//! StreamableHttp: the Streamable HTTP transport of MCP over requests already read
//! (utils/http_message), without a socket of its own. A POST carries one message of JSON-RPC:
//! `initialize` starts a session and names it in the `Mcp-Session-Id` header of its response,
//! every later request carries that header. A stateless request (revision 2026-07-28, its version in `_meta`)
//! carries none: mcp/http_stateless serves them all in one session and checks that its headers say what it does;
//! its client cancels it by closing the connection, which the transport watches while it waits for the answer
//! (docs/stories/mcp-stateless.md). Every request carries the token of the server
//! (`Authorization: Bearer <token>`): a program of another user of this machine reaches the
//! port too. A request of the client is answered in the
//! response of its own POST: as JSON when the session only answers it, as events
//! (text/event-stream) when notifications of its progress come first. Local clients only: a
//! Host or an Origin that is not of this machine is refused (a page of a browser must not
//! reach the server). The server sends nothing but answers, so there is no stream to GET.
module mcp.http_transport;

import core.time : Duration, MonoTime, msecs;
import mcp.http_session : Gone, HttpSession, Opened, Served;
import mcp.http_stateless : StatelessRequests;
import mcp.session : MessageSink;
import mcp.session_status : SessionEnd;
import std.json : JSONType, JSONValue, parseJSON;
import mcp.json_rpc : Message;
import utils.http_message : HttpReply, HttpRequest;

//! Makes the session of a new connection, which sends its messages to `sink`; `id` names it
//! (a secret: whoever has it speaks as its client)
alias Serve = Served delegate(MessageSink sink, string id);

//! The path of the endpoint
enum string mcpPath = "/mcp";

// How often a stateless request that waits for its answer looks whether its client is still there
private enum lookEvery = 250.msecs;

//! @brief The transport: give it every request (handle), from any thread; end it with endAll
final class StreamableHttp
{
    import core.sync.mutex : Mutex;

    private HttpSession delegate() _newSession; // its MCP session started
    private string _token;
    private void delegate(string line) nothrow _log;
    private Mutex _lock; // over _sessions and _ended
    private HttpSession[string] _sessions; // of the clients that started one: by its id
    private bool _ended;
    private StatelessRequests _stateless;

    //! @param token - what every request must carry, a secret nobody can guess; not empty
    //! @param newId - the id of a new session, one nobody can guess; null: secureRandomId
    //! @param log - takes a line on each message in and out (its method, id and size, not its
    //!   text), from any thread; null: none
    this(Serve serve, string token, string delegate() newId = null, void delegate(string line) nothrow log = null)
    {
        import std.functional : toDelegate;
        import utils.secure_random : secureRandomId;

        assert(token.length, "a server without a token serves anyone of this machine");
        auto makeId = newId !is null ? newId : toDelegate(&secureRandomId);
        _newSession = () {
            auto session = new HttpSession(makeId());
            session.served = serve(session, session.id);
            return session;
        };
        _token = token;
        _log = log;
        _lock = new Mutex;
        _stateless = new StatelessRequests(_newSession);
    }

    //! @returns the sessions open now
    size_t sessions()
    {
        size_t legacy;
        synchronized (_lock)
            legacy = _sessions.length;
        return legacy + _stateless.sessions;
    }

    //! @brief Ends the sessions idle for `limit` or longer at `now`: no request of theirs
    //! waits, the last one ended (or the session started) that long ago, and they keep no work
    //! (Served.keepsWork: no call runs, no result of a task of MCP is kept). A client that comes back is answered 404 and starts anew. From any thread
    //! @returns how many ended
    size_t endIdle(Duration limit, MonoTime now)
    {
        HttpSession[] idle;
        synchronized (_lock)
        {
            foreach (id, session; _sessions)
                if (session.idle(limit, now))
                    idle ~= session;
            foreach (session; idle)
                _sessions.remove(session.id);
        }
        if (auto session = _stateless.endingIdle(limit, now))
            idle ~= session;
        foreach (session; idle)
        {
            say("the end of session " ~ session.shortId ~ ": idle");
            session.finish(SessionEnd.idle);
        }
        return idle.length;
    }

    //! @brief Ends the session `id` as the user asks: as a DELETE of its client does (its
    //! requests waiting are answered 404, a later one is told to start anew). From any thread
    //! the session may be ended on
    //! @returns false if there is no such session
    bool end(string id)
    {
        HttpSession session;
        synchronized (_lock)
            if (auto found = id in _sessions)
            {
                session = *found;
                _sessions.remove(id);
            }
        if (session is null)
            session = _stateless.ending(id);
        if (session is null)
            return false;
        say("the end of session " ~ session.shortId ~ ": by the user");
        session.finish(SessionEnd.user);
        return true;
    }

    //! @brief Ends every session (their requests waiting are answered 404); a request after
    //! it finds none. Any thread a session may be ended on
    void endAll()
    {
        HttpSession[] all;
        synchronized (_lock)
        {
            _ended = true;
            all = _sessions.values;
            _sessions = null;
        }
        if (auto session = _stateless.endingAll())
            all ~= session;
        foreach (session; all)
            session.finish(SessionEnd.server);
    }

    //! @brief Serves one request: returns once its response is written whole. A request of
    //! JSON-RPC waits here for its answer; a stateless one whose client closed the connection is
    //! cancelled, nothing written. Throws what `reply` throws (the client gone)
    void handle(ref const HttpRequest request, HttpReply reply)
    {
        import mcp.json_rpc : ErrorCode, errorText;

        if (!localHost(request.header("host")) || (request.header("origin") !is null
                && !localOrigin(request.header("origin"))))
            return refuse(reply, 403, "only clients of this machine are served");
        if (!carriesToken(request.header("authorization"), _token))
            return reply.respond(401, [["Content-Type", "application/json"], ["WWW-Authenticate", "Bearer"]],
                errorText(JSONValue(null), ErrorCode.invalidRequest,
                    "no token of the server or another one: send the header Authorization: Bearer <token>"
                    ~ " with the token Log Tracy shows"));
        if (request.path != mcpPath)
            return refuse(reply, 404, "no such path: the MCP endpoint is " ~ mcpPath);
        switch (request.method)
        {
        case "POST":
            return post(request, reply);
        case "DELETE":
            if (request.header("mcp-session-id").length == 0) // a stateless client has no session to end
                return reply.respond(405, [["Allow", "POST"]], null);
            return remove(request, reply);
        default: // GET too: the server has no messages of its own to stream
            return reply.respond(405, [["Allow", "POST, DELETE"]], null);
        }
    }

    // A message of JSON-RPC from the client
    private void post(ref const HttpRequest request, HttpReply reply)
    {
        import mcp.json_rpc : ErrorCode, Message, MessageException, MessageKind, parseMessage;
        import mcp.request_meta : legacyProtocolVersions;
        import std.algorithm.searching : canFind;
        import std.format : format;

        import mcp.request_meta : isStateless, statelessProtocolVersions;

        Message message;
        try
            message = parseMessage(request.content);
        catch (MessageException e)
            return refuse(reply, 400, e.msg, e.code, e.id);

        const version_ = request.header("mcp-protocol-version");
        if (message.kind == MessageKind.request && isStateless(message.params))
            return postStateless(request, reply, message);
        if (statelessProtocolVersions.canFind(version_) || (message.kind != MessageKind.request
                && request.header("mcp-session-id").length == 0))
        {
            // A stateless notification tells nothing to act on: a cancel is a closed connection there
            if (message.kind != MessageKind.request)
                return reply.respond(202, null, null);
            return refuse(reply, 400, "MCP-Protocol-Version " ~ version_ ~ " names the protocol of 2026-07-28, but the"
                ~ " request carries no version in _meta", ErrorCode.headerMismatch, message.id);
        }
        // Before a session starts: a version refused starts none
        if (version_.length && !legacyProtocolVersions.canFind(version_))
            return refuse(reply, 400, format!"unknown MCP-Protocol-Version %s; the server speaks: %-(%s, %)"(version_,
                    legacyProtocolVersions));

        const sessionId = request.header("mcp-session-id");
        HttpSession session;
        const starts = message.kind == MessageKind.request && message.method == "initialize" && sessionId.length == 0;
        if (starts)
        {
            session = _newSession();
            bool ended;
            synchronized (_lock)
            {
                ended = _ended;
                if (!ended)
                    _sessions[session.id] = session;
            }
            if (ended)
            {
                session.finish(SessionEnd.server);
                return refuse(reply, 404, "the server is stopping");
            }
        }
        else
        {
            if (sessionId.length == 0)
                return refuse(reply, 400, "no Mcp-Session-Id header: send initialize first, then the id of its response");
            synchronized (_lock)
                if (auto found = sessionId in _sessions)
                    session = *found;
            if (session is null)
                return refuse(reply, 404, "no such session: it ended; send initialize again");
        }
        const summary = message.method.length ? message.method : "answer";
        if (message.kind != MessageKind.request)
        {
            say(format!"<- %s, %s bytes, session %s"(summary, request.content.length, session.shortId));
            session.touch();
            session.receive(request.content);
            if (message.method == "notifications/cancelled" && message.params.type == JSONType.object
                && "requestId" in message.params)
                session.abandon(message.params["requestId"].toString, Gone.cancelled);
            return reply.respond(202, null, null);
        }

        const key = message.id.toString;
        say(format!"<- %s #%s, %s bytes, session %s"(summary, key, request.content.length, session.shortId));
        final switch (session.open(key))
        {
        case Opened.yes:
            break;
        case Opened.running:
            return refuse(reply, 400, "A request with the id " ~ key ~ " is still running", ErrorCode.invalidRequest,
                message.id);
        case Opened.ended:
            return refuse(reply, 404, "no such session: it ended; send initialize again");
        }
        scope (exit)
            session.close(key);
        session.receive(request.content);
        answer(session, key, reply, starts ? Answering.starts : Answering.legacy);
    }

    // A stateless request: its headers checked, served by the session of mcp/http_stateless under an id of its own
    private void postStateless(ref const HttpRequest request, HttpReply reply, ref const Message message)
    {
        import mcp.http_stateless : checkHeaders, withId;
        import std.format : format;

        const check = checkHeaders(request, message);
        if (check.why.length)
            return refuse(reply, 400, check.why, check.code, message.id, check.data);
        auto admitted = _stateless.admit();
        if (admitted.session is null)
            return refuse(reply, 404, "the server is stopping");
        scope (exit)
            admitted.session.close(admitted.key);
        say(format!"<- %s #%s as %s, %s bytes, session %s"(message.method, message.id.toString, admitted.key,
                request.content.length, admitted.session.shortId));
        admitted.session.receive(withId(request.content, admitted.ownId));
        answer(admitted.session, admitted.key, reply, Answering.stateless(message.id));
    }

    // Writes what the session sends for the request `key` as its response: the answer alone as JSON, or events
    // when notifications came first
    private void answer(HttpSession session, string key, HttpReply reply, const Answering how)
    {
        import mcp.http_stateless : withId;
        import std.format : format;

        const starts = how.kind == Answering.Kind.starts;
        // A stateless request is cancelled by closing its connection (2026-07-28); before, a client gone cancels
        // nothing
        const stateless = how.kind == Answering.Kind.stateless;
        string[2][] named;
        if (starts)
            named ~= ["Mcp-Session-Id", session.id];
        const string[2] json = ["Content-Type", "application/json"];
        bool events;
        for (;;)
        {
            auto waited = session.wait(key, stateless ? lookEvery : Duration.max);
            if (waited.timedOut)
            {
                if (!reply.clientGone())
                    continue;
                say(format!"<- the client of #%s closed its connection: cancelled"(key));
                session.cancel(key);
                return; // nobody reads a response
            }
            auto messages = waited.messages;
            const answered = waited.answered, gone = waited.gone;
            if (answered && stateless)
                messages[$ - 1] = withId(messages[$ - 1], how.clientId);
            if (starts && answered && "error" in parseJSON(messages[$ - 1]))
            {
                // Refused: the client has no session, whatever it sends next starts anew
                synchronized (_lock)
                    _sessions.remove(session.id);
                session.finish(SessionEnd.refused);
                named = null;
            }
            if (!events && answered && messages.length == 1)
            {
                say(format!"-> answer #%s, %s bytes"(key, messages[0].length));
                return reply.respond(200, named ~ json, messages[0]);
            }
            if (messages.length && !events)
            {
                events = true;
                reply.startEvents(named);
            }
            foreach (i, text; messages)
            {
                const last = answered && i + 1 == messages.length;
                say(format!"-> %s #%s, %s bytes, an event"(last ? "answer" : "progress of", key, text.length));
                reply.event(text);
            }
            if (answered)
                return;
            if (gone != Gone.no)
            {
                // Cancelled: the client waits for nothing. The session ended: it is told so
                if (!events)
                    gone == Gone.cancelled ? reply.respond(202, null, null) : refuse(reply, 404,
                        "the session ended before the request was answered");
                return;
            }
        }
    }

    // The client ends its session
    private void remove(ref const HttpRequest request, HttpReply reply)
    {
        const sessionId = request.header("mcp-session-id");
        if (sessionId.length == 0)
            return refuse(reply, 400, "no Mcp-Session-Id header");
        HttpSession session;
        synchronized (_lock)
            if (auto found = sessionId in _sessions)
            {
                session = *found;
                _sessions.remove(sessionId);
            }
        if (session is null)
            return refuse(reply, 404, "no such session");
        say("<- the end of session " ~ session.shortId);
        session.finish(SessionEnd.client);
        reply.respond(200, null, null);
    }

    private void say(lazy string line) nothrow
    {
        if (_log is null)
            return;
        try
            _log(line);
        catch (Exception)
        {
        }
    }
}

// How the response of a request is written
private struct Answering
{
    enum Kind : ubyte
    {
        legacy, // of a session
        starts, // initialize: names the session it starts
        stateless, // its answer goes back with the id its client gave, the session saw its own
    }

    Kind kind;
    JSONValue clientId; // stateless: the id its client gave

    enum legacy = Answering(Kind.legacy);
    enum starts = Answering(Kind.starts);

    static Answering stateless(const JSONValue clientId)
    {
        return Answering(Kind.stateless, clientId);
    }
}

// Refuses a request: the status, and why as an error of JSON-RPC (clients show its message)
private void refuse(HttpReply reply, int status, string why, int code = -32_600, JSONValue id = JSONValue(null),
    JSONValue data = JSONValue(null))
{
    import mcp.json_rpc : ErrorCode, errorText;

    reply.respond(status, [["Content-Type", "application/json"]], errorText(id, cast(ErrorCode) code, why, data));
}

// True if `authorization` (the header) is `Bearer <token>`, the scheme in any case
private bool carriesToken(string authorization, string token) @safe
{
    import std.string : toLower;
    import utils.secure_random : sameSecret;

    enum scheme = "bearer ";
    return authorization.length > scheme.length && authorization[0 .. scheme.length].toLower == scheme
        && sameSecret(authorization[scheme.length .. $], token);
}

// True for the Host of this machine: localhost, 127.0.0.1 or [::1], with any port
private bool localHost(string host) pure @safe
{
    import std.algorithm.searching : countUntil;
    import std.string : toLower;

    import std.algorithm.searching : canFind;

    if (host.length == 0 || host.canFind(',')) // none, or a Host sent twice (joined by ", ")
        return false;
    string name = host;
    if (host[0] == '[')
    {
        const end = host.countUntil(']');
        if (end < 0)
            return false;
        name = host[0 .. end + 1];
    }
    else
    {
        const colon = host.countUntil(':');
        if (colon >= 0)
            name = host[0 .. colon];
    }
    switch (name.toLower)
    {
    case "localhost", "127.0.0.1", "[::1]":
        return true;
    default:
        return false;
    }
}

// True for the Origin of a page of this machine: http(s)://localhost and the like
private bool localOrigin(string origin) pure @safe
{
    import std.algorithm.searching : startsWith;

    foreach (scheme; ["http://", "https://"])
        if (origin.startsWith(scheme))
            return localHost(origin[scheme.length .. $]);
    return false;
}

version (unittest)
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : hours, minutes, MonoTime, msecs, seconds;
    import mcp.session : CallContext, McpSession, ServerInfo, Tool, ToolAnnotations, ToolResult;
    import std.json : parseJSON;

    // What a handler wrote
    private final class Reply : HttpReply
    {
        int status;
        string[string] headers;
        string content;
        bool started;
        string[] events;

        void respond(int status, const string[2][] headers, const(char)[] content)
        {
            synchronized (this)
            {
                assert(this.status == 0 && !started, "a response is written once");
                this.status = status;
                foreach (header; headers)
                    this.headers[header[0]] = header[1];
                this.content = content.idup;
            }
        }

        void startEvents(const string[2][] headers)
        {
            synchronized (this)
            {
                assert(status == 0 && !started);
                started = true;
                foreach (header; headers)
                    this.headers[header[0]] = header[1];
            }
        }

        void event(const(char)[] data)
        {
            synchronized (this)
            {
                assert(started);
                events ~= data.idup;
            }
        }

        size_t eventCount()
        {
            synchronized (this)
                return events.length;
        }

        shared bool gone; // set by a test: the client closed its connection
        shared int looked; // how many times the handler asked whether the client is gone

        bool clientGone()
        {
            import core.atomic : atomicOp;

            atomicOp!"+="(looked, 1);
            return atomicLoad(gone);
        }
    }

    // The ends of the sessions of a fixture, in order: "<id> <why>"
    private shared string[] endsSeen;

    // A transport over sessions of two tools: `echo` answers its text, telling its progress
    // first if asked to; `wait` returns once `release` is set or its call is cancelled
    private struct Fixture
    {
        StreamableHttp http;
        shared(bool)* release;
        shared(int)* ended; // sessions ended
        shared(int)* cancelled; // calls of `wait` that saw their cancel
        shared(int)* waiting; // calls of `wait` started
        string[] ids = ["s1", "s2", "s3"];

        static Fixture make()
        {
            Fixture f;
            f.release = new shared bool;
            f.ended = new shared int;
            f.cancelled = new shared int;
            f.waiting = new shared int;
            auto release = f.release, ended = f.ended, cancelled = f.cancelled, waiting = f.waiting;
            Tool echo = {
                name: "echo", description: "Answers its text",
                inputSchema: parseJSON(`{"type": "object"}`), annotations: ToolAnnotations(true, false, true),
                run: (const JSONValue arguments, CallContext context) {
                    context.progress(1, 2);
                    return ToolResult("said: " ~ arguments["text"].str);
                },
            };
            Tool wait = {
                name: "wait", description: "Waits", inputSchema: parseJSON(`{"type": "object"}`),
                annotations: ToolAnnotations(true, false, true),
                run: (const JSONValue arguments, CallContext context) {
                    import core.atomic : atomicOp;

                    atomicOp!"+="(*waiting, 1);
                    while (!atomicLoad(*release) && !context.cancelled)
                        Thread.sleep(1.msecs);
                    if (context.cancelled)
                        atomicOp!"+="(*cancelled, 1);
                    return ToolResult("waited");
                },
            };
            Tool long_ = {
                name: "long", description: "Runs till the test lets it go: one that may become a task",
                inputSchema: parseJSON(`{"type": "object"}`), taskLimit: 1.minutes,
                run: (const JSONValue arguments, CallContext context) {
                    while (!atomicLoad(*release) && !context.cancelled)
                        Thread.sleep(1.msecs);
                    return ToolResult("done long");
                },
            };
            auto next = new size_t;
            auto ids = f.ids;
            f.http = new StreamableHttp((MessageSink sink, string id) {
                import mcp.mcp_tasks : McpTasks, TaskSettings;
                import mcp.running_calls : RunningCalls;

                TaskSettings soon; // a call of `long` becomes a task at once
                soon.answerWithin = 1.msecs;
                auto session = new McpSession(ServerInfo("test", "1"), [echo, wait, long_], sink,
                    new RunningCalls(new McpTasks(soon)));
                return Served(&session.receive, (SessionEnd why) {
                    import core.atomic : atomicOp;
                    import std.conv : to;

                    session.end();
                    synchronized
                        endsSeen ~= id ~ " " ~ why.to!string;
                    atomicOp!"+="(*ended, 1);
                }, &session.keepsWork);
            }, token, () => ids[(*next)++]);
            return f;
        }

        Reply send(string method, string content, string session = null, string[string] more = null)
        {
            HttpRequest request;
            request.method = method;
            request.path = mcpPath;
            request.headers["host"] = "127.0.0.1:8765";
            request.headers["authorization"] = "Bearer " ~ token;
            if (session.length)
                request.headers["mcp-session-id"] = session;
            foreach (name, value; more)
                request.headers[name] = value;
            request.content = content;
            auto reply = new Reply;
            http.handle(request, reply);
            return reply;
        }

        Reply post(string content, string session = null)
        {
            return send("POST", content, session);
        }

        // A session initialized; its id
        string start()
        {
            auto reply = post(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
            assert(reply.status == 200, reply.content);
            const id = reply.headers["Mcp-Session-Id"];
            assert(post(`{"jsonrpc": "2.0", "method": "notifications/initialized"}`, id).status == 202);
            return id;
        }

        // Posts a call of `wait` on a thread of its own and returns once the tool runs;
        // `reply` is written once its response is
        Thread callWaitApart(string session, Reply* reply)
        {
            auto self = &this;
            const before = atomicLoad(*waiting);
            auto thread = new Thread({ *reply = self.post(callWait, session); });
            thread.start();
            const deadline = MonoTime.currTime + 3.seconds;
            while (atomicLoad(*waiting) == before && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            assert(atomicLoad(*waiting) == before + 1, "the call runs");
            return thread;
        }
    }

    private void waitFor(scope bool delegate() done, string what)
    {
        const deadline = MonoTime.currTime + 3.seconds;
        while (!done() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        assert(done(), what);
    }

    private enum token = "0123456789abcdef0123456789abcdef";

    private enum callWait = `{"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "wait"}}`;
}

version (unittest)
{
    // A request of revision 2026-07-28: `params` with its _meta added (an object's members without braces)
    private string statelessRequest(string id, string method, string params = null)
    {
        return `{"jsonrpc": "2.0", "id": ` ~ id ~ `, "method": "` ~ method ~ `", "params": {` ~ (params.length ? params ~ ", "
            : "") ~ `"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",`
            ~ ` "io.modelcontextprotocol/clientCapabilities": {}}}}`;
    }

    // The headers a client of 2026-07-28 sends with a request of `method` (of the tool `name`, for tools/call)
    private string[string] statelessHeaders(string method, string name = null)
    {
        auto headers = ["mcp-protocol-version": "2026-07-28", "mcp-method": method];
        if (name.length)
            headers["mcp-name"] = name;
        return headers;
    }

    private enum statelessEcho = `"name": "echo", "arguments": {"text": "a"}`;

    // A request of revision 2026-07-28 of a client that takes tasks of MCP
    private string taskRequest(string id, string method, string params)
    {
        return `{"jsonrpc": "2.0", "id": ` ~ id ~ `, "method": "` ~ method ~ `", "params": {` ~ params
            ~ `, "_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/`
            ~ `clientCapabilities": {"extensions": {"io.modelcontextprotocol/tasks": {}}}}}}`;
    }
}

@("StreamableHttp: a long call of the new era answers by its task, which outlives its POST; idle once its result went")
unittest
{
    import mcp.mcp_tasks : TaskSettings;

    auto f = Fixture.make();
    scope (exit)
        atomicStore(*f.release, true); // a failed test doesn't keep the call running
    auto created = f.send("POST", taskRequest("1", "tools/call", `"name": "long"`), null,
        statelessHeaders("tools/call", "long"));
    assert(created.status == 200, created.content);
    const task = parseJSON(created.content)["result"];
    assert(task["resultType"].str == "task" && task["status"].str == "working", created.content);
    const taskId = task["taskId"].str;
    assert(f.http.endIdle(Duration.zero, MonoTime.currTime + 1.hours) == 0, "the call of the task runs: not idle");

    atomicStore(*f.release, true);
    JSONValue got;
    waitFor(() {
        auto reply = f.send("POST", taskRequest("2", "tasks/get", `"taskId": "` ~ taskId ~ `"`), null,
            statelessHeaders("tasks/get", taskId));
        got = parseJSON(reply.content);
        return reply.status == 200 && got["result"]["status"].str != "working";
    }, "the task ended");
    assert(got["result"]["status"].str == "completed", got.toString);
    assert(got["result"]["result"]["content"][0]["text"].str == "done long");
    const ended = MonoTime.currTime;
    assert(f.http.endIdle(Duration.zero, ended + 1.minutes) == 0, "its result is kept: not idle");
    assert(f.http.endIdle(Duration.zero, ended + TaskSettings.init.keep + 1.minutes) == 1, "idle once it expired");
}

@("StreamableHttp: a request of the new era is served without a session: answered in its response, no session named")
unittest
{
    auto f = Fixture.make();
    auto discovered = f.send("POST", statelessRequest(`"server-discover-probe-1"`, "server/discover"), null,
        statelessHeaders("server/discover"));
    assert(discovered.status == 200, discovered.content);
    assert("Mcp-Session-Id" !in discovered.headers);
    const answer = parseJSON(discovered.content);
    assert(answer["id"].str == "server-discover-probe-1" && answer["result"]["supportedVersions"][0].str == "2026-07-28");

    auto called = f.send("POST", statelessRequest("1", "tools/call", statelessEcho), null,
        statelessHeaders("tools/call", "echo"));
    assert(called.status == 200 && parseJSON(called.content)["id"].integer == 1, called.content);
    assert(parseJSON(called.content)["result"]["content"][0]["text"].str == "said: a");
    assert(f.http.sessions == 1, "one session serves every request of the new era");
}

@("StreamableHttp: the progress of a request of the new era goes as events, the answer last with its own id")
unittest
{
    auto f = Fixture.make();
    // Progress is asked in _meta, next to the version
    auto progressed = f.send("POST", `{"jsonrpc": "2.0", "id": "c", "method": "tools/call", "params": {"name": "echo",`
        ~ ` "arguments": {"text": "a"}, "_meta": {"progressToken": 1, "io.modelcontextprotocol/protocolVersion":`
        ~ ` "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {}}}}`, null, statelessHeaders("tools/call", "echo"));
    assert(progressed.started && progressed.events.length == 2, progressed.content);
    assert(parseJSON(progressed.events[0])["method"].str == "notifications/progress");
    assert(parseJSON(progressed.events[1])["id"].str == "c");
}

@("StreamableHttp: requests of the new era with the same id, of two clients at once, each get their own answer")
unittest
{
    auto f = Fixture.make();
    Reply slow;
    auto self = &f;
    auto thread = new Thread({
        *(&slow) = self.send("POST", statelessRequest("7", "tools/call", `"name": "wait"`), null,
            statelessHeaders("tools/call", "wait"));
    });
    thread.start();
    waitFor(() => atomicLoad(*f.waiting) == 1, "the call waits");
    auto fast = f.send("POST", statelessRequest("7", "tools/call", statelessEcho), null,
        statelessHeaders("tools/call", "echo"));
    assert(fast.status == 200 && parseJSON(fast.content)["id"].integer == 7, fast.content);
    assert(parseJSON(fast.content)["result"]["content"][0]["text"].str == "said: a");
    atomicStore(*f.release, true);
    thread.join();
    assert(slow.status == 200 && parseJSON(slow.content)["id"].integer == 7, slow.content);
    assert(parseJSON(slow.content)["result"]["content"][0]["text"].str == "waited");
}

@("StreamableHttp: the headers of a request of the new era must say what it says; else 400 HeaderMismatch")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto f = Fixture.make();
    const call = statelessRequest("1", "tools/call", statelessEcho);
    void refused(string[string] headers, string what, string content = null)
    {
        auto reply = f.send("POST", content.length ? content : call, null, headers);
        assert(reply.status == 400, what ~ ": " ~ reply.content);
        assert(parseJSON(reply.content)["error"]["code"].integer == ErrorCode.headerMismatch, what ~ ": " ~ reply.content);
        assert(parseJSON(reply.content)["id"].integer == 1, what);
    }

    refused(["mcp-method": "tools/call", "mcp-name": "echo"], "no version");
    refused(["mcp-protocol-version": "2025-11-25", "mcp-method": "tools/call", "mcp-name": "echo"], "another version");
    refused(["mcp-protocol-version": "2026-07-28", "mcp-name": "echo"], "no method");
    refused(statelessHeaders("tools/list", "echo"), "another method");
    refused(statelessHeaders("tools/call", "wait"), "another tool");
    refused(statelessHeaders("tools/list"), "the version of the new era, a request without its _meta",
        `{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}`);
    assert(atomicLoad(*f.waiting) == 0 && f.http.sessions == 0, "nothing ran, no session started");
}

@("StreamableHttp: a call of the new era without Mcp-Name is served, for now: what Claude Code sends is not seen yet")
unittest
{
    auto f = Fixture.make();
    auto reply = f.send("POST", statelessRequest("1", "tools/call", statelessEcho), null, statelessHeaders("tools/call"));
    assert(reply.status == 200 && parseJSON(reply.content)["result"]["content"][0]["text"].str == "said: a",
        reply.content);
}

@("StreamableHttp: a request of a version of the new era it doesn't speak is refused 400 with the versions it speaks")
unittest
{
    import mcp.json_rpc : ErrorCode;

    auto f = Fixture.make();
    const content = `{"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": {`
        ~ `"io.modelcontextprotocol/protocolVersion": "2099-01-01", "io.modelcontextprotocol/clientCapabilities": {}}}}`;
    auto reply = f.send("POST", content, null, ["mcp-protocol-version": "2099-01-01", "mcp-method": "tools/list"]);
    assert(reply.status == 400, reply.content);
    const error = parseJSON(reply.content)["error"];
    assert(error["code"].integer == ErrorCode.unsupportedProtocolVersion, reply.content);
    assert(error["data"]["requested"].str == "2099-01-01" && error["data"]["supported"][0].str == "2026-07-28");
}

@("StreamableHttp: a notification without a session is taken and dropped; DELETE without one is not allowed")
unittest
{
    auto f = Fixture.make();
    assert(f.send("POST", `{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 1}}`, null,
        ["mcp-protocol-version": "2026-07-28", "mcp-method": "notifications/cancelled"]).status == 202);
    auto removed = f.send("DELETE", null);
    assert(removed.status == 405 && removed.headers["Allow"] == "POST", removed.content);
}

@("StreamableHttp: a request of the new era whose client closed the connection is cancelled, nothing written")
unittest
{
    auto f = Fixture.make();
    auto reply = new Reply;
    auto self = &f;
    auto thread = new Thread({
        HttpRequest request;
        request.method = "POST";
        request.path = mcpPath;
        request.headers = ["host": "127.0.0.1:8765", "authorization": "Bearer " ~ token, "mcp-protocol-version":
            "2026-07-28", "mcp-method": "tools/call", "mcp-name": "wait"];
        request.content = statelessRequest("7", "tools/call", `"name": "wait"`);
        self.http.handle(request, reply);
    });
    thread.start();
    scope (failure)
    {
        atomicStore(*f.release, true); // a failed test doesn't keep the call waiting for ever
        thread.join();
    }
    waitFor(() => atomicLoad(*f.waiting) == 1, "the call waits");
    atomicStore(reply.gone, true);
    waitFor(() => atomicLoad(*f.cancelled) == 1, "the tool saw the cancel");
    thread.join();
    assert(reply.status == 0 && !reply.started, "nobody reads it: nothing written");
}

@("StreamableHttp: a request of a legacy session whose client closed the connection is not cancelled by that")
unittest
{
    auto f = Fixture.make();
    const id = f.start();
    auto reply = new Reply;
    auto self = &f;
    auto thread = new Thread({
        HttpRequest request;
        request.method = "POST";
        request.path = mcpPath;
        request.headers = ["host": "127.0.0.1:8765", "authorization": "Bearer " ~ token, "mcp-session-id": id];
        request.content = callWait;
        self.http.handle(request, reply);
    });
    thread.start();
    waitFor(() => atomicLoad(*f.waiting) == 1, "the call waits");
    atomicStore(reply.gone, true);
    atomicStore(*f.release, true);
    thread.join();
    assert(atomicLoad(*f.cancelled) == 0 && reply.status == 200, "2025-11-25: a client gone is no cancel");
    assert(atomicLoad(reply.looked) == 0, "nobody looked whether the client is gone");
}

@("StreamableHttp: the session of the new era ends idle as any other; the next request of the new era starts one")
unittest
{
    auto f = Fixture.make();
    const call = statelessRequest("1", "tools/call", statelessEcho);
    assert(f.send("POST", call, null, statelessHeaders("tools/call", "echo")).status == 200);
    assert(f.http.endIdle(Duration.zero, MonoTime.currTime + 1.seconds) == 1 && f.http.sessions == 0);
    assert(f.send("POST", call, null, statelessHeaders("tools/call", "echo")).status == 200);
    assert(f.http.sessions == 1);
}

@("StreamableHttp: initialize starts a session named in its response; a call is answered as JSON in its own response")
unittest
{
    auto f = Fixture.make();
    auto first = f.post(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    assert(first.status == 200 && first.headers["Content-Type"] == "application/json" && !first.started);
    assert(first.headers["Mcp-Session-Id"] == "s1" && f.http.sessions == 1);
    assert(parseJSON(first.content)["result"]["serverInfo"]["name"].str == "test");

    auto noted = f.post(`{"jsonrpc": "2.0", "method": "notifications/initialized"}`, "s1");
    assert(noted.status == 202 && noted.content.length == 0);
    auto called = f.post(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "a"}}}`, "s1");
    assert(called.status == 200 && "Mcp-Session-Id" !in called.headers && !called.started);
    const answer = parseJSON(called.content);
    assert(answer["id"].integer == 1 && answer["result"]["content"][0]["text"].str == "said: a");

    // Another client: a session of its own
    assert(f.start() == "s2" && f.http.sessions == 2);
    assert(f.post(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`, "s2").status == 200);
}

@("StreamableHttp: a request without the token of the server, or with another, is refused 401")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    enum initialize = `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`;
    auto none = f.send("POST", initialize, null, ["authorization": ""]);
    assert(none.status == 401 && none.headers["WWW-Authenticate"] == "Bearer", none.content);
    assert(parseJSON(none.content)["error"]["message"].str.canFind("token"), none.content);
    assert(f.http.sessions == 0, "no session for a client without the token");
    assert(f.send("POST", initialize, null, ["authorization": "Bearer 0123456789abcdef0123456789abcdee"]).status == 401);
    assert(f.send("POST", initialize, null, ["authorization": "Bearer " ~ token ~ "0"]).status == 401);
    assert(f.send("POST", initialize, null, ["authorization": "Basic " ~ token]).status == 401);
    assert(f.send("POST", initialize, null, ["authorization": token]).status == 401);
    assert(f.http.sessions == 0);

    const id = f.start();
    enum ping = `{"jsonrpc": "2.0", "id": 1, "method": "ping"}`;
    assert(f.send("POST", ping, id, ["authorization": "Bearer wrong"]).status == 401, "every request, not only the first");
    assert(f.send("DELETE", null, id, ["authorization": ""]).status == 401);
    assert(f.http.sessions == 1, "a DELETE without the token ends nothing");
    assert(f.send("POST", ping, id, ["authorization": "bearer " ~ token]).status == 200, "the scheme in any case");
    assert(f.send("POST", ping, id, ["host": "evil.example", "authorization": ""]).status == 403, "the host is checked first");
}

@("StreamableHttp: endIdle ends the sessions without requests for the limit; their client is told 404")
unittest
{
    import core.time : hours, minutes;

    auto f = Fixture.make();
    const started = MonoTime.currTime;
    const id = f.start();
    const other = f.start();
    assert(f.http.endIdle(1.hours, started + 59.minutes) == 0, "not idle long enough");
    assert(f.http.endIdle(1.hours, MonoTime.currTime + 61.minutes) == 2);
    assert(f.http.sessions == 0 && atomicLoad(*f.ended) == 2, "ended as a DELETE ends them");
    assert(f.post(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`, id).status == 404);
    assert(f.post(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`, other).status == 404);
}

@("StreamableHttp: a request counts from its end; one that waits keeps its session")
unittest
{
    import core.time : hours, minutes;

    auto f = Fixture.make();
    const started = MonoTime.currTime;
    const id = f.start();
    Thread.sleep(30.msecs);
    assert(f.post(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`, id).status == 200);
    assert(f.http.endIdle(1.hours, started + 1.hours + 10.msecs) == 0, "the ping was later");

    Reply waited;
    auto call = f.callWaitApart(id, &waited);
    assert(f.http.endIdle(1.hours, MonoTime.currTime + 2.hours) == 0, "a request waits: not idle");
    atomicStore(*f.release, true);
    call.join();
    assert(waited.status == 200, waited.content);
    const answered = MonoTime.currTime;
    assert(f.http.endIdle(1.hours, answered + 59.minutes) == 0, "counted from the end of the call");
    assert(f.http.endIdle(1.hours, answered + 61.minutes) == 1);
}

@("StreamableHttp: a call that tells its progress is answered as events, the response last")
unittest
{
    auto f = Fixture.make();
    const id = f.start();
    auto called = f.post(`{"jsonrpc": "2.0", "id": "c", "method": "tools/call", "params": {"name": "echo",
        "arguments": {"text": "a"}, "_meta": {"progressToken": "p"}}}`, id);
    assert(called.started && called.status == 0 && called.events.length == 2);
    assert(parseJSON(called.events[0])["method"].str == "notifications/progress");
    assert(parseJSON(called.events[1])["id"].str == "c" && parseJSON(called.events[1])["result"]["content"][0]["text"].str == "said: a");
}

@("StreamableHttp: requests that can't be served say why")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    const id = f.start();
    enum ping = `{"jsonrpc": "2.0", "id": 1, "method": "ping"}`;
    auto noSession = f.post(ping);
    assert(noSession.status == 400 && parseJSON(noSession.content)["error"]["message"].str.canFind("Mcp-Session-Id"));
    assert(f.post(ping, "nope").status == 404);
    auto notJson = f.post("not json", id);
    assert(notJson.status == 400 && parseJSON(notJson.content)["error"]["code"].integer == -32_700);
    assert(f.send("POST", ping, id, ["mcp-protocol-version": "1999-01-01"]).status == 400);
    assert(f.send("POST", ping, id, ["mcp-protocol-version": "2025-06-18"]).status == 200);
    auto get = f.send("GET", null, id);
    assert(get.status == 405 && get.headers["Allow"] == "POST, DELETE");

    // Only this machine: a page of a browser elsewhere, a name that resolves here
    assert(f.send("POST", ping, id, ["origin": "https://evil.example"]).status == 403);
    assert(f.send("POST", ping, id, ["origin": "null"]).status == 403);
    assert(f.send("POST", ping, id, ["host": "evil.example:8765"]).status == 403);
    assert(f.send("POST", ping, id, ["host": "127.0.0.1.evil.example"]).status == 403);
    assert(f.send("POST", ping, id, ["origin": "http://localhost:6274", "host": "localhost:8765"]).status == 200);
    assert(f.send("POST", ping, id, ["host": "[::1]:8765"]).status == 200);
    assert(f.send("POST", ping, id, ["host": "localhost:8765, evil.example"]).status == 403,
        "a Host sent twice, joined: refused");
    assert(f.send("POST", ping, id, ["host": "[::1]:8765, evil.example"]).status == 403);

    // An initialize of a version the server doesn't speak starts no session
    const before = f.http.sessions;
    enum initialize = `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`;
    auto unknown = f.send("POST", initialize, null, ["mcp-protocol-version": "1999-01-01"]);
    assert(unknown.status == 400 && "Mcp-Session-Id" !in unknown.headers);
    assert(f.http.sessions == before && atomicLoad(*f.ended) == 0, "none started, none ended");
    assert(f.start() == "s2", "no id taken by it");

    HttpRequest elsewhere;
    elsewhere.method = "POST";
    elsewhere.path = "/other";
    elsewhere.headers["host"] = "localhost";
    elsewhere.headers["authorization"] = "Bearer " ~ token;
    auto reply = new Reply;
    f.http.handle(elsewhere, reply);
    assert(reply.status == 404);
}

@("StreamableHttp: each request gets its own answer, whichever comes first; an id still running is refused")
unittest
{
    auto f = Fixture.make();
    const id = f.start();
    Reply slow;
    auto waiting = f.callWaitApart(id, &slow);
    // Answered while the first call waits, on the same session
    auto fast = f.post(`{"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "b"}}}`, id);
    assert(fast.status == 200 && parseJSON(fast.content)["id"].integer == 8);
    assert(slow is null, "still waiting");
    assert(f.post(callWait, id).status == 400, "the id 7 is running");

    atomicStore(*f.release, true);
    waiting.join();
    assert(slow.status == 200 && parseJSON(slow.content)["id"].integer == 7);
    assert(parseJSON(slow.content)["result"]["content"][0]["text"].str == "waited");
}

@("StreamableHttp: a cancelled request is let go without an answer")
unittest
{
    auto f = Fixture.make();
    const id = f.start();
    Reply slow;
    auto waiting = f.callWaitApart(id, &slow);
    assert(f.post(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 7}}`, id).status == 202);
    waiting.join();
    assert(slow.status == 202 && slow.content.length == 0 && !slow.started);
    waitFor(() => atomicLoad(*f.cancelled) == 1, "the tool saw the cancel");
    assert(f.post(`{"jsonrpc": "2.0", "id": 9, "method": "ping"}`, id).status == 200, "the session goes on");
}

@("StreamableHttp: DELETE ends a session, endAll all of them; their requests waiting are told")
unittest
{
    auto f = Fixture.make();
    const first = f.start(), second = f.start();
    Reply slow;
    auto waiting = f.callWaitApart(first, &slow);
    assert(f.send("DELETE", null, first).status == 200);
    waiting.join();
    assert(slow.status == 404 && atomicLoad(*f.ended) == 1 && f.http.sessions == 1);
    assert(f.post(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`, first).status == 404);
    assert(f.send("DELETE", null, first).status == 404 && f.send("DELETE", null).status == 405);

    Reply other;
    auto waitingToo = f.callWaitApart(second, &other);
    f.http.endAll();
    waitingToo.join();
    assert(other.status == 404 && atomicLoad(*f.ended) == 2 && f.http.sessions == 0);
    assert(f.post(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`).status == 404,
        "no session starts any more");
}

@("StreamableHttp: end(id) ends a session as the user asks, as a DELETE would; each end says why")
unittest
{
    import std.conv : to;

    auto f = Fixture.make();
    synchronized
        endsSeen = null;
    const first = f.start(), second = f.start(), third = f.start();
    Reply slow;
    auto waiting = f.callWaitApart(first, &slow);
    assert(f.http.end(first), "ended");
    waiting.join();
    assert(slow.status == 404 && f.http.sessions == 2, "its request waiting is told");
    assert(f.post(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`, first).status == 404, "its client starts anew");
    assert(!f.http.end(first) && !f.http.end("none"), "no such session any more");
    assert(f.send("DELETE", null, second).status == 200);
    f.http.endAll();
    string[] seen;
    synchronized
        seen = cast(string[]) endsSeen.dup;
    assert(seen == [first ~ " user", second ~ " client", third ~ " server"], seen.to!string);
}

@("StreamableHttp: an initialize refused leaves no session")
unittest
{
    auto f = Fixture.make();
    auto reply = f.post(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [1]}`);
    assert("error" in parseJSON(reply.content), reply.content);
    assert("Mcp-Session-Id" !in reply.headers && f.http.sessions == 0);
    assert(atomicLoad(*f.ended) == 1, "its MCP session ended too");
}

@("StreamableHttp: a cancellation whose params are no object cancels nothing")
unittest
{
    auto f = Fixture.make();
    const id = f.start();
    assert(f.post(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": [1]}`, id).status == 202);
    assert(f.post(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 1}}`, id).status == 202);
}
