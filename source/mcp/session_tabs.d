//! SessionTabs: the tabs of the user as an MCP session reads them while the user shares the state of the app
//! (mcp/app_state): the list of them with their logs (list, for list_tabs), the filter, the selection and the anchors
//! of one (rules, selection, anchors, for tab(id) of a program). Reading a tab takes nothing: a task takes its log
//! through SessionLogs (take). The ids it showed as tabs are kept, to say of one that is a tab no more that it was
//! (shownPath). Every read of the window runs on the store's thread, as SessionLogs runs it.
module mcp.session_tabs;

import domain.document : Document;
import domain.document_id : DocumentId;
import domain.document_store : DocumentStore;
import log_core.rule_filter : FilterSet;
import mcp.app_state : AppState, SharedSelection, SharedTab;
import mcp.log_info : LogInfo, NoSuchLog, NotShared;

//! A tab of the user with its log as the session would have it (list)
struct TabInfo
{
    SharedTab tab;
    LogInfo info; // its log as the session would have it: `elapsed` is 0
    size_t[] anchors; // the records of its anchors (Document.exportAnchors), in no order
}

//! Runs `work` on the store's thread for the session (SessionLogs.onStore): a refusal is a tool error, the work not
//! done; `cancelled` of the call, checked while it waits (null: never)
alias StoreRun = void delegate(scope void delegate() work, scope bool delegate() cancelled);

//! @brief The tabs of the user for one MCP session. Thread-safe
final class SessionTabs
{
    import core.sync.mutex : Mutex;

    //! The most intervals of the records selected or anchored in a tab a program is given (selection, and the anchors
    //! by mcp/script_logs): past them it is told there are more. A trial value
    enum size_t intervalsLimit = 1000;

    //! The `max` of selection that asks for no interval: the current row and the count only
    enum size_t currentOnly = 0;

    private Mutex _lock; // over `_shown`: a leaf, the store's thread never asked under it
    private AppState _state; // null: no window, no tabs
    private DocumentStore _store;
    private StoreRun _run;
    private void delegate(const(uint)[] ids) _shownNow;
    // The ids list showed as tabs, with their paths: an id of them that is a tab no more is said so
    private string[uint] _shown;

    //! @param state - of the app, with the tabs of the window; null: none
    //! @param shownNow - told the ids list showed, after it, outside the lock: what happened to them last
    this(AppState state, DocumentStore store, StoreRun run, void delegate(const(uint)[] ids) shownNow)
    {
        _state = state;
        _store = store;
        _run = run;
        _shownNow = shownNow;
        _lock = new Mutex;
    }

    //! @returns true if there is a state of the app to share (a window)
    bool canShare() const pure nothrow @nogc
    {
        return _state !is null;
    }

    //! @returns true while the user shares the state of the app. Any thread
    bool sharing() nothrow
    {
        return _state !is null && _state.sharing;
    }

    //! @param all - the tabs of the user with their logs, in their order, each with the first `selected` intervals of
    //!   its selection; their ids are said of later: one that is a tab no more is told so (shownPath)
    //! @returns false if the user doesn't share the state of the app
    bool list(out TabInfo[] all, size_t selected)
    {
        if (!sharing)
            return false;
        TabInfo[] found;
        _run({
            foreach (tab; _state.tabs(selected))
            {
                const id = DocumentId(tab.log);
                auto doc = _store.doc(id);
                auto info = LogInfo(id, tab.path, doc.formatInfo, doc.columns, doc.state);
                info.generation = _store.generation(id);
                info.choice = doc.formatChoice;
                found ~= TabInfo(tab, info, doc.exportAnchors());
            }
        }, null);
        uint[] ids;
        foreach (ref tab; found)
            ids ~= tab.tab.log;
        // Told first, recorded after: a release meanwhile (SessionLogs.release, forget) then leaves why it went
        if (_shownNow !is null)
            _shownNow(ids);
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            foreach (ref tab; found)
                _shown[tab.tab.log] = tab.tab.path;
        }
        all = found;
        return true;
    }

    //! @returns the filter sets of the tab of the log `id` as the window has them (SharedTab.filters)
    //! @throws ToolError if the user doesn't share the state of the app (NotShared), NoSuchLog if `id` is no tab
    const(FilterSet)[] rules(DocumentId id, scope bool delegate() cancelled = null)
    {
        const(FilterSet)[] sets;
        withTab(id, cancelled, (ref const SharedTab tab, Document doc) { sets = tab.filters; });
        return sets;
    }

    //! @returns the records the user selected in the tab of the log `id`, intervalsLimit intervals at most, and its
    //!   current row; of that tab alone, the rows of those intervals walked only
    //! @param max - intervals at most; currentOnly (0): the current row and the count only
    //! @throws as rules
    SharedSelection selection(DocumentId id, size_t max = intervalsLimit, scope bool delegate() cancelled = null)
    {
        checkShared();
        SharedSelection part;
        bool found, shared_ = true;
        _run({
            shared_ = sharing; // the user may stop sharing while the call waits: asked where it is read
            if (shared_)
                found = _state.selection(id.toInt, max, part);
        }, cancelled);
        if (!shared_)
            checkShared();
        if (!found)
            throw noSuchTab(id);
        return part;
    }

    //! @returns the records of the anchors of the tab of the log `id`, ascending (Document.exportAnchors)
    //! @throws as rules
    size_t[] anchors(DocumentId id, scope bool delegate() cancelled = null)
    {
        import std.algorithm.sorting : sort;

        size_t[] found;
        withTab(id, cancelled, (ref const SharedTab tab, Document doc) { found = doc.exportAnchors(); });
        found.sort();
        return found;
    }

    //! @brief On the store's thread, while shared: the tab of the log `id`, no selection read (SessionLogs takes its
    //!   document, or looks at it, in the same work)
    //! @returns false if there is none, or the state is not shared
    bool tabOnStore(DocumentId id, out SharedTab found)
    {
        if (!sharing)
            return false;
        foreach (tab; _state.tabs(0))
            if (tab.log == id.toInt)
            {
                found = tab;
                return true;
            }
        return false;
    }

    //! @returns the path of the tab list showed with the log `id`; null if it showed none
    string shownPath(DocumentId id)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (auto path = id.toInt in _shown)
            return *path;
        return null;
    }

    //! @brief The log `id` is said of otherwise now (let go): no more as a tab shown
    void forget(DocumentId id)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        _shown.remove(id.toInt);
    }

    // Refuses a read while the user doesn't share the state of the app, saying what to do
    private void checkShared()
    {
        import mcp.app_state : askToShare;

        if (!sharing)
            throw new NotShared(_state is null ? "there are no tabs of the user: the app has no window"
                : "the user's tabs are not shared with you: " ~ askToShare);
    }

    // Runs `work` on the store's thread with the tab of the log `id` and its document
    private void withTab(DocumentId id, scope bool delegate() cancelled,
        scope void delegate(ref const SharedTab, Document) work)
    {
        checkShared();
        bool found;
        _run({
            SharedTab tab;
            if (tabOnStore(id, tab))
            {
                work(tab, _store.doc(id));
                found = true;
            }
        }, cancelled);
        if (!found)
            throw noSuchTab(id);
    }

    // What is said of the id `id` that is no tab
    private NoSuchLog noSuchTab(DocumentId id)
    {
        import std.format : format;

        if (const path = shownPath(id))
            return new NoSuchLog(id.toInt, format!"log %s was the user's tab of %s, no longer a tab: see list_tabs"(
                id.toInt, path));
        return new NoSuchLog(id.toInt, format!"no tab of the user has log %s: see list_tabs"(id.toInt));
    }
}
