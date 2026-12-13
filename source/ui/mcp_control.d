//! McpControl: what the session of the window (ui/app_session) asks of the MCP server of the
//! window, without knowing the MCP core: apply the settings saved, tell its state and its
//! sessions, the findings and the journal of a session, end or forget a session, check a port,
//! give the commands that connect a client, share the state of the app with the AI clients as
//! the user allows (docs/stories/mcp.md, «Этапы 8–11»). WindowMcpHost
//! (ui/mcp_window) does it; app.d gives it to the session.
module ui.mcp_control;

import log_core.log_format : FormatChoice;
import log_core.rule_filter : FilterSet;
import log_core.search_filter : SearchChip;
import ui.app_settings : McpSettings;
import utils.file_stamp : FileStamp;
import utils.interval_set : Interval;
import utils.ui_text : UiText;

//! A finding of an AI session: records of one reading of a file (or of a stream), with the model's comment
struct McpFinding
{
    uint id;
    string path; /// of the file its numbers are of
    FormatChoice choice; /// the format they are of
    FileStamp stamp; /// of the file when they were taken
    const(Interval)[] records; /// ascending, disjoint
    size_t count; /// of the records
    string comment;
    uint log; /// the id of its document when it was added
    uint generation; /// of the document then (DocumentStore.generation)
}

//! The records selected in the tables of a tab, a part of them: the first so many intervals
//! (the window's own copy of mcp/app_state SharedSelection, so that only ui/mcp_window knows the MCP core: it turns
//! one into the other)
struct McpSelection
{
    const(Interval)[] intervals; /// ascending
    bool hasMore; /// records after them are selected too: those intervals were not walked
    size_t count; /// of the records selected (the rows not walked each counted as one)
    bool hasCurrent; /// a row of its tables is current: the one the user picked last
    size_t current; /// its record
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

    //! @returns {"enabled", "running", "port", "sessions", "error", "sharing"}: whether it is on,
    //!   serving, on which port, how many sessions are open, why it doesn't serve ("" if it does
    //!   or is off), translated by `translate`, whether the user shares the state of the app
    string stateJson(scope string delegate(const UiText) translate);

    //! @returns why the server can't listen on `port` ("" text if it can): a port below 1024,
    //!   one another program has; the port it serves on now is fine
    UiText checkPort(ushort port);

    //! @returns {"stdio", "http"}: the commands that add the server to Claude Code, with
    //!   `port` and `token` (as the Settings dialog shows them, saved or not)
    string connectJson(ushort port, string token);

    //! @returns the sessions, in the order they started, ended ones too until forgotten (of
    //!   servers before a restart too): [{"number", "client", "clientVersion", "started" (ms
    //!   since 1970), "calls", "end" ("none", "client", "idle", "user", "server")}]
    string sessionsJson();

    //! @returns the logs the investigations of the server hold, of every session: [{"id", "path"}]; none while it
    //!   doesn't serve
    string heldLogsJson();

    //! @returns the findings of the server, of every session, in the order they were added; those of the servers
    //!   before a restart too
    McpFinding[] findings();

    //! @returns the last calls of the session `number`, the oldest first: [{"id", "tool", "investigation" (the name of
    //!   the investigation of run_script it is of, "" if none), "investigationStep" (what it did to its investigation
    //!   once its tool ran without an error, answered or cancelled: "opens", "closes", else "none"), "arguments"
    //!   (short, without the investigation and the code), "code" (what it ran: Tool.codeArgument, up to maxCode of
    //!   mcp.call_journal, 16 KB, cut past it with "…"; "" if none), "started" (ms since 1970), "took" (ms), "state"
    //!   ("running", "done", "failed", "cancelled"), "error"}]; "[]" if there is no such session
    string journalJson(uint number);

    //! @brief Ends the session `number` (it says so once it ended)
    //! @returns false if no such session goes on
    bool endSession(uint number);

    //! @brief Forgets the session `number` that ended
    //! @returns false if there is no such session, or it goes on
    bool forgetSession(uint number);

    //! @returns true if the state or the sessions changed since the last call: from any
    //!   thread it is only marked, the window asks on its own
    bool takeChanged();

    //! @brief The AI clients see the state of the app (the tabs of `tabs`) while `on`; turned
    //! off, their sessions let the logs of the tabs go. Off at the start: never saved
    void share(bool on);

    //! @brief Where the tabs shared come from
    void shareFrom(McpTabs tabs);
}
