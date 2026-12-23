//! relay: `log_tracy --mcp` with a window running: the messages of the client over stdio
//! (lines of JSON) go to the Streamable HTTP server of the window (mcp/endpoint_file names
//! its port and token), its answers and events come back as lines (docs/stories/mcp.md,
//! «Порт, токен, поиск окна»). `initialize` goes first and alone: its answer names the
//! session; notifications and answers of the client go in order; requests go each in a
//! POST of its own, so a long search doesn't hold the others. The session ended by the
//! window (it restarted) or the token refused (it changed) ends the relay: the client
//! starts the server again. The end of the input waits for the requests going on, then
//! ends the session. A stateless request (revision 2026-07-28, its version in `_meta`) has no session: it goes apart,
//! its headers saying its version, method and tool or task (mcp/request_meta.statelessHeaders); the client's cancel of it, or the end of the input, closes its
//! connection; a window gone or restarted (its token changed) is looked for anew and the request sent there, the
//! relay going on (docs/stories/mcp-stateless.md). A message that can't be read, or is larger than the window takes, the
//! relay refuses itself.
module mcp.relay;

import mcp.endpoint_file : Endpoint;
import mcp.http_path : mcpPath;
import std.stdio : File;

//! @brief Relays the lines of `input` to the window of `endpoint` and its messages to
//! `output`, until the input ends or the window can't serve any more
//! @param log - a line on what ends the relay or a message the window refused, from any
//!   thread; what it throws is dropped; null: none
//! @param refind - finds the window anew (its endpoint file), for a stateless request that found it gone or
//!   its token changed; null: none is looked for
//! @returns the exit code: 0 the input ended, 1 the window doesn't answer, ended the
//!   session or refused the token
int relay(File input, File output, Endpoint endpoint, void delegate(string line) log = null,
    bool delegate(out Endpoint endpoint) refind = null)
{
    import core.thread : Thread;
    import mcp.line_connection : readLines;

    // On the heap: a closure can't hold a File
    auto source = new File;
    *source = input;
    auto session = new Relay(output, new Window(endpoint, refind), log);
    // A daemon: blocked in a read when the relay ends otherwise, it doesn't keep the process
    auto reader = new Thread({
        try
            readLines(*source, &session.take);
        catch (Exception e)
            session.say("the input can't be read: " ~ e.msg);
        session.inputEnded();
    });
    reader.isDaemon = true;
    reader.start();
    return session.wait();
}

// One relay: the session of the window, the requests going on, how it ends
private final class Relay
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import mcp.json_rpc : Message;
    import mcp.line_connection : LineOutput;
    import std.json : JSONValue;
    import utils.http_client : HttpResponse;

    private LineOutput _output;
    private Window _window;
    private void delegate(string) _log;
    private Cancels _cancels;
    private Mutex _lock; // over what follows
    private Condition _changed;
    private string _session; // named by the answer to initialize
    private size_t _going; // requests posted, not answered yet
    private bool _ended; // the relay is over: nothing more is posted
    private int _code = -1; // once ended

    this(File output, Window window, void delegate(string) log)
    {
        _lock = new Mutex;
        _changed = new Condition(_lock);
        _output = new LineOutput(output, () nothrow { end(1, "the output can't be written: the client went away"); });
        _window = window;
        _log = log;
        _cancels = new Cancels;
    }

    // Waits for the end: its exit code
    int wait()
    {
        synchronized (_lock)
        {
            while (_code < 0)
                _changed.wait();
            return _code;
        }
    }

    // A line of the client, on the reader's thread
    void take(const(char)[] line)
    {
        import core.thread : Thread;
        import mcp.json_rpc : ErrorCode, MessageException, MessageKind, errorText, parseMessage;
        import std.json : JSONType;

        import mcp.request_meta : isStateless;
        import std.format : format;
        import utils.http_message : HttpLimits;

        Message message;
        try
            message = parseMessage(line);
        catch (MessageException e)
            return write(errorText(e.id, e.code, e.msg)); // as the window would answer
        // The window, whose server reads by the same limits (HttpLimits.init: mcp/server gives no others), would
        // close the connection before it read it all: that looks as if it were gone
        if (line.length > HttpLimits.init.content)
        {
            const why = format!"the message is too large: %s bytes, at most %s"(line.length, HttpLimits.init.content);
            return message.kind == MessageKind.request ? write(errorText(message.id, ErrorCode.invalidRequest, why))
                : say(why);
        }
        const stateless = message.kind == MessageKind.request && isStateless(message.params);
        synchronized (_lock)
        {
            if (_ended)
                return;
            if (message.method == "notifications/cancelled" && message.params.type == JSONType.object)
                if (const id = "requestId" in message.params)
                    if (_cancels.cancel(id.toString) == CancelBy.closedConnection)
                        return;
            if (stateless)
                _cancels.begin(message.id.toString);
            if (message.kind != MessageKind.request || (_session is null && !stateless))
            {
                // initialize alone, the notifications and answers in order: here, on this thread
            }
            else
            {
                ++_going;
                auto text = line.idup;
                auto apart = new Thread({
                    scope (exit)
                        requestDone();
                    stateless ? postStateless(text, message) : post(text, message);
                });
                apart.isDaemon = true;
                apart.start();
                return;
            }
        }
        post(line, message);
    }

    // The input ended: the stateless requests going on are cancelled (their connections closed); once the others
    // are answered, the session ends
    void inputEnded() nothrow
    {
        import utils.http_client : httpCall;

        string session;
        try
        {
            _cancels.cancelAll();
            synchronized (_lock)
            {
                while (_going > 0 && !_ended)
                    _changed.wait();
                if (_ended)
                    return;
                _ended = true; // the DELETE's 404s of the requests are not an end of the window
                session = _session;
            }
            if (session !is null)
                httpCall(_window.endpoint.port, "DELETE", mcpPath, headers(session), null);
        }
        catch (Exception e)
            say("the session can't be ended: " ~ e.msg);
        end(0, null);
    }

    void say(string line) nothrow
    {
        if (_log is null)
            return;
        try
            _log(line);
        catch (Exception)
        {
        }
    }

    // Under _lock
    private void wake() nothrow
    {
        try
            _changed.notifyAll();
        catch (Exception)
        {
        } // only a broken condition of the system throws: nothing is left to do then
    }

    private void requestDone() nothrow
    {
        _lock.lock_nothrow();
        --_going;
        wake();
        _lock.unlock_nothrow();
    }

    // Posts one message and writes what the window answers
    private void post(const(char)[] text, const Message message)
    {
        import mcp.json_rpc : ErrorCode, errorText, MessageKind;
        import std.format : format;
        import utils.http_client : HttpClientException, httpCall;

        const isRequest = message.kind == MessageKind.request;
        string session;
        synchronized (_lock)
            session = _session;
        HttpResponse response;
        bool answered; // by an event
        const port = _window.endpoint.port;
        try
            response = httpCall(port, "POST", mcpPath, headers(session), text, (const(char)[] data) {
                answered = answered || isAnswer(data);
                write(data);
            });
        catch (HttpClientException e)
            return end(1, format!"Log Tracy doesn't answer on port %s (closed?): %s"(port, e.msg));
        switch (response.status)
        {
        case 200:
            if (isRequest && message.method == "initialize" && session is null)
                synchronized (_lock)
                    _session = response.header("mcp-session-id");
            if (response.content.length)
                write(response.content);
            else if (isRequest && !answered && !wasCancelled(message.id.toString))
                write(errorText(message.id, ErrorCode.internalError,
                        "Log Tracy ended the session before the call was answered"));
            return;
        case 202:
            return;
        case 401:
            return end(1, "Log Tracy refused the token: it changed; start this MCP server of the client again");
        case 404:
            if (session !is null)
                return end(1, "the session ended in Log Tracy (restarted?); start this MCP server of the client again");
            goto default;
        default:
            // An error of the window answers the request it was, even without its id
            if (isRequest)
                write(errorOf(message.id, response.content, response.status));
            else
                say(format!"Log Tracy refused a message (%s): %s"(response.status, response.content));
            return;
        }
    }

    private bool wasCancelled(string id)
    {
        return _cancels.takeLegacyCancel(id);
    }

    // Posts a stateless request and writes what the window answers: to the window as it is now if it was
    // gone or its token changed; an error of the request if it can't be served there either. The relay goes on
    private void postStateless(const(char)[] text, const Message message)
    {
        import mcp.json_rpc : ErrorCode, errorText;
        import std.format : format;
        import utils.http_client : HttpClientException, httpCall;

        const id = message.id.toString;
        scope (exit)
            _cancels.end(id);
        foreach (attempt; 0 .. 2)
        {
            const endpoint = _window.endpoint;
            HttpResponse response;
            bool answered; // by an event
            string why; // the window wasn't reached, or refused the token
            try
            {
                response = httpCall(endpoint.port, "POST", mcpPath, statelessHeaders(message, endpoint), text,
                    (const(char)[] data) {
                        answered = answered || isAnswer(data);
                        write(data);
                    }, (void delegate() nothrow abort) { _cancels.opened(id, abort); });
                if (response.status == 401)
                    why = "Log Tracy refused the token: it restarted?";
            }
            catch (HttpClientException e)
                why = format!"Log Tracy doesn't answer on port %s: %s"(endpoint.port, e.msg);
            if (_cancels.cancelled(id) || answered)
                return; // the client waits for nothing more
            if (why is null)
            {
                if (response.status == 200 && response.content.length)
                    return write(response.content);
                if (response.status == 200)
                    return write(errorText(message.id, ErrorCode.internalError, "Log Tracy answered nothing"));
                return write(errorOf(message.id, response.content, response.status));
            }
            say(why);
            if (attempt == 0 && _window.findAnew(endpoint))
            {
                say(format!"the window found anew on port %s: the request goes there"(_window.endpoint.port));
                continue;
            }
            return write(errorText(message.id, ErrorCode.internalError, why ~ "; start Log Tracy and call again"));
        }
    }

    // The headers of a stateless request to `endpoint`: what it says, for the window to check
    private static string[2][] statelessHeaders(const Message message, Endpoint endpoint)
    {
        import mcp.request_meta : statelessHeaders, statelessVersion;

        string[2][] all = [["Content-Type", "application/json"], ["Authorization", "Bearer " ~ endpoint.token]];
        return all ~ statelessHeaders(statelessVersion(message.params), message.method, message.params);
    }

    // Whether the message `text` of the window answers a request
    private static bool isAnswer(const(char)[] text)
    {
        import mcp.json_rpc : anyDepth, MessageException, MessageKind, parseMessage;

        try
            return parseMessage(text, anyDepth).kind == MessageKind.response;
        catch (MessageException)
            return false;
    }

    // The error of `content` (an answer of JSON-RPC) with the id `id`
    private static string errorOf(const JSONValue id, string content, int status)
    {
        import mcp.json_rpc : ErrorCode, errorText;
        import std.conv : text;
        import std.json : JSONType, parseJSON;

        try
        {
            const json = parseJSON(content);
            if (const error = "error" in json)
                if (error.type == JSONType.object && "message" in *error && "code" in *error)
                {
                    const data = "data" in *error;
                    return errorText(id, cast(ErrorCode) (*error)["code"].integer, (*error)["message"].str,
                        data ? *data : JSONValue(null));
                }
        }
        catch (Exception)
        {
        }
        return errorText(id, ErrorCode.internalError, text("Log Tracy answered ", status));
    }

    private string[2][] headers(string session)
    {
        string[2][] all = [["Content-Type", "application/json"], ["Authorization", "Bearer " ~ _window.endpoint.token]];
        if (session !is null)
            all ~= ["Mcp-Session-Id", session];
        return all;
    }

    private void write(const(char)[] message)
    {
        _output.send(message.idup, JSONValue(null), false);
    }

    // Ends the relay with `code`, once; `why` to the log
    private void end(int code, string why) nothrow
    {
        _lock.lock_nothrow();
        const first = _code < 0;
        if (first)
        {
            _ended = true;
            _code = code;
            wake();
        }
        _lock.unlock_nothrow();
        if (first && why !is null)
            say(why);
    }
}

// Where the window is: its endpoint, found anew when a request of the new era finds it gone. Thread-safe
private final class Window
{
    private Endpoint _endpoint;
    private bool delegate(out Endpoint) _refind; // null: never found anew

    this(Endpoint endpoint, bool delegate(out Endpoint) refind)
    {
        _endpoint = endpoint;
        _refind = refind;
    }

    Endpoint endpoint()
    {
        synchronized (this)
            return _endpoint;
    }

    // Looks for the window again, `failed` the endpoint that didn't serve: true if another one is found (another
    // request may have found it meanwhile)
    bool findAnew(Endpoint failed)
    {
        synchronized (this)
        {
            if (_endpoint != failed)
                return true;
            Endpoint found;
            if (_refind is null || !_refind(found) || found.off || found == failed)
                return false;
            _endpoint = found;
            return true;
        }
    }
}

// What a cancel of the client does to its request
private enum CancelBy : ubyte
{
    notification, // of a legacy session: the window is told by notifications/cancelled
    closedConnection, // stateless: its connection is closed, now or once open; the window is told nothing more
}

// The requests the client cancelled, and how to close the connections of the stateless ones going on: their cancel
// is that. Thread-safe
private final class Cancels
{
    private bool[string] _cancelled; // by the id of the request, as text: they get no answer
    private void delegate() nothrow[string] _aborts; // of the stateless requests going on, once connected
    private bool[string] _stateless; // the stateless requests going on

    // A stateless request starts: a cancel of an earlier request of its id is not its own
    void begin(string id)
    {
        synchronized (this)
        {
            _stateless[id] = true;
            _cancelled.remove(id);
        }
    }

    // The connection of the stateless request `id` is open: `abort` closes it; at once if it was cancelled
    void opened(string id, void delegate() nothrow abort) nothrow
    {
        bool now;
        try
            synchronized (this)
            {
                _aborts[id] = abort;
                now = (id in _cancelled) !is null;
            }
        catch (Exception)
        {
        }
        if (now)
            abort();
    }

    // The stateless request `id` ended
    void end(string id) nothrow
    {
        try
            synchronized (this)
            {
                _aborts.remove(id);
                _stateless.remove(id);
                _cancelled.remove(id);
            }
        catch (Exception)
        {
        }
    }

    // The client cancelled `id`
    CancelBy cancel(string id)
    {
        void delegate() nothrow abort;
        bool stateless;
        synchronized (this)
        {
            _cancelled[id] = true;
            stateless = (id in _stateless) !is null;
            if (auto found = id in _aborts)
                abort = *found;
        }
        if (abort !is null)
            abort();
        return stateless ? CancelBy.closedConnection : CancelBy.notification;
    }

    // Cancels every stateless request going on (the client is gone): their connections closed now or once open
    void cancelAll()
    {
        void delegate() nothrow[] aborts;
        synchronized (this)
            foreach (id; _stateless.byKey)
            {
                _cancelled[id] = true;
                if (auto found = id in _aborts)
                    aborts ~= *found;
            }
        foreach (abort; aborts)
            abort();
    }

    // Whether the client cancelled the stateless request `id`: it gets no answer
    bool cancelled(string id)
    {
        synchronized (this)
            return (id in _cancelled) !is null;
    }

    // Whether the client cancelled the request `id` of a legacy session, forgotten then
    bool takeLegacyCancel(string id)
    {
        synchronized (this)
            return _cancelled.remove(id);
    }
}

version (unittest)
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import std.algorithm.searching : any, canFind;
    import std.functional : toDelegate;
    import std.json : JSONValue, parseJSON;
    import utils.http_message : HttpReply, HttpRequest;
    import utils.http_server : HttpServer;

    private enum token = "0123456789abcdef0123456789abcdef";

    // What the window of a test saw: a request a line, `METHOD message-method #id session`
    private final class Seen
    {
        string[] lines;

        void add(string line)
        {
            synchronized (this)
                lines ~= line;
        }

        string[] all()
        {
            synchronized (this)
                return lines.dup;
        }
    }

    // A relay to a window that serves with `handler`, over pipes, on a thread of its own
    private struct Fixture
    {
        import std.process : Pipe;

        HttpServer server;
        Pipe input, output;
        Thread thread;
        shared int code = -1;
        string[] logged;
        Seen seen;
        string[] received; // the lines written to the client, not taken yet (under `seen`)

        static Fixture* make(void delegate(ref const HttpRequest request, HttpReply reply, Seen seen) handler,
            bool listening = true, bool delegate(out Endpoint endpoint) refind = null)
        {
            import std.process : pipe, thisProcessID;

            auto f = new Fixture;
            f.seen = new Seen;
            auto seen = f.seen;
            f.server = new HttpServer(0, (ref const HttpRequest request, HttpReply reply) {
                seen.add(describe(request));
                handler(request, reply, seen);
            });
            const port = f.server.port;
            if (listening)
                f.server.start();
            else
                f.server.stop();
            f.input = pipe();
            f.output = pipe();
            f.thread = new Thread({
                const code = relay(f.input.readEnd, f.output.writeEnd, Endpoint(thisProcessID, port, token), (string line) {
                    synchronized (f.seen)
                        f.logged ~= line;
                }, refind);
                f.output.writeEnd.close();
                atomicStore(f.code, code);
            });
            f.thread.isDaemon = true; // a test that fails doesn't keep the process
            f.thread.start();
            auto collector = new Thread({
                import mcp.line_connection : readLines;

                readLines(f.output.readEnd, (const(char)[] line) {
                    synchronized (f.seen)
                        f.received ~= line.idup;
                });
            });
            collector.isDaemon = true;
            collector.start();
            return f;
        }

        void send(string message)
        {
            input.writeEnd.writeln(message);
            input.writeEnd.flush();
        }

        // The next line written to the client; "" if none comes in 5 s
        string receive()
        {
            const deadline = MonoTime.currTime + 5.seconds;
            while (MonoTime.currTime < deadline)
            {
                synchronized (seen)
                    if (received.length)
                    {
                        const line = received[0];
                        received = received[1 .. $];
                        return line;
                    }
                Thread.sleep(1.msecs);
            }
            return "";
        }

        // Ends the input and waits for the relay: its exit code
        int finish()
        {
            input.writeEnd.close();
            return waitEnd();
        }

        int waitEnd()
        {
            const deadline = MonoTime.currTime + 5.seconds;
            while (atomicLoad(code) < 0 && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            assert(atomicLoad(code) >= 0, "the relay ended");
            server.stop();
            return atomicLoad(code);
        }

        string[] log()
        {
            synchronized (seen)
                return logged.dup;
        }
    }

    // `POST initialize #0 s1`: what the window was asked
    private string describe(ref const HttpRequest request)
    {
        import mcp.json_rpc : parseMessage;

        string what = request.method;
        if (request.content.length)
        {
            const message = parseMessage(request.content);
            what ~= " " ~ (message.method.length ? message.method : "answer");
            if (!message.id.isNull)
                what ~= " #" ~ message.id.toString;
        }
        const session = request.header("mcp-session-id");
        return what ~ " " ~ (session.length ? session : "-") ~ (request.header("authorization") == "Bearer " ~ token ? "" : " no-token");
    }

    // The window's answer to the request of `request`: its id, `result`
    private string answer(ref const HttpRequest request, string result = `{}`)
    {
        import mcp.json_rpc : parseMessage;

        return `{"jsonrpc": "2.0", "id": ` ~ parseMessage(request.content).id.toString ~ `, "result": ` ~ result ~ `}`;
    }

    private enum initialize = `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`;
    private enum initialized = `{"jsonrpc": "2.0", "method": "notifications/initialized"}`;

    // A window that names its session s1 and answers every request at once
    private void plainWindow(ref const HttpRequest request, HttpReply reply, Seen seen)
    {
        if (request.method == "DELETE")
            return reply.respond(200, null, null);
        if (request.content.canFind(`"method"`) && !request.content.canFind(`"id"`))
            return reply.respond(202, null, null);
        string[2][] headers = [["Content-Type", "application/json"]];
        if (request.content.canFind(`"initialize"`))
        {
            Thread.sleep(50.msecs); // the other messages are sent meanwhile
            headers ~= ["Mcp-Session-Id", "s1"];
        }
        reply.respond(200, headers, answer(request));
    }
}

@("relay: initialize goes first and alone, the others carry its session; the end of the input ends the session")
unittest
{
    auto f = Fixture.make(toDelegate(&plainWindow));
    f.send(initialize);
    f.send(initialized);
    f.send(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`);
    assert(parseJSON(f.receive())["id"].integer == 0, "the answer to initialize");
    assert(parseJSON(f.receive())["id"].integer == 1, "then to ping; nothing for the notification");
    assert(f.finish() == 0);
    assert(f.seen.all == ["POST initialize #0 -", "POST notifications/initialized s1", "POST ping #1 s1", "DELETE s1"],
        f.seen.all[0]);
}

@("relay: requests go apart, a long one doesn't hold the next; the end of the input waits for them")
unittest
{
    shared bool secondSeen;
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        if (request.content.canFind(`"slow"`))
        {
            const deadline = MonoTime.currTime + 3.seconds;
            while (!atomicLoad(secondSeen) && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            Thread.sleep(100.msecs); // and the input ends meanwhile
            return reply.respond(200, [["Content-Type", "application/json"]], answer(request, `"slow"`));
        }
        if (request.content.canFind(`"fast"`))
            atomicStore(secondSeen, true);
        plainWindow(request, reply, seen);
    });
    f.send(initialize);
    assert(parseJSON(f.receive())["id"].integer == 0);
    f.send(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "slow"}}`);
    f.send(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "fast"}}`);
    const fastLine = f.receive();
    assert(parseJSON(fastLine)["id"].integer == 2, "the fast one first: " ~ fastLine);
    f.input.writeEnd.close(); // while the slow one goes on
    assert(parseJSON(f.receive())["result"].str == "slow", "the slow one answered before the end");
    assert(f.waitEnd() == 0);
    assert(f.seen.all[$ - 1] == "DELETE s1", "the session ended after the answer");
}

@("relay: a response of events is written event by event")
unittest
{
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        if (!request.content.canFind(`"tools/call"`))
            return plainWindow(request, reply, seen);
        reply.startEvents(null);
        reply.event(`{"jsonrpc": "2.0", "method": "notifications/progress", "params": {"progress": 1}}`);
        reply.event(answer(request));
    });
    f.send(initialize);
    f.receive();
    f.send(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "x"}}`);
    assert(parseJSON(f.receive())["method"].str == "notifications/progress");
    assert(parseJSON(f.receive())["id"].integer == 1);
    assert(f.finish() == 0);
}

@("relay: the session ended by the window, or the token refused, ends the relay: exit code 1, the log says why")
unittest
{
    foreach (status, why; [404: "ended", 401: "token"])
    {
        auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
            if (request.content.canFind(`"ping"`))
                return reply.respond(status, [["Content-Type", "application/json"]],
                    `{"jsonrpc": "2.0", "id": null, "error": {"code": -32600, "message": "no"}}`);
            plainWindow(request, reply, seen);
        });
        f.send(initialize);
        f.receive();
        f.send(`{"jsonrpc": "2.0", "id": 1, "method": "ping"}`);
        assert(f.waitEnd() == 1, why);
        assert(f.log.any!(l => l.canFind(why)), why);
        f.input.writeEnd.close();
    }
}

@("relay: a window that doesn't answer ends it: exit code 1")
unittest
{
    auto f = Fixture.make(toDelegate(&plainWindow), false);
    f.send(initialize);
    assert(f.waitEnd() == 1);
    assert(f.log.any!(l => l.canFind("doesn't answer")), f.log.length ? f.log[0] : "");
    f.input.writeEnd.close();
}

@("relay: an error of the window without an id answers the request it was")
unittest
{
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        if (request.content.canFind(`"ping"`))
            return reply.respond(400, [["Content-Type", "application/json"]],
                `{"jsonrpc": "2.0", "id": null, "error": {"code": -32600, "message": "a request with the id 7 is still running"}}`);
        plainWindow(request, reply, seen);
    });
    f.send(initialize);
    f.receive();
    f.send(`{"jsonrpc": "2.0", "id": 7, "method": "ping"}`);
    const error = parseJSON(f.receive());
    assert(error["id"].integer == 7 && error["error"]["message"].str.canFind("still running"), error.toString);
    assert(f.finish() == 0);
}

@("relay: a call whose events end without its answer (the session ended) is answered by an error; one cancelled isn't")
unittest
{
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        if (!request.content.canFind(`"tools/call"`))
            return plainWindow(request, reply, seen);
        reply.startEvents(null);
        reply.event(`{"jsonrpc": "2.0", "method": "notifications/progress", "params": {"progress": 1}}`);
        if (request.content.canFind(`"cancelled"`))
        {
            const deadline = MonoTime.currTime + 3.seconds;
            while (!seen.all.any!(l => l.canFind("notifications/cancelled")) && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
        }
    });
    f.send(initialize);
    f.receive();
    f.send(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "cancelled"}}`);
    assert(parseJSON(f.receive())["method"].str == "notifications/progress");
    f.send(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 1}}`);
    f.send(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "x"}}`);
    assert(parseJSON(f.receive())["method"].str == "notifications/progress");
    const error = f.receive();
    assert(error.length && parseJSON(error)["id"].integer == 2 && "error" in parseJSON(error), error);
    assert(f.finish() == 0);
    synchronized (f.seen)
        assert(f.received.length == 0, "nothing to the one cancelled");
}

version (unittest)
{
    // A request of revision 2026-07-28 (`params`: the members besides _meta, without braces)
    private string statelessRequest(string id, string method, string params = null)
    {
        return `{"jsonrpc": "2.0", "id": ` ~ id ~ `, "method": "` ~ method ~ `", "params": {` ~ (params.length ? params ~ ", "
            : "") ~ `"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",`
            ~ ` "io.modelcontextprotocol/clientCapabilities": {}}}}`;
    }

    // `version method name session` of the headers of a request, "-" for one not sent
    private string headersOf(ref const HttpRequest request)
    {
        string or(string value)
        {
            return value.length ? value : "-";
        }

        return or(request.header("mcp-protocol-version")) ~ " " ~ or(request.header("mcp-method")) ~ " "
            ~ or(request.header("mcp-name")) ~ " " ~ or(request.header("mcp-session-id"));
    }
}

@("relay: requests of the new era go each apart, without a session, their headers saying version, method, tool, task")
unittest
{
    import std.algorithm.sorting : sort;

    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        seen.add(headersOf(request));
        reply.respond(200, [["Content-Type", "application/json"]], answer(request));
    });
    f.send(statelessRequest(`"server-discover-probe-1"`, "server/discover"));
    f.send(statelessRequest("1", "tools/call", `"name": "echo"`));
    f.send(statelessRequest("2", "tasks/get", `"taskId": "t-1"`));
    string[] ids = [parseJSON(f.receive())["id"].toString, parseJSON(f.receive())["id"].toString,
        parseJSON(f.receive())["id"].toString];
    assert(ids.sort.release == [`"server-discover-probe-1"`, "1", "2"], ids[0] ~ " " ~ ids[1]);
    assert(f.finish() == 0);
    const all = f.seen.all;
    assert(all.canFind("2026-07-28 server/discover - -") && all.canFind("2026-07-28 tools/call echo -"), all[0]);
    assert(all.canFind("2026-07-28 tasks/get t-1 -"), "the task in Mcp-Name");
    assert(!all.any!(l => l.canFind("DELETE")), "no session to end");
}

@("relay: a request of the new era the client cancels has its connection closed: no answer, no notification posted")
unittest
{
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        const deadline = MonoTime.currTime + 3.seconds;
        while (!reply.clientGone() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        seen.add(reply.clientGone() ? "gone" : "still there");
    });
    f.send(statelessRequest("5", "tools/call", `"name": "wait"`));
    const deadline = MonoTime.currTime + 3.seconds;
    while (!f.seen.all.any!(l => l.canFind("tools/call")) && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    f.send(`{"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 5}}`);
    while (!f.seen.all.any!(l => l == "gone" || l == "still there") && MonoTime.currTime < deadline + 2.seconds)
        Thread.sleep(1.msecs);
    assert(f.seen.all.canFind("gone"), "the window saw the connection closed");
    assert(f.finish() == 0);
    assert(!f.seen.all.any!(l => l.canFind("notifications/cancelled")), "the cancel is the closed connection");
    synchronized (f.seen)
        assert(f.received.length == 0, "no answer to the one cancelled");
}

@("relay: the end of the input closes the connections of the stateless requests going on: that is their cancel")
unittest
{
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        const deadline = MonoTime.currTime + 3.seconds;
        while (!reply.clientGone() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        seen.add(reply.clientGone() ? "gone" : "still there");
    });
    f.send(statelessRequest("5", "tools/call", `"name": "wait"`));
    const deadline = MonoTime.currTime + 3.seconds;
    while (!f.seen.all.any!(l => l.canFind("tools/call")) && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(f.finish() == 0);
    assert(f.seen.all.canFind("gone"), "the window saw the connection closed, before the request ended by itself");
    synchronized (f.seen)
        assert(f.received.length == 0, "no answer to the one cancelled");
}

@("relay: a request of the new era that finds the window restarted goes to it anew; the relay goes on")
unittest
{
    import std.process : thisProcessID;

    // The window as it is now: the one the relay knows refuses its token
    auto now = new HttpServer(0, (ref const HttpRequest request, HttpReply reply) {
        reply.respond(200, [["Content-Type", "application/json"]], answer(request, `{"window": "new"}`));
    });
    now.start();
    scope (exit)
        now.stop();
    const port = now.port;
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        reply.respond(401, [["Content-Type", "application/json"]],
            `{"jsonrpc": "2.0", "id": null, "error": {"code": -32600, "message": "no token"}}`);
    }, true, (out Endpoint endpoint) { endpoint = Endpoint(thisProcessID, port, token); return true; });
    f.send(statelessRequest("1", "tools/list"));
    const answered = parseJSON(f.receive());
    assert(answered["id"].integer == 1 && answered["result"]["window"].str == "new", answered.toString);
    f.send(statelessRequest("2", "tools/list"));
    assert(parseJSON(f.receive())["result"]["window"].str == "new", "the next goes there at once");
    assert(atomicLoad(f.code) < 0, "the relay goes on");
    assert(f.finish() == 0);
}

@("relay: a request of the new era that finds no window is answered by an error; the relay goes on")
unittest
{
    auto f = Fixture.make(toDelegate(&plainWindow), false);
    f.send(statelessRequest("1", "tools/list"));
    const error = parseJSON(f.receive());
    assert(error["id"].integer == 1 && "error" in error, error.toString);
    assert(atomicLoad(f.code) < 0, "the relay goes on");
    f.input.writeEnd.close();
    assert(f.waitEnd() == 0);
}

@("relay: what the error of the window tells besides its message comes with it: the versions the server speaks")
unittest
{
    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        reply.respond(400, [["Content-Type", "application/json"]], `{"jsonrpc": "2.0", "id": 1, "error": {"code": -32022,`
            ~ ` "message": "Unsupported protocol version", "data": {"supported": ["2026-07-28"]}}}`);
    });
    f.send(`{"jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": {"_meta": {`
        ~ `"io.modelcontextprotocol/protocolVersion": "2027-01-01", "io.modelcontextprotocol/clientCapabilities": {}}}}`);
    const error = parseJSON(f.receive());
    assert(error["error"]["data"]["supported"][0].str == "2026-07-28", error.toString);
    assert(f.finish() == 0);
}

@("relay: a message the window wouldn't take for its size, or can't be read, is refused by the relay, which goes on")
unittest
{
    import std.array : replicate;

    auto f = Fixture.make(toDelegate(&plainWindow));
    f.send(initialize);
    f.receive();
    const large = `"params": {"a": "` ~ "x".replicate(5_000_000) ~ `"}}`;
    f.send(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", ` ~ large);
    const refused = parseJSON(f.receive());
    assert(refused["id"].integer == 1 && refused["error"]["message"].str.canFind("too large"), refused.toString);
    f.send(`{"jsonrpc": "2.0", "method": "notifications/x", ` ~ large);
    f.send(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"a": 100000000000000000000}}`);
    assert(parseJSON(f.receive())["id"].integer == 2);
    f.send(`{"jsonrpc": "2.0", "id": 3, "method": "ping"}`);
    const pong = parseJSON(f.receive());
    assert(pong["id"].integer == 3 && "result" in pong, pong.toString);
    assert(f.finish() == 0);
    assert(f.log.any!(l => l.canFind("too large")), "of the notification: to the log");
}

@("relay: an answer that comes as an event is one however deep it nests: no error is written after it")
unittest
{
    import std.array : replicate;

    auto f = Fixture.make((ref const HttpRequest request, HttpReply reply, Seen seen) {
        if (!request.content.canFind(`"tools/call"`))
            return plainWindow(request, reply, seen);
        reply.startEvents(null);
        reply.event(`{"jsonrpc": "2.0", "id": 1, "result": {"a": ` ~ "[".replicate(300) ~ "]".replicate(300) ~ `}}`);
    });
    f.send(initialize);
    f.receive();
    f.send(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "x"}}`);
    assert(f.receive().canFind(`"result"`));
    f.send(`{"jsonrpc": "2.0", "id": 2, "method": "ping"}`);
    const next = f.receive();
    assert(parseJSON(next)["id"].integer == 2, next);
    assert(f.finish() == 0);
}
