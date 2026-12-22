//! The MCP server of the window (docs/stories/mcp.md, «Этап 6. Ядро в окне», «Этап 8»): the
//! only place of `ui` that knows the MCP core. WindowMcpHost owns it for the window's life:
//! starts, restarts or stops it as the settings say (McpControl of the session), tells its
//! state, writes the endpoint file of a server turned off, stops it at the exit. WindowMcp runs
//! the server over the documents of the
//! window and writes the endpoint file for `--mcp` (mcp/endpoint_file); connectCommands are
//! the commands that add it to a client. WindowStoreThread makes the window's thread the store's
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
import mcp.findings : Finding, Findings;
import mcp.investigation_results : InvestigationResults;
import mcp.investigations : Investigations;
import mcp.logs : HeldLog;
import mcp.investigation_costs : InvestigationCosts;
import mcp.work_journal : WorkJournal;
import std.datetime.date : DateTime;
import std.datetime.systime : SysTime;
import std.datetime.timezone : UTC;
import mcp.app_state : AppState, SharedSelection, SharedTab;
import ui.mcp_control : McpControl, McpFinding, McpSelection, McpTab, McpTabs;
import utils.posted_work : Poster;
import utils.tr_text : TrText;

//! The commands that add the server of the window to an AI client, each for every project of
//! the user (`opencode` and `json` blocks to paste, not commands). All but `http` run the
//! program with `--mcp`, relayed to the window running: no port, no token
struct ConnectCommands
{
    string stdio; /// Claude Code
    string codex; /// Codex (OpenAI)
    string gemini; /// Gemini CLI
    string vscode; /// VS Code (GitHub Copilot)
    string opencode; /// OpenCode: the block of `mcp.servers` (its config V2) for its opencode.json; not a command
    string json; /// the block of `mcpServers` for the clients of a JSON file (Cursor, Claude Desktop...); not a command
    string http; /// to the port, with the token; not shown for now (HTTP clients aren't offered)
}

//! @returns the commands that add the server to each AI client, for every project of the user
//! @param program - the path of the executable
//! @param windows - the commands are for the shells of Windows: paths quoted in "
ConnectCommands connectCommands(string program, ushort port, string token, bool windows) pure @safe
{
    import mcp.http_transport : mcpPath;
    import std.format : format;

    const path = shellWord(program, windows);
    ConnectCommands commands;
    commands.stdio = format!"claude mcp add --scope user log-tracy -- %s --mcp"(path);
    commands.codex = format!"codex mcp add log-tracy -- %s --mcp"(path);
    // `--` before --mcp: else Gemini CLI takes it for an option of its own
    commands.gemini = format!"gemini mcp add --scope user log-tracy %s -- --mcp"(path);
    const server = `{"name":"log-tracy","command":` ~ jsonString(program) ~ `,"args":["--mcp"]}`;
    commands.vscode = "code --add-mcp " ~ shellQuoted(server, windows);
    commands.opencode = "{\n  \"mcp\": {\n    \"servers\": {\n      \"log-tracy\": {\n        \"type\": \"local\",\n"
        ~ "        \"command\": [" ~ jsonString(program) ~ ", \"--mcp\"]\n      }\n    }\n  }\n}";
    commands.json = "{\n  \"mcpServers\": {\n    \"log-tracy\": {\n      \"command\": " ~ jsonString(program)
        ~ ",\n      \"args\": [\"--mcp\"]\n    }\n  }\n}";
    commands.http = format!`claude mcp add --scope user --transport http log-tracy http://127.0.0.1:%s%s --header "Authorization: Bearer %s"`(
        port, mcpPath, token);
    return commands;
}

// `time` as the page takes it: the milliseconds since 1970 (unixMsecs)
private auto msecsOf(SysTime time)
{
    import std.json : JSONValue;
    import utils.iso_time : unixMsecs;

    return JSONValue(unixMsecs(time));
}

// `text` as a string of JSON
private string jsonString(string text) pure @safe
{
    import std.format : format;

    string json = `"`;
    foreach (char c; text)
    {
        if (c == '"' || c == '\\')
            json ~= ['\\', c];
        else if (c < 0x20)
            json ~= format!"\\u%04x"(c);
        else
            json ~= c;
    }
    return json ~ `"`;
}

// `word` quoted as one word of a shell, whatever it has
private string shellQuoted(string word, bool windows) pure @safe
{
    import std.array : replace;

    return windows ? `"` ~ word.replace(`"`, `\"`) ~ `"` : "'" ~ word.replace("'", `'\''`) ~ "'";
}

// `word` as one word of a shell: as it is if plain, else quoted
private string shellWord(string word, bool windows) pure @safe
{
    import std.algorithm.searching : all;
    import std.ascii : isAlphaNum;

    if (word.length && word.all!(c => c.isAlphaNum || c == '/' || c == '\\' || c == ':' || c == '.' || c == '_'
            || c == '-' || c == '+'))
        return word;
    return shellQuoted(word, windows);
}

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
                &markChanged, _state, _findings, _results);
        else
            writeTurnedOff();
        markChanged();
    }

    string heldLogsJson()
    {
        import log_core.stream_address : sourceDisplayName;
        import mcp.investigation_id : InvestigationId;
        import std.json : JSONValue;

        if (_server is null)
            return "[]";
        string[InvestigationId] names; // those closing too: they hold their logs till their programs end
        foreach (i; _server.investigations.list ~ _server.investigations.closing)
            names[i.id] = i.name;
        JSONValue[] logs;
        foreach (log; _server.heldLogs)
        {
            string[] owners;
            foreach (owner; log.owners)
                if (auto name = owner in names) // one closed this moment, its logs going, is left out
                    owners ~= *name;
            logs ~= JSONValue(["id": JSONValue(log.id), "path": JSONValue(log.path), "name": JSONValue(sourceDisplayName(log.path)),
                "investigations": JSONValue(owners)]);
        }
        return JSONValue(logs).toString;
    }

    string investigationsJson()
    {
        import core.time : hours;
        import mcp.session : clientText;
        import std.conv : to;
        import std.datetime.systime : Clock;
        import mcp.investigation_id : InvestigationId;
        import std.json : JSONValue;

        JSONValue[] open, closed, clients;
        if (_server !is null)
        {
            auto investigations = _server.investigations;
            const costs = _server.costs.all;
            // What the calls of the investigation `id` came to (InvestigationCosts): `spent` from the start of its
            // first call to the end of its latest, `busy` the time while any of its calls ran, both in ms; none if no call of it ended
            void addTotals(ref JSONValue j, InvestigationId id)
            {
                if (const c = id in costs)
                    j.object["totals"] = JSONValue(["spent": JSONValue((c.last - c.first).total!"msecs"),
                        "busy": JSONValue(c.busy.total!"msecs"), "characters": JSONValue(c.characters)]);
            }

            foreach (closing, list; [investigations.list, investigations.closing])
                foreach (i; list)
                {
                    JSONValue j = ["name": JSONValue(i.name), "goal": JSONValue(i.goal),
                        "created": msecsOf(i.created), "lastCallBy": JSONValue(clientText(i.lastCaller.client)),
                        "lastCallAt": msecsOf(i.lastCallAt), "running": JSONValue(i.running),
                        "closing": JSONValue(closing == 1)];
                    addTotals(j, i.id);
                    open ~= j;
                }
            foreach (c; investigations.closedNames)
            {
                JSONValue j = ["name": JSONValue(c.name), "goal": JSONValue(c.goal),
                    "by": JSONValue(c.by.to!string), "when": msecsOf(c.when),
                    "lastCallBy": JSONValue(clientText(c.lastCaller.client)), "lastCallAt": msecsOf(c.lastCallAt)];
                addTotals(j, c.id);
                closed ~= j;
            }
            foreach (c; _server.journal.clients(Clock.currTime - 1.hours))
                clients ~= JSONValue(["client": JSONValue(c.client), "lastCall": msecsOf(c.lastCall)]);
        }
        return JSONValue(["investigations": JSONValue(open), "closed": JSONValue(closed),
            "clients": JSONValue(clients)]).toString;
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
        import mcp.session : clientText;

        McpFinding[] found;
        foreach (f; _findings.list)
            found ~= McpFinding(f.id, f.log.path, f.log.choice, f.log.stamp, f.records, f.count, f.comment,
                f.log.id, f.log.generation, f.investigation, clientText(f.client), f.added);
        return found;
    }

    string resultsJson()
    {
        import mcp.session : clientText;
        import std.json : JSONValue;

        JSONValue[] results;
        foreach (r; _results.list)
        {
            JSONValue[] conclusions, hypotheses;
            foreach (ref c; r.content.conclusions)
                conclusions ~= JSONValue(["statement": JSONValue(c.statement), "confidence": JSONValue(cast(string) c.confidence),
                    "findings": JSONValue(c.findings.dup), "against": JSONValue(c.against.dup), "doubts": JSONValue(c.doubts)]);
            foreach (ref h; r.content.hypotheses)
                hypotheses ~= JSONValue(["statement": h.statement, "status": cast(string) h.status, "why": h.why]);
            results ~= JSONValue(["investigation": JSONValue(r.investigation), "goal": JSONValue(r.goal),
                "question": JSONValue(r.content.question), "outcome": JSONValue(cast(string) r.content.outcome),
                "answer": JSONValue(r.content.answer), "conclusions": JSONValue(conclusions),
                "hypotheses": JSONValue(hypotheses), "checked": JSONValue(r.content.checked.dup),
                "unchecked": JSONValue(r.content.unchecked.dup), "client": JSONValue(clientText(r.client)),
                "when": msecsOf(r.when), "wentOn": JSONValue(r.wentOn)]);
        }
        return JSONValue(results).toString;
    }

    ulong resultsRevision()
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_resultsRevision);
    }

    string journalJson()
    {
        import mcp.call_journal : CallTask;
        import std.conv : to;
        import std.json : JSONValue;

        JSONValue[] calls;
        foreach (c; _server !is null ? _server.journal.entries : null)
        {
            JSONValue j = ["id": JSONValue(c.id), "tool": JSONValue(c.tool), "client": JSONValue(c.client),
                "investigation": JSONValue(c.investigation),
                "investigationStep": JSONValue(c.investigationStep.to!string), "arguments": JSONValue(c.arguments),
                "code": JSONValue(c.code), "state": JSONValue(c.state.to!string), "error": JSONValue(c.error),
                "errorLine": JSONValue(c.errorPlace.line), "errorColumn": JSONValue(c.errorPlace.column),
                "task": JSONValue(c.task.to!string)];
            j.object["started"] = msecsOf(c.started);
            j.object["took"] = JSONValue(c.took.total!"msecs");
            if (c.task == CallTask.waiting)
                j.object["keptUntil"] = msecsOf(c.keptUntil);
            calls ~= j;
        }
        return JSONValue(calls).toString;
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

    string stateJson(scope string delegate(const TrText) translate)
    {
        import std.json : JSONValue;

        JSONValue j = ["enabled": JSONValue(_on), "running": JSONValue(_server !is null)];
        j.object["port"] = JSONValue(_server !is null ? _server.port : _applied.port);
        j.object["sessions"] = JSONValue(_server !is null ? _server.sessions : 0); // going on
        j.object["error"] = JSONValue(_failure.text.length ? translate(_failure) : "");
        j.object["sharing"] = JSONValue(_state.sharing);
        return j.toString;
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

    string connectJson(ushort port, string token)
    {
        import std.json : JSONValue;

        version (Windows)
            enum windows = true;
        else
            enum windows = false;
        const commands = connectCommands(_program, port, token, windows);
        return JSONValue(["stdio": commands.stdio, "codex": commands.codex, "gemini": commands.gemini,
            "vscode": commands.vscode, "opencode": commands.opencode,
            "json": commands.json, "http": commands.http]).toString;
    }

    //! @brief Stops the server, removes the endpoint file; nothing is started after. Once is
    //! enough; at the exit, before the documents close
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
    static WindowMcp start(DocumentStore store, Poster post, OpenDocument open, string version_,
        McpSettings settings, string endpointPath, void delegate(string line) nothrow log, ref TrText failure,
        void delegate() nothrow changed = null, AppState state = null, Findings findings = null,
        InvestigationResults results = null)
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
        import std.conv : text;

        log(text("MCP server at http://127.0.0.1:", server.port, "/mcp"));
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

        JSONValue state()
        {
            import std.json : parseJSON;

            return parseJSON(host.stateJson((const TrText t) => t.text));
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
    import std.json : JSONValue;
    import utils.tr_text : TrText;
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
    assert(first["enabled"].boolean && first["running"].boolean && first["port"].integer != 0, first.toString);
    assert(first["error"].str == "" && first["sessions"].integer == 0);
    assert(t.endpoint.port == first["port"].integer && t.endpoint.token == "token", "the file names it");

    auto pool = serving();
    pool.agents.threads = McpAgentThreads.max;
    pool.agents.lowPriority = false;
    t.host.apply(pool);
    assert(t.state()["port"].integer == first["port"].integer, "not restarted: the same port");

    pool.token = "another";
    t.host.apply(pool);
    const restarted = t.state();
    assert(restarted["running"].boolean && restarted["port"].integer != first["port"].integer, "a new start");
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
    assert(!state["enabled"].boolean && !state["running"].boolean && state["error"].str == "", state.toString);
    assert(t.endpoint.off, "--mcp says it is turned off, not that the window isn't running");

    t.host.apply(serving());
    assert(t.state()["running"].boolean && !t.endpoint.off, "on again");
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
    assert(state["enabled"].boolean && !state["running"].boolean, state.toString);
    assert(state["error"].str.canFind("{port}") && state["port"].integer == port, "why: the port is busy");

    t.host.apply(serving());
    const own = cast(ushort) t.state()["port"].integer;
    assert(t.host.checkPort(own).text.length == 0, "the port it serves on is fine");
    assert(t.state()["error"].str == "", "served now: no error");
}

@("connectCommands: Claude Code over stdio by the path of the program, over HTTP by port and token; paths quoted")
unittest
{
    auto mac = connectCommands("/Users/Jo Doe/Applications/LogTracy.app/Contents/MacOS/log_tracy", 47_231, "abc", false);
    assert(mac.stdio == `claude mcp add --scope user log-tracy -- '/Users/Jo Doe/Applications/LogTracy.app/Contents/MacOS/log_tracy' --mcp`,
        mac.stdio);
    assert(mac.http == `claude mcp add --scope user --transport http log-tracy http://127.0.0.1:47231/mcp`
        ~ ` --header "Authorization: Bearer abc"`, mac.http);
    assert(connectCommands("/opt/dlt/log_tracy", 1, "t", false).stdio
        == `claude mcp add --scope user log-tracy -- /opt/dlt/log_tracy --mcp`, "a plain path as it is");
    assert(connectCommands("/home/o'neil/log_tracy", 1, "t", false).stdio
        == `claude mcp add --scope user log-tracy -- '/home/o'\''neil/log_tracy' --mcp`, "a quote in it");
    assert(connectCommands(`C:\Program Files\Log Tracy\log_tracy.exe`, 1, "t", true).stdio
        == `claude mcp add --scope user log-tracy -- "C:\Program Files\Log Tracy\log_tracy.exe" --mcp`, "Windows");
    assert(connectCommands(`C:\dlt\log_tracy.exe`, 1, "t", true).stdio
        == `claude mcp add --scope user log-tracy -- C:\dlt\log_tracy.exe --mcp`);
}

@("connectCommands: Codex, Gemini CLI and VS Code run the program with --mcp too, for every project of the user")
unittest
{
    auto mac = connectCommands("/Users/Jo Doe/log_tracy", 1, "t", false);
    assert(mac.codex == `codex mcp add log-tracy -- '/Users/Jo Doe/log_tracy' --mcp`, mac.codex);
    assert(mac.gemini == `gemini mcp add --scope user log-tracy '/Users/Jo Doe/log_tracy' -- --mcp`, mac.gemini);
    assert(mac.vscode == `code --add-mcp '{"name":"log-tracy","command":"/Users/Jo Doe/log_tracy","args":["--mcp"]}'`,
        mac.vscode);
    assert(connectCommands("/home/o'neil/log_tracy", 1, "t", false).vscode
        == `code --add-mcp '{"name":"log-tracy","command":"/home/o'\''neil/log_tracy","args":["--mcp"]}'`, "a quote in it");
    auto win = connectCommands(`C:\Program Files\Log Tracy\log_tracy.exe`, 1, "t", true);
    assert(win.codex == `codex mcp add log-tracy -- "C:\Program Files\Log Tracy\log_tracy.exe" --mcp`, win.codex);
    assert(win.vscode == `code --add-mcp "{\"name\":\"log-tracy\",\"command\":\"C:\\Program Files\\Log Tracy\\log_tracy.exe\",`
        ~ `\"args\":[\"--mcp\"]}"`, win.vscode);
}

@("connectCommands: the universal block of mcpServers runs the program with --mcp, its path a string of JSON")
unittest
{
    assert(connectCommands("/Users/Jo Doe/log_tracy", 1, "t", false).json == `{
  "mcpServers": {
    "log-tracy": {
      "command": "/Users/Jo Doe/log_tracy",
      "args": ["--mcp"]
    }
  }
}`);
    auto win = connectCommands(`C:\Program Files\Log "Tracy"\log_tracy.exe`, 1, "t", true);
    assert(win.json == `{
  "mcpServers": {
    "log-tracy": {
      "command": "C:\\Program Files\\Log \"Tracy\"\\log_tracy.exe",
      "args": ["--mcp"]
    }
  }
}`, win.json);
}

@("connectCommands: the block of OpenCode is its `mcp.servers` (V2), a local server whose command is an array of the program and --mcp")
unittest
{
    assert(connectCommands("/Users/Jo Doe/log_tracy", 1, "t", false).opencode == `{
  "mcp": {
    "servers": {
      "log-tracy": {
        "type": "local",
        "command": ["/Users/Jo Doe/log_tracy", "--mcp"]
      }
    }
  }
}`);
    auto win = connectCommands(`C:\Program Files\Log Tracy\log_tracy.exe`, 1, "t", true);
    assert(win.opencode == `{
  "mcp": {
    "servers": {
      "log-tracy": {
        "type": "local",
        "command": ["C:\\Program Files\\Log Tracy\\log_tracy.exe", "--mcp"]
      }
    }
  }
}`, win.opencode);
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
    const port = cast(ushort) t.state()["port"].integer;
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
    const port = cast(ushort) t.state()["port"].integer;
    assert(t.state()["sessions"].integer == 0);
    startSession(port);
    assert(t.state()["sessions"].integer == 1);
}

@("WindowMcpHost: the findings, the logs held and the journal of the server; the findings over a restart")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.file : write;
    import std.json : parseJSON;
    import std.path : baseName, buildPath;
    import utils.file_stamp : fileStamp;

    auto t = HostFixture.make("findings", (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o));
    scope (exit)
        t.end();
    const log = buildPath(t.folder, "a.log");
    write(log, "one\ntwo\nthree\n");
    t.host.apply(serving());
    const port = cast(ushort) t.state()["port"].integer;
    const id = startSession(port);
    post(port, id, `{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    post(port, id, `{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the lines"}}}`);
    const opened = post(port, id, `{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(log) ~ `);"}}}`);
    assert(opened.canFind(`\"logId\": 1`) || opened.canFind(`"logId":1`), opened);
    waitFor(() => !post(port, id, `{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "add_finding",`
        ~ ` "arguments": {"logId": 1, "records": "[1, 3)", "comment": "here"}}}`).canFind("isError"));

    assert(parseJSON(t.host.heldLogsJson()).array[0]["path"].str == log, "the logs held, of the server");
    assert(parseJSON(t.host.heldLogsJson()).array[0]["name"].str == baseName(log), "named as a tab names its log");
    const found = t.host.findings();
    assert(found.length == 1 && found[0].id == 1 && found[0].path == log && found[0].comment == "here"
        && found[0].count == 2 && found[0].records.length == 1 && found[0].records[0].first == 1, found.to!string);
    assert(found[0].choice.id.length && found[0].stamp == fileStamp(log), "what finds the reading again");

    const journal = parseJSON(t.host.journalJson()).array;
    const revision = t.host.journalRevision;
    assert(journal.length >= 3 && journal[0]["client"].str == "claude-code 2.1" && journal[1]["tool"].str == "run_script" && journal[1]["state"].str == "done"
        && journal[1]["code"].str.canFind("openLog") && journal[$ - 1]["tool"].str == "add_finding", journal.to!string);
    assert(journal[0]["code"].str == "", "a call of no code: " ~ journal.to!string);
    assert(journal[0]["investigation"].str == "q" && journal[1]["investigation"].str == "q" && journal[$ - 1]["investigation"].str == "",
        "the investigation of each call: " ~ journal.to!string);
    assert(journal[0]["investigationStep"].str == "opens" && journal[1]["investigationStep"].str == "none", journal.to!string);
    assert(journal[0]["started"].integer > 0 && journal[0]["took"].integer >= 0);
    assert(journal[0]["task"].str == "none" && "keptUntil" !in journal[0].object, "no task: " ~ journal.to!string);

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

    const result = parseJSON(t.host.resultsJson()).array[0];
    assert(result["investigation"].str == "q" && result["outcome"].str == "found" && result["answer"].str == "three lines"
        && result["checked"][0].str == "all" && result["client"].str == "claude-code 2.1" && result["when"].integer > 0
        && !result["wentOn"].boolean && result["question"].str == result["goal"].str, result.toString);
    assert(result["conclusions"].toString == `[{"against":[2],"confidence":"likely","doubts":"d","findings":[1],"statement":"s"}]`
        && result["hypotheses"].toString == `[{"statement":"h","status":"rejected","why":"w"}]`
        && result["unchecked"][0].str == "the rest", "as the page reads them: " ~ result.toString);
    const last = parseJSON(t.host.journalJson()).array[$ - 1];
    assert(last["investigationStep"].str == "concludes", last.toString);
    const setAt = t.host.resultsRevision;
    assert(setAt != 0);
    post(port, id, `{"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "list_findings", "arguments": {}}}`);
    assert(t.host.resultsRevision == setAt, "another change of the server");
    post(port, id, `{"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return 1;"}}}`);
    assert(t.host.resultsRevision != setAt && parseJSON(t.host.resultsJson()).array[0]["wentOn"].boolean, "a program ran since");

    t.host.apply(serving("another")); // a new token: restarted
    assert(t.host.findings().length == 2, "the findings outlive the server");
    assert(parseJSON(t.host.resultsJson()).array[0]["answer"].str == "three lines", "so do the results");
    assert(parseJSON(t.host.journalJson()).array.length == 0, "the journal starts again");
    assert(t.host.journalRevision != revision && t.host.journalRevision != 0, "a revision of the new journal");
    assert(parseJSON(t.host.heldLogsJson()).array.length == 0, "its logs went with it");
}

@("WindowMcpHost: the investigations with their runs, the closed ones, the clients and the owners of the logs; the user closes one")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.algorithm.searching : canFind;
    import std.file : write;
    import std.json : parseJSON;
    import std.path : buildPath;

    auto t = HostFixture.make("investigations", (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o));
    scope (exit)
        t.end();
    assert(parseJSON(t.host.investigationsJson())["investigations"].array.length == 0);
    const log = buildPath(t.folder, "a.log");
    write(log, "one\n");
    t.host.apply(serving());
    const port = cast(ushort) t.state()["port"].integer;
    const id = startSession(port);
    post(port, id, `{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    post(port, id, `{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the lines"}}}`);
    post(port, id, `{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(log) ~ `);"}}}`);

    const held = parseJSON(t.host.heldLogsJson()).array;
    assert(held.length == 1 && held[0]["investigations"].array.length == 1 && held[0]["investigations"][0].str == "q",
        held.to!string);
    auto now = parseJSON(t.host.investigationsJson());
    const q = now["investigations"][0];
    assert(q["name"].str == "q" && q["goal"].str == "the lines" && q["lastCallBy"].str == "claude-code 2.1"
        && q["lastCallAt"].integer > 0 && q["created"].integer > 0 && q["running"].integer == 0 && !q["closing"].boolean,
        q.toString);
    assert(now["clients"].array.length == 1 && now["clients"][0]["client"].str == "claude-code 2.1"
        && now["clients"][0]["lastCall"].integer > 0, now.toString);
    const counted = q["totals"];
    assert(counted["characters"].integer > `{"name":"q","goal":"the lines"}`.length && counted["busy"].integer >= 0
        && counted["spent"].integer >= counted["busy"].integer, "what its calls came to: " ~ q.toString);

    assert(t.host.closeInvestigation("q"));
    waitFor(() => parseJSON(t.host.investigationsJson())["closed"].array.length == 1);
    now = parseJSON(t.host.investigationsJson());
    assert(now["investigations"].array.length == 0 && now["closed"][0]["name"].str == "q"
        && now["closed"][0]["by"].str == "user" && now["closed"][0]["goal"].str == "the lines"
        && now["closed"][0]["when"].integer > 0 && now["closed"][0]["lastCallBy"].str == q["lastCallBy"].str
        && now["closed"][0]["lastCallAt"].integer > 0, now.toString);
    assert(now["closed"][0]["totals"]["characters"].integer >= counted["characters"].integer, "kept once closed: " ~ now.toString);
    waitFor(() => parseJSON(t.host.heldLogsJson()).array.length == 0);
    const after = post(port, id, `{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return 1;"}}}`);
    assert(after.canFind("The user closed investigation"), after);
    assert(parseJSON(t.host.investigationsJson())["closed"][0]["totals"] == now["closed"][0]["totals"],
        "a call refused once closed counts to none");

    t.host.apply(McpSettings(McpEnabled.no, 0, "token")); // off
    assert(!t.host.closeInvestigation("q"), "no server");
    assert(parseJSON(t.host.investigationsJson())["closed"].array.length == 0, "of the server running only");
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
    import std.json : parseJSON;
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
    assert(t.state()["sharing"].boolean, "on at the start: the page has no switch");
    const port = cast(ushort) t.state()["port"].integer;
    const id = startSession(port);
    post(port, id, `{"jsonrpc": "2.0", "method": "notifications/initialized"}`);
    enum list = `{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_tabs"}}`;
    t.host.share(false);
    assert(post(port, id, list).canFind("not shared with you"));

    t.host.takeChanged();
    t.host.share(true);
    assert(t.state()["sharing"].boolean && t.host.takeChanged(), "said, marked");
    assert(post(port, id, list).canFind("Tabs of the user"));
    post(port, id, `{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the tab"}}}`);
    const taken = post(port, id, `{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLogById(` ~ tabId.to!string ~ `).id();"}}}`);
    assert(!taken.canFind("isError"), taken);
    waitFor(() => t.host.heldLogsJson().canFind(`"path":"` ~ log));
    assert(parseJSON(t.host.heldLogsJson()).array.length == 1, "the investigation holds the tab");

    t.host.share(false);
    assert(!t.state()["sharing"].boolean);
    assert(post(port, id, list).canFind("not shared with you"), "the tabs aren't told");
    assert(parseJSON(t.host.heldLogsJson()).array.length == 1, "the log taken is the investigation's still");
}
