//! StreamableHttp: the Streamable HTTP transport of MCP over requests already read
//! (utils/http_message), without a socket of its own. A POST carries one message of JSON-RPC:
//! `initialize` starts a session and names it in the `Mcp-Session-Id` header of its response,
//! every later request carries that header. Every request carries the token of the server
//! (`Authorization: Bearer <token>`): a program of another user of this machine reaches the
//! port too. A request of the client is answered in the
//! response of its own POST: as JSON when the session only answers it, as events
//! (text/event-stream) when notifications of its progress come first. Local clients only: a
//! Host or an Origin that is not of this machine is refused (a page of a browser must not
//! reach the server). The server sends nothing but answers, so there is no stream to GET.
module mcp.http_transport;

import core.time : Duration, MonoTime;
import mcp.session : MessageSink;
import mcp.session_status : SessionEnd;
import std.json : JSONType, JSONValue, parseJSON;
import utils.http_message : HttpReply, HttpRequest;

//! One session as a transport feeds it: every message received, in order; its end, and why
struct Served
{
    void delegate(const(char)[] message) receive;
    void delegate(SessionEnd why) end;
}

//! Makes the session of a new connection, which sends its messages to `sink`; `id` names it
//! (a secret: whoever has it speaks as its client)
alias Serve = Served delegate(MessageSink sink, string id);

//! The path of the endpoint
enum string mcpPath = "/mcp";

//! @brief The transport: give it every request (handle), from any thread; end it with endAll
final class StreamableHttp
{
    import core.sync.mutex : Mutex;

    private Serve _serve;
    private string _token;
    private string delegate() _newId;
    private void delegate(string line) nothrow _log;
    private Mutex _lock; // over _sessions and _ended
    private HttpSession[string] _sessions;
    private bool _ended;

    //! @param token - what every request must carry, a secret nobody can guess; not empty
    //! @param newId - the id of a new session, one nobody can guess; null: secureRandomId
    //! @param log - takes a line on each message in and out (its method, id and size, not its
    //!   text), from any thread; null: none
    this(Serve serve, string token, string delegate() newId = null, void delegate(string line) nothrow log = null)
    {
        import std.functional : toDelegate;
        import utils.secure_random : secureRandomId;

        assert(token.length, "a server without a token serves anyone of this machine");
        _serve = serve;
        _token = token;
        _newId = newId !is null ? newId : toDelegate(&secureRandomId);
        _log = log;
        _lock = new Mutex;
    }

    //! @returns the sessions open now
    size_t sessions()
    {
        synchronized (_lock)
            return _sessions.length;
    }

    //! @brief Ends the sessions idle for `limit` or longer at `now`: no request of theirs
    //! waits, and the last one ended (or the session started) that long ago. A client that
    //! comes back is answered 404 and starts anew. From any thread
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
        foreach (session; all)
            session.finish(SessionEnd.server);
    }

    //! @brief Serves one request: returns once its response is written whole. A request of
    //! JSON-RPC waits here for its answer. Throws what `reply` throws (the client gone)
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
            return remove(request, reply);
        default: // GET too: the server has no messages of its own to stream
            return reply.respond(405, [["Allow", "POST, DELETE"]], null);
        }
    }

    // A message of JSON-RPC from the client
    private void post(ref const HttpRequest request, HttpReply reply)
    {
        import mcp.json_rpc : ErrorCode, Message, MessageException, MessageKind, parseMessage;
        import mcp.session : legacyProtocolVersions;
        import std.algorithm.searching : canFind;
        import std.format : format;

        Message message;
        try
            message = parseMessage(request.content);
        catch (MessageException e)
            return refuse(reply, 400, e.msg, e.code, e.id);

        // Before a session starts: a version refused starts none
        const version_ = request.header("mcp-protocol-version");
        if (version_.length && !legacyProtocolVersions.canFind(version_))
            return refuse(reply, 400, format!"unknown MCP-Protocol-Version %s; the server speaks: %-(%s, %)"(version_,
                    legacyProtocolVersions));

        const sessionId = request.header("mcp-session-id");
        HttpSession session;
        const starts = message.kind == MessageKind.request && message.method == "initialize" && sessionId.length == 0;
        if (starts)
        {
            session = new HttpSession(_newId());
            session.served = _serve(session, session.id);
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

        string[2][] named;
        if (starts)
            named ~= ["Mcp-Session-Id", session.id];
        const string[2] json = ["Content-Type", "application/json"];
        bool events;
        for (;;)
        {
            bool answered;
            Gone gone;
            const messages = session.wait(key, answered, gone);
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

// Why a request waiting gets no answer any more
private enum Gone : ubyte
{
    no,
    cancelled, // by the client (notifications/cancelled): a cancelled request is not answered
    ended, // the session ended
}

// Whether a request was taken to wait for its answer
private enum Opened : ubyte
{
    yes,
    running, // a request of the same id still waits
    ended, // the session ended
}

// A session of the transport: the sink of its MCP session, which hands each message to the
// request it belongs to (its channel), where the thread of that POST waits for it
private final class HttpSession : MessageSink
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;

    // What the session sent for a request waiting
    private static final class Channel
    {
        string[] messages; // not taken yet
        bool answered; // its response is among them, the last
        Gone gone;
    }

    immutable string id;
    Served served;
    private Mutex _lock; // over _channels and _ended
    private Condition _changed;
    private Channel[string] _channels; // by the text of the id of the request
    private bool _ended;
    private MonoTime _active; // when its last request ended, or it started
    private Mutex _receiving; // the session takes its messages one at a time

    this(string id)
    {
        this.id = id;
        _active = MonoTime.currTime;
        _lock = new Mutex;
        _changed = new Condition(_lock);
        _receiving = new Mutex;
    }

    // Enough of the id to tell sessions apart in a log: the whole id opens the session
    string shortId() const pure nothrow @safe
    {
        return id.length > 8 ? id[0 .. 8] : id;
    }

    void receive(const(char)[] message)
    {
        synchronized (_receiving)
            served.receive(message);
    }

    // MessageSink: any thread. A message of no request waiting is dropped: its client is gone
    void send(string message, const JSONValue request, bool answers)
    {
        synchronized (_lock)
            if (auto channel = request.toString in _channels)
            {
                channel.messages ~= message;
                if (answers)
                    channel.answered = true;
                _changed.notifyAll();
            }
    }

    Opened open(string key)
    {
        synchronized (_lock)
        {
            if (_ended)
                return Opened.ended;
            if (key in _channels)
                return Opened.running;
            _channels[key] = new Channel;
            return Opened.yes;
        }
    }

    void close(string key) nothrow
    {
        _lock.lock_nothrow();
        _channels.remove(key);
        _active = MonoTime.currTime;
        _lock.unlock_nothrow();
    }

    // A message that is no request (a notification, an answer of the client) came
    void touch() nothrow
    {
        _lock.lock_nothrow();
        _active = MonoTime.currTime;
        _lock.unlock_nothrow();
    }

    // True if no request of it waits and none ended in `limit` before `now`
    bool idle(Duration limit, MonoTime now)
    {
        synchronized (_lock)
            return _channels.length == 0 && now - _active >= limit;
    }

    // Waits for the next messages of the request `key`, its answer, or that none comes
    string[] wait(string key, out bool answered, out Gone gone)
    {
        synchronized (_lock)
        {
            auto channel = _channels[key];
            while (channel.messages.length == 0 && !channel.answered && channel.gone == Gone.no)
                _changed.wait();
            auto messages = channel.messages;
            channel.messages = null;
            answered = channel.answered;
            gone = channel.gone;
            return messages;
        }
    }

    void abandon(string key, Gone why)
    {
        synchronized (_lock)
            if (auto channel = key in _channels)
            {
                channel.gone = why;
                _changed.notifyAll();
            }
    }

    // Ends the session for `why`: its requests waiting get no answer; then the MCP session ends
    void finish(SessionEnd why)
    {
        synchronized (_lock)
        {
            if (_ended)
                return;
            _ended = true;
            foreach (channel; _channels)
                channel.gone = Gone.ended;
            _changed.notifyAll();
        }
        served.end(why);
    }
}

// Refuses a request: the status, and why as an error of JSON-RPC (clients show its message)
private void refuse(HttpReply reply, int status, string why, int code = -32_600, JSONValue id = JSONValue(null))
{
    import mcp.json_rpc : ErrorCode, errorText;

    reply.respond(status, [["Content-Type", "application/json"]], errorText(id, cast(ErrorCode) code, why));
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
    import core.time : MonoTime, msecs, seconds;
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
            auto next = new size_t;
            auto ids = f.ids;
            f.http = new StreamableHttp((MessageSink sink, string id) {
                auto session = new McpSession(ServerInfo("test", "1"), [echo, wait], sink);
                return Served(&session.receive, (SessionEnd why) {
                    import core.atomic : atomicOp;
                    import std.conv : to;

                    session.end();
                    synchronized
                        endsSeen ~= id ~ " " ~ why.to!string;
                    atomicOp!"+="(*ended, 1);
                });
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
    assert(f.send("DELETE", null, first).status == 404 && f.send("DELETE", null).status == 400);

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
