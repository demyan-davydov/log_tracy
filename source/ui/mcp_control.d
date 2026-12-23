//! McpControl: what the session of the window (ui/app_session) asks of the MCP server of the
//! window, without knowing the MCP core: apply the settings saved, tell its state, its investigations, their results, its findings and
//! journal, close an investigation, check a port,
//! give the commands that connect a client, share the state of the app with the AI clients (on from the start:
//! docs/backlog.md, «MCP: шеринг состояния программы»; docs/stories/mcp.md, «Этапы 8–11»). WindowMcpHost
//! (ui/mcp_window) does it; app.d gives it to the session.
module ui.mcp_control;

import log_core.log_format : FormatChoice;
import log_core.rule_filter : FilterSet;
import log_core.search_filter : SearchChip;
import ui.app_settings : McpSettings;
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
    FileStamp stamp; /// of the file when they were taken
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
    string stateJson(scope string delegate(const TrText) translate);

    //! @returns why the server can't listen on `port` ("" text if it can): a port below 1024,
    //!   one another program has; the port it serves on now is fine
    TrText checkPort(ushort port);

    //! @returns {"stdio", "http"}: the commands that add the server to Claude Code, with
    //!   `port` and `token` (as the Settings dialog shows them, saved or not)
    string connectJson(ushort port, string token);

    //! @returns the logs the investigations of the server hold, of every session: [{"id", "path", "name" (as a tab names
    //!   it: sourceDisplayName), "investigations" (the names of those that hold it)}]; none while it doesn't serve
    string heldLogsJson();

    //! @returns the investigations of the server running: {"investigations": [{"name", "goal", "created", "lastCallBy"
    //!   (caller.clientText of the client that called it last, "" if unnamed), "lastCallAt", "running" (its
    //!   programs running now), "closing" (closed, a program of it runs still)}], "closed": [{"name", "goal", "by"
    //!   ("model", "idle", "sessionEnded", "user"), "when", "lastCallBy", "lastCallAt"}] (the names closed in this start of the server, the oldest
    //!   first), "clients": [{"client", "lastCall"}] (those that called within the last hour, the latest first)}; the
    //!   times in ms since 1970; all empty while it doesn't serve. An investigation open or closed, once a call of it
    //!   ended, has "totals": {"spent" (ms from the start of its first call to the end of its latest), "busy" (ms while
    //!   any of its calls ran), "characters" (the model wrote and read: mcp/call_size)} (mcp/investigation_costs)
    string investigationsJson();

    //! @brief Closes the investigation `name` as the user asks: its programs stop, the model is told so when it calls
    //!   (docs/stories/mcp-stateless.md, 5d, А). Apart: it says so once closed
    //! @returns false while it doesn't serve
    bool closeInvestigation(string name);

    //! @returns the findings of the server, of every session, in the order they were added; those of the servers
    //!   before a restart too
    McpFinding[] findings();

    //! @returns the results of the investigations of the server, those of the servers before a restart too, the one set
    //!   the longest ago first: [{"investigation" (its name), "goal" (of the investigation), "question" (it answers: the
    //!   goal, or as made clearer), "outcome" ("found", "suspected", "nothing_found", "not_enough_data"), "answer",
    //!   "conclusions": [{"statement", "confidence" ("proven", "likely", "guess"), "findings", "against" (ids of findings,
    //!   removed since or not), "doubts"}], "hypotheses" (not taken): [{"statement", "status" ("rejected", "undecided"),
    //!   "why"}], "checked", "unchecked" (texts), "client" (caller.clientText, "" if unnamed), "when" (ms since 1970),
    //!   "wentOn" (the investigation went on since: it may be of the past)}]; texts not given are ""
    string resultsJson();

    //! @returns the revision of the results of resultsJson: another once they changed, so the page asks for them only
    //!   then; 0: none was set since Log Tracy started
    ulong resultsRevision();

    //! @returns the last calls of every client of the server since it started, the oldest first: [{"id", "tool", "client"
    //!   (who called: caller.clientText, "" if unnamed), "investigation" (the name of the investigation it is of, ""
    //!   if none), "investigationStep" (what it did to its investigation once its tool ran without an error, answered
    //!   or cancelled: "opens", "closes", "concludes" (set its result), else "none"), "arguments" (short, without the investigation and the code),
    //!   "code" (what it ran: Tool.codeArgument, up to maxCode of mcp.call_journal, 16 KB, cut past it with "…"; ""
    //!   if none), "started" (ms since 1970), "took" (ms), "state" ("running", "done", "failed", "cancelled"),
    //!   "error", "task" (of a call that became a task of MCP: "running", "waiting" for the client till "keptUntil"
    //!   (ms since 1970), "fetched", "dropped" (let go unfetched before that time); else "none")}]; "[]" while no
    //!   server runs
    string journalJson();

    //! @returns the revision of the journal of journalJson: another once it changed (WorkJournal.revision), so the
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
