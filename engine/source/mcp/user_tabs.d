//! UserTabs: the tabs of the user as the clients of an MCP server read them while the user shares the state of the app
//! (mcp/app_state): the list of them with their logs (list, for list_tabs), the filter, the selection and the anchors
//! of one (rules, selection, anchors, for tab(id) of a program). Reading a tab takes nothing: an investigation takes
//! its log through InvestigationLogs (take). The ids it shows as tabs are written to the history of the ids of the server
//! (mcp/id_history), to say of one that is a tab no more that it was. Every read of the window runs on the store's
//! thread of the server (mcp/store_access), shared with InvestigationLogs; it knows nothing of InvestigationLogs.
module mcp.user_tabs;

import domain.document : Document, ViewOrder;
import domain.document_id : DocumentId;
import domain.document_store : DocumentStore;
import log_core.rule_filter : FilterSet;
import mcp.app_state : AppState, SharedSelection, SharedTab;
import mcp.id_history : IdEvent, IdHistory;
import mcp.log_texts : pastText;
import mcp.store_access : StoreAccess;
import mcp.log_info : LogInfo, NoSuchLog, NotShared;

//! A tab of the user with its log as the server would have it (list)
struct TabInfo
{
    SharedTab tab;
    LogInfo info; // its log as the server would have it: `elapsed` is 0
    size_t[] anchors; // the records of its anchors (Document.exportAnchors), in no order
    bool sortedByTime; // its views show the records by time (Document.shownOrder); the record numbers are the same
}

//! @brief The tabs of the user for an MCP server. Thread-safe
final class UserTabs
{
    //! The most intervals of the records selected or anchored in a tab a program is given (selection, and the anchors
    //! by mcp/tools/script_logs): past them it is told there are more. A trial value
    enum size_t intervalsLimit = 1000;

    //! The `max` of selection that asks for no interval: the current row and the count only
    enum size_t currentOnly = 0;

    private AppState _state; // null: no window, no tabs
    private DocumentStore _store;
    private StoreAccess _served; // the store's thread for the calls of the server
    private IdHistory _history; // of the server: the ids shown as tabs written there

    //! @param state - of the app, with the tabs of the window; null: none
    //! @param history - of the ids of the server: list writes the ids it shows there, noSuchTab reads it
    //! @param served - the store's thread of the server, as InvestigationLogs has it: every read of the window runs there
    this(AppState state, DocumentStore store, StoreAccess served, IdHistory history)
    {
        _state = state;
        _store = store;
        _served = served;
        _history = history;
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
    //!   its selection; their ids are written to the history (shown): one that is a tab no more is told so
    //! @returns false if the user doesn't share the state of the app
    bool list(out TabInfo[] all, size_t selected)
    {
        if (!sharing)
            return false;
        TabInfo[] found;
        _served.run({
            foreach (tab; _state.tabs(selected))
            {
                const id = DocumentId(tab.log);
                auto doc = _store.doc(id);
                auto info = LogInfo(id, tab.path, doc.formatInfo, doc.columns, doc.state);
                info.generation = _store.generation(id);
                info.choice = doc.formatChoice;
                found ~= TabInfo(tab, info, doc.exportAnchors(), doc.shownOrder == ViewOrder.byTime);
            }
        }, null);
        // After the read of the window: a release of one of them meanwhile is overwritten, it was a tab as read
        foreach (ref tab; found)
            _history.shown(tab.tab.log, tab.tab.path);
        all = found;
        return true;
    }

    //! @returns the filter sets of the tab of the log `id` its window filters by, and those that filter nothing (SharedTab.filters)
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
        _served.run({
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

    //! @brief On the store's thread, while shared: the tab of the log `id`, no selection read (InvestigationLogs takes its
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
        _served.run({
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

        const last = _history.last(id.toInt);
        if (last.kind == IdEvent.Kind.shown) // asked of a tab: shared, or checkShared would have told so
            return new NoSuchLog(id.toInt, pastText(id.toInt, last, true));
        return new NoSuchLog(id.toInt, format!"no tab of the user has log %s: see list_tabs"(id.toInt));
    }
}
