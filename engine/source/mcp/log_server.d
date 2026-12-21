//! LogServer: what the owner gives an MCP server over the logs (made by newLogServer as it runs on this machine) and the
//! instructions the server gives the model of its tools. LogSession serves over it, SharedWork shares its work among
//! the sessions of one start.
module mcp.log_server;

import domain.document_store : DocumentStore;
import mcp.agent_scans : AgentScans;
import mcp.app_state : AppState;
import mcp.tool_texts : toolText;
import mcp.findings : Findings;
import mcp.investigation_results : InvestigationResults;
import mcp.logs : OpenDocument;
import mcp.mcp_tasks : TaskSettings;
import mcp.tools.run_script : ScriptSettings;
import mcp.session : ServerInfo;
import mcp.store_thread : StoreThread;
import std.datetime.timezone : TimeZone;

//! What the owner gives a server over the logs, the same for every start of it: what it serves over (the store, its
//! thread, how a log opens, the scans), how it answers (the home folder, the time zone, the settings of the programs
//! and of the tasks of MCP), the findings and the results of the investigations, which outlive a restart of the server
//! in the window. What one start of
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
    InvestigationResults results; // of the investigations of every start: the owner's, as the findings; never null once served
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
    server.results = new InvestigationResults;
    return server;
}

//! What the server tells the model of its tools: in the answer to `initialize` and to `server/discover`
enum string serverInstructions = toolText!"instructions";

@("newLogServer: the name, version and instructions, the home folder and the zone of this machine")
unittest
{
    import domain.document : Document;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.store_thread : DirectStoreThread;
    import std.algorithm.searching : canFind;
    import std.conv : to;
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
    assert(!server.info.instructions.canFind("session"), "the investigations, not a session, keep the work: a client "
        ~ "of revision 2026-07-28 has none");
    foreach (tool; ["list_investigations", "close_investigation", "close_log", "list_tabs", "list_findings", "log.attachments()",
            "log.openAttachment", "describe_script_api", "set_investigation_result"])
        assert(server.info.instructions.canFind(tool), "the tools that stay: " ~ tool);
    assert(!server.info.instructions.canFind("list_attachments") && !server.info.instructions.canFind("save_attachment"),
        "the files sent in a log are read by programs");
    // Bytes, stricter than characters: a client cut them past 2048 a while, as descriptions (docs/stories/script-api.md)
    assert(server.info.instructions.length <= 2048, server.info.instructions.length.to!string);
    assert(server.attachmentsRoot.length, "its sessions open attachments");
    assert(server.findings !is null, "findings of its own: the window gives those it keeps");
    assert(server.results !is null, "results too");
    foreach (going; ["read_records", "get_columns", "count_by", "top_messages", "time_range", "search finds",
            "call it again"])
        assert(!server.info.instructions.canFind(going), "records are read by programs alone: " ~ going);
    version (Windows)
        assert(server.home == environment.get("USERPROFILE", ""));
    else
        assert(server.home == environment.get("HOME", ""));
    assert(server.zone is LocalTime() && server.scans is scans && server.open !is null);
}
