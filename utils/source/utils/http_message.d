//! The messages of HTTP/1.1 as a small local server needs them: a request read from a stream
//! of bytes (readRequest), the head of a response (responseHead), an event of a response of
//! events (eventText: `text/event-stream`), and where a handler writes its response
//! (HttpReply). One request a connection: no keep-alive, no chunked bodies, no TLS.
module utils.http_message;

//! A request, as much of it as a handler needs
struct HttpRequest
{
    string method; // as sent: GET, POST, ...
    string path; // of the target, without its query
    string query; // after the "?"; empty for none
    string[string] headers; // by name in lower case; a header given twice: its values joined by ", "
    string content; // the body; empty for none

    //! @returns the value of the header `name` (in lower case); null if it wasn't sent
    string header(string name) const pure nothrow @safe
    {
        const value = name in headers;
        return value ? *value : null;
    }
}

//! A request that can't be served: the status to answer it with, and why
class HttpException : Exception
{
    int status;

    this(int status, string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
        this.status = status;
    }
}

//! Where a handler writes the response of a request: either whole (respond), or as events
//! sent one by one until the handler returns (startEvents, then event). A write that fails
//! throws (the client is gone)
interface HttpReply
{
    //! @brief The whole response, once
    //! @param headers - name and value of each; Content-Length and Connection are added
    void respond(int status, const string[2][] headers, const(char)[] content);

    //! @brief Starts a response of events (200, text/event-stream), once, instead of respond
    void startEvents(const string[2][] headers);

    //! @brief Sends an event of `data` (after startEvents), at once
    void event(const(char)[] data);

    //! @returns true once the client closed its connection: nobody reads the response. Waits for nothing; from the
    //!   thread serving the request
    bool clientGone();
}

//! The limits of a request read
struct HttpLimits
{
    size_t head = 16 * 1024; // bytes of the request line and the headers
    size_t content = 4 * 1024 * 1024; // bytes of the body
}

//! @brief Reads one request from a stream of bytes
//! @param read - fills the buffer with the next bytes of the stream and returns how many; 0
//!   at its end
//! @param expects - called before the body is read if the client waits for a go-ahead
//!   (`Expect: 100-continue`): the server sends continueHead then; null: nothing
//! @returns false if the stream ended before its first byte (a connection opened and closed)
//! @throws HttpException for a request that can't be served: not HTTP/1.x (400, 505), too
//!   large (431, 413), a body without its length (411) or chunked (501), ended early (400)
bool readRequest(scope size_t delegate(ubyte[] buffer) read, out HttpRequest request,
    scope void delegate() expects = null, HttpLimits limits = HttpLimits.init)
{
    import std.algorithm.searching : countUntil;
    import std.conv : ConvException, to;
    import std.string : representation;

    ubyte[] bytes; // read so far
    ubyte[4096] buffer;
    ptrdiff_t headEnd = -1;
    while (headEnd < 0)
    {
        const got = read(buffer[]);
        if (got == 0)
        {
            if (bytes.length == 0)
                return false;
            throw new HttpException(400, "the request ended before the end of its headers");
        }
        // The end of the head may lie across two reads: look from 3 bytes back
        const from = bytes.length < 3 ? 0 : bytes.length - 3;
        bytes ~= buffer[0 .. got];
        const at = bytes[from .. $].countUntil("\r\n\r\n".representation);
        if (at >= 0)
            headEnd = from + at;
        else if (bytes.length > limits.head)
            throw new HttpException(431, "the headers of the request are too large");
    }
    if (headEnd > limits.head)
        throw new HttpException(431, "the headers of the request are too large");
    parseHead(cast(string) bytes[0 .. headEnd].idup, request);

    if (request.header("transfer-encoding").length)
        throw new HttpException(501, "a chunked body is not supported: send Content-Length");
    size_t length;
    const given = request.header("content-length");
    if (given.length)
    {
        try
            length = given.to!size_t;
        catch (ConvException)
            throw new HttpException(400, "Content-Length is not a number");
    }
    else if (request.method == "POST" || request.method == "PUT")
        throw new HttpException(411, "the request needs Content-Length");
    if (length > limits.content)
        throw new HttpException(413, "the body of the request is too large");

    auto content = bytes[headEnd + 4 .. $];
    if (content.length < length && expects !is null && request.header("expect") == "100-continue")
        expects();
    while (content.length < length)
    {
        const got = read(buffer[]);
        if (got == 0)
            throw new HttpException(400, "the request ended before the end of its body");
        content ~= buffer[0 .. got];
    }
    request.content = cast(string) content[0 .. length].idup;
    return true;
}

// Reads the request line and the headers
private void parseHead(string head, ref HttpRequest request)
{
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : countUntil, startsWith;
    import std.array : array;
    import std.string : strip, toLower;

    auto lines = head.splitter("\r\n");
    const parts = lines.front.splitter(' ').array;
    lines.popFront();
    if (parts.length != 3 || parts[0].length == 0 || parts[1].length == 0 || parts[1][0] != '/')
        throw new HttpException(400, "not a request of HTTP");
    if (!parts[2].startsWith("HTTP/1."))
        throw new HttpException(505, "only HTTP/1.1 is served");
    request.method = parts[0];
    const mark = parts[1].countUntil('?');
    request.path = mark < 0 ? parts[1] : parts[1][0 .. mark];
    request.query = mark < 0 ? null : parts[1][mark + 1 .. $];
    foreach (line; lines)
    {
        const colon = line.countUntil(':');
        if (colon <= 0)
            throw new HttpException(400, "a header of the request has no name");
        const name = line[0 .. colon].toLower, value = line[colon + 1 .. $].strip;
        if (auto had = name in request.headers)
            *had ~= ", " ~ value;
        else
            request.headers[name] = value;
    }
}

//! The head a server sends for `Expect: 100-continue` before it reads the body
enum string continueHead = "HTTP/1.1 100 Continue\r\n\r\n";

//! @returns the head of a response: the status line, the headers, the empty line
string responseHead(int status, const string[2][] headers) pure @safe
{
    import std.conv : to;

    auto head = "HTTP/1.1 " ~ status.to!string ~ " " ~ reasonOf(status) ~ "\r\n";
    foreach (header; headers)
        head ~= header[0] ~ ": " ~ header[1] ~ "\r\n";
    return head ~ "\r\n";
}

// The words of a status
private string reasonOf(int status) pure nothrow @safe @nogc
{
    switch (status)
    {
    case 200: return "OK";
    case 202: return "Accepted";
    case 204: return "No Content";
    case 400: return "Bad Request";
    case 401: return "Unauthorized";
    case 403: return "Forbidden";
    case 404: return "Not Found";
    case 405: return "Method Not Allowed";
    case 411: return "Length Required";
    case 413: return "Content Too Large";
    case 431: return "Request Header Fields Too Large";
    case 500: return "Internal Server Error";
    case 501: return "Not Implemented";
    case 505: return "HTTP Version Not Supported";
    default: return "Status";
    }
}

//! @returns an event of a text/event-stream carrying `data`: a `data:` line for each of its
//!   lines, then the empty line that ends the event
string eventText(const(char)[] data) pure @safe
{
    import std.algorithm.iteration : splitter;

    auto text = "event: message\n";
    foreach (line; data.splitter('\n'))
        text ~= "data: " ~ line ~ "\n";
    return text ~ "\n";
}

version (unittest)
{
    // Reads `text` as a stream that gives `step` bytes a read
    private bool readText(string text, out HttpRequest request, size_t step = 7, scope void delegate() expects = null,
        HttpLimits limits = HttpLimits.init)
    {
        size_t at;
        return readRequest((ubyte[] buffer) {
            import std.algorithm.comparison : min;

            const n = min(step, buffer.length, text.length - at);
            buffer[0 .. n] = cast(const(ubyte)[]) text[at .. at + n];
            at += n;
            return n;
        }, request, expects, limits);
    }

    // The status of the HttpException reading `text` throws; 0 if none
    private int statusOf(string text, HttpLimits limits = HttpLimits.init)
    {
        HttpRequest request;
        try
            readText(text, request, 7, null, limits);
        catch (HttpException e)
            return e.status;
        return 0;
    }
}

@("readRequest: the method, the path and its query, the headers by lower-case name, the body; whatever the reads give")
unittest
{
    const text = "POST /mcp?x=1&y=2 HTTP/1.1\r\nHost: 127.0.0.1:8765\r\nContent-Type:application/json\r\n"
        ~ "Accept: application/json\r\nACCEPT:  text/event-stream \r\nContent-Length: 12\r\n\r\n{\"id\": \"я\"}and more";
    foreach (step; [1, 2, 3, 7, 4096])
    {
        HttpRequest r;
        assert(readText(text, r, step));
        assert(r.method == "POST" && r.path == "/mcp" && r.query == "x=1&y=2");
        assert(r.header("host") == "127.0.0.1:8765" && r.header("content-type") == "application/json");
        assert(r.header("accept") == "application/json, text/event-stream", "given twice: joined");
        assert(r.header("origin") is null);
        assert(r.content == "{\"id\": \"я\"}", "as long as Content-Length says, in bytes");
    }

    HttpRequest get;
    assert(readText("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", get));
    assert(get.method == "GET" && get.path == "/" && get.query is null && get.content is null);
    HttpRequest none;
    assert(!readText("", none), "a connection opened and closed");
}

@("readRequest: a request that can't be served says its status")
unittest
{
    assert(statusOf("GET / HTTP/1.1\r\nHost: a") == 400, "ended in its headers");
    assert(statusOf("hello\r\n\r\n") == 400 && statusOf("GET mcp HTTP/1.1\r\n\r\n") == 400);
    assert(statusOf("GET / HTTP/1.1\r\n: nameless\r\n\r\n") == 400);
    assert(statusOf("GET / HTTP/2\r\n\r\n") == 505);
    assert(statusOf("POST / HTTP/1.1\r\n\r\n") == 411, "a POST without its length");
    assert(statusOf("POST / HTTP/1.1\r\nContent-Length: many\r\n\r\n") == 400);
    assert(statusOf("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n") == 501);
    assert(statusOf("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nabc") == 400, "ended in its body");
    assert(statusOf("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nabcde", HttpLimits(16 * 1024, 4)) == 413);
    assert(statusOf("GET / HTTP/1.1\r\nX: 0123456789012345678901234567890123456789\r\n\r\n", HttpLimits(32, 4)) == 431);
    assert(statusOf("GET / HTTP/1.1\r\nHost: a\r\n\r\n") == 0);
}

@("readRequest: a client waiting for a go-ahead is told before its body is read, only then")
unittest
{
    const head = "POST / HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\n";
    int told;
    HttpRequest waited;
    size_t at;
    // The body comes only after the go-ahead
    assert(readRequest((ubyte[] buffer) {
            const text = told ? head ~ "abc" : head;
            const n = text.length - at;
            buffer[0 .. n] = cast(const(ubyte)[]) text[at .. $];
            at += n;
            return n;
        }, waited, () { told++; }));
    assert(told == 1 && waited.content == "abc");

    HttpRequest whole;
    assert(readText(head ~ "abc", whole, 4096, () { told++; }) && told == 1, "the body is there already");
    HttpRequest plain;
    assert(readText("POST / HTTP/1.1\r\nContent-Length: 3\r\n\r\nabc", plain, 1, () { told++; }) && told == 1,
        "not asked for");
}

@("responseHead, eventText: the texts sent")
unittest
{
    assert(responseHead(202, null) == "HTTP/1.1 202 Accepted\r\n\r\n");
    assert(responseHead(200, [["Content-Type", "application/json"], ["Content-Length", "2"]])
        == "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n");
    assert(responseHead(401, null) == "HTTP/1.1 401 Unauthorized\r\n\r\n");
    import std.algorithm : endsWith, startsWith;

    const unknown = responseHead(418, null); // no reason phrase of its own
    assert(unknown.startsWith("HTTP/1.1 418 ") && unknown.endsWith("\r\n\r\n"), unknown);
    assert(eventText(`{"id": 1}`) == "event: message\ndata: {\"id\": 1}\n\n");
    assert(eventText("a\nb") == "event: message\ndata: a\ndata: b\n\n");
}
