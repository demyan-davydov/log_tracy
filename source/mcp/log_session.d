//! LogSession: one MCP session over the logs, made whole: its protocol (McpSession), its
//! logs (SessionLogs), its background jobs (Jobs), its findings (Findings) and the tools
//! over them, what the user sees of it (SessionStatus: kept up to date here, from the threads
//! of its calls), and the one place that ends them in order (docs/stories/mcp.md, «Потоки:
//! правила»). Whoever owns a connection (the window, an adapter of a transport) makes one
//! per connection and ends it.
module mcp.log_session;

import domain.document_store : DocumentStore;
import mcp.agent_scans : AgentScans;
import mcp.app_state : AppState;
import mcp.findings : Finding, Findings;
import mcp.jobs : Jobs;
import mcp.logs : OpenDocument, SessionLogs;
import mcp.run_script : ScriptSettings;
import mcp.script_tasks : ScriptTasks;
import mcp.task_fields : TaskFields;
import mcp.counts : CountStates, maxGroupsDefault;
import mcp.store_thread : StoreThread;
import mcp.session : CallObserver, McpSession, MessageSink, ServerInfo, StartCall;
import mcp.session_status : SessionStatus;
import core.time : Duration, seconds;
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
    Duration wait = 20.seconds; // the longest a call waits for a scan: then it answers how far it has got
    size_t maxGroups = maxGroupsDefault; // of a count: more is an error that asks to narrow it
    Duration idle = 60.seconds; // a job of a session nobody asked for this long goes
    AppState state; // of the app, with the tabs of the window, while the user shares it; null: none
    ScriptSettings script; // what the programs of run_script run under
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
    return LogServer(ServerInfo("log-tracy", version_, serverInstructions), store, storeThread, open, scans, home,
        LocalTime());
}

//! What the server tells the model of its tools in `initialize`
enum string serverInstructions = "Log Tracy reads log files of any size (DLT, logcat, syslog, "
    ~ "plain text and others) without loading them into the conversation. Open a log by its absolute path "
    ~ "with open_log, then ask about it with run_script: a short program over the record sets of the logs reads, "
    ~ "finds, counts, groups and relates records by time, one program a question, everything it needs returned "
    ~ "at once. It runs in a task of the question (create_task; list_tasks, close_task): what its programs keep "
    ~ "is in the fields of the task. Record numbers are positions in the log, the same in every answer; give "
    ~ "them to the user as they are. Note what you find with add_finding: the user sees the findings in the "
    ~ "app, and list_findings recalls them later. list_attachments and save_attachment handle the files sent "
    ~ "inside a DLT log; close_log lets a log go. Once the user shares the state of the app, list_logs shows "
    ~ "the user's tabs too: their logs, filters, search and the records selected.";

//! @brief One session over the logs: give it the messages received (receive), end it once
//! the connection ends (end)
final class LogSession
{
    private McpSession _session;
    private SessionLogs _logs;
    private Jobs _jobs;
    private CountStates _counts; // what the counts that may go on leave for the next ones
    private Findings _findings;
    private TaskFields _fields; // of the tasks of run_script
    private ScriptTasks _tasks;
    private SessionStatus _status; // null: none kept
    private bool _clientTold; // to _status

    //! @param startCall - how a call of a tool runs apart; null: a thread of its own
    //! @param status - kept up to date with the session; null: none
    this(LogServer server, MessageSink sink, StartCall startCall = null, SessionStatus status = null)
    {
        import mcp.attachments : attachmentTools;
        import mcp.counts : countByTool, topMessagesTool;
        import mcp.findings : findingTools;
        import mcp.log_tools : logTools;
        import mcp.read_records : readRecordsTool;
        import mcp.run_script : runScriptTool, ScriptSession;
        import mcp.task_tools : taskTools;
        import mcp.search : searchTool;
        import mcp.time_range : timeRangeTool;

        _logs = new SessionLogs(server.store, server.storeThread, server.open, null, server.state);
        _jobs = new Jobs(server.scans, server.idle);
        _counts = new CountStates;
        _findings = new Findings;
        _fields = new TaskFields;
        _tasks = new ScriptTasks(_fields);
        _status = status;
        if (status !is null)
        {
            _logs.onChanged = (logs) nothrow {
                try
                    status.logs(logs);
                catch (Exception)
                {
                }
            };
            _findings.onChanged = (const(Finding)[] findings) nothrow {
                try
                    status.findings(findings);
                catch (Exception)
                {
                }
            };
            sink = new StatusSink(sink, this);
        }
        auto counts = _counts;
        auto tools = logTools(_logs, _jobs, server.home, (uint log) { counts.forget(log); })
            ~ readRecordsTool(_logs, server.zone)
            ~ searchTool(_logs, _jobs, server.zone, server.wait)
            ~ timeRangeTool(_logs, _jobs, server.zone, server.wait)
            ~ countByTool(_logs, _jobs, _counts, server.zone, server.wait, server.maxGroups)
            ~ topMessagesTool(_logs, _jobs, _counts, server.zone, server.wait, server.maxGroups)
            ~ attachmentTools(_logs, server.home) ~ findingTools(_logs, _findings)
            ~ runScriptTool(_logs, server.scans, server.zone, server.script, ScriptSession(_tasks, _fields), server.home) ~ taskTools(_logs, _tasks, _fields);
        _session = new McpSession(server.info, tools, sink, startCall,
            status !is null ? new StatusCalls(status) : null);
    }

    //! @brief Handles one message received; on one thread, in order
    void receive(const(char)[] message)
    {
        _session.receive(message);
    }

    // The calls of the session to its status: the text of the arguments is made on the
    // thread of the call
    private static final class StatusCalls : CallObserver
    {
        import mcp.call_journal : CallState;

        private SessionStatus _status;

        this(SessionStatus status)
        {
            _status = status;
        }

        void callStarted(string key, string tool, const JSONValue arguments)
        {
            import mcp.call_journal : argumentsText;

            _status.callStarted(key, tool, argumentsText(arguments));
        }

        void callEnded(string key, CallState state, string error)
        {
            _status.callEnded(key, state, error);
        }
    }

    // The sink of the session with its status kept: the client is told once `initialize` is
    // answered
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
            if (!_owner._clientTold && _owner._session !is null && _owner._session.initialized)
            {
                _owner._clientTold = true;
                const client = _owner._session.client;
                _owner._status.client(client.name, client.version_);
            }
        }
    }

    //! @brief Ends the session, in this order: the calls waiting for the store's thread are
    //! refused (this thread may be the store's: it can't run them while it waits for them);
    //! the calls are cancelled and waited for; the jobs are cancelled and waited for (their
    //! leases let go); what the counts left is let go (after the jobs: a count that goes leaves
    //! it); the logs are let go. Any thread, the store's too.
    void end()
    {
        _logs.refuse();
        _session.end();
        _jobs.end();
        _counts.clear();
        _logs.closeAll();
    }
}

@("LogSession: end on the store's thread, with a call waiting for it and a search going on, ends at once")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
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
        (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice), scans, "/home/u", UTC());
    auto sink = new Sink;
    auto session = new LogSession(server, sink);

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
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "open_log",
        "arguments": {"path": "` ~ first ~ `"}}}`);
    pumpUntil(2);
    string opened;
    synchronized (sink)
        opened = sink.last;
    import std.json : parseJSON;

    const log = parseJSON(opened)["result"]["structuredContent"]["log"].integer.to!string;

    // The turn of the scans taken: the search waits for it in a job, its call waits for the job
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
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "search",
        "arguments": {"log": ` ~ log ~ `, "regex": "line"}}}`);
    foreach (_; 0 .. 50) // the search leases its records on the store's thread
    {
        queue.pump();
        Thread.sleep(1.msecs);
    }
    // A call waiting for the store's thread, which doesn't pump any more
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "open_log",
        "arguments": {"path": "` ~ second ~ `"}}}`);
    Thread.sleep(20.msecs);
    assert(atomicLoad(sink.sent) == 2, "the search and the second open_log wait");

    const started = MonoTime.currTime;
    session.end(); // on the store's thread, nothing pumped
    assert(MonoTime.currTime - started < 2.seconds, "ended at once");
    assert(store.length == 0, "the logs of the session let go");
    assert(!atomicLoad(released), "the other scan still runs: the search left the queue");
}

@("newLogServer: the name, version and instructions, the home folder and the zone of this machine")
unittest
{
    import domain.document : Document;
    import log_core.log_format : FormatChoice;
    import mcp.store_thread : DirectStoreThread;
    import std.algorithm.searching : canFind;
    import std.datetime.timezone : LocalTime;
    import std.process : environment;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto server = newLogServer(new DocumentStore, new DirectStoreThread,
        (string path, FormatChoice choice) => cast(Document) null, scans, "1.2.3");
    assert(server.info.name == "log-tracy" && server.info.version_ == "1.2.3");
    assert(server.info.instructions.canFind("open_log") && server.info.instructions.canFind("add_finding")
        && server.info.instructions.canFind("the user's tabs") && server.info.instructions.canFind("run_script")
        && server.info.instructions.canFind("create_task"));
    foreach (tool; ["list_tasks", "close_task", "close_log", "list_attachments", "save_attachment", "list_findings"])
        assert(server.info.instructions.canFind(tool), "the tools that stay: " ~ tool);
    foreach (going; ["read_records", "get_columns", "count_by", "top_messages", "time_range", "search finds",
            "call it again"])
        assert(!server.info.instructions.canFind(going), "records are read by programs alone: " ~ going);
    version (Windows)
        assert(server.home == environment.get("USERPROFILE", ""));
    else
        assert(server.home == environment.get("HOME", ""));
    assert(server.zone is LocalTime() && server.scans is scans && server.open !is null);
}

@("LogSession: its tools are those over the logs, the counts, time_range, the attachments, the findings, run_script and its tasks")
unittest
{
    import domain.document : Document;
    import log_core.log_format : FormatChoice;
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
        (string path, FormatChoice choice) => cast(Document) null, scans, "/home/u", UTC());
    auto sink = new Sink;
    auto session = new LogSession(server, sink);
    scope (exit)
        session.end();
    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}`);
    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}`);
    string listed;
    synchronized (sink)
        listed = sink.sent[$ - 1];
    auto names = parseJSON(listed)["result"]["tools"].array.map!(t => t["name"].str).array.sort.array;
    assert(names == ["add_finding", "close_log", "close_task", "count_by", "create_task", "get_columns",
        "list_attachments", "list_findings", "list_logs", "list_tasks", "open_log", "read_records", "remove_finding",
        "run_script", "save_attachment", "search", "time_range", "top_messages"], names.to!string);
}

@("LogSession: its status follows it: the client, the logs it holds, its findings, the calls running")
unittest
{
    import domain.document : Document;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import mcp.session_status : SessionLog, SessionStatus;
    import mcp.store_thread : DirectStoreThread;
    import std.conv : to;
    import std.datetime.systime : Clock;
    import std.datetime.timezone : UTC;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.algorithm.searching : endsWith;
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
        (string p, FormatChoice c) { opened = new LogDocument(p, c); return cast(Document) opened; }, scans,
        "/home/u", UTC());
    int told;
    auto status = new SessionStatus(1, Clock.currTime, () nothrow { ++told; });
    auto sink = new Sink;
    // Calls on this thread: the status sees each start and its answer
    auto session = new LogSession(server, sink, (void delegate() call) { call(); }, status);
    session.receive(`{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18",`
        ~ ` "clientInfo": {"name": "claude-code", "version": "2.1"}}}`);
    assert(status.summary.client == "claude-code" && status.summary.clientVersion == "2.1");

    session.receive(`{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "open_log",`
        ~ ` "arguments": {"path": "` ~ path ~ `"}}}`);
    const log = parseJSON(sink.sent[$ - 1])["result"]["structuredContent"]["log"].integer;
    assert(status.summary.logs == [SessionLog(cast(uint) log, path)], "the log it holds");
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
    session.receive(`{"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "add_finding",`
        ~ ` "arguments": {"log": ` ~ log.to!string ~ `, "records": "0", "comment": "the first"}}}`);
    assert(status.summary.findings.length == 1 && status.summary.findings[0].comment == "the first"
        && status.summary.findings[0].log.path == path, sink.sent[$ - 1]);
    session.receive(`{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "close_log",`
        ~ ` "arguments": {"log": ` ~ log.to!string ~ `}}}`);
    assert(status.summary.logs.length == 0, "let go");
    assert(status.summary.findings.length == 1, "a finding outlives its log");
    const journal = status.summary.journal;
    assert(journal.length == 3 && journal[0].tool == "open_log" && journal[0].arguments.endsWith(`a.log"`)
        && journal[1].tool == "add_finding" && journal[2].tool == "close_log", "the journal of the calls");
    import mcp.call_journal : CallState;

    assert(journal[2].state == CallState.done);
    assert(told > 0);
    session.end();
}
