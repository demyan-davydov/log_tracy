//! McpServer: the MCP server over Streamable HTTP on a port of this machine, over a store of
//! documents it doesn't own (the window's, or one of a loop without a window: mcp/headless).
//! It makes a session for each client (mcp/log_session over mcp/http_transport), serves them
//! on utils/http_server and ends those idle too long on a thread of its own, closing there the investigations idle too
//! long as well (Investigations.closeIdle, a limit of their own). It keeps the
//! summary of each session (mcp/session_status), ended ones too until forgotten, for the
//! user to see, and ends one when the user asks. Its sessions share the work its owner made (mcp/shared_work); the
//! owner keeps the order of docs/stories/mcp.md («Потоки: правила»): it ends the work around stop()
//! (SharedWork.end(&stop): the calls waiting for the store's thread refused before the idle look is waited for, the
//! logs let go after), then finishes the agent scans, stops the store's thread and closes the documents.
module mcp.server;

import core.time : Duration, hours, minutes;
import mcp.log_session : LogServer;
import mcp.shared_work : SharedWork;
import mcp.session_status : SessionEnd, SessionStatus, SessionSummary;

//! How the server is reached and how long a session and an investigation may stay idle
struct McpServerSettings
{
    ushort port; /// 0: any free one (McpServer.port tells which)
    string token; /// what every request must carry (`Authorization: Bearer`), not empty
    /// a session without requests this long ends, once no call of it runs and no result of a task is kept
    Duration idleLimit = 1.hours;
    Duration idleCheck = 1.minutes; /// how often the idle sessions and investigations are looked for
    uint firstSession = 1; /// the number of its first session: those of a server before keep theirs
    /// an investigation without a call this long is closed, once no program of it runs (a trial value)
    Duration investigationIdle = 1.hours;
}

//! @brief The server: made listening, serving once started, until stopped
final class McpServer
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;
    import mcp.http_transport : StreamableHttp;
    import mcp.log_session : LogSession;
    import utils.http_server : HttpServer;

    private StreamableHttp _http;
    private SharedWork _work;
    private HttpServer _listener;
    private McpServerSettings _settings;
    private void delegate(string) nothrow _log;
    private Thread _idleLook;
    private Mutex _lock; // over _stopping
    private Condition _stopped; // wakes the idle look at once
    private bool _stopping;
    private Mutex _registry; // over the sessions below: a leaf, nothing is called under it
    private SessionStatus[] _statuses; // in the order they started, ended ones too until forgotten
    private string[uint] _ids; // of the transport, of the sessions that go on, by number
    private LogSession[uint] _live; // the sessions that go on, by number
    private uint _next; // the number of the next session
    private Thread[] _ending; // what the user asked done apart (apart): joined by stop()

    //! @brief Listens on the port of `settings` of 127.0.0.1
    //! @param server - the store, its thread, the documents, the agent scans of the sessions
    //! @param work - shared by its sessions; ended by the owner around stop()
    //! @param log - takes a line on each message in and out (not its text), from any thread;
    //!   null: none
    //! @param changed - told that the summaries changed, from any thread: it only marks so
    //!   (the summaries are read later, never under its call); null: none
    //! @throws McpPortUnavailable if the port can't be listened on (taken by another program)
    this(LogServer server, SharedWork work, McpServerSettings settings, void delegate(string line) nothrow log = null,
        void delegate() nothrow changed = null)
    {
        import mcp.http_session : Served;
        import mcp.log_session : LogSession;
        import mcp.session : MessageSink;
        import std.socket : SocketException;
        import utils.http_message : HttpReply, HttpRequest;

        _settings = settings;
        _work = work;
        _log = log;
        _lock = new Mutex;
        _stopped = new Condition(_lock);
        _registry = new Mutex;
        _next = settings.firstSession;
        auto http = new StreamableHttp((MessageSink sink, string id) {
            import std.datetime.systime : Clock;

            SessionStatus status;
            synchronized (_registry)
            {
                status = new SessionStatus(_next++, Clock.currTime, changed);
                _statuses ~= status;
                _ids[status.summary.number] = id;
            }
            if (changed !is null)
                changed();
            auto session = new LogSession(server, work, sink, null, status);
            synchronized (_registry)
                _live[status.summary.number] = session;
            return Served(&session.receive, (SessionEnd why) {
                session.end();
                const number = status.summary.number;
                synchronized (_registry)
                {
                    _ids.remove(number);
                    _live.remove(number);
                }
                status.ended(why);
                if (why == SessionEnd.refused && forget(number) && changed !is null)
                    changed();
            }, &session.keepsWork);
        }, settings.token, null, log);
        _http = http;
        try
            _listener = new HttpServer(settings.port, (ref const HttpRequest request, HttpReply reply) {
                http.handle(request, reply);
            }, log);
        catch (SocketException e)
            throw new McpPortUnavailable(settings.port, e.msg);
    }

    //! @returns the port it listens on
    ushort port() const
    {
        return _listener.port;
    }

    //! @returns the sessions open now
    size_t sessions()
    {
        return _http.sessions;
    }

    //! @returns the summaries of its sessions, in the order they started; ended ones too
    SessionSummary[] summaries()
    {
        SessionStatus[] statuses;
        synchronized (_registry)
            statuses = _statuses.dup;
        SessionSummary[] all;
        foreach (status; statuses)
            all ~= status.summary;
        return all;
    }

    //! @brief Ends the session `number` as the user asks, on a thread of its own (its calls
    //! are waited for): returns at once; its summary says once it ended
    //! @returns false if no such session goes on
    bool end(uint number)
    {
        string id;
        synchronized (_registry)
        {
            auto found = number in _ids;
            if (found is null)
                return false;
            id = *found;
        }
        auto http = _http;
        return apart({ http.end(id); });
    }

    //! @brief Closes the investigation `name` as the user asks (ClosedBy.user: its programs stop), on a thread of its
    //! own (its logs let go wait for the store's thread, maybe the caller's): returns at once
    //! @returns false once the server stops
    bool closeInvestigation(string name)
    {
        import mcp.investigations : ClosedBy;

        auto investigations = _work.investigations;
        return apart({
            try
                investigations.close(name, ClosedBy.user);
            catch (Exception e)
                say("investigation " ~ name ~ " can't be closed: " ~ e.msg);
        });
    }

    // Runs `work` the user asked for on a thread of its own, joined by stop(): @returns false once stopping (none run)
    private bool apart(void delegate() work)
    {
        auto thread = new Thread(work);
        synchronized (_lock)
        {
            if (_stopping)
                return false; // stop() ends what it would
            _ending ~= thread;
        }
        thread.start();
        return true;
    }

    //! @brief Forgets the session `number` that ended: its summary goes
    //! @returns false if there is no such session, or it goes on
    bool forget(uint number)
    {
        import std.algorithm.mutation : remove;

        synchronized (_registry)
            foreach (i, s; _statuses)
                if (s.summary.number == number)
                {
                    if (s.summary.end == SessionEnd.none)
                        return false;
                    _statuses = _statuses.remove(i);
                    return true;
                }
        return false;
    }

    //! @brief Starts serving: the clients' connections, the look for idle sessions; once
    void start()
    {
        assert(_idleLook is null, "started once");
        _listener.start();
        _idleLook = new Thread(&lookForIdle);
        _idleLook.start();
    }

    //! @brief Stops: no idle look any more, no new connection, every session ended (its calls too, the investigations
    //! it called last closed). Once; from the store's thread too, within SharedWork.end
    void stop()
    {
        synchronized (_lock)
        {
            if (_stopping)
                return;
            _stopping = true;
            _stopped.notifyAll();
        }
        // The idle look first: it ends sessions too, not after the store's thread stops
        if (_idleLook !is null)
            _idleLook.join();
        _listener.stop();
        _http.endAll();
        foreach (ending; _ending) // added no more once stopping
            ending.join();
    }

    // The thread of the idle look: every `idleCheck` until stopped, the sessions, then the investigations (a close may
    // wait for the store's thread: never on it)
    private void lookForIdle()
    {
        import core.time : MonoTime;

        for (;;)
        {
            synchronized (_lock)
            {
                if (!_stopping)
                    _stopped.wait(_settings.idleCheck);
                if (_stopping)
                    return;
            }
            try
                _http.endIdle(_settings.idleLimit, MonoTime.currTime);
            catch (Exception e)
                say("idle sessions can't be ended: " ~ e.msg);
            try
                _work.investigations.closeIdle(_settings.investigationIdle, MonoTime.currTime);
            catch (Exception e)
                say("idle investigations can't be closed: " ~ e.msg);
        }
    }

    private void say(string line) nothrow
    {
        if (_log !is null)
            _log(line);
    }
}

//! The port of the server can't be listened on: another program (or a copy of this one)
//! took it
class McpPortUnavailable : Exception
{
    immutable ushort port;

    this(ushort port, string why, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        import std.conv : text;

        this.port = port;
        super(text("port ", port, " can't be listened on (taken by another program?): ", why), file, line);
    }
}

version (unittest)
{
    import core.time : msecs, seconds;

    // A server over a store with no documents, its agent scans finished when the test ends
    private struct TestServer
    {
        import mcp.agent_scans : AgentScans;

        McpServer server;
        SharedWork work;
        AgentScans scans;
        enum token = "0123456789abcdef0123456789abcdef";

        static TestServer make(McpServerSettings settings, void delegate() nothrow changed = null)
        {
            import domain.document : Document;
            import domain.document_store : DocumentStore;
            import log_core.log_format : ChoiceOrigin, FormatChoice;
            import mcp.log_session : newLogServer;
            import mcp.store_thread : DirectStoreThread;

            TestServer t;
            t.scans = new AgentScans(1);
            auto logServer = newLogServer(new DocumentStore, new DirectStoreThread,
                (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) null, t.scans, "9.9.9");
            settings.token = token;
            t.work = new SharedWork(logServer);
            t.server = new McpServer(logServer, t.work, settings, null, changed);
            return t;
        }

        void finish()
        {
            work.end(&server.stop);
            scans.finish();
        }
    }

    // A POST of `message` to `port`: the whole response, its head too; "" if nobody answers
    private string post(ushort port, string message, string session = null)
    {
        import std.format : format;
        import std.socket : InternetAddress, SocketException, TcpSocket;

        TcpSocket client;
        try
            client = new TcpSocket(new InternetAddress("127.0.0.1", port));
        catch (SocketException)
            return "";
        scope (exit)
            client.close();
        client.send(format!"POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer %s\r\n%sContent-Length: %s\r\n\r\n%s"(
            TestServer.token, session.length ? "Mcp-Session-Id: " ~ session ~ "\r\n" : "", message.length, message));
        string answer;
        ubyte[4096] buffer;
        for (;;)
        {
            const n = client.receive(buffer[]);
            if (n <= 0)
                return answer;
            answer ~= cast(string) buffer[0 .. n].idup;
        }
    }

    // The id of the session a response of initialize names
    private string sessionOf(string response)
    {
        import std.algorithm.searching : countUntil, find;
        import std.string : strip;

        auto named = response.find("Mcp-Session-Id: ");
        assert(named.length, response);
        named = named["Mcp-Session-Id: ".length .. $];
        return named[0 .. named.countUntil("\r\n")].strip;
    }

    private enum initialize = `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`;
    private enum ping = `{"jsonrpc": "2.0", "id": 1, "method": "ping"}`;
}

@("McpServer: serves the sessions of its clients once started; stopped, it ends them and closes the port")
unittest
{
    import std.algorithm.searching : canFind, startsWith;

    auto t = TestServer.make(McpServerSettings(0));
    scope (exit)
        t.finish();
    const port = t.server.port;
    assert(port != 0, "listens on a free port");
    t.server.start();
    const first = post(port, initialize);
    assert(first.startsWith("HTTP/1.1 200") && first.canFind(`"name":"log-tracy"`), first);
    const id = sessionOf(first);
    assert(post(port, ping, id).startsWith("HTTP/1.1 200"));
    assert(t.server.sessions == 1);

    t.server.stop();
    assert(t.server.sessions == 0, "its sessions ended");
    assert(post(port, ping, id) == "", "nobody answers on the port");
    t.server.stop(); // once is enough; again does nothing
}

@("McpServer: a port taken is told by its number")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.exception : collectException;

    auto first = TestServer.make(McpServerSettings(0));
    scope (exit)
        first.finish();
    auto e = collectException!McpPortUnavailable(TestServer.make(McpServerSettings(first.server.port)));
    assert(e !is null, "a second server on the same port");
    assert(e.port == first.server.port && e.msg.canFind(first.server.port.to!string), e.msg);
}

@("McpServer: a session without requests for the limit is ended by the server itself")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime;
    import std.algorithm.searching : startsWith;

    auto t = TestServer.make(McpServerSettings(0, null, 50.msecs, 10.msecs));
    scope (exit)
        t.finish();
    t.server.start();
    const id = sessionOf(post(t.server.port, initialize));
    const deadline = MonoTime.currTime + 3.seconds;
    while (t.server.sessions != 0 && MonoTime.currTime < deadline)
        Thread.sleep(5.msecs);
    assert(t.server.sessions == 0, "ended, idle");
    assert(post(t.server.port, ping, id).startsWith("HTTP/1.1 404"), "its client is told");
}

@("McpServer: an investigation without a call for its limit is closed by the idle look, by a limit of its own")
unittest
{
    import core.thread : Thread;
    import core.time : hours, MonoTime;
    import mcp.investigations : ClosedBy;

    auto settings = McpServerSettings(0, null, 1.hours, 10.msecs);
    settings.investigationIdle = 1.msecs;
    auto t = TestServer.make(settings);
    scope (exit)
        t.finish();
    t.work.investigations.create("boot", "a goal");
    t.server.start();
    const deadline = MonoTime.currTime + 3.seconds;
    while (t.work.investigations.names.length && MonoTime.currTime < deadline)
        Thread.sleep(5.msecs);
    assert(t.work.investigations.names.length == 0 && t.work.investigations.closedNames[0].by == ClosedBy.idle);
}

@("McpServer: the user closes an investigation on a thread of its own, closed by the user; none after it stopped")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime;
    import mcp.investigations : ClosedBy;

    auto t = TestServer.make(McpServerSettings(0));
    scope (exit)
        t.finish();
    t.work.investigations.create("boot", "a goal");
    t.server.start();
    assert(t.server.closeInvestigation("boot"));
    const deadline = MonoTime.currTime + 3.seconds;
    while (t.work.investigations.names.length && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(t.work.investigations.closedNames[0].by == ClosedBy.user);
    t.work.investigations.create("net", "a goal");
    t.server.stop();
    assert(!t.server.closeInvestigation("net") && t.work.investigations.names == ["net"], "stopped: none");
}

@("McpServer: the summaries of its sessions, from the number it starts at; the user ends one, an ended one is forgotten")
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.thread : Thread;
    import core.time : MonoTime;
    import mcp.session_status : SessionEnd;
    import std.algorithm.searching : startsWith;

    auto settings = McpServerSettings(0);
    settings.firstSession = 5;
    shared int told;
    auto t = TestServer.make(settings, () nothrow { atomicOp!"+="(told, 1); });
    scope (exit)
        t.finish();
    t.server.start();
    const id = sessionOf(post(t.server.port, `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params":`
        ~ ` {"protocolVersion": "2025-06-18", "clientInfo": {"name": "claude-code", "version": "2.1"}}}`));
    auto summaries = t.server.summaries;
    assert(summaries.length == 1 && summaries[0].number == 5 && summaries[0].client == "claude-code", "numbered, named");
    assert(summaries[0].end == SessionEnd.none && atomicLoad(told) > 0, "told");

    assert(!t.server.end(4) && t.server.end(5), "the user ends it");
    const deadline = MonoTime.currTime + 3.seconds;
    while (t.server.summaries[0].end == SessionEnd.none && MonoTime.currTime < deadline)
        Thread.sleep(2.msecs);
    assert(t.server.summaries[0].end == SessionEnd.user && t.server.sessions == 0, "ended, kept to be seen");
    assert(post(t.server.port, ping, id).startsWith("HTTP/1.1 404"), "its client starts anew");
    assert(!t.server.end(5), "ended already");
    assert(t.server.forget(5) && t.server.summaries.length == 0, "forgotten");

    sessionOf(post(t.server.port, initialize));
    assert(!t.server.forget(6), "one that goes on isn't forgotten");
    t.server.stop();
    assert(t.server.summaries[0].end == SessionEnd.server, "the server stopped: ended so");
}

@("McpServer: a session whose initialize was refused isn't kept to be seen")
unittest
{
    import std.algorithm.searching : canFind;

    auto t = TestServer.make(McpServerSettings(0));
    scope (exit)
        t.finish();
    t.server.start();
    const refused = post(t.server.port, `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": [1]}`);
    assert(refused.canFind(`"error"`), refused);
    assert(t.server.summaries.length == 0 && t.server.sessions == 0);
}
