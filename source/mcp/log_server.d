//! LogServer: what the owner gives an MCP server over the logs (made by newLogServer as it runs on this machine) and the
//! instructions the server gives the model of its tools. LogSession serves over it, SharedWork shares its work among
//! the sessions of one start.
module mcp.log_server;

import domain.document_store : DocumentStore;
import mcp.agent_scans : AgentScans;
import mcp.app_state : AppState;
import mcp.findings : Findings;
import mcp.logs : OpenDocument;
import mcp.mcp_tasks : TaskSettings;
import mcp.run_script : ScriptSettings;
import mcp.session : ServerInfo;
import mcp.store_thread : StoreThread;
import std.datetime.timezone : TimeZone;

//! What the owner gives a server over the logs, the same for every start of it: what it serves over (the store, its
//! thread, how a log opens, the scans), how it answers (the home folder, the time zone, the settings of the programs
//! and of the tasks of MCP) and the findings, which outlive a restart of the server in the window. What one start of
//! the server shares among its sessions is SharedWork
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
    Findings findings; // of every session of every start: the owner's, the window's over a restart of its server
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

//! What the server tells the model of its tools: in the answer to `initialize` and to `server/discover`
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
    ~ "programs in it. A program's answer stays in the conversation and is read again at every later step: if your "
    ~ "client can start subagents, hand the questions of a long investigation to them, one question each with the "
    ~ "name of the investigation and the log's number (they share this server: the log is open for them too), and "
    ~ "keep their conclusions and add_finding to yourself. To find what went wrong: errors that run at a steady rate through the whole log are "
    ~ "mostly its background, and a message is no fault because of its level or its words. Look for what changes: a "
    ~ "message or a program that starts, stops or grows at some point, a program that goes silent, a request with "
    ~ "no answer, a value that drifts; then check the records after it for its consequences. A log may have no "
    ~ "problem at all.";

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
    assert(server.info.instructions.canFind("subagents"), "a long investigation handed out in questions: the "
        ~ "context of the conversation grows by conclusions, not by every answer");
    assert(!server.info.instructions.canFind("session"), "the investigations, not a session, keep the work: a client "
        ~ "of revision 2026-07-28 has none");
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
