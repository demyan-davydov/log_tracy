//! SharedWork: what the sessions of one start of an MCP server share (docs/stories/mcp-stateless.md, stage 5): the
//! investigations with their fields, the logs they hold (with the tabs of the user and the history of the ids of logs),
//! the files sent in logs opened as logs, the journal of the calls of every client (mcp/work_journal), what the calls of
//! each investigation came to (mcp/investigation_costs). Made once by whoever starts the server (ui/mcp_window's WindowMcp,
//! mcp/headless) beside LogServer and given to each session (mcp/log_session); it ends with the server, once, in the
//! order of docs/stories/mcp.md («Потоки: правила»): end. What the user sees of the logs held is kept here under a leaf
//! lock (heldLogs), for the window to read: the locks of the logs may be held while a call waits for the window's
//! thread. The findings and the results of the investigations are not here: the owner of the server keeps them
//! (LogServer.findings, LogServer.results), the window over a restart of its server.
module mcp.shared_work;

import mcp.investigations : Investigations;
import mcp.log_server : LogServer;
import mcp.logs : InvestigationLogs;
import mcp.logs : HeldLog;
import mcp.investigation_costs : InvestigationCosts;
import mcp.work_journal : WorkJournal;

//! @brief The work of the sessions of a server: made with it, ended with it (end)
final class SharedWork
{
    import core.sync.mutex : Mutex;

    private InvestigationLogs _logs;
    private Investigations _investigations;
    private WorkJournal _journal;
    private InvestigationCosts _costs;
    private Mutex _seen; // over _held: a leaf
    private const(HeldLog)[] _held;
    private void delegate() nothrow _changed;

    //! @param changed - told that the logs held or the journal changed, from the thread that changed them: it only
    //!   marks so (they are read later, heldLogs, journal); null: none
    this(LogServer server, void delegate() nothrow changed = null)
    {
        import core.atomic : atomicFetchAdd;
        import mcp.attachment_files : AttachmentFiles;
        import mcp.id_history : IdHistory;
        import mcp.investigation_fields : InvestigationFields;
        import mcp.store_access : StoreAccess;
        import mcp.user_tabs : UserTabs;
        import std.process : thisProcessID;

        _seen = new Mutex;
        _changed = changed;
        _journal = new WorkJournal(server.tasks.keep, changed); // a server restarted starts another
        auto files = server.attachmentsRoot.length ? new AttachmentFiles(server.attachmentsRoot, thisProcessID,
            atomicFetchAdd(worksMade, 1)) : null;
        // Each part made here and given to those that use it: the store's thread and the history of the ids to the tabs
        // and the logs, the tabs to the logs (read and taken there), the logs to the investigations
        auto served = new StoreAccess(server.storeThread);
        auto history = new IdHistory;
        auto tabs = new UserTabs(server.appState, server.store, served, history);
        _logs = new InvestigationLogs(server.store, served, server.open, tabs, history, null, files);
        // Investigations closes the investigations and lets their logs go by InvestigationLogs.release, one of them
        // (close_log) by InvestigationLogs.releaseOne
        _investigations = new Investigations(new InvestigationFields, &_logs.release, &_logs.releaseOne);
        assert(server.results !is null, "the results of the server, given before its work is made");
        // Its result may be of the past from now, and takes its goal
        _investigations.onWork = &server.results.markWentOn;
        _costs = new InvestigationCosts(&_investigations.openId);
        _logs.onTaken = &_investigations.taken; // a log taken again cancels a close_log waiting for a run
        _logs.onChanged = &held; // under the lock of the logs: only a leaf here
    }

    //! @returns the logs the investigations hold
    InvestigationLogs logs() pure nothrow @nogc
    {
        return _logs;
    }

    //! @returns the investigations
    Investigations investigations() pure nothrow @nogc
    {
        return _investigations;
    }

    //! @returns the journal of the calls of every session
    WorkJournal journal() pure nothrow @nogc
    {
        return _journal;
    }

    //! @returns what the calls of each investigation came to
    InvestigationCosts costs() pure nothrow @nogc
    {
        return _costs;
    }

    //! @returns the logs held now, as the user sees them. Any thread, the window's too
    const(HeldLog)[] heldLogs()
    {
        synchronized (_seen)
            return _held;
    }

    //! @brief Ends, once, in this order: every call waiting for the store's thread, and every later one, is refused
    //! (this thread may be the store's: it couldn't run them while it waits for them); `endSessions` ends the sessions
    //! (their calls cancelled and waited for); every log is let go. Any thread, the store's too
    void end(scope void delegate() endSessions)
    {
        _logs.refuse();
        endSessions();
        _logs.closeAll();
    }

    private void held(const(HeldLog)[] logs) nothrow
    {
        _seen.lock_nothrow();
        _held = logs;
        _seen.unlock_nothrow();
        if (_changed !is null)
            _changed();
    }
}

// The works made in this process: the number of the folder of the next one's attachments
private shared size_t worksMade;
