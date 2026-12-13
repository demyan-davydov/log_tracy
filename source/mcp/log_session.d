//! LogSession: one MCP session over the logs: its protocol (McpSession), the tools over the work of its server
//! (mcp/shared_work: the investigations, their logs and fields, shared by every session of the server) and over the
//! findings of the server (LogServer.findings), what the user sees of it (SessionStatus: kept up to date here, from the
//! threads of its calls). Whoever owns a connection (the window, an adapter of a transport) makes one per connection
//! and ends it; over HTTP one serves the stateless requests of every client (mcp/http_stateless). A legacy session that
//! ends closes the investigations it called last (docs/stories/mcp-stateless.md, stage 5); the work itself ends with
//! the server (SharedWork.end).
module mcp.log_session;

import core.time : MonoTime;
import domain.document_store : DocumentStore;
import mcp.agent_scans : AgentScans;
import mcp.app_state : AppState;
import mcp.findings : Findings;
import mcp.logs : OpenDocument;
import mcp.mcp_tasks : TaskSettings;
import mcp.run_script : ScriptSettings;
import mcp.shared_work : SharedWork;
import mcp.store_thread : StoreThread;
import mcp.running_calls : CallObserver, StartCall;
import mcp.session : McpSession, MessageSink, ServerInfo;
import mcp.session_status : SessionStatus;
import mcp.work_journal : WorkJournal;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;

//! What every session of a server shares
struct LogServer
{
    ServerInfo info;
    DocumentStore store;
    StoreThread storeThread;
    OpenDocument open;
    AgentScans scans;
    string home; // the home folder of the user, for paths starting with ~
    immutable(TimeZone) zone; // of the times of the answers
    AppState appState; // of the app, with the tabs of the window, while the user shares it; null: none
    ScriptSettings script; // what the programs of run_script run under
    TaskSettings tasks; // how a call that runs long answers a client that takes tasks of MCP
    Findings findings; // of every session: the owner's, the window's over a restart of its server
    // The folder of the folders of the processes where the files sent in logs opened as logs are written
    // (mcp/attachment_files); null: no session opens them
    string attachmentsRoot;
}

//! @brief The server over the logs of `store` as it runs on this machine: the home folder of
//! the user (HOME, on Windows USERPROFILE), the local time zone, the instructions for the
//! model; the defaults of LogServer otherwise. The MCP adapter makes it so, the window will
//! @param version_ - of the application
LogServer newLogServer(DocumentStore store, StoreThread storeThread, OpenDocument open, AgentScans scans,
    string version_)
{
    import std.datetime.timezone : LocalTime;
    import std.process : environment;

    version (Windows)
        const home = environment.get("USERPROFILE", "");
    else
        const home = environment.get("HOME", "");
    import mcp.attachment_files : attachmentsRoot, sweepAttachmentFolders;
    import std.process : thisProcessID;

    const root = attachmentsRoot();
    sweepAttachmentFolders(root, thisProcessID); // left by a process that ended badly
    auto server = LogServer(ServerInfo("log-tracy", version_, serverInstructions), store, storeThread, open, scans,
        home, LocalTime());
    server.attachmentsRoot = root;
    server.findings = new Findings;
    return server;
}

// Sessions made in this process: the key of the next one (McpSession), never 0
private shared uint sessionsMade;

//! What the server tells the model of its tools in `initialize`
enum string serverInstructions = "Log Tracy reads log files of any size (DLT, logcat, syslog, "
    ~ "plain text and others) without loading them into the conversation. Ask about logs with run_script: a short "
    ~ "program opens a log by its absolute path (openLog) and reads, finds, counts, groups and relates records by "
    ~ "time, one program a question, everything it needs returned at once. It runs in an investigation of the question "
    ~ "(create_investigation; list_investigations, close_investigation): the logs it opens are the investigation's, what its programs keep is in the "
    ~ "fields of the investigation, and close_investigation lets both go (close_log one log of it). Record numbers are positions in "
    ~ "the log, the same in every "
    ~ "answer; give them to the user as they are. Note what you find with add_finding: the user sees the findings in "
    ~ "the app, and list_findings recalls them later. A program lists the files sent inside a DLT log with "
    ~ "log.attachments() and opens one that is a log with log.openAttachment(id). Once the user shares the state of the app, list_tabs shows the user's tabs: their logs, "
    ~ "filters, search, the records selected and anchored; a program takes one by its id (openLogById, tab). The "
    ~ "investigations and the findings are shared by every client of the server (list_investigations and "
    ~ "list_findings say which client called last and when): keep the name of your investigation and run your "
    ~ "programs in it.";

//! @brief One session over the logs: give it the messages received (receive), end it once
//! the connection ends (end)
final class LogSession
{
    private McpSession _session;
    private SharedWork _work;
    private uint _key; // of the session among those of the process: its calls carry it (Caller.session)
    private SessionStatus _status; // null: none kept
    private shared bool _clientTold; // to _status; the calls answer on threads of their own

    //! @param work - of its server, shared by its sessions
    //! @param startCall - how a call of a tool runs apart; null: a thread of its own
    //! @param status - kept up to date with the session; null: none
    this(LogServer server, SharedWork work, MessageSink sink, StartCall startCall = null, SessionStatus status = null)
    {
        import core.atomic : atomicOp;
        import mcp.findings : findingTools;
        import mcp.investigation_tools : investigationTools;
        import mcp.mcp_tasks : McpTasks;
        import mcp.run_script : runScriptTool;
        import mcp.running_calls : RunningCalls;
        import mcp.tab_tools : tabTools;

        assert(server.findings !is null, "the findings of the server");
        _work = work;
        _key = atomicOp!"+="(sessionsMade, 1);
        _status = status;
        if (status !is null)
            sink = new StatusSink(sink, this);
        auto logs = work.logs, investigations = work.investigations;
        auto tools = tabTools(logs)
            ~ findingTools(logs, server.findings, investigations)
            ~ runScriptTool(logs, server.scans, server.zone, server.script, investigations, server.home, server.tasks)
            ~ investigationTools(logs, investigations);
        // The tasks of MCP the calls become are the session's: a session ends them with it
        _session = new McpSession(server.info, tools, sink, new RunningCalls(new McpTasks(server.tasks), startCall,
            new JournalCalls(work.journal, status, tools)), _key);
    }

    //! @brief Handles one message received; on one thread, in order
    void receive(const(char)[] message)
    {
        _session.receive(message);
    }

    //! @returns true while a call runs or the result of a task of MCP is kept, at `now`: not idle. Any thread
    bool keepsWork(MonoTime now)
    {
        return _session.keepsWork(now);
    }

    // The calls of the session to the journal of the server and to its status, if kept: the text of the arguments is
    // made on the thread of the call
    private static final class JournalCalls : CallObserver
    {
        import mcp.call_journal : CallState, InvestigationStep;
        import mcp.session : Tool;

        // What a tool says of the investigation of run_script its calls are of
        private static struct InvestigationOfCalls
        {
            string argument; // Tool.investigationArgument
            InvestigationStep step; // Tool.investigationStep
        }

        private WorkJournal _journal;
        private SessionStatus _status; // null: none
        private InvestigationOfCalls[string] _investigations; // by the name of the tool: those of an investigation only
        private string[string] _codeArguments; // Tool.codeArgument by the name of the tool: those that run code only

        this(WorkJournal journal, SessionStatus status, const Tool[] tools)
        {
            _journal = journal;
            _status = status;
            foreach (ref tool; tools)
            {
                if (tool.investigationArgument.length)
                    _investigations[tool.name] = InvestigationOfCalls(tool.investigationArgument, tool.investigationStep);
                if (tool.codeArgument.length)
                    _codeArguments[tool.name] = tool.codeArgument;
            }
        }

        void callStarted(string key, string tool, string client, const JSONValue arguments)
        {
            import mcp.call_journal : callArguments;

            const investigation = tool in _investigations; // what the tool says of its investigation (Tool.investigationArgument, investigationStep)
            const codeArgument = tool in _codeArguments;
            _journal.started(key, tool, client, callArguments(arguments, investigation !is null
                    ? investigation.argument : null, codeArgument !is null ? *codeArgument : null),
                investigation !is null ? investigation.step : InvestigationStep.none);
            if (_status !is null)
                _status.callStarted(key);
        }

        void callEnded(string key, CallState state, string error)
        {
            _journal.ended(key, state, error);
            if (_status !is null)
                _status.callEnded(key);
        }

        void callBecameTask(string key)
        {
            _journal.becameTask(key);
        }

        void taskFetched(string key)
        {
            _journal.taskFetched(key);
        }
    }

    // The sink of the session with its status kept: the client is told once it is known (`initialize` answered, or
    // a request of the new era read)
    private static final class StatusSink : MessageSink
    {
        private MessageSink _sink;
        private LogSession _owner;

        this(MessageSink sink, LogSession owner)
        {
            _sink = sink;
            _owner = owner;
        }

        void send(string message, const JSONValue request, bool answers)
        {
            _sink.send(message, request, answers);
            if (!answers)
                return;
            import core.atomic : atomicLoad, cas;

            if (!atomicLoad(_owner._clientTold) && _owner._session !is null && _owner._session.clientKnown
                && cas(&_owner._clientTold, false, true))
            {
                const client = _owner._session.client;
                _owner._status.client(client.name, client.version_);
            }
        }
    }

    //! @brief Ends the session: its calls cancelled and waited for (a call waiting for the store's thread ends by its
    //! cancel), then the investigations it called last closed (Investigations.closeLastCalledBy): their logs let go,
    //! which waits for the store's thread unless the work ends (SharedWork.end refused it first). Not on the store's
    //! thread but within SharedWork.end
    void end()
    {
        _session.end();
        _work.investigations.closeLastCalledBy(_key);
    }
}

@("SharedWork.end on the store's thread, with a call of one session waiting for it and a program of another going on, ends at once")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.store_thread : QueueStoreThread;
    import std.conv : to;
    import std.datetime.timezone : UTC;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.parallelism : TaskPool;
    import std.path : buildPath;
    import std.process : thisProcessID;

    static final class Sink : MessageSink
    {
        shared int sent;
        string last;

        void send(string message, const JSONValue request, bool answers)
        {
            import core.atomic : atomicOp;

            synchronized (this)
                last = message;
            atomicOp!"+="(sent, 1);
        }
    }

    const folder = buildPath(tempDir, "mcp_log_session_test_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    string text;
    foreach (i; 0 .. 100)
        text ~= "line " ~ i.to!string ~ "\n";
    const first = buildPath(folder, "first.log"), second = buildPath(folder, "second.log");
    write(first, text);
    write(second, text);

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto queue = new QueueStoreThread(30.seconds); // this thread is the store's
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto server = LogServer(ServerInfo("log-tracy", "1"), store, queue,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin), scans, "/home/u", UTC());
    server.findings = new Findings;
    auto work = new SharedWork(server);
    auto sink = new Sink, otherSink = new Sink;
    auto session = new LogSession(server, work, sink), other = new LogSession(server, work, otherSink);

    void pumpUntil(int sent)
    {
        const deadline = MonoTime.currTime + 3.seconds;
        while (atomicLoad(sink.sent) < sent && MonoTime.currTime < deadline)
        {
            queue.pump();
            store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
        assert(atomicLoad(sink.sent) >= sent);
    }

    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    other.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",
        "arguments": {"name": "q", "goal": "the lines"}}}`);
    pumpUntil(2);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",
        "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(first) ~ `);"}}}`);
    pumpUntil(3);
    string opened;
    synchronized (sink)
        opened = sink.last;
    import std.json : parseJSON;

    const log = parseJSON(opened)["result"]["structuredContent"]["logId"].integer.to!string;

    // The turn of the scans taken: the program waits for it
    shared bool holding, released;
    auto holder = new Thread({
        scans.runTurn((TaskPool pool) {
            atomicStore(holding, true);
            while (!atomicLoad(released))
                Thread.sleep(1.msecs);
        });
    });
    holder.start();
    scope (exit)
    {
        atomicStore(released, true);
        holder.join();
    }
    while (!atomicLoad(holding))
        Thread.sleep(1.msecs);
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "run_script",
        "arguments": {"investigation": "q", "script": "return openLogById(` ~ log ~ `).records().where(text(re(\"line\"))).count();"}}}`);
    foreach (_; 0 .. 50) // the program leases its records on the store's thread
    {
        queue.pump();
        Thread.sleep(1.msecs);
    }
    // A call of the other session, of the log of the first, waiting for the store's thread, which doesn't pump any more
    other.receive(`{"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "add_finding",
        "arguments": {"logId": ` ~ log ~ `, "records": "1", "comment": "a line"}}}`);
    Thread.sleep(20.msecs);
    assert(atomicLoad(sink.sent) == 3 && atomicLoad(otherSink.sent) == 1, "the program and add_finding wait");

    const started = MonoTime.currTime;
    work.end({ session.end(); other.end(); }); // on the store's thread, nothing pumped
    assert(MonoTime.currTime - started < 2.seconds, "ended at once");
    assert(store.length == 0, "the logs of the work let go");
    assert(!atomicLoad(released), "the other scan still runs: the program left the queue");
}

@("newLogServer: the name, version and instructions, the home folder and the zone of this machine")
unittest
{
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.store_thread : DirectStoreThread;
    import std.algorithm.searching : canFind;
    import std.datetime.timezone : LocalTime;
    import std.process : environment;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto server = newLogServer(new DocumentStore, new DirectStoreThread,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) null, scans, "1.2.3");
    assert(server.info.name == "log-tracy" && server.info.version_ == "1.2.3");
    assert(server.info.instructions.canFind("openLog") && server.info.instructions.canFind("add_finding")
        && server.info.instructions.canFind("the user's tabs") && server.info.instructions.canFind("run_script")
        && server.info.instructions.canFind("create_investigation"));
    assert(server.info.instructions.canFind("shared by every client of the server"), "said once for all the tools");
    foreach (tool; ["list_investigations", "close_investigation", "close_log", "list_tabs", "list_findings", "log.attachments()",
            "log.openAttachment"])
        assert(server.info.instructions.canFind(tool), "the tools that stay: " ~ tool);
    assert(!server.info.instructions.canFind("list_attachments") && !server.info.instructions.canFind("save_attachment"),
        "the files sent in a log are read by programs");
    assert(server.attachmentsRoot.length, "its sessions open attachments");
    assert(server.findings !is null, "findings of its own: the window gives those it keeps");
    foreach (going; ["read_records", "get_columns", "count_by", "top_messages", "time_range", "search finds",
            "call it again"])
        assert(!server.info.instructions.canFind(going), "records are read by programs alone: " ~ going);
    version (Windows)
        assert(server.home == environment.get("USERPROFILE", ""));
    else
        assert(server.home == environment.get("HOME", ""));
    assert(server.zone is LocalTime() && server.scans is scans && server.open !is null);
}

@("LogSession: its tools are those over the logs, the attachments, the findings, run_script and its investigations")
unittest
{
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.store_thread : DirectStoreThread;
    import std.algorithm.iteration : map;
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.conv : to;
    import std.datetime.timezone : UTC;
    import std.json : parseJSON;

    static final class Sink : MessageSink
    {
        string[] sent;

        void send(string message, const JSONValue request, bool answers)
        {
            synchronized (this)
                sent ~= message;
        }
    }

    auto store = new DocumentStore;
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto server = LogServer(ServerInfo("log-tracy", "1"), store, new DirectStoreThread,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) null, scans, "/home/u", UTC());
    server.findings = new Findings;
    auto work = new SharedWork(server);
    auto sink = new Sink;
    auto session = new LogSession(server, work, sink);
    scope (exit)
        work.end(&session.end);
    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}`);
    string listed;
    synchronized (sink)
        listed = sink.sent[$ - 1];
    auto names = parseJSON(listed)["result"]["tools"].array.map!(t => t["name"].str).array.sort.array;
    assert(names == ["add_finding", "close_investigation", "close_log", "create_investigation", "list_findings",
        "list_investigations", "list_tabs", "remove_finding", "run_script"], names.to!string);
}

@("LogSession: its status names the client of a request of the new era, without initialize")
unittest
{
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.session_status : SessionStatus;
    import mcp.store_thread : DirectStoreThread;
    import std.datetime.systime : Clock;
    import std.datetime.timezone : UTC;

    static final class Sink : MessageSink
    {
        void send(string message, const JSONValue request, bool answers)
        {
        }
    }

    auto store = new DocumentStore;
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto server = LogServer(ServerInfo("log-tracy", "1"), store, new DirectStoreThread,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) null, scans, "/home/u", UTC());
    server.findings = new Findings;
    auto work = new SharedWork(server);
    auto status = new SessionStatus(1, Clock.currTime, () nothrow {});
    auto session = new LogSession(server, work, new Sink, (void delegate() call) { call(); }, status);
    scope (exit)
        work.end(&session.end);
    session.receive(`{"jsonrpc": "2.0", "id": "server-discover-probe-1", "method": "server/discover", "params": {"_meta": {`
        ~ `"io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {},`
        ~ ` "io.modelcontextprotocol/clientInfo": {"name": "claude-code", "version": "2.1.345"}}}}`);
    assert(status.summary.client == "claude-code" && status.summary.clientVersion == "2.1.345", status.summary.client);
}

@("LogSession: its status follows its client and calls; the logs held and the findings are of the server")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.session_status : SessionLog, SessionStatus;
    import mcp.store_thread : DirectStoreThread;
    import std.conv : to;
    import std.datetime.systime : Clock;
    import std.datetime.timezone : UTC;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.process : thisProcessID;

    static final class Sink : MessageSink
    {
        string[] sent;

        void send(string message, const JSONValue request, bool answers)
        {
            synchronized (this)
                sent ~= message;
        }
    }

    const folder = buildPath(tempDir, "mcp_log_session_status_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.log");
    write(path, "one\ntwo\nthree\n");

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    LogDocument opened; // the log the session opens, to wait for its load
    auto server = LogServer(ServerInfo("log-tracy", "1"), store, new DirectStoreThread,
        (string p, FormatChoice c, ChoiceOrigin o) { opened = new LogDocument(p, c, o); return cast(Document) opened; }, scans,
        "/home/u", UTC());
    server.findings = new Findings;
    int told, heldChanged;
    auto work = new SharedWork(server, () nothrow { ++heldChanged; });
    auto status = new SessionStatus(1, Clock.currTime, () nothrow { ++told; });
    auto sink = new Sink;
    // Calls on this thread: the status sees each start and its answer
    auto session = new LogSession(server, work, sink, (void delegate() call) { call(); }, status);
    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18",`
        ~ ` "clientInfo": {"name": "claude-code", "version": "2.1"}}}`);
    assert(status.summary.client == "claude-code" && status.summary.clientVersion == "2.1");

    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",`
        ~ ` "arguments": {"name": "q", "goal": "the lines"}}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",`
        ~ ` "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(path) ~ `);"}}}`);
    const log = parseJSON(sink.sent[$ - 1])["result"]["structuredContent"]["logId"].integer;
    assert(work.heldLogs == [SessionLog(cast(uint) log, path, [work.investigations.idOf("q")])] && heldChanged > 0,
        "the log held by its investigation, told");
    assert(status.summary.calls == 0, "answered: no call runs");

    // A finding is of records loaded: under load the three lines may not be yet
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs, seconds;

        const deadline = MonoTime.currTime + 3.seconds;
        while (!opened.state.loaded && MonoTime.currTime < deadline)
        {
            store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
        assert(opened.state.loaded);
    }
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "add_finding",`
        ~ ` "arguments": {"logId": ` ~ log.to!string ~ `, "records": "0", "comment": "the first"}}}`);
    const findings = server.findings.list;
    assert(findings.length == 1 && findings[0].comment == "the first" && findings[0].log.path == path, sink.sent[$ - 1]);
    session.receive(`{"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "close_investigation",`
        ~ ` "arguments": {"name": "q"}}}`);
    assert(work.heldLogs.length == 0, "let go with its investigation");
    assert(server.findings.list.length == 1, "a finding outlives its log");
    const journal = work.journal.entries;
    assert(journal.length == 4 && journal[0].client == "claude-code 2.1" && journal[1].tool == "run_script" && journal[1].code.canFind(`openLog`)
        && !journal[1].arguments.canFind("script=")
        && journal[2].tool == "add_finding" && journal[3].tool == "close_investigation", "the journal of the calls");
    assert(journal[0].investigation == "q" && journal[1].investigation == "q" && journal[2].investigation.length == 0 && journal[3].investigation == "q"
        && !journal[1].arguments.canFind("investigation=") && journal[0].arguments == `goal="the lines"`,
        "the calls of the investigation named apart: " ~ journal[1].arguments);
    import mcp.call_journal : CallState, InvestigationStep;

    assert(journal[0].investigationStep == InvestigationStep.opens && journal[1].investigationStep == InvestigationStep.none
        && journal[3].investigationStep == InvestigationStep.closes, "what each did to its investigation");

    assert(journal[3].state == CallState.done);
    assert(told > 0);
    work.end(&session.end);
}

@("LogSession: sessions share the investigations and the findings; one ends closing those it called last, not another's")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.store_thread : DirectStoreThread;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.conv : to;
    import std.datetime.timezone : UTC;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.process : thisProcessID;

    static final class Sink : MessageSink
    {
        string last;

        void send(string message, const JSONValue request, bool answers)
        {
            synchronized (this)
                last = message;
        }
    }

    const folder = buildPath(tempDir, "mcp_log_session_shared_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.log");
    write(path, "one\ntwo\nthree\n");

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto server = LogServer(ServerInfo("log-tracy", "1"), store, new DirectStoreThread,
        (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o), scans, "/home/u", UTC());
    server.findings = new Findings;
    auto work = new SharedWork(server);
    scope (exit)
        work.end({});
    LogSession[] sessions;
    Sink[] sinks;
    int ids;
    foreach (client; ["codex", "claude-code"])
    {
        sinks ~= new Sink;
        sessions ~= new LogSession(server, work, sinks[$ - 1], (void delegate() call) { call(); });
        sessions[$ - 1].receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion":`
            ~ ` "2025-06-18", "clientInfo": {"name": "` ~ client ~ `", "version": "1"}}}`);
    }
    JSONValue call(size_t session, string tool, string arguments)
    {
        sessions[session].receive(`{"jsonrpc": "2.0", "id": ` ~ (++ids).to!string ~ `, "method": "tools/call",`
            ~ ` "params": {"name": "` ~ tool ~ `", "arguments": ` ~ arguments ~ `}}`);
        return parseJSON(sinks[session].last)["result"];
    }
    string[] named()
    {
        return work.investigations.list.map!(i => i.name).array;
    }

    call(0, "create_investigation", `{"name": "boot", "goal": "the restarts"}`);
    call(0, "create_investigation", `{"name": "net", "goal": "the drops"}`);
    call(1, "create_investigation", `{"name": "disk", "goal": "the writes"}`);
    const log = call(0, "run_script", `{"investigation": "boot", "script": "return openLog(` ~ scriptStringInJson(path)
        ~ `);"}`)["structuredContent"]["logId"].integer;
    call(1, "run_script", `{"investigation": "net", "script": "return 1;"}`); // the other session goes on with it
    const listed = call(1, "list_investigations", `{}`);
    assert("isError" !in listed.object && named() == ["boot", "net", "disk"], listed.toString);
    assert(work.investigations.list[1].lastCaller.client.name == "claude-code", "who called it last");

    call(0, "add_finding", `{"logId": ` ~ log.to!string ~ `, "records": "1", "comment": "two", "investigation": "boot"}`);
    const found = call(1, "list_findings", `{}`);
    assert(found["structuredContent"]["findings"].array.length == 1, "the finding of one session is the other's too");

    sessions[0].end();
    assert(named() == ["net", "disk"], "the one it called last closed: " ~ named().to!string);
    assert(work.heldLogs.length == 0 && store.length == 0, "its log let go with it");
    const missing = call(1, "run_script", `{"investigation": "boot", "script": "return 1;"}`);
    assert(missing["isError"].boolean, "closed for the other session too");
    assert(log > 0);
    sessions[1].end();
    assert(named().length == 0, "the rest as the other ends");
}

@("LogSession.end while a call of another session holds the logs, waiting for the store's thread: ends once it is served")
unittest
{
    import mcp.tool_testing : scriptStringInJson;
    import core.atomic : atomicLoad, atomicOp;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.store_thread : QueueStoreThread;
    import std.conv : to;
    import std.datetime.timezone : UTC;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.json : parseJSON;
    import std.path : buildPath;
    import std.process : thisProcessID;

    static final class Sink : MessageSink
    {
        shared int sent;
        string last;

        void send(string message, const JSONValue request, bool answers)
        {
            synchronized (this)
                last = message;
            atomicOp!"+="(sent, 1);
        }
    }

    const folder = buildPath(tempDir, "mcp_log_session_lock_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.log");
    write(path, "one\ntwo\nthree\n");

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto queue = new QueueStoreThread(30.seconds); // this thread is the store's
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto server = LogServer(ServerInfo("log-tracy", "1"), store, queue,
        (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o), scans, "/home/u", UTC());
    server.findings = new Findings;
    auto work = new SharedWork(server);
    auto sink = new Sink, otherSink = new Sink;
    auto session = new LogSession(server, work, sink), other = new LogSession(server, work, otherSink);
    scope (exit)
        work.end({ other.end(); });

    void pumpWhile(scope bool delegate() going)
    {
        const deadline = MonoTime.currTime + 3.seconds;
        while (going() && MonoTime.currTime < deadline)
        {
            queue.pump();
            store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
        assert(!going(), "served");
    }

    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    other.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "create_investigation",
        "arguments": {"name": "q", "goal": "the lines"}}}`);
    pumpWhile(() => atomicLoad(sink.sent) < 2); // each call on a thread of its own: one after the other
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "run_script",
        "arguments": {"investigation": "q", "script": "return openLog(` ~ scriptStringInJson(path) ~ `);"}}}`);
    pumpWhile(() => atomicLoad(sink.sent) < 3);
    string opened;
    synchronized (sink)
        opened = sink.last;
    const log = parseJSON(opened)["result"]["structuredContent"]["logId"].integer.to!string;

    // The other session reads the log under the lock of the logs, waiting for the store's thread, not pumped now
    other.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "add_finding",
        "arguments": {"logId": ` ~ log ~ `, "records": "1", "comment": "a line"}}}`);
    Thread.sleep(20.msecs);
    assert(atomicLoad(otherSink.sent) == 1, "add_finding waits");
    auto ending = new Thread({ session.end(); }); // as the user or the transport ends it: not on the store's thread
    ending.start();
    Thread.sleep(20.msecs);
    assert(ending.isRunning, "closing its investigation waits for the lock of the logs");

    pumpWhile(() => ending.isRunning || atomicLoad(otherSink.sent) < 2);
    ending.join();
    string added;
    synchronized (otherSink)
        added = otherSink.last;
    assert("isError" !in parseJSON(added)["result"].object && server.findings.list.length == 1, added);
    assert(work.investigations.list.length == 0 && store.length == 0, "its investigation closed, its log let go");
}
