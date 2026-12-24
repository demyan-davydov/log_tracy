//! McpControl: what the session of the window (ui/app_session) asks of the MCP server of the window: apply the settings
//! saved, tell its state, its investigations, their results, its findings and journal, close an investigation, tell a file
//! it removes at the exit, check a port, give the commands that connect a client, share the state of the app with the AI clients (on from the start:
//! docs/backlog.md, «MCP: шеринг состояния программы»; docs/stories/mcp.md, «Этапы 8–11»). WindowMcpHost
//! (ui/mcp_window), the only one that knows the server itself, its threads and sessions, does it; app.d gives it to the
//! session. Values alone pass here, never JSON (ui/mcp_json writes it).
//! Whose type a value is of: what the session reads or makes is a type of the window (McpServerState, McpFinding, McpTab,
//! McpSelection), so its code knows nothing of the MCP core; what it only hands on to ui/mcp_json is a record of the
//! core as it is (CallEntry, InvestigationResult): no copy of it here. What WindowMcpHost puts together for it is a type
//! of the window again: of several records (McpInvestigations), a record with names for its ids (McpHeldLog), or what the
//! core has no word for (ConnectCommands).
module ui.mcp_control;

import log_core.log_format : FormatChoice;
import log_core.rule_filter : FilterSet;
import log_core.search_filter : SearchChip;
import mcp.call_journal : CallEntry;
import mcp.closed_names : ClosedName;
import mcp.investigation_costs : InvestigationCost;
import mcp.investigation_id : InvestigationId;
import mcp.investigation_info : InvestigationInfo;
import mcp.investigation_results : InvestigationResult;
import mcp.work_journal : ClientSeen;
import ui.app_settings : McpSettings;
import ui.connect_commands : ConnectCommands;
import utils.file_stamp : FileStamp;
import utils.interval_set : Interval;
import std.datetime.systime : SysTime;
import utils.tr_text : TrText;

//! A finding of the MCP server, of any client: records of one reading of a file (or of a stream), with the model's comment
struct McpFinding
{
    uint id;
    string path; /// of the file its numbers are of
    FormatChoice choice; /// the format they are of
    FileStamp stamp; /// of the file when the server opened it, or found it read anew (LogInfo.stamp)
    const(Interval)[] records; /// ascending, disjoint
    size_t count; /// of the records
    string comment;
    uint log; /// the id of its document when it was added
    uint generation; /// of the document then (DocumentStore.generation)
    string investigation; /// the name of the investigation it is of; empty: none given
    string addedBy; /// the client that added it (caller.clientText); empty: unnamed
    SysTime added;
}

//! The records selected in the tables of a tab, a part of them: the first so many intervals
//! (the window's own copy of mcp/app_state SharedSelection, as the session makes it: ui/mcp_window turns one into the
//! other)
struct McpSelection
{
    const(Interval)[] intervals; /// ascending
    bool hasMore; /// records after them are selected too: those intervals were not walked
    size_t count; /// of the records selected (the rows not walked each counted as one)
    bool hasCurrent; /// a row of its tables is current: the one the user picked last
    size_t current; /// its record
}

//! The server of the window as it is now
struct McpServerState
{
    bool enabled; /// it is on, as applied last: serving, or `failure` says why not
    bool running; /// it serves
    ushort port; /// it serves on; else the one of the settings
    size_t sessions; /// open now
    TrText failure; /// why it doesn't serve though on; empty: it does, or is off
    bool sharing; /// the user shares the state of the app with the AI clients
}

//! A log the investigations of the server hold
struct McpHeldLog
{
    uint id;
    string path;
    const(string)[] investigations; /// the names of those that hold it
}

//! The investigations of the server that runs, those closed since it started and who called it: records of the core
struct McpInvestigations
{
    const(InvestigationInfo)[] open; /// as created
    const(InvestigationInfo)[] closing; /// closed, a program of each runs still
    const(ClosedName)[] closed; /// the oldest first
    const(ClientSeen)[] clients; /// that called within the last hour, the latest first
    /// What the calls of each came to, open, closing or closed; none of it: no call of it ended yet
    InvestigationCost[InvestigationId] costs;
}

//! A tab of the window, as the user shares it with the AI clients
struct McpTab
{
    uint id; /// of its document
    string path;
    bool active; /// the tab shown
    const(FilterSet)[] filters;
    const(SearchChip)[] search; /// the chips of its search; none: no search
    McpSelection selection; /// the first part of the records selected in its tables, as tabs() was asked
}

//! @brief The tabs of the window, for the AI clients the user shares them with
interface McpTabs
{
    //! @returns the tabs, in their order. On the window's thread, short
    //! @param selected - with the first `selected` intervals of the records selected in each (McpTab.selection); 0:
    //!   none
    McpTab[] tabs(size_t selected);

    //! @brief The records selected in the tab of the document `id`, `max` intervals at most (mcp/app_state
    //!   AppState.selection)
    //! @returns false if there is no such tab
    bool selection(uint id, size_t max, out McpSelection part);
}

//! @brief The MCP server of the window as the session sees it. On the window's thread
interface McpControl
{
    //! @brief Serves as `settings` say: started, stopped or restarted if whether it is on,
    //! its port or its token changed; the agent pool changed without a restart. Its token is
    //! there when it is on (ensureMcpToken)
    void apply(in McpSettings settings);

    //! @returns whether it is on, serving, on which port, or why not
    McpServerState state();

    //! @returns why the server can't listen on `port` ("" text if it can): a port below 1024,
    //!   one another program has; the port it serves on now is fine
    TrText checkPort(ushort port);

    //! @returns the commands that add the server to each AI client, with `port` and `token` (as the Settings dialog
    //!   shows them, saved or not)
    ConnectCommands commandsFor(ushort port, string token);

    //! @returns whether the file `path` is a copy of a file sent in a log, which the Log Tracy that wrote it for its
    //!   server, this one or another running, removes at its exit; told whether the server serves or not
    bool removedAtExit(string path);

    //! @returns the logs the investigations of the server hold, of every session; none while it doesn't serve
    McpHeldLog[] heldLogs();

    //! @returns the investigations of the server running, those closed in this start of it, the clients of the last
    //!   hour; all empty while it doesn't serve
    McpInvestigations investigations();

    //! @brief Closes the investigation `name` as the user asks: its programs stop, the model is told so when it calls
    //!   (docs/stories/mcp-stateless.md, 5d, А). Apart: it says so once closed
    //! @returns false while it doesn't serve
    bool closeInvestigation(string name);

    //! @returns the findings of the server, of every session, in the order they were added; those of the servers
    //!   before a restart too
    McpFinding[] findings();

    //! @returns the results of the investigations of the server, those of the servers before a restart too, the one set
    //!   the longest ago first
    InvestigationResult[] results();

    //! @returns the revision of results(): another once they changed, so the page asks for them only
    //!   then; 0: none was set since Log Tracy started
    ulong resultsRevision();

    //! @returns the last calls of every client of the server since it started, the oldest first; none while it doesn't
    //!   serve
    CallEntry[] journal();

    //! @returns the revision of journal(): another once it changed (WorkJournal.revision), so the
    //!   page asks for the journal only then; 0 while no server runs
    ulong journalRevision();

    //! @returns true if the state, the investigations, the journal or the logs held changed since the last call: from any
    //!   thread it is only marked, the window asks on its own
    bool takeChanged();

    //! @brief The AI clients see the state of the app (the tabs of `tabs`) while `on`. Turned
    //! off, the logs the investigations hold stay theirs, those of tabs too. On from the start, never saved; nothing in the window
    //! turns it off any more (docs/backlog.md, «MCP: шеринг состояния программы»)
    void share(bool on);

    //! @brief Where the tabs shared come from
    void shareFrom(McpTabs tabs);
}
