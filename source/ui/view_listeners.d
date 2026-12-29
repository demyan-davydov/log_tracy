//! What the session tells those who listen to the views of the documents (the painted tables): a view shown anew, with the version of
//! its content (and whether it is the content before reordered: `ViewVersion.reordering`), the filter rules of a document changed, the
//! columns changed, an anchor set or cleared (`anchorChanged`), the text of the last message grown (`textGrown`), the head of a stream's log gone, the same log read anew (`reread`), another document in its place (`replaced`), the order the views show (`OrderShown`: the
//! sort marks of the tables, ui/log_table/order_marks); and the list of the
//! listeners, each of one document. Knows no table: what a table makes of the views is ui/log_table/view_events, of the order ui/log_table/order_marks. The rule of the version is
//! that of ReadyView.dataVersion (ui/main_view_fsm): under one version a view grows at its end, a new version replaces it; what else
//! changes under the same version (listed there) is told here by itself, at once, before the views shown of its round
//! (`anchorChanged`, `textGrown`, `headTrimmed`). Free of Sciter.
module ui.view_listeners;

import domain.document : RecordRows, TextGrown;
import domain.document_id : DocumentId;
import std.sumtype : match;
import ui.main_view_fsm : MainViewModel;
import ui.reordering : joined, Reorder, Reordering;
import ui.search_view_fsm : SearchViewModel;

/// The content version of a view shown; a view without content (cancelled, failed, lost) has none
struct ViewVersion
{
    bool has;
    uint value;
    /// how the content is that of the version before, its records in another order (ReadyView.reordering of
    /// ui.main_view_fsm)
    Reordering reordering;
    uint steps = 1; /// of `reordering`: how many versions back the content is that of, reordered (UntoldView joins several)
}

/// A view of a document between two tellings: whether it was shown since the last one, and with which version. Several may be
/// shown untold (a modal dialog only lets the events through): the reorderings among them are told as one, else a table
/// would take the versions it didn't hear for another list
struct UntoldView
{
    bool changed; /// shown since it was told
    private ViewVersion _told, _now;

    /// The view was shown anew with the content `version_`
    void shown(ViewVersion version_)
    {
        const before = _now;
        const untold = changed && before.has && !(_told.has && before.value == _told.value);
        changed = true;
        _now = version_;
        if (!untold || !version_.has)
            return;
        if (version_.value == before.value) // only grown
            _now = before;
        else if (version_.value == before.value + 1 && before.reordering.how != Reorder.none
            && version_.reordering.how != Reorder.none)
        {
            _now.reordering = joined(before.reordering, version_.reordering);
            _now.steps = before.steps + 1;
        }
    }

    /// The version to tell: told from now on
    ViewVersion take()
    {
        changed = false;
        return _told = _now;
    }
}

/// The version of the content a view shows
ViewVersion versionOf(in MainViewModel vm)
{
    return vm.match!((in v) => versionOfView(v));
}

/// ditto
ViewVersion versionOf(in SearchViewModel vm)
{
    return vm.match!((in v) => versionOfView(v));
}

// The fields of the type Reordering of a view
private enum size_t reorderingFields(V) = () {
    size_t n;
    static foreach (F; typeof(V.tupleof))
        static if (is(F == Reordering))
            ++n;
    return n;
}();

// The version of a view with content, and how it is reordered: its field of the type Reordering, whatever its name
private ViewVersion versionOfView(V)(in V view)
{
    static if (is(typeof(view.dataVersion)))
    {
        auto shown = ViewVersion(true, view.dataVersion);
        static assert(reorderingFields!V <= 1, V.stringof ~ ": one field of the type Reordering at most");
        static foreach (i, F; typeof(V.tupleof))
            static if (is(F == Reordering))
                shown.reordering = view.tupleof[i];
        return shown;
    }
    else
        return ViewVersion(false, 0);
}

/// The order the views of a document show, and whether a change of it is under way: what of its OrderState
/// (Document.orderState) the tables read, their sort marks (ui/log_table/order_marks)
struct OrderShown
{
    import domain.document : OrderState, OrderUnavailable, ViewOrder;

    ViewOrder shown;
    bool changing; /// a change to the other order is under way, waiting or running
    OrderUnavailable unavailable; /// alreadyByTime: the records go by time already

    /// What of `state` the tables read
    static OrderShown of(in OrderState state) pure nothrow @nogc @safe
    {
        return OrderShown(state.shown, state.asked != state.shown, state.unavailable);
    }
}

/// What a listener to the views of a document hears
struct ViewListener
{
    void delegate(bool search, ViewVersion shown) viewShown; /// a view of the document was shown anew
    void delegate() columnsChanged; /// the columns the tables show changed (the Settings)
    void delegate() rulesChanged; /// the filter rules of the document changed: a row may match another one, of another color
    /// the ring of a stream let the head of the log go (HeadTrimmed): each view begins at its first now (DocumentView.firstPosition),
    /// the rows before it went from its top. Told at once, before the views shown of the round
    void delegate() headTrimmed;
    /// the document was opened anew in its place, its file written again from the start, say: the versions of the views
    /// shown next are those of another document. Told at once, before them
    void delegate() replaced;
    /// the same log was opened anew in its tab, read another way (the format its first bytes tell): the views shown next are its
    /// rows read anew, not another list. Told before them, after `replaced`
    void delegate() reread;
    /// the order the views show, or the change of it under way, may be another one (AppSession.lastOrderShown has it): told in the
    /// round after the views shown, so a reorder comes after the rows reordered; and once for a document opened in its tab
    void delegate(in OrderShown order) orderChanged;
    /// an anchor was set or cleared, and which views its row came into or left (none: it only looks another way). One the views take
    /// later is told twice: as it is set, with no view, and when its row came or went. Told as the
    /// document changes, before any view shown after it: a view's rows are counted anew here, else the ones appended next
    /// would be taken for the row of the anchor, or for another list
    void delegate(in RecordRows rows) anchorChanged;
    /// the text of the last message grew: its row is to be read and measured again, or it came into a view or left it
    /// (TextGrown). Told as anchorChanged, before any view shown after it
    void delegate(in TextGrown grown) textGrown;
}

/// The listeners to the views, each of one document: a view shown is told to those of its document, a change of the columns to all.
/// A listener may unsubscribe one (itself too) while it is told: one gone is not told any more.
struct ViewListeners
{
    private struct Entry
    {
        size_t handle;
        DocumentId doc;
        ViewListener listener;
    }

    private Entry[] _entries;
    private size_t _next;

    /// `listener` hears the views of `doc` from now on; the handle is for `unsubscribe`
    size_t subscribe(DocumentId doc, ViewListener listener)
    {
        _entries ~= Entry(_next, doc, listener);
        return _next++;
    }

    /// The listener of `handle` hears nothing more
    void unsubscribe(size_t handle)
    {
        import std.algorithm.mutation : remove;

        foreach (i, ref entry; _entries)
            if (entry.handle == handle)
            {
                _entries = _entries.remove(i); // a copy is made when told (`tell`): the list being told keeps its length
                return;
            }
    }

    /// A view of `doc` was shown anew
    void viewShown(DocumentId doc, bool search, ViewVersion shown)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.viewShown !is null)
                e.listener.viewShown(search, shown);
        });
    }

    /// The ring of a stream let the head of the log of `doc` go
    void headTrimmed(DocumentId doc)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.headTrimmed !is null)
                e.listener.headTrimmed();
        });
    }

    /// `doc` was opened anew in its place
    void replaced(DocumentId doc)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.replaced !is null)
                e.listener.replaced();
        });
    }

    /// The same log of `doc` was opened anew, read another way
    void reread(DocumentId doc)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.reread !is null)
                e.listener.reread();
        });
    }

    /// The order the views of `doc` show, or the change of it under way, may be another one
    void orderChanged(DocumentId doc, in OrderShown order)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.orderChanged !is null)
                e.listener.orderChanged(order);
        });
    }

    /// An anchor of `doc` was set or cleared
    void anchorChanged(DocumentId doc, in RecordRows rows)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.anchorChanged !is null)
                e.listener.anchorChanged(rows);
        });
    }

    /// The text of the last message of `doc` grew
    void textGrown(DocumentId doc, in TextGrown grown)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.textGrown !is null)
                e.listener.textGrown(grown);
        });
    }

    /// The filter rules of `doc` changed
    void rulesChanged(DocumentId doc)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.rulesChanged !is null)
                e.listener.rulesChanged();
        });
    }

    /// The columns of `doc` changed (it was opened again in a format with others): the listeners of
    /// that document hear it
    void columnsChanged(DocumentId doc)
    {
        tell((ref Entry e) {
            if (e.doc == doc && e.listener.columnsChanged !is null)
                e.listener.columnsChanged();
        });
    }

    /// The columns changed: every listener hears it
    void columnsChanged()
    {
        tell((ref Entry e) {
            if (e.listener.columnsChanged !is null)
                e.listener.columnsChanged();
        });
    }

    // Tells the listeners there are now, each unless it was unsubscribed in the meantime
    private void tell(scope void delegate(ref Entry) call)
    {
        foreach (entry; _entries.dup)
            if (has(entry.handle))
                call(entry);
    }

    private bool has(size_t handle) const
    {
        foreach (ref entry; _entries)
            if (entry.handle == handle)
                return true;
        return false;
    }
}

@("ViewListeners: the order shown is heard by the listeners of its document that hear it")
unittest
{
    import domain.document : ViewOrder;

    ViewListeners listeners;
    OrderShown[] heard;
    ViewListener ears;
    ears.orderChanged = (in OrderShown order) { heard ~= order; };
    listeners.subscribe(DocumentId(1), ears);
    listeners.subscribe(DocumentId(1), ViewListener((bool search, ViewVersion v) {})); // hears no order: not told
    listeners.subscribe(DocumentId(2), ears);
    listeners.orderChanged(DocumentId(1), OrderShown(ViewOrder.byTime));
    assert(heard == [OrderShown(ViewOrder.byTime)], "only the listener of the document");
}

@("OrderShown.of: what of the state of the order the tables read")
unittest
{
    import domain.document : OrderChangePhase, OrderState, OrderUnavailable, ViewOrder;

    OrderState state;
    state.shown = ViewOrder.file;
    state.asked = ViewOrder.byTime;
    state.phase = OrderChangePhase.runs;
    state.done = 0.5;
    state.unavailable = OrderUnavailable.none;
    assert(OrderShown.of(state) == OrderShown(ViewOrder.file, true, OrderUnavailable.none));
}

@("ViewListeners: a view shown is heard by the listeners of its document, a change of the columns by all")
unittest
{
    ViewListeners listeners;
    string[] heard;
    listeners.subscribe(DocumentId(1), ViewListener((bool search, ViewVersion v) { heard ~= "a" ~ (search ? "s" : "m"); }, () { heard ~= "a cols"; }));
    listeners.subscribe(DocumentId(2), ViewListener((bool search, ViewVersion v) { heard ~= "b"; }, () { heard ~= "b cols"; }));
    listeners.viewShown(DocumentId(1), true, ViewVersion(true, 3));
    assert(heard == ["as"], "only the listener of the document");
    listeners.columnsChanged();
    assert(heard == ["as", "a cols", "b cols"]);
}

@("ViewListeners: a change of the columns of a document is heard by the listeners of that document only")
unittest
{
    ViewListeners listeners;
    string[] heard;
    listeners.subscribe(DocumentId(1), ViewListener(null, () { heard ~= "a"; }));
    listeners.subscribe(DocumentId(2), ViewListener(null, () { heard ~= "b"; }));
    listeners.columnsChanged(DocumentId(2));
    assert(heard == ["b"]);
}

@("ViewListeners: a change of the rules is heard by the listeners of its document")
unittest
{
    ViewListeners listeners;
    string[] heard;
    ViewListener a, b;
    a.rulesChanged = () { heard ~= "a"; };
    b.rulesChanged = () { heard ~= "b"; };
    listeners.subscribe(DocumentId(1), a);
    listeners.subscribe(DocumentId(2), b);
    listeners.subscribe(DocumentId(1), ViewListener.init); // one without the hook is passed by
    listeners.rulesChanged(DocumentId(1));
    assert(heard == ["a"]);
}

@("ViewListeners: the head of a log gone is heard by the listeners of its document")
unittest
{
    ViewListeners listeners;
    string[] heard;
    ViewListener a, b;
    a.headTrimmed = () { heard ~= "a"; };
    b.headTrimmed = () { heard ~= "b"; };
    listeners.subscribe(DocumentId(1), a);
    listeners.subscribe(DocumentId(2), b);
    listeners.subscribe(DocumentId(1), ViewListener.init);
    listeners.headTrimmed(DocumentId(1));
    assert(heard == ["a"]);
}

@("UntoldView: the reorderings of a view shown one after another untold are told as one, back to the version told")
unittest
{
    static ViewVersion merged(uint v, size_t from) => ViewVersion(true, v, Reordering(Reorder.tailMerged, from));

    UntoldView view;
    assert(!view.changed);
    view.shown(ViewVersion(true, 1));
    assert(view.changed && view.take() == ViewVersion(true, 1) && !view.changed);

    view.shown(merged(2, 30));
    view.shown(merged(2, 30)); // grown
    view.shown(merged(3, 20));
    view.shown(merged(4, 25));
    assert(view.take() == ViewVersion(true, 4, Reordering(Reorder.tailMerged, 20), 3));

    view.shown(merged(4, 25)); // grown: told already how it is reordered
    view.shown(merged(5, 40));
    assert(view.take() == merged(5, 40), "only what was not told");

    view.shown(merged(6, 40));
    view.shown(ViewVersion(true, 7, Reordering(Reorder.sameRows)));
    assert(view.take() == ViewVersion(true, 7, Reordering(Reorder.sameRows), 2), "a sort among them: any row may have moved");

    view.shown(merged(8, 5));
    view.shown(ViewVersion(true, 9));
    view.shown(merged(10, 50));
    assert(view.take() == merged(10, 50), "a filter among them: a table that heard 7 takes it for a new list");

    view.shown(ViewVersion(false, 0));
    view.shown(merged(11, 50));
    assert(view.take() == merged(11, 50));
}

@("ViewListeners: a document opened anew in the place of another is heard by the listeners of its id")
unittest
{
    ViewListeners listeners;
    string[] heard;
    ViewListener a, b;
    a.replaced = () { heard ~= "a"; };
    b.replaced = () { heard ~= "b"; };
    listeners.subscribe(DocumentId(1), a);
    listeners.subscribe(DocumentId(2), b);
    listeners.subscribe(DocumentId(1), ViewListener.init);
    listeners.replaced(DocumentId(1));
    assert(heard == ["a"]);
}

@("ViewListeners: the same log opened anew is heard by the listeners of its document")
unittest
{
    ViewListeners listeners;
    string[] heard;
    ViewListener a, b;
    a.reread = () { heard ~= "a"; };
    b.reread = () { heard ~= "b"; };
    listeners.subscribe(DocumentId(1), a);
    listeners.subscribe(DocumentId(2), b);
    listeners.subscribe(DocumentId(1), ViewListener.init);
    listeners.reread(DocumentId(1));
    assert(heard == ["a"]);
}

@("ViewListeners: a listener unsubscribed hears nothing, also when another unsubscribes it while it is being told")
unittest
{
    ViewListeners listeners;
    int first, second;
    size_t secondHandle;
    const firstHandle = listeners.subscribe(DocumentId(1), ViewListener((bool, ViewVersion) {
        ++first;
        listeners.unsubscribe(secondHandle); // the second goes before it is told
    }, null));
    secondHandle = listeners.subscribe(DocumentId(1), ViewListener((bool, ViewVersion) { ++second; }, null));
    listeners.viewShown(DocumentId(1), false, ViewVersion.init);
    assert(first == 1 && second == 0, "the one gone is not told");
    listeners.unsubscribe(firstHandle);
    listeners.viewShown(DocumentId(1), false, ViewVersion.init);
    listeners.columnsChanged(); // a listener without a hook for the columns is passed by
    assert(first == 1);
}

@("versionOf: the views with content have a version, the others none")
unittest
{
    import ui.main_view_fsm : FilterCancelledView, FilteringView, ReadyView;
    import ui.search_view_fsm : SearchResultsView, SearchWaitingView;

    assert(versionOf(MainViewModel(ReadyView(7))) == ViewVersion(true, 7));
    assert(versionOf(MainViewModel(FilteringView(0.5, 3))) == ViewVersion(true, 3));
    assert(!versionOf(MainViewModel(FilterCancelledView())).has);
    assert(versionOf(SearchViewModel(SearchResultsView(2))) == ViewVersion(true, 2));
    assert(versionOf(MainViewModel(ReadyView(7, Reordering(Reorder.sameRows)))) == ViewVersion(true, 7, Reordering(Reorder.sameRows)), "reordered: told the tables");
    assert(versionOf(SearchViewModel(SearchResultsView(2, Reordering(Reorder.sameRows)))) == ViewVersion(true, 2, Reordering(Reorder.sameRows)));
    assert(!versionOf(SearchViewModel(SearchWaitingView())).has);
}
