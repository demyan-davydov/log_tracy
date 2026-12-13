//! IdHistory: what happened last to each id of a document an MCP session showed or let go, so that an id the model
//! gives that is no log of the session (InvestigationLogs.noSuchLog) or no tab (UserTabs.noSuchTab) is told why: shown
//! as a tab by list_tabs (shown), let go as its last investigation was closed (released), let go by close_log of its
//! last investigation (closed), let go as the session ended (ended).
//! One object of both, written by both: the last thing written of an id wins. Not bounded: ids are never used again
//! (DocumentIdGenerator), one entry per document the session showed or let go. Thread-safe, its lock a leaf.
module mcp.id_history;

import mcp.log_info : AttachedFrom;

//! What happened last to an id (IdHistory.last)
struct IdEvent
{
    enum Kind
    {
        none, /// nothing the session said or did of it
        shown, /// list_tabs showed it as a tab of the user (`path`)
        released, /// let go as its last investigation (`investigation`) was closed (`path`, `from`)
        closed, /// let go by close_log of its last investigation (`investigation`) (`path`, `from`)
        ended, /// let go as the session ended
    }

    Kind kind;
    string investigation; //!< released, closed: the name of the investigation
    string path; //!< shown, released, closed: the path of its log
    AttachedFrom from; //!< released, closed: of a file sent in a log, where it came from
}

//! @brief What happened last to the ids of one session. Thread-safe
final class IdHistory
{
    import core.sync.mutex : Mutex;

    private Mutex _lock; // a leaf
    private IdEvent[uint] _events;

    this()
    {
        _lock = new Mutex;
    }

    //! @brief The id `id` was shown as a tab of the user, its log at `path`
    void shown(uint id, string path)
    {
        note(id, IdEvent(IdEvent.Kind.shown, null, path));
    }

    //! @brief The id `id` was let go as its last investigation, `investigation` by name, was closed: its log at `path`,
    //!   of a file sent in
    //! a log `from`
    void released(uint id, string investigation, string path, AttachedFrom from)
    {
        note(id, IdEvent(IdEvent.Kind.released, investigation, path, from));
    }

    //! @brief The id `id` was let go by close_log of its last investigation, `investigation` by name: its log at
    //!   `path`, of a file sent
    //! in a log `from`
    void closed(uint id, string investigation, string path, AttachedFrom from)
    {
        note(id, IdEvent(IdEvent.Kind.closed, investigation, path, from));
    }

    //! @brief The id `id` was let go as the session ended
    void ended(uint id)
    {
        note(id, IdEvent(IdEvent.Kind.ended));
    }

    //! @returns what happened last to `id`; IdEvent.Kind.none if nothing
    IdEvent last(uint id)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (auto event = id in _events)
            return *event;
        return IdEvent.init;
    }

    private void note(uint id, IdEvent event)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        _events[id] = event;
    }
}

@("IdHistory: the last thing written of an id wins; one never written is none")
unittest
{
    auto history = new IdHistory;
    assert(history.last(4).kind == IdEvent.Kind.none);
    history.shown(4, "/a.log");
    history.released(4, "boot", "/a.log", AttachedFrom.init);
    const released = history.last(4);
    assert(released.kind == IdEvent.Kind.released && released.investigation == "boot" && released.path == "/a.log");
    history.shown(4, "/a.log");
    assert(history.last(4).kind == IdEvent.Kind.shown && history.last(4).path == "/a.log", "shown again as a tab");
    history.ended(4);
    assert(history.last(4).kind == IdEvent.Kind.ended && history.last(4).path is null);
    assert(history.last(5).kind == IdEvent.Kind.none, "of each id apart");
}
