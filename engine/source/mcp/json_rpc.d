//! The messages of JSON-RPC 2.0 as MCP uses them: one message a text, read into a Message
//! or refused with the error to answer; responses and notifications written as compact text
//! (one line: the stdio transport of MCP separates messages by newlines). No batches: MCP
//! dropped them (protocol version 2025-06-18). Every text written is UTF-8: a byte that is not is
//! U+FFFD (utils/utf.repairedUtf8), as a string of a program of run_script may hold a half of a
//! surrogate pair (a text cut in the middle of a character), echoed in a value, a name or an error. So is a text read.
module mcp.json_rpc;

import std.json : JSONValue;
import utils.utf : repairedUtf8;

//! The error codes of JSON-RPC 2.0, and those MCP adds (revision 2026-07-28)
enum ErrorCode : int
{
    parseError = -32_700, // not JSON
    invalidRequest = -32_600, // JSON, but not a message
    methodNotFound = -32_601,
    invalidParams = -32_602,
    internalError = -32_603,
    headerMismatch = -32_020, // a header of HTTP says other than the request (its version, its method)
    missingRequiredClientCapability = -32_021, // the answer needs a capability the client didn't declare
    unsupportedProtocolVersion = -32_022, // data: the versions the server speaks, the one asked
}

//! Thrown for a request that can't be served: the error to answer it with
class RequestError : Exception
{
    ErrorCode code;
    JSONValue data; // what the error tells besides its message; null for none

    this(ErrorCode code, string msg, JSONValue data = JSONValue(null), string file = __FILE__, size_t line = __LINE__)
        @safe
    {
        super(msg, file, line);
        this.code = code;
        this.data = data;
    }
}

//! What a message is
enum MessageKind : ubyte
{
    request, // method and id: wants a response
    notification, // method, no id
    response, // id and result or error: the answer to a request of ours
}

//! A message received
struct Message
{
    MessageKind kind;
    JSONValue id; // a string or an integer (request, response)
    string method; // request, notification
    JSONValue params; // an object or an array; null if none
    JSONValue result; // response: its result, or null with error set
    JSONValue error; // response: the error object, null if none
}

//! Thrown by parseMessage: the error to answer, with the id of the request if it was read
class MessageException : Exception
{
    ErrorCode code;
    JSONValue id; // null if unknown

    this(ErrorCode code, string msg, JSONValue id = JSONValue(null), string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(msg, file, line);
        this.code = code;
        this.id = id;
    }
}

//! The deepest a message of a client nests: JSON is read by recursion, on the stack of a thread of its connection
//! (512 KB on macOS: some 1000 levels end the application)
enum int maxRequestDepth = 128;

//! No limit of the depth, for a text of our own: an answer nests as its program made it (parseMessage)
enum int anyDepth = -1;

//! @brief Reads one message.
//! @param maxDepth - the deepest it may nest, or anyDepth
//! @throws MessageException if `text` is not JSON, or is one the server can't hold (a number out of range, nested
//!   too deep) (parseError), or not a message of JSON-RPC 2.0 (invalidRequest), with the id when the message had a
//!   valid one
Message parseMessage(const(char)[] text, int maxDepth = maxRequestDepth)
{
    import std.json : JSONType, parseJSON;
    import utils.utf : isUtf8;

    if (!isUtf8(text))
        text = repairedUtf8(text.idup);
    JSONValue json;
    try
        json = parseJSON(text, maxDepth);
    catch (Exception e) // of the JSON, of a number that doesn't fit (ConvException), of a broken escape (UTFException)
        throw new MessageException(ErrorCode.parseError, "Parse error: " ~ e.msg, idIn(text));
    if (json.type != JSONType.object)
        throw new MessageException(ErrorCode.invalidRequest, "Invalid request: a message is a JSON object");

    Message message;
    // The id first, so that an error about the rest answers the request
    const id = "id" in json.object;
    if (id)
    {
        if (id.type != JSONType.string && id.type != JSONType.integer && id.type != JSONType.uinteger)
            throw new MessageException(ErrorCode.invalidRequest, "Invalid request: an id is a string or an integer");
        message.id = *id;
    }
    void refuse(string why)
    {
        throw new MessageException(ErrorCode.invalidRequest, "Invalid request: " ~ why, message.id);
    }

    const version_ = "jsonrpc" in json.object;
    if (!version_ || version_.type != JSONType.string || version_.str != "2.0")
        refuse(`"jsonrpc" must be "2.0"`);
    if (const method = "method" in json.object)
    {
        if (method.type != JSONType.string)
            refuse(`"method" is a string`);
        message.method = method.str;
        message.kind = id ? MessageKind.request : MessageKind.notification;
        if (const params = "params" in json.object)
        {
            if (params.type != JSONType.object && params.type != JSONType.array)
                refuse(`"params" is an object or an array`);
            message.params = *params;
        }
        return message;
    }
    if (!id)
        refuse(`a message has a "method", or an "id" and a "result" or an "error"`);
    message.kind = MessageKind.response;
    if (const result = "result" in json.object)
        message.result = *result;
    else if (const error = "error" in json.object)
        message.error = *error;
    else
        refuse(`a response has a "result" or an "error"`);
    return message;
}

// The id of the message `text` that can't be read as a whole: of its outer object, followed by "," or "}"; null if
// there is none that can be an id. Without recursion, whatever the text is
private JSONValue idIn(const(char)[] text) nothrow
{
    import std.algorithm.searching : canFind;
    import std.json : JSONType, parseJSON;

    size_t i;
    // The string or the word that starts at i, i after it
    const(char)[] token()
    {
        const start = i;
        if (text[i] == '"')
        {
            for (++i; i < text.length && text[i] != '"'; ++i)
                if (text[i] == '\\')
                    ++i;
            i = i < text.length ? i + 1 : text.length;
        }
        else
            while (i < text.length && !"{}[],:\" \t\r\n".canFind(text[i]))
                ++i;
        return text[start .. i];
    }

    void skipSpace()
    {
        while (i < text.length && " \t\r\n".canFind(text[i]))
            ++i;
    }

    try
    {
        size_t depth;
        const(char)[] key; // the last string of the outer object, when ":" follows it
        while (i < text.length)
        {
            const c = text[i];
            if (c == '{' || c == '[')
                ++depth;
            else if (c == '}' || c == ']')
            {
                if (depth <= 1)
                    break;
                --depth;
            }
            else if (c != ',' && c != ':' && !" \t\r\n".canFind(c))
            {
                const found = token();
                skipSpace();
                if (depth != 1 || found != `"id"` || i >= text.length || text[i] != ':')
                    continue;
                ++i;
                skipSpace();
                if (i >= text.length)
                    break;
                const value = token();
                skipSpace();
                if (value.length == 0 || i >= text.length || (text[i] != ',' && text[i] != '}'))
                    break;
                auto id = parseJSON(value);
                return id.type == JSONType.string || id.type == JSONType.integer || id.type == JSONType.uinteger ? id
                    : JSONValue(null);
            }
            ++i;
        }
    }
    catch (Exception)
    {
        // no id
    }
    return JSONValue(null);
}

//! @returns the text of a successful response to the request `id`
string responseText(const JSONValue id, const JSONValue result)
{
    JSONValue message = ["jsonrpc": "2.0"];
    message["id"] = id;
    message["result"] = result;
    return repairedUtf8(message.toString);
}

//! @returns the text of an error response; `id` null if the request couldn't be read
//! @param data - what the error tells besides its message; null for none
string errorText(const JSONValue id, ErrorCode code, const(char)[] message, const JSONValue data = JSONValue(null))
{
    JSONValue error = ["code": JSONValue(cast(int) code), "message": JSONValue(message.idup)];
    if (!data.isNull)
        error["data"] = data;
    JSONValue response = ["jsonrpc": "2.0"];
    response["id"] = id;
    response["error"] = error;
    return repairedUtf8(response.toString);
}

//! @returns the text of a notification; `params` null for none
string notificationText(const(char)[] method, const JSONValue params)
{
    JSONValue message = ["jsonrpc": "2.0", "method": method.idup];
    if (!params.isNull)
        message["params"] = params;
    return repairedUtf8(message.toString);
}

@("parseMessage: a request, a notification, a response")
unittest
{
    auto request = parseMessage(`{"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "x"}}`);
    assert(request.kind == MessageKind.request);
    assert(request.id.integer == 7 && request.method == "tools/call" && request.params["name"].str == "x");

    auto stringId = parseMessage(`{"jsonrpc": "2.0", "id": "a-1", "method": "ping"}`);
    assert(stringId.kind == MessageKind.request && stringId.id.str == "a-1");
    assert(stringId.params.isNull);

    auto notification = parseMessage(`{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    assert(notification.kind == MessageKind.notification && notification.method == "notifications/initialized");

    auto response = parseMessage(`{"jsonrpc": "2.0", "id": 3, "result": {}}`);
    assert(response.kind == MessageKind.response && response.id.integer == 3 && response.error.isNull);

    auto failed = parseMessage(`{"jsonrpc": "2.0", "id": 4, "error": {"code": -1, "message": "no"}}`);
    assert(failed.kind == MessageKind.response && failed.error["message"].str == "no");
}

@("parseMessage: not JSON is a parse error, a wrong message an invalid request with its id")
unittest
{
    import std.exception : collectException;

    auto notJson = collectException!MessageException(parseMessage(`{"jsonrpc": `));
    assert(notJson !is null && notJson.code == ErrorCode.parseError && notJson.id.isNull);

    foreach (text; [`[]`, `[{"jsonrpc": "2.0", "id": 1, "method": "ping"}]`, `"ping"`, `{"id": 1, "method": "ping"}`,
            `{"jsonrpc": "1.0", "id": 1, "method": "ping"}`, `{"jsonrpc": "2.0", "id": 1, "method": 5}`,
            `{"jsonrpc": "2.0", "id": 1}`, `{"jsonrpc": "2.0", "id": 1.5, "method": "ping"}`,
            `{"jsonrpc": "2.0", "id": null, "method": "ping"}`, `{"jsonrpc": "2.0", "id": 1, "method": "x", "params": 3}`])
    {
        auto e = collectException!MessageException(parseMessage(text));
        assert(e !is null && e.code == ErrorCode.invalidRequest, text);
    }
    // The id is answered when it was valid
    auto withId = collectException!MessageException(parseMessage(`{"jsonrpc": "2.0", "id": 9, "method": 5}`));
    assert(withId.id.integer == 9);
}

@("parseMessage: JSON the server can't hold is refused, with the id of its request: nested too deep, a number out of range, a broken pair")
unittest
{
    import std.array : replicate;
    import std.exception : collectException;

    const deep = "[".replicate(1000) ~ "]".replicate(1000);
    foreach (value; [deep, "100000000000000000000", "1e999", `"\ud800"`, `"\ud800\u0041"`])
        foreach (text; [`{"jsonrpc": "2.0", "id": 9, "method": "x", "params": {"id": 5, "a": ` ~ value ~ `}}`,
                `{"method": "x\\"id\\": 1", "params": [{"id": 5}, ` ~ value ~ `], "jsonrpc": "2.0", "id" : 9}`])
        {
            Exception thrown;
            try
                parseMessage(text);
            catch (Exception e)
                thrown = e;
            auto refused = cast(MessageException) thrown;
            assert(refused !is null && refused.code == ErrorCode.parseError, value[0 .. value.length < 30 ? $ : 30]);
            assert(refused.id == JSONValue(9), refused.id.toString);
        }
    auto named = collectException!MessageException(parseMessage(`{"id": "a\"1", "x": 1e999}`));
    assert(named.id.str == `a"1`);
    auto cut = collectException!MessageException(parseMessage(`{"jsonrpc": "2.0", "id": 9`));
    assert(cut.id.isNull, "a message cut short: its id may be too");
}

@("parseMessage: bytes that are not UTF-8 are read as U+FFFD")
unittest
{
    auto message = parseMessage("{\"jsonrpc\": \"2.0\", \"id\": 1, \"method\": \"x\", \"params\": {\"name\": \"a\xFFb\"}}");
    assert(message.params["name"].str == "a\uFFFDb");
}

@("responseText: bytes that are not UTF-8 are written as U+FFFD, so is a message of an error and of a notification")
unittest
{
    import std.json : parseJSON;
    import utils.utf : isUtf8;

    // A half of a surrogate pair as QuickJS writes a string cut in the middle of a character
    enum half = "ab\xED\xA0\x80c";
    foreach (text; [responseText(JSONValue(1), JSONValue([half: half])),
            errorText(JSONValue(1), ErrorCode.internalError, half),
            notificationText("x", JSONValue([half: 1]))])
    {
        assert(isUtf8(text), text);
        parseJSON(text);
    }
    const written = parseJSON(responseText(JSONValue(1), JSONValue(["a": half])))["result"]["a"].str;
    assert(written == "ab\uFFFD\uFFFD\uFFFDc", written); // a U+FFFD a byte (utils/utf)
}

@("responseText, errorText, notificationText: one line of JSON-RPC 2.0")
unittest
{
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    auto response = parseJSON(responseText(JSONValue(7), JSONValue(["a": "line\nbreak"])));
    assert(response["jsonrpc"].str == "2.0" && response["id"].integer == 7 && response["result"]["a"].str == "line\nbreak");
    assert(!responseText(JSONValue("x"), JSONValue(["a": "line\nbreak"])).canFind('\n'));

    auto error = parseJSON(errorText(JSONValue(null), ErrorCode.parseError, "not JSON"));
    assert(error["id"].isNull && error["error"]["code"].integer == -32_700 && error["error"]["message"].str == "not JSON");
    assert("data" !in error["error"].object);
    auto withData = parseJSON(errorText(JSONValue(2), ErrorCode.unsupportedProtocolVersion, "Unsupported protocol version",
        JSONValue(["requested": "1900-01-01"])));
    assert(withData["error"]["code"].integer == -32_022 && withData["error"]["data"]["requested"].str == "1900-01-01");

    auto notification = parseJSON(notificationText("notifications/progress", JSONValue(["progress": 1])));
    assert(notification["method"].str == "notifications/progress" && notification["params"]["progress"].integer == 1);
    assert("id" !in notification.object);
    assert("params" !in parseJSON(notificationText("x", JSONValue(null))).object);
}
