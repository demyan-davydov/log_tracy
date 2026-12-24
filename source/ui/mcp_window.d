//! The MCP server of the window (docs/stories/mcp.md, «Этап 6. Ядро в окне», «Этап 8»): the
//! only place of `ui` that knows the MCP server itself, its threads and sessions (the others read records of the core
//! at most: ui/mcp_control). WindowMcpHost owns it for the window's life:
//! starts, restarts or stops it as the settings say (McpControl of the session), tells its
//! state, writes the endpoint file of a server turned off, stops it at the exit. WindowMcp runs
//! the server over the documents of the
//! window and writes the endpoint file for `--mcp` (mcp/endpoint_file). WindowStoreThread makes the window's thread the store's
//! thread of the core: a work of another thread is posted to the window's event loop
//! (utils/posted_work) and waited for; on the window's thread it runs at once. Free of Sciter:
//! main() gives the poster (postToWindowThread). The agent scans of the server tell when they are
//! busy (AgentScans.BusyChanged): WindowMcp keeps the program at full speed meanwhile, if the
//! settings say (ui/full_speed); reconfigure splits the settings between the two.
module ui.mcp_window;

import core.time : Duration;
import domain.document_store : DocumentStore;
import mcp.logs : OpenDocument;
import mcp.store_thread : StoreThread;
import mcp.agent_scans : AgentPool, AgentThreads;
import ui.app_settings : McpAgents, McpAgentThreads, McpEnabled, McpSettings;
import mcp.attachment_files : AttachmentFiles, newAttachmentFiles;
import mcp.findings : Finding, Findings;
import mcp.investigation_results : InvestigationResult, InvestigationResults;
import mcp.investigations : Investigations;
import mcp.logs : HeldLog;
import mcp.investigation_costs : InvestigationCosts;
import mcp.work_journal : WorkJournal;
import std.datetime.date : DateTime;
import std.datetime.systime : SysTime;
import std.datetime.timezone : UTC;
import mcp.app_state : AppState, SharedSelection, SharedTab;
import mcp.call_journal : CallEntry;
import ui.connect_commands : ConnectCommands, connectCommands;
import ui.mcp_control : McpControl, McpFinding, McpHeldLog, McpInvestigations, McpSelection, McpServerState, McpTab,
    McpTabs;
import utils.posted_work : Poster;
import utils.tr_text : TrText;

//! @returns the pool of the agent scans the settings name, as the core takes it
AgentPool agentPoolOf(in McpAgents agents) pure nothrow @nogc @safe
{
    final switch (agents.threads)
    {
    case McpAgentThreads.half:
        return AgentPool(AgentThreads.half, agents.count, agents.lowPriority);
    case McpAgentThreads.max:
        return AgentPool(AgentThreads.max, agents.count, agents.lowPriority);
    case McpAgentThreads.count:
        return AgentPool(AgentThreads.count, agents.count, agents.lowPriority);
    }
}

//! @brief The MCP server of the window for its whole life (McpControl): made once by app.d,
//! its stop() run at the exit whether a server runs or not. On the window's thread
final class WindowMcpHost : McpControl
{

    private DocumentStore _store;
    private Poster _post;
    private OpenDocument _open;
    private string _version, _endpointPath, _program;
    private bool _debugBuild;
    private void delegate(string line) nothrow _log;
    private WindowMcp _server; // null: none serves
    private McpSettings _applied;
    private bool _on; // as applied last
    private TrText _failure; // why it doesn't serve though on; "": it does
    private bool _stopped;
    private Findings _findings; // of every server it starts: they outlive a restart
    private InvestigationResults _results; // of the investigations of every server it starts, as the findings
    private AttachmentFiles _attachments; // the copies of the files sent in logs, which the findings name: as they are
    private WindowAppState _state; // shared with the AI clients (from the start; share turns it off)
    private shared ulong _resultsRevision; // another with each change of _results; 0: none since the start
    private shared bool _changed; // the state, the investigations, the journal, the logs held, since takeChanged

    //! @param post - posts a task to the window's event loop
    //! @param endpointPath - of the endpoint file for `--mcp`
    //! @param program - the path of the executable, for the commands that connect a client
    //! @param debugBuild - of the default of McpEnabled.byBuild
    //! @param log - a line of the server, from any thread
    this(DocumentStore store, Poster post, OpenDocument open, string version_, string endpointPath, string program,
        bool debugBuild, void delegate(string line) nothrow log)
    {
        _store = store;
        _post = post;
        _open = open;
        _version = version_;
        _endpointPath = endpointPath;
        _program = program;
        _debugBuild = debugBuild;
        _log = log;
        _state = new WindowAppState;
        _findings = new Findings;
        _findings.onChanged = (const(Finding)[] findings) nothrow { markChanged(); };
        _results = new InvestigationResults;
        _results.onChanged = &resultsChanged;
        _attachments = newAttachmentFiles();
    }

    void apply(in McpSettings settings)
    {
        import ui.app_settings : mcpEnabled;

        if (_stopped)
            return;
        const on = mcpEnabled(settings, _debugBuild);
        const restart = on != _on || settings.port != _applied.port || settings.token != _applied.token
            || (on && _server is null && _failure.text.length == 0);
        _applied = settings;
        _on = on;
        if (!restart)
        {
            if (_server !is null)
                _server.reconfigure(settings.agents);
            return;
        }
        stopServer();
        _failure = TrText.init;
        if (on)
            _server = WindowMcp.start(_store, _post, _open, _version, settings, _endpointPath, _log, _failure,
                &markChanged, _state, _findings, _results, _attachments);
        else
            writeTurnedOff();
        markChanged();
    }

    bool removedAtExit(string path)
    {
        return _attachments.isCopy(path);
    }

    McpHeldLog[] heldLogs()
    {
        import mcp.investigation_id : InvestigationId;

        if (_server is null)
            return null;
        string[InvestigationId] names; // those closing too: they hold their logs till their programs end
        foreach (i; _server.investigations.list ~ _server.investigations.closing)
            names[i.id] = i.name;
        McpHeldLog[] logs;
        foreach (log; _server.heldLogs)
        {
            string[] owners;
            foreach (owner; log.owners)
                if (auto name = owner in names) // one closed this moment, its logs going, is left out
                    owners ~= *name;
            logs ~= McpHeldLog(log.id, log.path, owners);
        }
        return logs;
    }

    McpInvestigations investigations()
    {
        import core.time : hours;
        import std.datetime.systime : Clock;

        if (_server is null)
            return McpInvestigations.init;
        auto investigations = _server.investigations;
        auto costs = _server.costs.all;
        return McpInvestigations(investigations.list, investigations.closing, investigations.closedNames,
            _server.journal.clients(Clock.currTime - 1.hours), costs);
    }

    bool closeInvestigation(string name)
    {
        return _server !is null && _server.closeInvestigation(name);
    }

    void share(bool on)
    {
        import core.atomic : atomicExchange;

        if (atomicExchange(&_state.on, on) == on)
            return;
        markChanged(); // sharing tells the model what the user has open: no log of a session goes
    }

    void shareFrom(McpTabs tabs)
    {
        _state.source = tabs;
    }

    McpFinding[] findings()
    {
        import mcp.caller : clientText;

        McpFinding[] found;
        foreach (f; _findings.list)
            found ~= McpFinding(f.id, f.log.path, f.log.choice, f.log.stamp, f.records, f.count, f.comment,
                f.log.id, f.log.generation, f.investigation, clientText(f.client), f.added);
        return found;
    }

    InvestigationResult[] results()
    {
        return _results.list;
    }

    ulong resultsRevision()
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_resultsRevision);
    }

    CallEntry[] journal()
    {
        return _server !is null ? _server.journal.entries : null;
    }

    ulong journalRevision()
    {
        return _server !is null ? _server.journal.revision : 0;
    }

    bool takeChanged()
    {
        import core.atomic : atomicExchange;

        return atomicExchange(&_changed, false);
    }

    // From any thread
    private void resultsChanged() nothrow
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(_resultsRevision, 1);
        markChanged();
    }

    private void markChanged() nothrow
    {
        import core.atomic : atomicStore;

        atomicStore(_changed, true);
    }

    // Stops the server serving: its sessions end, its journal goes with it
    private void stopServer()
    {
        if (_server is null)
            return;
        _server.stop();
        _server = null;
    }

    McpServerState state()
    {
        return McpServerState(_on, _server !is null, _server !is null ? _server.port : _applied.port,
            _server !is null ? _server.sessions : 0, _failure, _state.sharing);
    }

    TrText checkPort(ushort port)
    {
        import std.socket : InternetAddress, SocketException, SocketOption, SocketOptionLevel, TcpSocket;
        import utils.tr_text : trText;

        if (port < 1024)
            return trText("Use a port from 1024 to 65535");
        if (_server !is null && _server.port == port)
            return TrText.init;
        auto socket = new TcpSocket;
        scope (exit)
            socket.close();
        try
        {
            version (Posix) // as the server binds (utils/http_server): a port just let go is free
                socket.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
            socket.bind(new InternetAddress("127.0.0.1", port));
            socket.listen(1); // another program may have bound it without listening yet
        }
        catch (SocketException)
            return trText("Port {port} is busy: another program listens on it", "port", port);
        return TrText.init;
    }

    ConnectCommands commandsFor(ushort port, string token)
    {
        version (Windows)
            enum windows = true;
        else
            enum windows = false;
        return connectCommands(_program, port, token, windows);
    }

    //! @brief Stops the server, removes the endpoint file and the copies of the files sent in logs, a server running or not;
    //! nothing is started after. Once is enough; at the exit, before the documents close: a copy a tab still shows
    //! Windows keeps, for the sweep of the next start
    void stop()
    {
        import mcp.endpoint_file : removeEndpoint;
        import std.process : thisProcessID;

        if (_stopped)
            return;
        _stopped = true;
        if (_server !is null)
            _server.stop(); // removes the file too
        removeEndpoint(_endpointPath, thisProcessID); // of a server turned off
        _server = null;
        _attachments.removeAll();
    }

    // The endpoint file of a window whose server the user turned off: `--mcp` says so
    private void writeTurnedOff()
    {
        import mcp.endpoint_file : Endpoint, writeEndpoint;
        import std.process : thisProcessID;

        try
            writeEndpoint(_endpointPath, Endpoint.turnedOff(thisProcessID));
        catch (Exception e)
            _log("the MCP endpoint file can't be written: " ~ e.msg);
    }
}

//! @brief The MCP server of the window: made on the window's thread, stopped there before
//! the documents close (AppSession.setBeforeExit)
final class WindowMcp
{
    import mcp.agent_scans : AgentScans;
    import mcp.server : McpServer;
    import ui.full_speed : AgentsFullSpeed;
    import mcp.shared_work : SharedWork;

    private WindowStoreThread _storeThread;
    private AgentScans _scans;
    private AgentsFullSpeed _speed;
    private SharedWork _work;
    private McpServer _server;
    private string _endpointPath;
    private bool _stopped;

    private this(WindowStoreThread storeThread, AgentScans scans, AgentsFullSpeed speed, SharedWork work,
        McpServer server, string endpointPath)
    {
        _storeThread = storeThread;
        _scans = scans;
        _speed = speed;
        _work = work;
        _server = server;
        _endpointPath = endpointPath;
    }

    //! @brief Starts serving the documents of `store` on the port of `settings`, and writes
    //! the endpoint file at `endpointPath`
    //! @param post - posts a task to the window's event loop
    //! @param log - a line of the server, from any thread
    //! @returns null if the port can't be listened on: said in the log, the window runs on
    static WindowMcp start(DocumentStore store, Poster post, OpenDocument open, string version_,
        McpSettings settings, string endpointPath, void delegate(string line) nothrow log)
    {
        TrText failure;
        return start(store, post, open, version_, settings, endpointPath, log, failure);
    }

    //! @brief As above; `failure` says why if it can't be started
    //! @param changed - told that the logs held or the journal changed, from any thread
    //! @param findings - of its sessions, kept by the caller over a restart; null: of its own
    //! @param results - of its investigations, kept as the findings
    //! @param attachments - of the files sent in logs its sessions open, kept as the findings, which name them: given
    //!   with them; null: of its own, left to a later sweep
    static WindowMcp start(DocumentStore store, Poster post, OpenDocument open, string version_,
        McpSettings settings, string endpointPath, void delegate(string line) nothrow log, ref TrText failure,
        void delegate() nothrow changed = null, AppState state = null, Findings findings = null,
        InvestigationResults results = null, AttachmentFiles attachments = null)
    {
        import core.time : seconds;
        import mcp.endpoint_file : Endpoint, writeEndpoint;
        import mcp.log_server : newLogServer;
        import mcp.server : McpPortUnavailable, McpServerSettings;
        import std.process : thisProcessID;

        auto storeThread = new WindowStoreThread(post, 5.seconds);
        auto speed = new AgentsFullSpeed(settings.agents.fullSpeed);
        auto scans = new AgentScans(agentPoolOf(settings.agents), &speed.busyChanged);
        McpServer server;
        SharedWork work;
        try
        {
            auto serverSettings = McpServerSettings(settings.port, settings.token);
            auto logServer = newLogServer(store, storeThread, open, scans, version_);
            logServer.appState = state;
            if (findings !is null)
                logServer.findings = findings;
            if (results !is null)
                logServer.results = results;
            if (attachments !is null)
                logServer.attachments = attachments;
            work = new SharedWork(logServer, changed);
            server = new McpServer(logServer, work, serverSettings, log);
        }
        catch (McpPortUnavailable e)
        {
            import utils.tr_text : trText;

            scans.finish();
            failure = trText("Port {port} is busy: another program listens on it", "port", e.port);
            log("MCP server not started: " ~ e.msg);
            return null;
        }
        auto mcp = new WindowMcp(storeThread, scans, speed, work, server, endpointPath);
        server.start();
        try
            writeEndpoint(endpointPath, Endpoint(thisProcessID, server.port, settings.token));
        catch (Exception e)
            log("the MCP endpoint file can't be written (--mcp won't find the window): " ~ e.msg);
        import mcp.http_path : mcpPath;
        import std.conv : text;

        log(text("MCP server at http://127.0.0.1:", server.port, mcpPath));
        return mcp;
    }

    //! @returns the port it listens on
    ushort port() const
    {
        return _server.port;
    }

    //! @returns the sessions open now
    size_t sessions()
    {
        return _server.sessions;
    }

    //! @returns the investigations of its sessions (SharedWork.investigations): the window may read them, their lock
    //!   is never held while a call waits for the window's thread
    Investigations investigations()
    {
        return _work.investigations;
    }

    //! @brief Closes the investigation `name` as the user asks, apart (McpServer.closeInvestigation)
    //! @returns false once it stops
    bool closeInvestigation(string name)
    {
        return _server.closeInvestigation(name);
    }

    //! @returns the journal of the calls of its sessions (SharedWork.journal)
    WorkJournal journal()
    {
        return _work.journal;
    }

    //! @returns what the calls of each investigation came to (SharedWork.costs)
    InvestigationCosts costs()
    {
        return _work.costs;
    }

    //! @returns the logs the investigations of its sessions hold (SharedWork.heldLogs)
    const(HeldLog)[] heldLogs()
    {
        return _work.heldLogs;
    }

    //! @brief The next agent scans run as `agents` say: the sessions go on
    void reconfigure(in McpAgents agents)
    {
        _speed.want(agents.fullSpeed);
        _scans.reconfigure(agentPoolOf(agents));
    }

    //! @brief Stops, in the order of «Потоки: правила»: works of other threads refused, the
    //! sessions ended and the logs let go (SharedWork.end), the agent scans finished, the endpoint file removed. Once;
    //! on the window's thread
    void stop()
    {
        import mcp.endpoint_file : removeEndpoint;
        import std.process : thisProcessID;

        if (_stopped)
            return;
        _stopped = true;
        _storeThread.stop(); // after the event loop nobody would take a posted work
        _work.end(&_server.stop); // the sessions end here: their works run at once on this thread
        _scans.finish();
        removeEndpoint(_endpointPath, thisProcessID);
    }
}

// The records selected in a tab as the MCP core takes them: the window's own copy (ui/mcp_control), field by field
private SharedSelection sharedOf(const McpSelection part) pure nothrow @safe
{
    SharedSelection shared_ = {intervals: part.intervals, hasMore: part.hasMore, count: part.count,
        hasCurrent: part.hasCurrent, current: part.current};
    return shared_;
}

// The state of the app as the window shares it with the core: the tabs of McpTabs while
// sharing is on (from the start)
private final class WindowAppState : AppState
{
    shared bool on = true; // from the start: the page has no switch (docs/backlog.md)
    McpTabs source; // null: no tabs

    bool sharing() nothrow
    {
        import core.atomic : atomicLoad;

        return atomicLoad(on);
    }

    SharedTab[] tabs(size_t selected)
    {
        SharedTab[] all;
        if (source is null)
            return all;
        foreach (t; source.tabs(selected))
            all ~= SharedTab(t.id, t.path, t.active, t.filters, t.search, sharedOf(t.selection));
        return all;
    }

    bool selection(uint log, size_t max, out SharedSelection part)
    {
        McpSelection mine;
        if (source is null || !source.selection(log, max, mine))
            return false;
        part = sharedOf(mine);
        return true;
    }
}

//! @brief The window's thread as the store's thread of the MCP core: made on it
final class WindowStoreThread : StoreThread
{
    import core.thread : Thread;

    private Thread _owner;
    private Poster _post;
    private Duration _budget;
    private shared bool _stopped;

    //! @param post - posts a task to the window's event loop
    //! @param budget - how long a work of another thread waits for the window to take it
    this(Poster post, Duration budget)
    {
        _owner = Thread.getThis;
        _post = post;
        _budget = budget;
    }

    void run(scope void delegate() work, scope bool delegate() refused = null)
    {
        import core.atomic : atomicLoad;
        import mcp.store_thread : StoreStopping, StoreUnavailable;
        import utils.posted_work : runPosted;

        if (Thread.getThis is _owner)
            return work();
        if (atomicLoad(_stopped))
            throw new StoreStopping;
        bool given() => atomicLoad(_stopped) || (refused !is null && refused());
        if (!runPosted(_post, work, _budget, &given))
        {
            if (atomicLoad(_stopped))
                throw new StoreStopping;
            throw new StoreUnavailable;
        }
    }

    // Stopped too: the event loop may go on (the server restarts)
    void later(void delegate() nothrow work) nothrow
    {
        if (Thread.getThis is _owner)
            return work();
        try
            _post(work);
        catch (Exception) // no window any more: its documents are closed by the exit
        {
        }
    }

    //! @brief From now on a work of another thread is refused at once (StoreStopping), one
    //! waiting too: after the event loop nobody takes them. A work of the window's thread
    //! still runs. On the window's thread
    void stop()
    {
        import core.atomic : atomicStore;

        atomicStore(_stopped, true);
    }
}

version (unittest)
{
    import core.time : msecs, seconds;

    // The event loop of a window for tests: a thread that runs the tasks posted to it
    private final class TestLoop
    {
        import core.sync.mutex : Mutex;
        import core.thread : Thread;

        private Mutex _lock;
        private void delegate() nothrow[] _tasks;
        private shared bool _paused, _ended;
        private Thread _thread;

        this()
        {
            _lock = new Mutex;
            _thread = new Thread(&loop);
            _thread.start();
        }

        void post(void delegate() nothrow task)
        {
            synchronized (_lock)
                _tasks ~= task;
        }

        void pause(bool paused)
        {
            import core.atomic : atomicStore;

            atomicStore(_paused, paused);
        }

        Thread thread() => _thread;

        void end()
        {
            import core.atomic : atomicStore;

            atomicStore(_ended, true);
            _thread.join();
        }

        private void loop()
        {
            import core.atomic : atomicLoad;

            while (!atomicLoad(_ended))
            {
                void delegate() nothrow[] tasks;
                if (!atomicLoad(_paused))
                    synchronized (_lock)
                    {
                        tasks = _tasks;
                        _tasks = null;
                    }
                foreach (task; tasks)
                    task();
                Thread.sleep(1.msecs);
            }
        }
    }
}

@("WindowStoreThread: a work of another thread runs on the window's thread; of the window's own, at once")
unittest
{
    import core.thread : Thread;

    auto loop = new TestLoop;
    scope (exit)
        loop.end();
    auto store = new WindowStoreThread(&loop.post, 5.seconds); // made on "the window's thread": this one
    Thread ranOn;
    auto other = new Thread({ store.run({ ranOn = Thread.getThis; }); });
    other.start();
    other.join();
    assert(ranOn is loop.thread, "posted to the window's loop");

    loop.pause(true); // nothing posted would run now
    bool here;
    store.run({ here = true; });
    assert(here, "on the window's thread itself: at once, not posted");
}

@("WindowStoreThread: a work not taken in time, or refused, never runs: StoreUnavailable")
unittest
{
    import core.thread : Thread;
    import mcp.store_thread : StoreStopping, StoreUnavailable;
    import std.exception : collectException;

    auto loop = new TestLoop;
    scope (exit)
        loop.end();
    auto store = new WindowStoreThread(&loop.post, 30.msecs);
    auto patient = new WindowStoreThread(&loop.post, 10.seconds);
    loop.pause(true); // the window is busy (a modal loop, say)
    bool ran;
    Exception late, refused;
    auto other = new Thread({
        late = collectException(store.run({ ran = true; }));
        refused = collectException(patient.run({ ran = true; }, () => true));
    });
    other.start();
    other.join();
    assert(cast(StoreUnavailable) late !is null && cast(StoreStopping) late is null, "busy past the budget");
    assert(cast(StoreUnavailable) refused !is null, "refused");
    loop.pause(false);
    Thread.sleep(50.msecs);
    assert(!ran, "never run later");
}

@("WindowStoreThread: stopped, a work of another thread is refused at once, one waiting too; the window's own runs")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime;
    import mcp.store_thread : StoreStopping;
    import std.exception : collectException;

    auto loop = new TestLoop;
    scope (exit)
        loop.end();
    auto store = new WindowStoreThread(&loop.post, 10.seconds);
    loop.pause(true); // the event loop is over: nothing posted runs
    Exception waiting;
    auto other = new Thread({ waiting = collectException(store.run({})); });
    other.start();
    Thread.sleep(30.msecs); // it waits for the window now
    const start = MonoTime.currTime;
    store.stop();
    other.join();
    assert(cast(StoreStopping) waiting !is null, "the one waiting");
    assert(MonoTime.currTime - start < 5.seconds, "at once, not past the budget");

    Exception after;
    auto later = new Thread({ after = collectException(store.run({})); });
    later.start();
    later.join();
    assert(cast(StoreStopping) after !is null, "a later one");
    bool own;
    store.run({ own = true; });
    assert(own, "the window's own work still runs: the sessions end on it");
}

@("WindowStoreThread.later: a work of another thread runs on the window's, of a store stopped too: the window may go on")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;

    auto loop = new TestLoop;
    scope (exit)
        loop.end();
    auto store = new WindowStoreThread(&loop.post, 5.seconds);
    store.stop();
    shared bool ran;
    auto other = new Thread({ store.later(() nothrow { atomicStore(ran, true); }); });
    other.start();
    other.join();
    waitFor(() => atomicLoad(ran));
    assert(atomicLoad(ran));
}

@("WindowMcp: serves on its port and names it in the endpoint file; stopped, it ends the sessions and removes the file")
unittest
{
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.endpoint_file : Endpoint, findEndpoint;
    import std.algorithm.searching : canFind, startsWith;
    import std.conv : to;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.format : format;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : InternetAddress, SocketException, TcpSocket;

    const folder = buildPath(tempDir, "mcp_window_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "mcp-endpoint.json");
    auto loop = new TestLoop;
    scope (exit)
        loop.end();
    enum token = "0123456789abcdef0123456789abcdef";
    string[] logged;
    auto mcp = WindowMcp.start(new DocumentStore, &loop.post, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) null, "9.9.9",
        McpSettings(McpEnabled.yes, 0, token), path, (string line) nothrow { synchronized logged ~= line; });
    assert(mcp !is null && mcp.port != 0, "serving");

    Endpoint endpoint;
    assert(findEndpoint(path, endpoint) && endpoint == Endpoint(thisProcessID, mcp.port, token), "the file names it");

    string post(string message)
    {
        TcpSocket client;
        try
            client = new TcpSocket(new InternetAddress("127.0.0.1", endpoint.port));
        catch (SocketException)
            return "";
        scope (exit)
            client.close();
        client.send(format!"POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer %s\r\nContent-Length: %s\r\n\r\n%s"(
            endpoint.token, message.length, message));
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

    const first = post(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    assert(first.startsWith("HTTP/1.1 200") && first.canFind(`"version":"9.9.9"`), first);

    mcp.stop();
    assert(!exists(path), "the file removed");
    assert(post(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {}}`) == "", "the port closed");
    mcp.stop(); // once
}

@("WindowMcp: a port taken is said in the log; no server, no endpoint file")
unittest
{
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : any, canFind;
    import std.conv : to;
    import std.file : exists, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.socket : InternetAddress, TcpSocket;

    auto taken = new TcpSocket;
    scope (exit)
        taken.close();
    taken.bind(new InternetAddress("127.0.0.1", 0));
    taken.listen(1);
    const port = (cast(InternetAddress) taken.localAddress).port;

    const path = buildPath(tempDir, "mcp_window_taken_" ~ thisProcessID.to!string ~ ".json");
    auto loop = new TestLoop;
    scope (exit)
        loop.end();
    string[] logged;
    auto mcp = WindowMcp.start(new DocumentStore, &loop.post, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) null, "1",
        McpSettings(McpEnabled.yes, port, "token"), path, (string line) nothrow { logged ~= line; });
    assert(mcp is null, "no server");
    assert(!exists(path), "no file: another program has the port");
    assert(logged.any!(l => l.canFind(port.to!string)), "the log says which port");
}

version (unittest)
{
    // A host of the tests: its endpoint file in a folder of its own, a free port each start
    private struct HostFixture
    {
        import domain.document : Document;
        import log_core.log_format : ChoiceOrigin, FormatChoice;

        TestLoop loop;
        WindowMcpHost host;
        string folder, path;

        static HostFixture make(string name, Document delegate(string, FormatChoice, ChoiceOrigin) open = null)
        {
            import std.conv : to;
            import std.file : mkdirRecurse, tempDir;
            import std.path : buildPath;
            import std.process : thisProcessID;

            HostFixture t;
            t.folder = buildPath(tempDir, "mcp_host_" ~ name ~ "_" ~ thisProcessID.to!string);
            mkdirRecurse(t.folder);
            t.path = buildPath(t.folder, "mcp-endpoint.json");
            t.loop = new TestLoop;
            t.host = new WindowMcpHost(new DocumentStore, &t.loop.post,
                open !is null ? open : delegate(string p, FormatChoice c, ChoiceOrigin o) => cast(Document) null, "1", t.path, "/bin/log_tracy", false,
                (string line) nothrow {});
            return t;
        }

        void end()
        {
            import std.file : rmdirRecurse;

            host.stop();
            loop.end();
            rmdirRecurse(folder);
        }

        McpServerState state()
        {
            return host.state();
        }

        Endpoint endpoint()
        {
            Endpoint found;
            return findEndpoint(path, found) ? found : Endpoint.init;
        }
    }

    private McpSettings serving(string token = "token")
    {
        return McpSettings(McpEnabled.yes, 0, token); // port 0: any free one, another each start
    }

    import mcp.endpoint_file : Endpoint, findEndpoint;
}

@("agentPoolOf: the pool of the settings as the core takes it, field by field; full speed is the window's, not the pool's")
unittest
{
    import mcp.agent_scans : AgentPool, AgentThreads;
    import ui.app_settings : McpAgents, McpAgentThreads;

    assert(agentPoolOf(McpAgents.init) == AgentPool.init, "the defaults agree");
    McpAgents agents = McpAgents(McpAgentThreads.max, 0, false);
    foreach (fullSpeed; [false, true])
    {
        agents.fullSpeed = fullSpeed;
        assert(agentPoolOf(agents) == AgentPool(AgentThreads.max, 0, false), "the same pool either way");
    }
    assert(agentPoolOf(McpAgents(McpAgentThreads.count, 3, true)) == AgentPool(AgentThreads.count, 3, true));
}

@("WindowMcpHost: applied, it serves; the agent pool changed, it goes on as it is; the token changed, it restarts")
unittest
{
    import ui.app_settings : McpAgentThreads;

    auto t = HostFixture.make("restart");
    scope (exit)
        t.end();
    t.host.apply(serving());
    const first = t.state();
    assert(first.enabled && first.running && first.port != 0, first.to!string);
    assert(first.failure.text == "" && first.sessions == 0);
    assert(t.endpoint.port == first.port && t.endpoint.token == "token", "the file names it");

    auto pool = serving();
    pool.agents.threads = McpAgentThreads.max;
    pool.agents.lowPriority = false;
    t.host.apply(pool);
    assert(t.state().port == first.port, "not restarted: the same port");

    pool.token = "another";
    t.host.apply(pool);
    const restarted = t.state();
    assert(restarted.running && restarted.port != first.port, "a new start");
    assert(t.endpoint.token == "another", "the file has the new token");
}

@("WindowMcpHost: turned off, it stops and its file says so; on again, it serves; stopped, the file goes")
unittest
{
    import std.file : exists;

    auto t = HostFixture.make("off");
    scope (exit)
        t.end();
    t.host.apply(serving());
    auto off = serving();
    off.enabled = McpEnabled.no;
    t.host.apply(off);
    const state = t.state();
    assert(!state.enabled && !state.running && state.failure.text == "", state.to!string);
    assert(t.endpoint.off, "--mcp says it is turned off, not that the window isn't running");

    t.host.apply(serving());
    assert(t.state().running && !t.endpoint.off, "on again");
    t.host.stop();
    assert(!exists(t.path), "the file goes at the exit");
}

@("WindowMcpHost: a port another program has: not serving, the state says why; checkPort says it before")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.socket : InternetAddress, TcpSocket;

    auto taken = new TcpSocket;
    scope (exit)
        taken.close();
    taken.bind(new InternetAddress("127.0.0.1", 0));
    taken.listen(1);
    const port = (cast(InternetAddress) taken.localAddress).port;

    auto t = HostFixture.make("taken");
    scope (exit)
        t.end();
    assert(t.host.checkPort(port).text.length, "taken");
    assert(t.host.checkPort(80).text.length, "below 1024");

    auto settings = serving();
    settings.port = port;
    t.host.apply(settings);
    const state = t.state();
    assert(state.enabled && !state.running, state.to!string);
    assert(state.failure.text.canFind("{port}") && state.port == port, "why: the port is busy");

    t.host.apply(serving());
    const own = t.state().port;
    assert(t.host.checkPort(own).text.length == 0, "the port it serves on is fine");
    assert(t.state().failure.text == "", "served now: no error");
}

@("WindowMcpHost: the port of a server just stopped, a client served on it, is free to check again")
unittest
{
    import std.format : format;
    import std.socket : InternetAddress, TcpSocket;

    auto t = HostFixture.make("again");
    scope (exit)
        t.end();
    t.host.apply(serving());
    const port = t.state().port;
    foreach (i; 0 .. 3) // connections the server ends: their ports wait a while (TIME_WAIT)
    {
        auto client = new TcpSocket(new InternetAddress("127.0.0.1", port));
        enum message = `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {}}`;
        client.send(format!"POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer token\r\nContent-Length: %s\r\n\r\n%s"(
            message.length, message));
        ubyte[4096] buffer;
        while (client.receive(buffer[]) > 0)
        {
        }
        client.close();
    }
    auto off = serving();
    off.enabled = McpEnabled.no;
    t.host.apply(off);
    assert(t.host.checkPort(port).text.length == 0, "free: the server would listen on it again");
}

version (unittest)
{
    import std.conv : to;

    // initialize of a client named "claude-code" on `port` with the token "token": the session id
    private string startSession(ushort port, string token = "token")
    {
        import std.algorithm.searching : countUntil, find;
        import std.format : format;
        import std.socket : InternetAddress, TcpSocket;
        import std.string : strip;

        auto client = new TcpSocket(new InternetAddress("127.0.0.1", port));
        scope (exit)
            client.close();
        enum message = `{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18",`
            ~ ` "clientInfo": {"name": "claude-code", "version": "2.1"}}}`;
        client.send(format!"POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer %s\r\nContent-Length: %s\r\n\r\n%s"(
            token, message.length, message));
        string answer;
        ubyte[4096] buffer;
        for (ptrdiff_t n; (n = client.receive(buffer[])) > 0;)
            answer ~= cast(string) buffer[0 .. n].idup;
        auto named = answer.find("Mcp-Session-Id: ");
        assert(named.length, answer);
        named = named["Mcp-Session-Id: ".length .. $];
        return named[0 .. named.countUntil("\r\n")].strip;
    }

    // A request of the session `id` on `port`: the text of its answer
    private string post(ushort port, string id, string message)
    {
        import std.format : format;
        import std.socket : InternetAddress, TcpSocket;

        auto client = new TcpSocket(new InternetAddress("127.0.0.1", port));
        scope (exit)
            client.close();
        client.send(format!("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer token\r\n"
            ~ "Mcp-Session-Id: %s\r\nContent-Length: %s\r\n\r\n%s")(id, message.length, message));
        string answer;
        ubyte[4096] buffer;
        for (ptrdiff_t n; (n = client.receive(buffer[])) > 0;)
            answer ~= cast(string) buffer[0 .. n].idup;
        return answer;
    }

    // Waits until `done` is true, 3 s at most
    private void waitFor(scope bool delegate() done)
    {
        import core.thread : Thread;
        import core.time : MonoTime;

        const deadline = MonoTime.currTime + 3.seconds;
        while (!done() && MonoTime.currTime < deadline)
            Thread.sleep(2.msecs);
    }
}

@("WindowMcpHost: started, a change marked once; the sessions going on counted in its state")
unittest
{
    auto t = HostFixture.make("sessions");
    scope (exit)
        t.end();
    t.host.apply(serving());
    assert(t.host.takeChanged() && !t.host.takeChanged(), "started: marked, once");
    const port = t.state().port;
    assert(t.state().sessions == 0);
    startSession(port);
    assert(t.state().sessions == 1);
}

@("WindowMcpHost: the findings, the logs held and the journal of the server; the findings over a restart")
unittest
{
    import mcp.call_journal : CallState, CallTask, InvestigationStep;
    import mcp.investigation_results : Conclusion, Confidence, Hypothesis, HypothesisStatus, Outcome;
    import mcp.tool_testing : scriptStringInJson;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.file : write;
    import std.path : buildPath;
    import utils.file_stamp : fileStamp;

    auto t = HostFixture.make("findings", (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o));
    scope (exit)
        t.end();
    const log = buildPath(t.folder, "a.log");
    write(log, "one\ntwo\nthree\n");
    t.host.apply(serving());
    const port = t.state().port;
    const id = startSession(port);
    post(port, id, `{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    post(port, id, `{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the lines"}}}`);
    const opened = post(port, id, `{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(log) ~ `);"}}}`);
    assert(opened.canFind(`\"logId\": 1`) || opened.canFind(`"logId":1`), opened);
    waitFor(() => !post(port, id, `{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "add_finding",`
        ~ ` "arguments": {"logId": 1, "records": "[1, 3)", "comment": "here"}}}`).canFind("isError"));

    assert(t.host.heldLogs()[0].path == log, "the logs held, of the server");
    const found = t.host.findings();
    assert(found.length == 1 && found[0].id == 1 && found[0].path == log && found[0].comment == "here"
        && found[0].count == 2 && found[0].records.length == 1 && found[0].records[0].first == 1, found.to!string);
    assert(found[0].choice.id.length && found[0].stamp == fileStamp(log), "what finds the reading again");

    const journal = t.host.journal();
    const revision = t.host.journalRevision;
    assert(journal.length >= 3 && journal[0].client == "claude-code 2.1" && journal[1].tool == "run_script"
        && journal[1].state == CallState.done && journal[1].code.canFind("openLog") && journal[$ - 1].tool == "add_finding",
        journal.to!string);
    assert(journal[0].code == "", "a call of no code: " ~ journal.to!string);
    assert(journal[0].investigation == "q" && journal[1].investigation == "q" && journal[$ - 1].investigation == "",
        "the investigation of each call: " ~ journal.to!string);
    assert(journal[0].investigationStep == InvestigationStep.opens && journal[1].investigationStep == InvestigationStep.none,
        journal.to!string);
    assert(journal[0].started > SysTime.init && journal[0].took >= Duration.zero && journal[0].task == CallTask.none,
        journal.to!string);

    // Of another log: its id and generation differ, each in its place
    const other = buildPath(t.folder, "b.log");
    write(other, "one\n");
    post(port, id, `{"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(other) ~ `);"}}}`);
    waitFor(() => !post(port, id, `{"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "add_finding",`
        ~ ` "arguments": {"logId": 2, "records": "0", "comment": "there"}}}`).canFind("isError"));
    const second = t.host.findings()[1];
    assert(second.path == other && second.log == 2 && second.generation == 1, second.to!string);

    post(port, id, `{"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "set_investigation_result",`
        ~ ` "arguments": {"investigation": "q", "outcome": "found", "answer": "three lines", "checked": ["all"],`
        ~ ` "unchecked": ["the rest"], "conclusions": [{"statement": "s", "confidence": "likely", "findings": [1], "against": [2],`
        ~ ` "doubts": "d"}], "hypotheses": [{"statement": "h", "status": "rejected", "why": "w"}]}}}`);

    const result = t.host.results()[0];
    assert(result.investigation == "q" && result.content.outcome == Outcome.found && result.content.answer == "three lines"
        && result.client.name == "claude-code" && result.when > SysTime.init && !result.wentOn
        && result.content.question == result.goal, result.to!string);
    assert(result.content.checked == ["all"] && result.content.unchecked == ["the rest"]
        && result.content.conclusions == [Conclusion("s", Confidence.likely, [1], [2], "d")]
        && result.content.hypotheses == [Hypothesis("h", HypothesisStatus.rejected, "w")], result.to!string);
    const last = t.host.journal()[$ - 1];
    assert(last.investigationStep == InvestigationStep.concludes, last.to!string);
    const setAt = t.host.resultsRevision;
    assert(setAt != 0);
    post(port, id, `{"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "list_findings", "arguments": {}}}`);
    assert(t.host.resultsRevision == setAt, "another change of the server");
    post(port, id, `{"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return 1;"}}}`);
    assert(t.host.resultsRevision != setAt && t.host.results()[0].wentOn, "a program ran since");

    t.host.apply(serving("another")); // a new token: restarted
    assert(t.host.findings().length == 2, "the findings outlive the server");
    assert(t.host.results()[0].content.answer == "three lines", "so do the results");
    assert(t.host.journal().length == 0, "the journal starts again");
    assert(t.host.journalRevision != revision && t.host.journalRevision != 0, "a revision of the new journal");
    assert(t.host.heldLogs().length == 0, "its logs went with it");
}

@("WindowMcpHost: a finding of a file sent in a log leads to its copy past its investigation and a restart; the exit removes it, the server off")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, scriptStringInJson;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.file : exists, write;
    import std.path : buildPath;
    import utils.file_stamp : fileStamp;

    auto t = HostFixture.make("copies", (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o));
    scope (exit)
        t.end();
    const log = buildPath(t.folder, "outer.dlt");
    write(log, nestedLog(buildDltMessage() ~ buildDltMessage()));
    t.host.apply(serving());
    const port = t.state().port;
    const id = startSession(port);
    post(port, id, `{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    post(port, id, `{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the file"}}}`);
    waitFor(() => post(port, id, `{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(log)
        ~ `).openAttachment(0).id();"}}}`).canFind(`"isError":false`) || t.host.heldLogs().length == 2);
    const copyId = t.host.heldLogs()[1].id.to!string;
    waitFor(() => !post(port, id, `{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "add_finding",`
        ~ ` "arguments": {"logId": ` ~ copyId ~ `, "records": "0", "comment": "here"}}}`).canFind("isError"));
    const found = t.host.findings()[0];
    assert(found.path != log && exists(found.path), found.to!string);

    assert(t.host.closeInvestigation("q"));
    waitFor(() => t.host.heldLogs().length == 0);
    assert(exists(found.path) && fileStamp(found.path) == found.stamp, "the investigation closed");
    t.host.apply(serving("another"));
    assert(exists(found.path), "the server restarted");
    t.host.apply(McpSettings(McpEnabled.no, 0, "token"));
    assert(exists(found.path) && t.host.findings().length == 1, "the server off: the finding is still shown");
    assert(t.host.removedAtExit(found.path) && !t.host.removedAtExit(log));
    t.host.stop();
    assert(!exists(found.path), "gone with the findings");
}

@("WindowMcpHost: the investigations with their runs, the closed ones, the clients and the owners of the logs; the user closes one")
unittest
{
    import mcp.caller : clientText;
    import mcp.closed_names : ClosedBy;
    import mcp.tool_testing : scriptStringInJson;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.file : write;
    import std.path : buildPath;

    auto t = HostFixture.make("investigations", (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o));
    scope (exit)
        t.end();
    assert(t.host.investigations().open.length == 0);
    const log = buildPath(t.folder, "a.log");
    write(log, "one\n");
    t.host.apply(serving());
    const port = t.state().port;
    const id = startSession(port);
    post(port, id, `{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    post(port, id, `{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the lines"}}}`);
    post(port, id, `{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(log) ~ `);"}}}`);

    const held = t.host.heldLogs();
    assert(held.length == 1 && held[0].investigations == ["q"],
        held.to!string);
    auto now = t.host.investigations();
    const q = now.open[0];
    assert(q.name == "q" && q.goal == "the lines" && clientText(q.lastCaller.client) == "claude-code 2.1"
        && q.lastCallAt > SysTime.init && q.created > SysTime.init && q.running == 0 && now.closing.length == 0, q.to!string);
    assert(now.clients.length == 1 && now.clients[0].client == "claude-code 2.1" && now.clients[0].lastCall > SysTime.init,
        now.clients.to!string);
    const counted = now.costs[q.id];
    assert(counted.characters > `{"name":"q","goal":"the lines"}`.length && counted.busy >= Duration.zero
        && counted.last - counted.first >= counted.busy, "what its calls came to: " ~ counted.to!string);

    assert(t.host.closeInvestigation("q"));
    waitFor(() => t.host.investigations().closed.length == 1);
    now = t.host.investigations();
    const closed = now.closed[0];
    assert(now.open.length == 0 && closed.name == "q" && closed.by == ClosedBy.user && closed.goal == "the lines"
        && closed.when > SysTime.init && closed.lastCaller == q.lastCaller && closed.lastCallAt > SysTime.init,
        closed.to!string);
    assert(closed.id == q.id && now.costs[closed.id].characters >= counted.characters, "kept once closed");
    waitFor(() => t.host.heldLogs().length == 0);
    const after = post(port, id, `{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return 1;"}}}`);
    assert(after.canFind("The user closed investigation"), after);
    assert(t.host.investigations().costs[now.closed[0].id] == now.costs[now.closed[0].id],
        "a call refused once closed counts to none");

    t.host.apply(McpSettings(McpEnabled.no, 0, "token")); // off
    assert(!t.host.closeInvestigation("q"), "no server");
    assert(t.host.investigations().closed.length == 0, "of the server running only");
}

@("WindowMcpHost: the tabs shared from the start: list_tabs shows them, a program takes one by its id; turned off, the tabs aren't told, a log taken stays")
unittest
{
    import domain.document : Document;
    import domain.document_store : DocumentStore;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.file : write;
    import std.path : buildPath;

    static final class Tabs : McpTabs
    {
        McpTab[] all;

        McpTab[] tabs(size_t selected)
        {
            return all;
        }

        bool selection(uint id, size_t max, out McpSelection part)
        {
            return false;
        }
    }

    auto t = HostFixture.make("sharing", (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o));
    scope (exit)
        t.end();
    const log = buildPath(t.folder, "tab.log");
    write(log, "one\ntwo\n");
    auto store = t.host._store;
    shared uint tabId;
    t.loop.post(() nothrow { // the window's thread opens its tab
        try
        {
            import core.atomic : atomicStore;

            atomicStore(tabId, store.add(new LogDocument(log, FormatChoice.init), log).docId.toInt);
        }
        catch (Exception)
        {
        }
    });
    waitFor(() => tabId != 0);
    auto tabs = new Tabs;
    tabs.all = [McpTab(tabId, log, true)];
    t.host.shareFrom(tabs);
    t.host.apply(serving());
    assert(t.state().sharing, "on at the start: the page has no switch");
    const port = t.state().port;
    const id = startSession(port);
    post(port, id, `{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    enum list = `{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_tabs"}}`;
    t.host.share(false);
    assert(post(port, id, list).canFind("not shared with you"));

    t.host.takeChanged();
    t.host.share(true);
    assert(t.state().sharing && t.host.takeChanged(), "said, marked");
    assert(post(port, id, list).canFind("Tabs of the user"));
    post(port, id, `{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the tab"}}}`);
    const taken = post(port, id, `{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLogById(` ~ tabId.to!string ~ `).id();"}}}`);
    assert(!taken.canFind("isError"), taken);
    waitFor(() => t.host.heldLogs().canFind!(l => l.path.canFind(log)));
    assert(t.host.heldLogs().length == 1, "the investigation holds the tab");

    t.host.share(false);
    assert(!t.state().sharing);
    assert(post(port, id, list).canFind("not shared with you"), "the tabs aren't told");
    assert(t.host.heldLogs().length == 1, "the log taken is the investigation's still");
}
