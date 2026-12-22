//! McpSession: one MCP session over a stream of messages: of one client, from `initialize` to
//! its end, or of the stateless requests (revision 2026-07-28, served without `initialize`) a
//! transport hands it, of any number of clients, their ids told apart by the transport (they
//! key the calls running). It takes each message received as text and sends what it answers to
//! a MessageSink: it knows no transport (stdio, HTTP, a socket of the window). It negotiates the
//! protocol, lists its tools and calls them; what a tool does is the tool's (a Tool of its registry).
module mcp.session;

import core.time : Duration;
import mcp.call_journal : InvestigationStep;
import mcp.json_rpc : ErrorCode, Message, RequestError;
import std.json : JSONValue;

import mcp.request_meta : legacyProtocolVersions, statelessProtocolVersions;
import mcp.request_meta : RequestMeta;
import mcp.running_calls : Call, CallObserver, RunningCalls, StartCall;

//! Where a session sends its messages (responses, notifications), each one a text. Its
//! implementation is the transport's; it may be called from any thread
interface MessageSink
{
    //! @param request - the id of the request of the client the message belongs to: its
    //!   response, or a notification of its progress; null for a message of no request (the
    //!   error of a message that couldn't be read). A transport with a channel per request
    //!   (HTTP) sends the message there; one with a single stream (stdio) ignores it
    //! @param answers - the message is the response of `request` (its result, an error, or the task it became):
    //!   nothing more comes for it
    void send(string message, const JSONValue request, bool answers);
}

//! What the server tells a client about itself in `initialize`
struct ServerInfo
{
    string name;
    string version_;
    string instructions; // for the model: how to use the tools; empty for none
}

//! What a client told about itself: in `initialize`, or in `_meta` of a stateless request
struct ClientInfo
{
    string name;
    string version_;
}

//! @returns `client` as the answers name it: `codex 0.9`; null for a client without a name
string clientText(const ClientInfo client) pure @safe
{
    return client.name.length == 0 ? null : client.version_.length ? client.name ~ " " ~ client.version_ : client.name;
}

@("clientText: the name and the version; none without a name")
unittest
{
    assert(clientText(ClientInfo("codex", "0.9")) == "codex 0.9" && clientText(ClientInfo("codex")) == "codex");
    assert(clientText(ClientInfo(null, "1")) is null);
}

//! Who a call of a tool comes from, as the tools record it (the investigation it names, the finding it adds)
struct Caller
{
    ClientInfo client; //!< of its request: in `_meta` (stateless), or `initialize` (a legacy session)
    uint session; //!< the legacy session of its request, as its owner keys it (McpSession); 0: none, a stateless one
}

//! The hints MCP gives a client about a tool (`annotations`): a client may ask the user
//! before it calls one that changes something
struct ToolAnnotations
{
    bool readOnly; // changes nothing
    bool destructive; // may destroy what is there (overwrite a file); only if not readOnly
    bool idempotent; // calling it again with the same arguments changes nothing more
}

//! What a tool answers: a text for the model, and the same as data when the tool has an
//! output schema
struct ToolResult
{
    string text;
    JSONValue structured; // an object matching the output schema; null if none
    bool isError; // the call failed: `text` says why and what to do
}

//! The most characters of one answer (of a program, the findings). Claude Code gives the model the data of an answer
//! as JSON, and one past 50,000 characters it writes to a file instead: the rest up to there is for the notes and marks
//! added to an answer
enum size_t answerBudget = 40_000;

//! @returns the answer of a tool whose text is `head`, then `rows` (the lines that show the
//!   items of `data`), then `tail`; rows and tail are empty or lines each after a "\n". The
//!   lines of head and tail are the `notes` of the data too: a client may give the model the
//!   data alone (Claude Code does), and they say what its fields don't say in words: what was
//!   looked at, how the question was understood, the call that goes on
ToolResult notedResult(string head, string rows, string tail, JSONValue data)
{
    import std.algorithm.iteration : filter, map, splitter;
    import std.array : array;

    auto result = ToolResult(head ~ rows ~ tail, data);
    result.structured["notes"] = (head ~ tail).splitter('\n').filter!(line => line.length).map!(line => JSONValue(line)).array;
    return result;
}

//! @brief Adds a line to the text of `result` and, if it has data, to the notes of its data
//! (notedResult)
void addNote(ref ToolResult result, string line)
{
    import std.json : JSONType;

    result.text ~= "\n" ~ line;
    if (result.structured.type != JSONType.object)
        return;
    if ("notes" in result.structured.object)
        result.structured["notes"].array ~= JSONValue(line);
    else
        result.structured["notes"] = [JSONValue(line)];
}

//! Thrown by a tool for a call it can't do (an argument out of range, no such log): the
//! model gets its message as the result of the call, marked an error, and can call again
class ToolError : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! What a tool may do while it runs, besides answering
struct CallContext
{
    private MessageSink _sink;
    private JSONValue _request; // the id of the request of the call
    private JSONValue _progressToken; // null if the client asked for no progress
    private Call _call; // null: a call nobody cancels
    private Caller _caller;

    //! @returns who the call comes from
    Caller caller() const pure nothrow @nogc
    {
        return _caller;
    }

    //! @returns the context of a call from `caller` that nobody is told of or cancels: a tool called by a test
    static CallContext from(Caller caller) pure nothrow @nogc
    {
        CallContext context;
        context._caller = caller;
        return context;
    }

    //! @returns true once the call was cancelled (`notifications/cancelled`, tasks/cancel of the task it became, the
    //!   session ended): nobody wants its answer any more. Any thread
    bool cancelled() const nothrow @nogc
    {
        return _call !is null && _call.cancelled;
    }

    //! @returns true if the client asked to be told how far the call has got
    bool wantsProgress() const pure nothrow @nogc
    {
        return !_progressToken.isNull;
    }

    //! @brief Tells the client how far the call has got, if it asked to be told
    //! (`_meta.progressToken` of the call) and the call still answers its request; nothing otherwise: a task of MCP
    //! has no progress (its statusMessage tells how long it runs)
    //! @param total - 0 if unknown
    void progress(double done, double total = 0, string message = null)
    {
        import mcp.json_rpc : notificationText;

        if (_progressToken.isNull)
            return;
        JSONValue params = ["progress": JSONValue(done)];
        params["progressToken"] = _progressToken;
        if (total > 0)
            params["total"] = total;
        if (message.length)
            params["message"] = message;
        const text = notificationText("notifications/progress", params);
        if (_call is null)
            return _sink.send(text, _request, false);
        _call.whileAnswering({ _sink.send(text, _request, false); });
    }
}

//! A tool of the server
struct Tool
{
    string name; // what the model calls it by: stable
    string title; // for people; empty for none
    string description; // for the model: what it does and when to use it
    JSONValue inputSchema; // JSON Schema of its arguments: an object
    JSONValue outputSchema; // JSON Schema of `ToolResult.structured`; null if none
    ToolAnnotations annotations;
    //! The argument that names the investigation of run_script a call is of (`investigation`, `name`), and what a call
    //! answered without an error does to it: for the journal of the window (mcp/log_session reads them, call_journal);
    //! the session only keeps them. Empty: a call of no investigation
    string investigationArgument;
    InvestigationStep investigationStep;
    //! The argument that is the code a call runs (`script`): the journal of the window shows it, its lines kept,
    //! apart from the short text of the other arguments, up to maxCode of mcp.call_journal (16 KB, cut past it with
    //! "…"). Empty: none
    string codeArgument;
    //! The longest a call runs, if it may become a task of MCP (mcp/running_calls): a call of a client that takes
    //! tasks that runs longer than TaskSettings.answerWithin answers by a task. Zero: it never becomes one
    Duration taskLimit;
    //! Runs a call: `arguments` is an object (empty if none were given). Throws ToolError
    //! for a call it can't do; any other exception is an internal error of the server
    ToolResult delegate(const JSONValue arguments, CallContext context) run;
}

//! @brief One MCP session (see the module): give it every message received, in order (`receive`), on one
//! thread; it sends its answers to the sink. A call of a tool runs apart (mcp/running_calls) and its
//! answer is sent from there: the session goes on reading messages, so a call can be
//! cancelled (`notifications/cancelled`), and other requests are answered meanwhile. A call of a stateless request
//! may be answered by a task of MCP instead (Tool.taskLimit), its result asked for later (tasks/get). end()
//! cancels the calls running, those of tasks too, and waits for them.
final class McpSession
{
    import core.sync.mutex : Mutex;
    import core.time : MonoTime;

    private ServerInfo _server;
    private Tool[] _tools;
    private MessageSink _sink;
    private ClientInfo _client; // under _clientLock: read by the calls, written by receive()
    private string _protocolVersion; // agreed in `initialize`; empty before; written under _clientLock
    private Mutex _clientLock;
    private RunningCalls _calls;
    private uint _key;

    //! @param calls - runs the calls of tools (made by the owner, with the tasks they may become); null: on threads
    //!   of their own, no observer, tasks of their own
    //! @param key - of this session among the sessions of its server, as its owner keys them: the calls of its legacy
    //!   requests carry it (Caller.session); not 0
    this(ServerInfo server, Tool[] tools, MessageSink sink, RunningCalls calls, uint key)
    {
        import mcp.mcp_tasks : McpTasks;

        assert(key != 0, "0 is the key of no session");
        _key = key;
        _server = server;
        _tools = tools;
        _sink = sink;
        _calls = calls !is null ? calls : new RunningCalls(new McpTasks);
        _clientLock = new Mutex;
    }

    //! @brief The session ends: cancels the calls running (they send no answer; the tasks of those that became one
    //! end cancelled) and waits for them to return; messages received after it are ignored
    void end()
    {
        _calls.end();
    }

    //! @returns true while a call runs or the result of a task is kept, at `now`: the session is not idle. Any thread
    bool keepsWork(MonoTime now)
    {
        return _calls.keepsWork(now);
    }

    //! @returns true once `initialize` was answered
    bool initialized() const pure nothrow @nogc
    {
        return _protocolVersion.length != 0;
    }

    //! @returns true once the client said who it is: `initialize` answered, or a stateless request that named its
    //!   client read. Any thread
    bool clientKnown() const
    {
        synchronized (_clientLock)
            return clientKnownLocked;
    }

    //! @returns the first client known: the one `initialize` named, or the first a stateless request named; the
    //!   requests after it don't change it (a session over HTTP serves the stateless requests of every client). Any
    //!   thread
    ClientInfo client() const
    {
        synchronized (_clientLock)
            return _client;
    }

    // clientKnown, _clientLock held
    private bool clientKnownLocked() const pure nothrow @nogc
    {
        return initialized || _client != ClientInfo.init;
    }

    //! @returns the version of the protocol agreed in `initialize`; empty before
    string protocolVersion() const pure nothrow @nogc
    {
        return _protocolVersion;
    }

    //! @brief Handles one message received: a request is answered, a notification acted on,
    //! a response (the server sends no requests yet) ignored, a wrong message refused.
    void receive(const(char)[] text)
    {
        import mcp.json_rpc : MessageException, MessageKind, errorText, parseMessage, responseText;

        if (_calls.ended)
            return;
        Message message;
        try
            message = parseMessage(text);
        catch (MessageException e)
            return _sink.send(errorText(e.id, e.code, e.msg), e.id, !e.id.isNull); // of the request, if its id was read
        final switch (message.kind)
        {
        case MessageKind.notification:
            // `notifications/initialized` needs nothing
            if (message.method == "notifications/cancelled")
                if (const id = memberOf(message.params, "requestId"))
                    _calls.cancel(id.toString);
            return;
        case MessageKind.response:
            return; // the server sends no requests yet
        case MessageKind.request:
            import mcp.request_meta : isStateless, requestMeta;

            string response;
            try
            {
                // A stateless request is served alone, whatever came before it: no session to agree on
                const meta = isStateless(message.params) ? requestMeta(message.params) : RequestMeta.init;
                if (meta.stateless)
                    noteClient(meta);
                if (message.method == "tools/call" && (meta.stateless || initialized))
                    return startToolCall(message, meta); // answered by the call
                response = responseText(message.id, meta.stateless ? statelessAnswer(message) : answer(message));
            }
            catch (RequestError e)
                response = errorText(message.id, e.code, e.msg, e.data);
            catch (Exception e) // a bug of the server, or a result JSON can't hold (NaN): the request is still answered
                response = errorText(message.id, ErrorCode.internalError, "Internal error of the server: " ~ e.msg);
            _sink.send(response, message.id, true);
            return;
        }
    }

    // The result of a request, or a RequestError for its error response
    private JSONValue answer(ref const Message request)
    {
        if (request.method == "ping")
            return JSONValue(string[string].init);
        if (request.method == "initialize")
        {
            if (initialized)
                throw new RequestError(ErrorCode.invalidRequest, "Already initialized: a session is initialized once");
            return initialize(request.params);
        }
        if (!initialized)
            throw new RequestError(ErrorCode.invalidRequest, "Server not initialized: send initialize first");
        switch (request.method)
        {
        case "tools/list":
            return listTools();
        default:
            throw new RequestError(ErrorCode.methodNotFound, "Method not found: " ~ request.method);
        }
    }

    // The result of a stateless request but tools/call, or a RequestError for its error response
    private JSONValue statelessAnswer(ref const Message request)
    {
        import mcp.request_meta : discoverResult, markCacheable, markComplete;

        switch (request.method)
        {
        case "server/discover":
            return discoverResult(_server.name, _server.version_, _server.instructions);
        case "tools/list":
            auto result = listTools();
            markCacheable(result);
            markComplete(result, _server.name, _server.version_);
            return result;
        case "tasks/get":
            auto task = _calls.tasks.get(taskIdOf(request.params), MonoTime.currTime);
            markComplete(task, _server.name, _server.version_);
            return task;
        case "tasks/cancel":
            _calls.tasks.cancel(taskIdOf(request.params), MonoTime.currTime);
            return completeEmpty();
        case "tasks/update": // no tool asks the client anything: nothing to take, the task is only looked for
            _calls.tasks.ensureKnown(taskIdOf(request.params), MonoTime.currTime);
            return completeEmpty();
        default: // ping, logging/setLevel and initialize too: the new era has none of them
            throw new RequestError(ErrorCode.methodNotFound, "Method not found in protocol version "
                ~ statelessProtocolVersions[0] ~ ": " ~ request.method);
        }
    }

    // An empty result of a stateless request, marked complete
    private JSONValue completeEmpty()
    {
        import mcp.request_meta : markComplete;

        JSONValue result = JSONValue(string[string].init);
        markComplete(result, _server.name, _server.version_);
        return result;
    }

    // The task a request of tasks/* names; throws RequestError for none
    private string taskIdOf(const JSONValue params)
    {
        const id = stringOf(params, "taskId");
        if (!id.length)
            throw new RequestError(ErrorCode.invalidParams, "Missing the taskId");
        return id;
    }

    // The client a stateless request names, kept if none is known yet: what the user sees of the session
    // doesn't change with every request
    private void noteClient(in RequestMeta meta)
    {
        synchronized (_clientLock)
            if (!clientKnownLocked)
                _client = ClientInfo(meta.clientName, meta.clientVersion);
    }

    private JSONValue initialize(const JSONValue params)
    {
        import std.algorithm.searching : canFind;

        const asked = stringOf(params, "protocolVersion");
        if (asked.length == 0)
            throw new RequestError(ErrorCode.invalidParams, "initialize needs the protocolVersion of the client");
        synchronized (_clientLock)
        {
            _protocolVersion = legacyProtocolVersions.canFind(asked) ? asked : legacyProtocolVersions[0];
            if (const info = memberOf(params, "clientInfo"))
                _client = ClientInfo(stringOf(*info, "name"), stringOf(*info, "version"));
        }

        JSONValue result = ["protocolVersion": _protocolVersion];
        result["capabilities"] = ["tools": ["listChanged": false]];
        result["serverInfo"] = ["name": _server.name, "version": _server.version_];
        if (_server.instructions.length)
            result["instructions"] = _server.instructions;
        return result;
    }

    private JSONValue listTools()
    {
        JSONValue[] tools;
        foreach (const ref tool; _tools)
        {
            JSONValue item = ["name": tool.name, "description": tool.description];
            if (tool.title.length)
                item["title"] = tool.title;
            item["inputSchema"] = tool.inputSchema;
            if (!tool.outputSchema.isNull)
                item["outputSchema"] = tool.outputSchema;
            // Every hint given: the defaults of MCP are the cautious ones (destructive, open world)
            item["annotations"] = [
                "readOnlyHint": tool.annotations.readOnly,
                "destructiveHint": !tool.annotations.readOnly && tool.annotations.destructive,
                "idempotentHint": tool.annotations.idempotent,
                "openWorldHint": false, // the logs of this machine only
            ];
            tools ~= item;
        }
        return JSONValue(["tools": tools]);
    }

    // Starts a call of a tool apart; its answer is sent once it returns, unless cancelled; that of a stateless request
    // (`meta` read from it; RequestMeta.init for a request of a legacy session) marked complete, and a call of a
    // client that takes tasks may become one (Tool.taskLimit). Throws RequestError for a wrong call, answered here
    private void startToolCall(ref const Message request, in RequestMeta meta)
    {
        import mcp.json_rpc : errorText, responseText;
        import mcp.running_calls : CallError, CallOutcome, CallResponder;

        CallContext context;
        const tool = toolOf(request.params, context);
        JSONValue arguments = argumentsOf(request.params);
        JSONValue id = request.id;
        auto call = _calls.begin(id.toString, meta.wantsTasks ? tool.taskLimit : Duration.zero, CallResponder(
            (ref const CallOutcome outcome) {
                _sink.send(outcome.error.isNull ? responseText(id, outcome.result)
                    : errorText(id, outcome.error.get.code, outcome.error.get.message), id, true);
            },
            (JSONValue task) {
                import mcp.request_meta : markTask;

                markTask(task, _server.name, _server.version_);
                _sink.send(responseText(id, task), id, true);
            }));
        if (call is null) // the session ended since receive() looked
            return;
        context._call = call;
        context._request = id;
        context._caller = meta.stateless ? Caller(ClientInfo(meta.clientName, meta.clientVersion)) : Caller(client, _key);
        const stateless = meta.stateless;
        _calls.run(call, tool.name, clientText(context._caller.client), arguments, () {
            import mcp.request_meta : markComplete;

            CallOutcome outcome;
            ToolResult result;
            try
            {
                auto answer = callTool(tool, arguments, context, result);
                if (stateless)
                    markComplete(answer, _server.name, _server.version_);
                // Written whole once here, on purpose, and the text dropped: a result that can't be written (NaN,
                // or whatever JSON can't hold) fails here, where it is still an error of the call, not where it is
                // sent, or later in every tasks/get of the task it became. The cost is one more writing of an answer
                // of at most answerBudget characters a call
                cast(void) answer.toString;
                outcome.result = answer;
            }
            catch (Exception e) // a result JSON can't hold (NaN), a bug of the server
            {
                result = ToolResult("Internal error of the server: " ~ e.msg, JSONValue(null), true);
                outcome.error = CallError(ErrorCode.internalError, result.text);
            }
            outcome.failure = result.isError ? result.text : null;
            return outcome;
        });
    }

    // The tool a call names, and its context; throws RequestError for a wrong one
    private const(Tool)* toolOf(const JSONValue params, ref CallContext context)
    {
        const name = stringOf(params, "name");
        const tool = toolNamed(name);
        if (!tool)
            throw new RequestError(ErrorCode.invalidParams, name.length ? "Unknown tool: " ~ name : "Missing the tool name");
        context._sink = _sink;
        if (const meta = memberOf(params, "_meta"))
            if (const token = memberOf(*meta, "progressToken"))
                context._progressToken = *token;
        return tool;
    }

    // The arguments of a call: an object, empty if none were given
    private JSONValue argumentsOf(const JSONValue params)
    {
        import std.json : JSONType;

        JSONValue arguments = JSONValue(string[string].init);
        if (const given = memberOf(params, "arguments"))
        {
            if (given.type != JSONType.object)
                throw new RequestError(ErrorCode.invalidParams, "The arguments of a tool are an object");
            arguments = *given;
        }
        return arguments;
    }

    // The result of a call of `tool`; `result` what the tool answered
    private JSONValue callTool(const(Tool)* tool, const JSONValue arguments, CallContext context,
        out ToolResult result)
    {
        const name = tool.name;

        try
            result = tool.run(arguments, context);
        catch (ToolError e)
            result = ToolResult(e.msg, JSONValue(null), true);
        catch (Exception e)
            result = ToolResult("Internal error of the server: " ~ e.msg, JSONValue(null), true);
        // MCP: a tool with an output schema gives data with every result but an error
        if (!result.isError && result.structured.isNull && !tool.outputSchema.isNull)
            result = ToolResult("Internal error of the server: the tool " ~ name ~ " gave no structured result",
                JSONValue(null), true);

        JSONValue answer = ["content": [JSONValue(["type": "text", "text": result.text])]];
        if (!result.structured.isNull)
            answer["structuredContent"] = result.structured;
        if (result.isError)
            answer["isError"] = true;
        return answer;
    }

    private const(Tool)* toolNamed(string name) const
    {
        foreach (ref tool; _tools)
            if (tool.name == name)
                return &tool;
        return null;
    }
}

// The member `name` of `json` if it is an object that has it
private const(JSONValue)* memberOf(const ref JSONValue json, string name)
{
    import std.json : JSONType;

    return json.type == JSONType.object ? name in json.object : null;
}

// The string member `name` of `json`; empty if it has none
private string stringOf(const ref JSONValue json, string name)
{
    import std.json : JSONType;

    const member = memberOf(json, name);
    return member && member.type == JSONType.string ? member.str : null;
}

version (unittest)
{
    import mcp.mcp_tasks : McpTasks;
    import std.functional : toDelegate;

    private final class Collector : MessageSink
    {
        private string[] messages;

        private string[] requests; // of each message since the last take: the id as text and "!" if it answers

        void send(string message, const JSONValue request, bool answers)
        {
            synchronized (this)
            {
                messages ~= message;
                requests ~= request.toString ~ (answers ? "!" : "");
            }
        }

        //! The messages sent since the last call, parsed
        JSONValue[] take()
        {
            import std.algorithm.iteration : map;
            import std.array : array;
            import std.json : parseJSON;

            synchronized (this)
            {
                auto parsed = messages.map!(m => parseJSON(m)).array;
                messages = null;
                return parsed;
            }
        }

        //! Waits (up to 3 s) until `count` messages were sent since the last take, and takes them
        JSONValue[] take(size_t count)
        {
            import core.thread : Thread;
            import core.time : MonoTime, msecs, seconds;

            const deadline = MonoTime.currTime + 3.seconds;
            while (MonoTime.currTime < deadline)
            {
                synchronized (this)
                    if (messages.length >= count)
                        break;
                Thread.sleep(1.msecs);
            }
            return take();
        }
    }

    // The calls run on the thread of the session: the answers are there once receive returns
    private void inline(void delegate() call)
    {
        call();
    }

    // Set by a test: the tool `wait` returns once it is true or its call is cancelled
    private shared bool waitOver;
    private shared bool waitSawCancel;

    // A session with two tools: `echo` (read-only, with an output schema) answers its
    // argument `text`, tells progress and fails as asked; `save` changes something
    private McpSession testSession(Collector sink, void delegate(void delegate()) startCall = toDelegate(&inline),
        CallObserver observer = null, Alarms alarms = null, McpTasks tasks = null)
    {
        import std.functional : toDelegate;
        import std.json : parseJSON;

        Tool echo = {
            name: "echo", title: "Echo", description: "Answers its text",
            inputSchema: parseJSON(`{"type": "object", "properties": {"text": {"type": "string"}}}`),
            outputSchema: parseJSON(`{"type": "object", "properties": {"text": {"type": "string"}}}`),
            annotations: ToolAnnotations(true, false, true),
            run: (const JSONValue arguments, CallContext context) {
                const text = "text" in arguments.object ? arguments["text"].str : "";
                if (text == "fail")
                    throw new ToolError("no log with id 7; open logs: 3, 5");
                if (text == "crash")
                    throw new Exception("index out of range");
                if (text == "error") // a bug that isn't an exception: an assert, a range error
                    throw new Error("assertion failure");
                if (text == "nan") // a result that can't be written as JSON
                    return ToolResult("nan", JSONValue(["ratio": double.nan]));
                if (text == "bare") // no data, though the tool has an output schema
                    return ToolResult("bare");
                context.progress(1, 2, "half");
                return ToolResult("said: " ~ text, JSONValue(["text": text]));
            },
        };
        Tool wait = {
            name: "wait", description: "Waits until the test lets it go, or its call is cancelled",
            inputSchema: parseJSON(`{"type": "object"}`), taskLimit: 1.minutes,
            run: (const JSONValue arguments, CallContext context) {
                import core.atomic : atomicLoad, atomicStore;
                import core.thread : Thread;
                import core.time : msecs;

                while (!atomicLoad(waitOver) && !context.cancelled)
                    Thread.sleep(1.msecs);
                if (context.cancelled)
                    atomicStore(waitSawCancel, true);
                return ToolResult("waited");
            },
        };
        Tool save = {
            name: "save", description: "Saves a file",
            inputSchema: parseJSON(`{"type": "object"}`),
            annotations: ToolAnnotations(false, true, false),
            run: (const JSONValue arguments, CallContext context) => ToolResult("saved"),
        };
        return new McpSession(ServerInfo("log-tracy", "1.2.3", "Logs by number."), [echo, save, wait], sink,
            new RunningCalls(tasks !is null ? tasks : new McpTasks, startCall, observer, alarms), 1);
    }

    private void initialize(McpSession session, Collector sink)
    {
        session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18",
            "capabilities": {}, "clientInfo": {"name": "claude-code", "version": "2.1.0"}}}`);
        session.receive(`{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
        sink.take();
    }
}

@("McpSession: initialize agrees on the version the client asks for, if it is known")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    assert(!session.initialized);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26",
        "capabilities": {}, "clientInfo": {"name": "claude-code", "version": "2.1.0"}}}`);
    auto sent = sink.take();
    assert(sent.length == 1);
    auto result = sent[0]["result"];
    assert(sent[0]["id"].integer == 1);
    assert(result["protocolVersion"].str == "2025-03-26");
    assert(result["serverInfo"]["name"].str == "log-tracy" && result["serverInfo"]["version"].str == "1.2.3");
    assert(result["instructions"].str == "Logs by number.");
    assert("tools" in result["capabilities"].object);
    assert(session.initialized && session.protocolVersion == "2025-03-26");
    assert(session.client == ClientInfo("claude-code", "2.1.0"));
}

@("McpSession: initialize answers its latest version for one it doesn't know")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "1999-01-01",
        "capabilities": {}, "clientInfo": {"name": "x", "version": "1"}}}`);
    assert(sink.take()[0]["result"]["protocolVersion"].str == legacyProtocolVersions[0]);
}

@("McpSession: before initialize only ping is answered")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "ping"}`);
    auto sent = sink.take();
    assert(sent.length == 2);
    assert(sent[0]["id"].integer == 1 && sent[0]["error"]["code"].integer == ErrorCode.invalidRequest);
    assert(sent[1]["id"].integer == 2 && sent[1]["result"].object.length == 0);
}

version (unittest)
{
    // The _meta of a request of revision 2026-07-28, as Claude Code 2.1.345 sends it
    private enum statelessMeta = `"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientInfo": {"name": "claude-code", "version": "2.1.345"},
        "io.modelcontextprotocol/clientCapabilities": {"extensions": {"io.modelcontextprotocol/tasks": {}}}}`;
}

@("McpSession: a call knows its caller: the client of initialize and the session's key, or the client of _meta and none")
unittest
{
    import std.json : parseJSON;

    Caller[] seen;
    Tool who = {
        name: "who", description: "Who calls",
        inputSchema: parseJSON(`{"type": "object"}`),
        run: (const JSONValue arguments, CallContext context) {
            seen ~= context.caller;
            return ToolResult("you");
        },
    };
    auto sink = new Collector;
    auto session = new McpSession(ServerInfo("log-tracy", "1"), [who], sink,
        new RunningCalls(new McpTasks, toDelegate(&inline)), 7);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18",
        "clientInfo": {"name": "codex", "version": "0.9"}}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "who"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "who", ` ~ statelessMeta
        ~ `}}`);
    session.end();
    assert(seen == [Caller(ClientInfo("codex", "0.9"), 7), Caller(ClientInfo("claude-code", "2.1.345"), 0)]);
}

@("McpSession: initialize never agrees on a version of the new era")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2026-07-28",
        "capabilities": {}, "clientInfo": {"name": "x", "version": "1"}}}`);
    assert(sink.take()[0]["result"]["protocolVersion"].str == "2025-11-25");
}

@("McpSession: server/discover of the new era is answered without initialize")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": "server-discover-probe-1", "method": "server/discover", "params": {`
        ~ statelessMeta ~ `}}`);
    auto sent = sink.take();
    assert(sent.length == 1 && sent[0]["id"].str == "server-discover-probe-1", sent.length ? sent[0].toString : "");
    auto result = sent[0]["result"];
    assert(result["resultType"].str == "complete" && result["supportedVersions"][0].str == "2026-07-28");
    assert(result["instructions"].str == "Logs by number.");
    assert(result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"].str == "log-tracy");
    assert(!session.initialized, "no session was agreed");
}

@("McpSession: server/discover without _meta is a request of a legacy session: refused before initialize")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": {}}`);
    assert(sink.take()[0]["error"]["code"].integer == ErrorCode.invalidRequest);
}

@("McpSession: tools/list of the new era is complete, says how long to keep it, names the server")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "tools/list", "params": {` ~ statelessMeta ~ `}}`);
    auto result = sink.take()[0]["result"];
    assert(result["tools"].array.length == 3 && result["tools"][0]["name"].str == "echo");
    assert(result["resultType"].str == "complete");
    assert(result["ttlMs"].integer > 0 && result["cacheScope"].str == "private");
    assert(result["_meta"]["io.modelcontextprotocol/serverInfo"]["version"].str == "1.2.3");
}

@("McpSession: tools/call of the new era is answered complete, with its progress, without initialize")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "echo",
        "arguments": {"text": "hi"}, "_meta": {"progressToken": "p", "io.modelcontextprotocol/protocolVersion":
        "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {}}}}`);
    auto sent = sink.take();
    assert(sent.length == 2, "the progress, the answer");
    assert(sent[0]["method"].str == "notifications/progress" && sent[0]["params"]["progressToken"].str == "p");
    auto result = sent[1]["result"];
    assert(result["resultType"].str == "complete" && result["content"][0]["text"].str == "said: hi");
    assert(result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"].str == "log-tracy");
}

@("McpSession: a tool that failed answers complete too, marked an error")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "echo",
        "arguments": {"text": "fail"}, ` ~ statelessMeta ~ `}}`);
    auto result = sink.take()[0]["result"];
    assert(result["isError"].boolean && result["resultType"].str == "complete");
}

@("McpSession: the answers of a legacy session carry nothing of the new era")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "echo", "arguments": {}}}`);
    auto answers = sink.take();
    assert(answers.length == 2);
    foreach (sent; answers)
        assert("resultType" !in sent["result"].object && "_meta" !in sent["result"].object, sent.toString);
}

@("McpSession: a request of a version it doesn't speak is refused with the versions it speaks")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": {
        "io.modelcontextprotocol/protocolVersion": "1900-01-01", "io.modelcontextprotocol/clientCapabilities": {}}}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "echo", "_meta": {
        "io.modelcontextprotocol/protocolVersion": "1900-01-01", "io.modelcontextprotocol/clientCapabilities": {}}}}`);
    auto answers = sink.take(2);
    assert(answers.length == 2);
    foreach (sent; answers)
    {
        assert(sent["error"]["code"].integer == ErrorCode.unsupportedProtocolVersion, sent.toString);
        assert(sent["error"]["data"]["supported"][0].str == "2026-07-28" && sent["error"]["data"]["requested"].str
            == "1900-01-01");
    }
}

@("McpSession: ping, logging/setLevel and initialize are not of the new era")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    foreach (i, method; ["ping", "logging/setLevel", "initialize"])
        session.receive(`{"jsonrpc": "2.0", "id": ` ~ (cast(char)('0' + i)) ~ `, "method": "` ~ method ~ `", "params": {`
            ~ statelessMeta ~ `}}`);
    auto sent = sink.take();
    assert(sent.length == 3);
    foreach (answer; sent)
        assert(answer["error"]["code"].integer == ErrorCode.methodNotFound, answer.toString);
    assert(!session.initialized);
}

@("McpSession: the client of the new era is known from its first request")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    assert(!session.clientKnown);
    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "server/discover", "params": {` ~ statelessMeta ~ `}}`);
    assert(session.clientKnown && session.client == ClientInfo("claude-code", "2.1.345"));
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {},
        "io.modelcontextprotocol/clientInfo": {"name": "other", "version": "9"}}}}`);
    assert(session.client.name == "claude-code", "the first one stays: what the user sees doesn't flicker");
}

@("McpSession: the client of a legacy session is known once initialize is answered")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    assert(session.clientKnown && session.client.name == "claude-code");
}

@("McpSession: tools/list gives every tool with its schemas and hints")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}`);
    auto tools = sink.take()[0]["result"]["tools"].array;
    assert(tools.length == 3);
    assert(tools[0]["name"].str == "echo" && tools[0]["title"].str == "Echo");
    assert(tools[0]["description"].str == "Answers its text");
    assert(tools[0]["inputSchema"]["type"].str == "object");
    assert(tools[0]["outputSchema"]["properties"]["text"]["type"].str == "string");
    auto hints = tools[0]["annotations"];
    assert(hints["readOnlyHint"].boolean && !hints["destructiveHint"].boolean && hints["idempotentHint"].boolean);
    assert(!hints["openWorldHint"].boolean); // the logs of this machine only
    assert("outputSchema" !in tools[1].object && "title" !in tools[1].object);
    assert(!tools[1]["annotations"]["readOnlyHint"].boolean && tools[1]["annotations"]["destructiveHint"].boolean);
}

@("McpSession: tools/call answers the text and the data of the tool")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": "c1", "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "hi"}}}`);
    auto sent = sink.take();
    assert(sent.length == 1 && sent[0]["id"].str == "c1");
    auto result = sent[0]["result"];
    assert(result["content"].array.length == 1);
    assert(result["content"][0]["type"].str == "text" && result["content"][0]["text"].str == "said: hi");
    assert(result["structuredContent"]["text"].str == "hi");
    assert("isError" !in result.object || !result["isError"].boolean);

    // No arguments: the tool gets an empty object; no data: no structuredContent
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "save"}}`);
    auto saved = sink.take()[0]["result"];
    assert(saved["content"][0]["text"].str == "saved" && "structuredContent" !in saved.object);
}

@("McpSession: a tool error and an internal error are results marked isError")
unittest
{
    import std.algorithm.searching : canFind;

    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "fail"}}}`);
    auto failed = sink.take()[0]["result"];
    assert(failed["isError"].boolean && failed["content"][0]["text"].str == "no log with id 7; open logs: 3, 5");

    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "crash"}}}`);
    auto crashed = sink.take()[0]["result"];
    assert(crashed["isError"].boolean && crashed["content"][0]["text"].str.canFind("index out of range"));
}

@("McpSession: an unknown tool or wrong call parameters are protocol errors")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "nope"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "echo", "arguments": [1]}}`);
    auto answers = sink.take();
    assert(answers.length == 3);
    foreach (i, response; answers)
    {
        assert(response["id"].integer == i + 1);
        assert(response["error"]["code"].integer == ErrorCode.invalidParams);
    }
}

@("McpSession: progress is sent before the answer, only if the client asked for it")
unittest
{
    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": {"name": "echo", "arguments": {"text": "a"}, "_meta": {"progressToken": "p7"}}}`);
    auto sent = sink.take();
    assert(sent.length == 2);
    assert(sent[0]["method"].str == "notifications/progress");
    auto progress = sent[0]["params"];
    assert(progress["progressToken"].str == "p7" && progress["progress"].floating == 1);
    assert(progress["total"].floating == 2 && progress["message"].str == "half");
    assert(sent[1]["id"].integer == 1);
    assert(sink.requests[$ - 2 .. $] == ["1", "1!"], "both are of request 1, the response ends it");

    session.receive(`{"jsonrpc": "2.0", "id": "a", "method": "ping"}`);
    session.receive(`not json`);
    sink.take();
    assert(sink.requests[$ - 2 .. $] == [`"a"!`, "null"], "an answer of the session itself; an error of no request");

    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "a"}}}`);
    assert(sink.take().length == 1);
}

@("McpSession: unknown methods, notifications, responses and wrong messages")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "resources/list"}`);
    auto unknown = sink.take();
    assert(unknown.length == 1 && unknown[0]["error"]["code"].integer == ErrorCode.methodNotFound);

    session.receive(`{"jsonrpc": "2.0", "method": "notifications/whatever"}`);
    session.receive(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 5}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 9, "result": {}}`);
    assert(sink.take().length == 0);

    session.receive(`not json`);
    auto broken = sink.take();
    assert(broken.length == 1 && broken[0]["id"].isNull && broken[0]["error"]["code"].integer == ErrorCode.parseError);

    session.receive(`{"jsonrpc": "2.0", "id": 4, "method": 5}`);
    auto wrong = sink.take();
    assert(wrong[0]["id"].integer == 4 && wrong[0]["error"]["code"].integer == ErrorCode.invalidRequest);
}

@("McpSession: a result that can't be written is an internal error, not an exception")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "nan"}}}`);
    auto sent = sink.take();
    assert(sent.length == 1 && sent[0]["id"].integer == 1);
    assert(sent[0]["error"]["code"].integer == ErrorCode.internalError);
}

@("McpSession: a tool with an output schema that gives no data answers an error")
unittest
{
    import std.algorithm.searching : canFind;

    auto sink = new Collector;
    auto session = testSession(sink);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "bare"}}}`);
    auto result = sink.take()[0]["result"];
    assert(result["isError"].boolean && result["content"][0]["text"].str.canFind("echo"));
}

@("McpSession: initialize is answered once, and needs a protocol version")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"capabilities": {}}}`);
    auto missing = sink.take();
    assert(missing[0]["error"]["code"].integer == ErrorCode.invalidParams && !session.initialized);

    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {"protocolVersion": "2025-03-26",
        "capabilities": {}, "clientInfo": {"name": "other", "version": "9"}}}`);
    auto again = sink.take();
    assert(again[0]["error"]["code"].integer == ErrorCode.invalidRequest);
    assert(session.protocolVersion == "2025-06-18" && session.client.name == "claude-code");
}

@("McpSession: a call runs on its own thread; ping is answered while it runs")
unittest
{
    import core.atomic : atomicStore;

    atomicStore(waitOver, false);
    auto sink = new Collector;
    auto session = testSession(sink, null); // the default: a thread per call
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "wait"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "ping"}`);
    auto first = sink.take(1);
    assert(first.length == 1 && first[0]["id"].integer == 2, "ping answered, the call still runs");
    atomicStore(waitOver, true);
    auto answered = sink.take(1);
    assert(answered.length == 1 && answered[0]["id"].integer == 1);
    assert(answered[0]["result"]["content"][0]["text"].str == "waited");
    session.end();
}

@("McpSession: notifications/cancelled reaches the call running, which is not answered")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;

    atomicStore(waitOver, false);
    atomicStore(waitSawCancel, false);
    auto sink = new Collector;
    auto session = testSession(sink, null);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": "c7", "method": "tools/call", "params": {"name": "wait"}}`);
    session.receive(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": "c7", "reason": "user"}}`);
    foreach (_; 0 .. 3000)
        if (!atomicLoad(waitSawCancel))
            Thread.sleep(1.msecs);
    assert(atomicLoad(waitSawCancel), "the tool saw its call cancelled");
    session.end(); // waits for the call
    assert(sink.take().length == 0, "a cancelled call is not answered");
}

@("McpSession: the observer is told of each call: started before it is answered, ended done, failed or cancelled")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import mcp.call_journal : CallState;
    import std.conv : to;

    // Names each call by the order the observer first heard of it: #1, #2 (its key is a number of its own)
    static final class Observer : CallObserver
    {
        string[] told;
        string[] keys;
        Collector sink;

        void callStarted(string key, string tool, string client, const JSONValue arguments)
        {
            synchronized (this)
                told ~= "start " ~ name(key) ~ " " ~ tool ~ " " ~ arguments.toString ~ " answers "
                    ~ sink.messages.length.to!string;
        }

        void callEnded(string key, CallState state, string error, const JSONValue result)
        {
            synchronized (this)
                told ~= "end " ~ name(key) ~ " " ~ state.to!string ~ (error.length ? " " ~ error : "");
        }

        void callBecameTask(string key)
        {
        }

        void taskFetched(string key)
        {
        }

        void taskDropped(string key)
        {
        }

        private string name(string key)
        {
            import std.algorithm.searching : countUntil;

            auto index = keys.countUntil(key);
            if (index < 0)
            {
                keys ~= key;
                index = keys.length - 1;
            }
            return "#" ~ (index + 1).to!string;
        }
    }

    auto sink = new Collector;
    auto observer = new Observer;
    observer.sink = sink;
    auto session = testSession(sink, toDelegate(&inline), observer);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "hi"}}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "fail"}}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "nope"}}`); // never started
    session.receive(`{"jsonrpc": "2.0", "id": 4, "method": "ping"}`);
    assert(observer.told == [`start #1 echo {"text":"hi"} answers 0`, "end #1 done",
        `start #2 echo {"text":"fail"} answers 1`, "end #2 failed no log with id 7; open logs: 3, 5"],
        observer.told.to!string);

    atomicStore(waitOver, false);
    atomicStore(waitSawCancel, false);
    auto apart = testSession(sink, null, observer);
    initialize(apart, sink);
    observer.told = null;
    observer.keys = null;
    apart.receive(`{"jsonrpc": "2.0", "id": "w", "method": "tools/call", "params": {"name": "wait"}}`);
    apart.receive(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": "w"}}`);
    apart.end();
    synchronized (observer)
        assert(observer.told.length == 2 && observer.told[1] == `end #1 cancelled`, observer.told.to!string);
}

@("McpSession: end cancels the calls running, waits for them, and takes no message after it")
unittest
{
    import core.atomic : atomicLoad, atomicStore;

    atomicStore(waitOver, false);
    atomicStore(waitSawCancel, false);
    auto sink = new Collector;
    auto session = testSession(sink, null);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "wait"}}`);
    session.end();
    assert(atomicLoad(waitSawCancel), "cancelled, and waited for");
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "ping"}`);
    assert(sink.take().length == 0);
}

@("McpSession: a call with the id of a call still running is refused")
unittest
{
    import core.atomic : atomicStore;
    import mcp.json_rpc : ErrorCode;

    atomicStore(waitOver, false);
    auto sink = new Collector;
    auto session = testSession(sink, null);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "wait"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "echo"}}`);
    auto refused = sink.take(1);
    assert(refused.length == 1 && refused[0]["error"]["code"].integer == ErrorCode.invalidRequest);
    atomicStore(waitOver, true);
    assert(sink.take(1)[0]["id"].integer == 5);
    session.end();
}

@("McpSession: a call whose tool throws an Error still ends: end doesn't wait forever")
unittest
{
    import utils.fatal : fatalsOf;

    // The Error ends the program once the call ended (mcp/running_calls): caught here
    assert(fatalsOf({ endsAfterAnError(); }).length == 1);
}

version (unittest) private void endsAfterAnError()
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;

    auto sink = new Collector;
    auto session = testSession(sink, null);
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "error"}}}`);
    shared bool ended;
    auto ending = new Thread({
        session.end();
        atomicStore(ended, true);
    });
    ending.isDaemon = true; // a hang fails the test, not the run
    ending.start();
    const deadline = MonoTime.currTime + 3.seconds;
    while (!atomicLoad(ended) && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(atomicLoad(ended));
}

version (unittest)
{
    import core.time : Duration, minutes;
    import utils.alarms : Alarms, ManualAlarms;

    // A stateless request `method` (`id` its id as JSON) with `params` (members, no braces) of a client that takes
    // tasks
    private string taskRequest(string id, string method, string params)
    {
        return `{"jsonrpc": "2.0", "id": ` ~ id ~ `, "method": "` ~ method ~ `", "params": {` ~ params
            ~ (params.length ? ", " : "") ~ statelessMeta ~ `}}`;
    }

    // Asks for the task `taskId` till its status is not `working` (up to 3 s): @returns its last tasks/get
    private JSONValue taskEnded(McpSession session, Collector sink, string taskId)
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs, seconds;

        const deadline = MonoTime.currTime + 3.seconds;
        for (;;)
        {
            session.receive(taskRequest(`"g"`, "tasks/get", `"taskId": "` ~ taskId ~ `"`));
            auto got = sink.take(1)[0];
            if ("error" in got.object || got["result"]["status"].str != "working" || MonoTime.currTime > deadline)
                return got;
            Thread.sleep(1.msecs);
        }
    }
}

@("McpSession: a call that may become a task, of a client that takes tasks, becomes one once it runs too long")
unittest
{
    import core.atomic : atomicStore;

    atomicStore(waitOver, false);
    auto sink = new Collector;
    auto alarms = new ManualAlarms;
    auto session = testSession(sink, null, null, alarms);
    session.receive(taskRequest("8", "tools/call", `"name": "wait"`));
    assert(alarms.fire() == 1, "the call is given its time");
    auto created = sink.take(1);
    assert(created.length == 1 && created[0]["id"].integer == 8, "its request answered at once by the task");
    auto task = created[0]["result"];
    assert(task["resultType"].str == "task" && task["status"].str == "working", task.toString);
    const taskId = task["taskId"].str;
    assert(taskId.length >= 32 && task["ttlMs"].integer > 0 && task["pollIntervalMs"].integer > 0);

    session.receive(taskRequest("8", "tools/call", `"name": "echo", "arguments": {"text": "again"}`));
    auto again = sink.take(1);
    assert(again.length == 1 && again[0]["result"]["content"][0]["text"].str == "said: again",
        "its request id is free: " ~ (again.length ? again[0].toString : ""));
    session.receive(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 8}}`);

    atomicStore(waitOver, true);
    auto ended = taskEnded(session, sink, taskId)["result"];
    assert(ended["status"].str == "completed", "notifications/cancelled doesn't reach a task: " ~ ended.toString);
    assert(ended["resultType"].str == "complete" && ended["result"]["content"][0]["text"].str == "waited");
    session.end();
}

@("McpSession: a call is answered by itself for a client that takes no tasks, or a tool that never becomes one")
unittest
{
    import core.atomic : atomicStore;

    atomicStore(waitOver, true); // the call runs on this thread: it returns at once
    auto sink = new Collector;
    auto alarms = new ManualAlarms;
    auto session = testSession(sink, toDelegate(&inline), null, alarms);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "wait", "_meta": {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {}}}}`);
    session.receive(taskRequest("2", "tools/call", `"name": "echo", "arguments": {"text": "hi"}`));
    assert(alarms.fire() == 0, "no call given a time to become a task");
    assert(sink.take().length == 2, "both answered by themselves");
}

@("McpSession: tasks/cancel cancels the call of a task, which ends cancelled; tasks/update is acknowledged")
unittest
{
    import core.atomic : atomicLoad, atomicStore;

    atomicStore(waitOver, false);
    atomicStore(waitSawCancel, false);
    auto sink = new Collector;
    auto alarms = new ManualAlarms;
    auto session = testSession(sink, null, null, alarms);
    session.receive(taskRequest("1", "tools/call", `"name": "wait"`));
    alarms.fire();
    const taskId = sink.take(1)[0]["result"]["taskId"].str;
    session.receive(taskRequest("2", "tasks/update", `"taskId": "` ~ taskId ~ `", "inputResponses": {}`));
    session.receive(taskRequest("3", "tasks/cancel", `"taskId": "` ~ taskId ~ `"`));
    auto acks = sink.take(2);
    assert(acks.length == 2, "both acknowledged");
    foreach (ack; acks)
        assert(ack["result"]["resultType"].str == "complete" && ack["result"].object.length == 2, ack.toString);
    auto ended = taskEnded(session, sink, taskId)["result"];
    assert(ended["status"].str == "cancelled" && "result" !in ended.object, ended.toString);
    assert(atomicLoad(waitSawCancel));
    session.end();
}

@("McpSession: tasks/get, tasks/cancel, tasks/update of a task it doesn't know are refused; a legacy session has none")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto sink = new Collector;
    auto session = testSession(sink);
    foreach (method; ["tasks/get", "tasks/cancel", "tasks/update"])
    {
        session.receive(taskRequest("1", method, `"taskId": "no-such"`));
        session.receive(taskRequest("2", method, ``));
        auto answers = sink.take();
        assert(answers.length == 2, method);
        foreach (refused; answers)
            assert(refused["error"]["code"].integer == ErrorCode.invalidParams, method ~ ": " ~ refused.toString);
    }
    initialize(session, sink);
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tasks/get", "params": {"taskId": "x"}}`);
    assert(sink.take()[0]["error"]["code"].integer == ErrorCode.methodNotFound);
}

@("McpSession: end cancels the call of a task and waits for it; the task is forgotten; keepsWork while it runs")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : MonoTime;
    import mcp.json_rpc : RequestError;
    import mcp.mcp_tasks : McpTasks;
    import std.exception : collectException;

    atomicStore(waitOver, false);
    atomicStore(waitSawCancel, false);
    auto sink = new Collector;
    auto alarms = new ManualAlarms;
    auto tasks = new McpTasks;
    auto session = testSession(sink, null, null, alarms, tasks);
    assert(!session.keepsWork(MonoTime.currTime));
    session.receive(taskRequest("1", "tools/call", `"name": "wait"`));
    alarms.fire();
    const taskId = sink.take(1)[0]["result"]["taskId"].str;
    assert(session.keepsWork(MonoTime.currTime), "a call that became a task runs");
    session.end();
    assert(atomicLoad(waitSawCancel), "cancelled, and waited for");
    assert(collectException!RequestError(tasks.get(taskId, MonoTime.currTime)) !is null,
        "forgotten with the session: no client asks for it");
}

@("notedResult: the lines of the text besides its rows are the notes of the data; addNote adds one")
unittest
{
    import std.algorithm.iteration : map;
    import std.array : array;

    auto result = notedResult("3 matches (the limit)", "\n#1 | a\n#2 | b", "\nOnly 5 records loaded\nMore: from=3",
        JSONValue(["matches": 3]));
    assert(result.text == "3 matches (the limit)\n#1 | a\n#2 | b\nOnly 5 records loaded\nMore: from=3");
    assert(result.structured["notes"].array.map!(n => n.str).array == ["3 matches (the limit)", "Only 5 records loaded",
        "More: from=3"]);
    addNote(result, "Note: read anew");
    assert(result.text[$ - 22 .. $] == "from=3\nNote: read anew" && result.structured["notes"].array.length == 4);
    assert(result.structured["notes"][3].str == "Note: read anew" && result.structured["matches"].integer == 3);

    auto plain = ToolResult("Log 1 closed"); // no data: nothing to note in
    addNote(plain, "Note");
    assert(plain.text == "Log 1 closed\nNote" && plain.structured.isNull);
    auto bare = ToolResult("Summary", JSONValue(["log": 1]));
    addNote(bare, "Note");
    assert(bare.structured["notes"].array.map!(n => n.str).array == ["Note"]);
}
