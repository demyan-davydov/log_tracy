//! @brief State machine of the search view of one document: the search
//! results, a search that waits for the change of the order (OperationWaits) or runs,
//! a cancelled or failed one, the wait for the main view and the loss of the file.
//!
//! The search runs over the main view: while the file loads or a filter
//! rebuilds the main view there is no result to show, and the document repeats
//! the search after the filter (see LogDocument.applyViewFilter).
//!
//! Input: the operation events of the document, SearchViewJoined and SearchCancelPressed.
//! Output: SearchViewModel shown through SearchViewSink, and requests to the
//! document through SearchViewCommands. Same structure as ui.main_view_fsm.
module ui.search_view_fsm;

import utils.fsm : Fsm, NoTransition, To, Transition;
import domain.document : ContentGrown, Document, DocumentState, OperationFinished, OperationProgress, OperationStarted,
    OperationWaits, OrderReplaced,
    SourceLost;

import std.json : JSONValue;
import ui.reordering : Reorder, Reordering, reorderingOf;
import ui.view_state_json : ForTablesOnly, viewStateJson;
import utils.tr_text : plainText, TextForUser, TrText;
import std.sumtype : SumType, match;

// ─── Output ────────────────────────────────────────────────────────────────

/// The main view was left incomplete (a cancelled or failed load or filter): no result
/// until the next filter
struct SearchWaitingView
{
    enum status = "waitingForView";
}

/// The view shows the search results (the anchors only when nothing was searched)
struct SearchResultsView
{
    enum status = "ready";
    /// The content of the view: changes when it is replaced (a search starts,
    /// the main view is rebuilt), the table reloads then. Under one version
    /// the content only grows, see ReadyView.dataVersion of ui.main_view_fsm
    uint dataVersion;
    /// How the results are those of the version before, in another order: see ReadyView.reordering of
    /// ui.main_view_fsm
    @ForTablesOnly Reordering reordering;
}

/// A search is running
struct SearchingView
{
    enum status = "searching";
    enum canCancel = true;
    float progress = 0; // 0..1
    /// The content the view is being filled with, see SearchResultsView.dataVersion:
    /// what the search found so far is shown
    uint dataVersion;
    /// It waits for the change of the order to end (OperationWaits): the results there were are shown, no progress yet
    bool waiting;
}

/// The search was cancelled: no result until the next search, whatever filters the main view meanwhile
struct SearchCancelledView
{
    enum status = "searchCancelled";
}

/// The search failed: no result until the next search (SearchCancelledView)
struct SearchFailedView
{
    enum status = "searchFailed";
    TrText error; // for the user, see toJson
}

/// The file can't be read any more
struct SearchLostView
{
    enum status = "sourceLost";
}

/// What the search view shows: exactly one of the views above
alias SearchViewModel = SumType!(SearchWaitingView, SearchResultsView, SearchingView,
    SearchCancelledView, SearchFailedView, SearchLostView);

/// Receives the view to show each time it changes
interface SearchViewSink
{
    void show(in SearchViewModel vm);
}

/// Requests of the search view to its document
interface SearchViewCommands
{
    /// Cancels the search that runs, or drops the one that waits for the sort (Document.requestCancel). Returns: false if there was
    /// none
    bool cancelSearch();
}

/// Serializes the view for JS: {"status": "<name>", "canCancel": bool, <fields of the view>}
/// A text for the user (the error of a view) is put in by `text`: translated by the session,
/// english if none is given.
JSONValue toJson(in SearchViewModel vm, scope TextForUser text = null)
{
    return vm.match!((v) => viewStateJson(v, text));
}

// ─── Machine ───────────────────────────────────────────────────────────────

/// The user pressed Cancel in the search view
struct SearchCancelPressed
{
}

/// The view is shown over a document open for long, right after the machine starts: `state` tells
/// where it is (ui.main_view_fsm.MainViewJoined)
struct SearchViewJoined
{
    DocumentState state;
}

struct SearchViewContext
{
    SearchViewSink view;
    SearchViewCommands commands;
    uint dataVersion; // see SearchResultsView.dataVersion
    uint reorderedVersion; // the version whose content is that of the one before, reordered; 0 if none (MainViewContext.reorderedVersion)
    Reordering reordering; // of reorderedVersion: how (ui.reordering.reorderingOf)
    bool filterRuns; // the main view is built by a filter, not only by the load
    TrText error; // of the failed search, set before the transition to SearchFailed
    // The view a search that waits for the change of the order (SearchWaits) came over: its cancel goes back to it, as
    // it was
    SearchWaitsOver waitsOver;
}

/// The view a search that waits for the change of the order came over (SearchViewContext.waitsOver)
enum SearchWaitsOver
{
    results, /// the results of the search before (ShowingResults)
    waitingForView, /// the wait for the main view a filter left incomplete
    cancelled, /// a search cancelled
    failed, /// a search failed, its error in the context
}

// The results complete, as the context has them now
private SearchResultsView resultsView(in SearchViewContext c)
{
    return SearchResultsView(c.dataVersion, c.dataVersion == c.reorderedVersion ? c.reordering : Reordering.init);
}

alias SearchViewFsm = Fsm!(SearchViewContext, ListingAnchors, WaitingForView, ShowingResults, SearchWaits, Searching,
    SearchCancelled, SearchFailed, SearchLost);

/// Creates the machine of a document whose file is being loaded; call start() on it.
SearchViewFsm makeSearchViewFsm(SearchViewSink view, SearchViewCommands commands)
{
    return SearchViewFsm(SearchViewContext(view, commands));
}

private enum loadOperation = Document.Operation.BuildOffsetIndex;
private enum filterOperation = Document.Operation.BuildFilterIndex;
private enum searchOperation = Document.Operation.BuildSearchIndex;

private void show(View)(ref SearchViewContext c, View v)
{
    c.view.show(SearchViewModel(v));
}

/// Transitions shared by the states that show what the main view has: a new search
/// starts over, a new filter makes the result obsolete
private Transition onSearchOrFilterStarted(in OperationStarted e, ref SearchViewContext c)
{
    if (e.operation == searchOperation)
        return To!Searching;
    if (e.operation == filterOperation)
    {
        c.filterRuns = true;
        return To!ListingAnchors;
    }
    return NoTransition;
}

/// Initial state: the main view is being built (the file loads, a filter runs) and
/// nothing is searched. The view lists the anchors of the rows the main view has so
/// far, as they come; complete once the main view is. A cancelled or failed load or
/// filter stops the listing: the view waits for the next filter.
struct ListingAnchors
{
    void onEnter(ref SearchViewContext c)
    {
        ++c.dataVersion; // the results shown before are gone with the main view
        c.show(resultsView(c));
    }

    Transition on(in OperationStarted e, ref SearchViewContext c)
    {
        return onSearchOrFilterStarted(e, c); // another filter: the main view is built anew
    }

    /// An anchor was listed: the table counts it
    void on(in ContentGrown e, ref SearchViewContext c)
    {
        c.show(resultsView(c));
    }

    Transition on(in OperationFinished e, ref SearchViewContext c)
    {
        if (e.operation == filterOperation)
        {
            c.filterRuns = false;
            // Cancelled: replaced by another filter, which starts at once, or stopped
            // with the search: the main view is left incomplete
            return e.result == OperationFinished.Result.Completed ? To!ShowingResults : To!WaitingForView;
        }
        if (e.operation != loadOperation)
            return NoTransition;
        if (e.result != OperationFinished.Result.Completed)
            return To!WaitingForView;
        return c.filterRuns ? NoTransition : To!ShowingResults; // the filter goes on with the view
    }

    Transition on(in SourceLost e, ref SearchViewContext c)
    {
        return To!SearchLost;
    }

    /// Lost, or loaded: the anchors are all listed. Still loading: listed as it goes
    Transition on(in SearchViewJoined e, ref SearchViewContext c)
    {
        if (e.state.sourceLost)
            return To!SearchLost;
        return e.state.loaded ? To!ShowingResults : NoTransition;
    }
}

/// The main view was left incomplete (a cancelled or failed load or filter) and the
/// search stopped with it: nothing is listed until the next filter or search.
struct WaitingForView
{
    void onEnter(ref SearchViewContext c)
    {
        ++c.dataVersion; // the results shown before are gone with the main view
        c.show(SearchWaitingView());
    }

    /// The end of the load doesn't complete a main view left by a failed filter: only
    /// the next filter or search does
    Transition on(in OperationStarted e, ref SearchViewContext c)
    {
        return onSearchOrFilterStarted(e, c);
    }

    /// A search asked while the sort runs over the view left (it may be sorted so): it waits as from the results
    Transition on(in OperationWaits e, ref SearchViewContext c)
    {
        if (e.operation != searchOperation)
            return NoTransition;
        c.waitsOver = SearchWaitsOver.waitingForView;
        return To!SearchWaits;
    }

    Transition on(in SourceLost e, ref SearchViewContext c)
    {
        return To!SearchLost;
    }
}

/// The content the search filled, complete (the anchors only without a search)
struct ShowingResults
{
    void onEnter(ref SearchViewContext c)
    {
        c.show(resultsView(c));
    }

    Transition on(in OperationStarted e, ref SearchViewContext c)
    {
        return onSearchOrFilterStarted(e, c);
    }

    /// The source of the document got more: the view may show more rows
    void on(in ContentGrown e, ref SearchViewContext c)
    {
        c.show(resultsView(c));
    }

    /// The same results in another order (a sort by time, done only while they are complete): new content
    void on(in OrderReplaced e, ref SearchViewContext c)
    {
        c.reorderedVersion = ++c.dataVersion;
        c.reordering = reorderingOf(e.tailMerged, e.searchFrom);
        c.show(resultsView(c));
    }

    Transition on(in OperationWaits e, ref SearchViewContext c)
    {
        if (e.operation != searchOperation)
            return NoTransition;
        c.waitsOver = SearchWaitsOver.results;
        return To!SearchWaits;
    }

    Transition on(in SourceLost e, ref SearchViewContext c)
    {
        return To!SearchLost;
    }
}

// The search waits for the change of the order: no share of it yet, the results the view has
private SearchingView waitingView(in SearchViewContext c)
{
    SearchingView view = {dataVersion: c.dataVersion, waiting: true};
    return view;
}

/// A search asked while the order of the views changes waits for its end (OperationWaits): the results there were stay,
/// the change may show them in another order meanwhile; its Started fills the view anew. Its Cancel is asked as that of a
/// search that runs, but leaves the view as it was (waitsOver): the results of the search before, no status
struct SearchWaits
{
    void onEnter(ref SearchViewContext c)
    {
        c.show(waitingView(c));
    }

    /// The sort ended before it: the same results in another order, new content (ShowingResults.on(OrderReplaced))
    void on(in OrderReplaced e, ref SearchViewContext c)
    {
        c.reorderedVersion = ++c.dataVersion;
        c.reordering = reorderingOf(e.tailMerged, e.searchFrom);
        c.show(waitingView(c));
    }

    Transition on(in OperationStarted e, ref SearchViewContext c)
    {
        return onSearchOrFilterStarted(e, c);
    }

    Transition on(in OperationFinished e, ref SearchViewContext c)
    {
        if (e.operation != searchOperation)
            return NoTransition;
        if (e.result == OperationFinished.Result.Failed)
        {
            c.error = e.error;
            return To!SearchFailed;
        }
        if (e.result == OperationFinished.Result.Completed)
            return To!ShowingResults; // done with no Started: not told so by LogDocument (Started first), complete
        // Cancelled: it never began, the view is as it was (the results of the search before, no status: the user's,
        // 2026-12-16)
        final switch (c.waitsOver)
        {
        case SearchWaitsOver.results:
            return To!ShowingResults;
        case SearchWaitsOver.waitingForView:
            return To!WaitingForView;
        case SearchWaitsOver.cancelled:
            return To!SearchCancelled;
        case SearchWaitsOver.failed:
            return To!SearchFailed; // its error is still in the context
        }
    }

    void on(in SearchCancelPressed e, ref SearchViewContext c)
    {
        c.commands.cancelSearch(); // the transition follows on OperationFinished(Cancelled)
    }

    Transition on(in SourceLost e, ref SearchViewContext c)
    {
        return To!SearchLost;
    }
}

struct Searching
{
    void onEnter(ref SearchViewContext c)
    {
        ++c.dataVersion; // the search fills the view anew
        c.show(SearchingView(0, c.dataVersion));
    }

    void on(in OperationProgress e, ref SearchViewContext c)
    {
        if (e.has(searchOperation))
            c.show(SearchingView(e.of(searchOperation), c.dataVersion));
    }

    Transition on(in OperationFinished e, ref SearchViewContext c)
    {
        if (e.operation != searchOperation)
            return NoTransition;
        final switch (e.result)
        {
        case OperationFinished.Result.Completed:
            return To!ShowingResults;
        case OperationFinished.Result.Cancelled:
            return To!SearchCancelled;
        case OperationFinished.Result.Failed:
            c.error = e.error;
            return To!SearchFailed;
        }
    }

    /// A new filter cancels the search first: its Finished(Cancelled) comes
    /// before the Started of the filter, so it isn't handled here
    void on(in SearchCancelPressed e, ref SearchViewContext c)
    {
        c.commands.cancelSearch(); // the transition follows on OperationFinished(Cancelled)
    }

    Transition on(in SourceLost e, ref SearchViewContext c)
    {
        return To!SearchLost;
    }
}

/// The query of the bar has no results: only a search ends that. A filter of the main view doesn't repeat the search: were the
/// view listed again after it, it would tell that nothing was found. One that replaced the filter the search ran over is
/// followed by the Started of the search
struct SearchCancelled
{
    void onEnter(ref SearchViewContext c)
    {
        c.show(SearchCancelledView());
    }

    Transition on(in OperationStarted e, ref SearchViewContext c)
    {
        return e.operation == searchOperation ? To!Searching : NoTransition;
    }

    Transition on(in OperationWaits e, ref SearchViewContext c)
    {
        if (e.operation != searchOperation)
            return NoTransition;
        c.waitsOver = SearchWaitsOver.cancelled;
        return To!SearchWaits;
    }

    Transition on(in SourceLost e, ref SearchViewContext c)
    {
        return To!SearchLost;
    }
}

/// As SearchCancelled: only a search ends it
struct SearchFailed
{
    void onEnter(ref SearchViewContext c)
    {
        c.show(SearchFailedView(c.error));
    }

    Transition on(in OperationStarted e, ref SearchViewContext c)
    {
        return e.operation == searchOperation ? To!Searching : NoTransition;
    }

    Transition on(in OperationWaits e, ref SearchViewContext c)
    {
        if (e.operation != searchOperation)
            return NoTransition;
        c.waitsOver = SearchWaitsOver.failed;
        return To!SearchWaits;
    }

    Transition on(in SourceLost e, ref SearchViewContext c)
    {
        return To!SearchLost;
    }
}

/// Final: reopening the file creates a new document with a new machine
struct SearchLost
{
    void onEnter(ref SearchViewContext c)
    {
        c.show(SearchLostView());
    }
}

// ─── Tests ─────────────────────────────────────────────────────────────────

version (unittest) private
{
    class SinkMock : SearchViewSink
    {
        SearchViewModel[] shown;

        void show(in SearchViewModel vm)
        {
            shown ~= vm;
        }

        SearchViewModel last()
        {
            assert(shown.length, "nothing was shown");
            return shown[$ - 1];
        }
    }

    class CommandsMock : SearchViewCommands
    {
        int cancelCalls;

        bool cancelSearch()
        {
            ++cancelCalls;
            return true;
        }
    }

    alias Result = OperationFinished.Result;

    struct Fixture
    {
        SinkMock sink;
        CommandsMock commands;
        SearchViewFsm fsm;

        static Fixture started()
        {
            Fixture f;
            f.sink = new SinkMock;
            f.commands = new CommandsMock;
            f.fsm = makeSearchViewFsm(f.sink, f.commands);
            f.fsm.start();
            return f;
        }

        void process(E)(E e)
        {
            fsm.process(e);
        }

        void start(Document.Operation op)
        {
            process(OperationStarted(op));
        }

        void progress(Document.Operation op, float value)
        {
            process(OperationProgress(op, value));
        }

        void finish(Document.Operation op, Result result, string error = null)
        {
            process(OperationFinished(op, result, error is null ? TrText.init : plainText(error)));
        }

        /// The file is loaded: the view shows the (empty) result
        static Fixture ready()
        {
            auto f = started();
            f.start(loadOperation);
            f.finish(loadOperation, Result.Completed);
            return f;
        }

        /// A search is running over the loaded file
        static Fixture searching()
        {
            auto f = ready();
            f.start(searchOperation);
            return f;
        }

        size_t shownCount()
        {
            return sink.shown.length;
        }
    }

    SearchViewModel vm(View)(View v)
    {
        return SearchViewModel(v);
    }
}

@("SearchViewFsm: lists the anchors while the file loads, then shows them complete")
unittest
{
    auto f = Fixture.started();
    assert(f.sink.shown == [vm(SearchResultsView(1))], "the anchors found so far, none yet");

    f.start(loadOperation);
    f.progress(loadOperation, 0.5);
    assert(f.shownCount == 1, "the load progress is shown by the main view");
    f.process(ContentGrown());
    assert(f.shownCount == 2 && f.sink.last == vm(SearchResultsView(1)), "an anchor listed: the table counts it");

    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last == vm(SearchResultsView(1)), "the same content, complete: the table isn't reloaded");
}

@("SearchViewFsm: the anchors listed with a filter that runs with the load are complete with the filter")
unittest
{
    auto f = Fixture.started();
    f.start(filterOperation);
    assert(f.sink.last == vm(SearchResultsView(2)), "the main view is built anew: so are its anchors");
    const count = f.shownCount;
    f.finish(loadOperation, Result.Completed);
    assert(f.shownCount == count, "the filter still builds the main view");
    f.finish(filterOperation, Result.Completed);
    assert(f.shownCount == count + 1 && f.sink.last == vm(SearchResultsView(2)));
}

@("SearchViewFsm: a search asked for while the file loads runs with the load")
unittest
{
    auto f = Fixture.started();
    f.start(loadOperation);
    f.start(searchOperation);
    assert(f.sink.last == vm(SearchingView(0, 2)));
    f.progress(searchOperation, 0.5);
    assert(f.sink.last == vm(SearchingView(0.5, 2)));

    // The load and the search end together
    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last == vm(SearchingView(0.5, 2)), "the end of the load isn't the end of the search");
    f.finish(searchOperation, Result.Completed);
    assert(f.sink.last == vm(SearchResultsView(2)));
}

@("SearchViewFsm: the results shown get the rows the source gets later")
unittest
{
    auto f = Fixture.ready();
    const count = f.shownCount;
    f.process(ContentGrown());
    assert(f.shownCount == count + 1 && f.sink.last == vm(SearchResultsView(1)));
}

@("SearchViewFsm: the results shown in another order are a new content of the view")
unittest
{
    import domain.document : OrderReplaced;

    auto f = Fixture.ready();
    f.process(OrderReplaced());
    assert(f.sink.last == vm(SearchResultsView(2, Reordering(Reorder.sameRows))), "a new version, of the same results reordered");
    f.process(ContentGrown());
    assert(f.sink.last == vm(SearchResultsView(2, Reordering(Reorder.sameRows))), "shown again, the same version: still reordered");
    assert("reordering" !in toJson(f.sink.last).object, "for the tables only: the script is not told");
}

@("SearchViewFsm: results merged into the order as the log grew are reordered content whose tables keep their scroll")
unittest
{
    import domain.document : OrderReplaced;

    auto f = Fixture.ready();
    OrderReplaced merged = {tailMerged: true, mainFrom: 7, searchFrom: 3};
    f.process(merged);
    assert(f.sink.last.match!((SearchResultsView v) => v.reordering == Reordering(Reorder.tailMerged, 3), _ => false),
        "the rows of the search view from 3 on replaced");
}

@("SearchViewFsm: a failed load leaves the view waiting")
unittest
{
    auto f = Fixture.started();
    f.finish(loadOperation, Result.Failed, "bad file");
    assert(f.sink.last == vm(SearchWaitingView()));
}

@("SearchViewFsm: a filter failed while the file loads leaves the view waiting past the load")
unittest
{
    auto f = Fixture.started();
    f.start(filterOperation);
    f.finish(filterOperation, Result.Failed, "bad regex");
    assert(f.sink.last == vm(SearchWaitingView()), "the search stopped with the filter");
    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last == vm(SearchWaitingView()), "the main view is still incomplete: nothing listed");

    f.start(filterOperation);
    f.finish(filterOperation, Result.Completed);
    assert(f.sink.last == vm(SearchResultsView(4)), "the next filter lists the anchors again");
}

@("SearchViewFsm: shows the search progress, then the result")
unittest
{
    auto f = Fixture.searching();
    f.progress(searchOperation, 0.25);
    assert(f.sink.last == vm(SearchingView(0.25, 2)));

    f.finish(searchOperation, Result.Completed);
    assert(f.sink.last == vm(SearchResultsView(2)), "the same content, complete: the table isn't reloaded");
}

@("SearchViewFsm: cancelling asks the document and waits for its result")
unittest
{
    auto f = Fixture.searching();
    f.process(SearchCancelPressed());
    assert(f.commands.cancelCalls == 1);
    assert(f.sink.last == vm(SearchingView(0, 2)), "the search is still running");

    f.finish(searchOperation, Result.Cancelled);
    assert(f.sink.last == vm(SearchCancelledView()));

    f.start(searchOperation);
    assert(f.sink.last == vm(SearchingView(0, 3)), "the next search starts over");
}

@("SearchViewFsm: a search that waits for the change of the order shows its progress waiting over the results there are, then runs")
unittest
{
    import domain.document : OperationWaits, OrderReplaced;

    auto f = Fixture.ready();
    const v = f.sink.last.match!((SearchResultsView r) => r.dataVersion, _ => uint.max);
    f.process(OperationWaits(searchOperation));
    assert(f.sink.last == vm(SearchingView(0, v, true)), "the results there are stay");
    assert(toJson(f.sink.last)["waiting"].boolean, "the script is told it waits");
    f.process(OperationWaits(filterOperation));
    assert(f.sink.last == vm(SearchingView(0, v, true)), "a filter that waits is the main view's");
    f.process(OrderReplaced());
    assert(f.sink.last == vm(SearchingView(0, v + 1, true)), "the sort shown: new content, still waiting");
    f.start(searchOperation);
    assert(f.sink.last == vm(SearchingView(0, v + 2)), "it runs: it fills the view anew");
}

@("SearchViewFsm: a search that waits is cancelled, fails or is lost as one that runs; one asked over a main view left waits too")
unittest
{
    import domain.document : OperationWaits;

    auto f = Fixture.ready();
    const results = f.sink.last;
    f.process(OperationWaits(searchOperation));
    f.process(SearchCancelPressed());
    assert(f.commands.cancelCalls == 1);
    f.finish(searchOperation, Result.Cancelled);
    assert(f.sink.last == results, "it never began: the results of the search before, no status (the user's)");
    f.process(OperationWaits(searchOperation));
    f.finish(searchOperation, Result.Failed, "no pass");
    assert(f.sink.last == vm(SearchFailedView(plainText("no pass"))));
    f.process(OperationWaits(searchOperation));
    f.process(SourceLost());
    assert(f.sink.last == vm(SearchLostView()));

    auto left = Fixture.ready();
    left.start(filterOperation);
    left.finish(filterOperation, Result.Cancelled); // the main view left incomplete
    assert(left.sink.last == vm(SearchWaitingView()));
    left.process(OperationWaits(searchOperation));
    assert(left.sink.last.match!((SearchingView s) => s.waiting, _ => false));
    left.finish(searchOperation, Result.Cancelled);
    assert(left.sink.last == vm(SearchWaitingView()), "back to the wait for the main view");

    auto cancelled = Fixture.searching();
    cancelled.finish(searchOperation, Result.Cancelled);
    cancelled.process(OperationWaits(searchOperation));
    cancelled.finish(searchOperation, Result.Cancelled);
    assert(cancelled.sink.last == vm(SearchCancelledView()), "the view a cancel left, as it was");

    auto failed = Fixture.searching();
    failed.finish(searchOperation, Result.Failed, "read error");
    failed.process(OperationWaits(searchOperation));
    failed.finish(searchOperation, Result.Cancelled);
    assert(failed.sink.last == vm(SearchFailedView(plainText("read error"))));
}

@("SearchViewFsm: a failed search waits for the next one")
unittest
{
    auto f = Fixture.searching();
    f.finish(searchOperation, Result.Failed, "read error");
    assert(f.sink.last == vm(SearchFailedView(plainText("read error"))));

    f.start(searchOperation);
    f.finish(searchOperation, Result.Completed);
    assert(f.sink.last == vm(SearchResultsView(3)));
}

@("SearchViewFsm: a new filter lists the anchors of the view it builds, then shows the repeated search")
unittest
{
    auto f = Fixture.ready();
    f.start(filterOperation);
    assert(f.sink.last == vm(SearchResultsView(2)), "new content: the table reloads");

    const count = f.shownCount;
    f.progress(filterOperation, 0.5);
    f.process(SearchCancelPressed());
    assert(f.shownCount == count, "the filter progress is shown by the main view");
    assert(f.commands.cancelCalls == 0, "no search to cancel while the view is built");

    // The document repeats the search right after the filter
    f.finish(filterOperation, Result.Completed);
    f.start(searchOperation);
    f.finish(searchOperation, Result.Completed);
    assert(f.sink.last == vm(SearchResultsView(3)));
}

@("SearchViewFsm: a rebuilt main view without a search shows new (empty) content")
unittest
{
    auto f = Fixture.ready();
    f.start(filterOperation);
    f.finish(filterOperation, Result.Completed);
    assert(f.sink.last == vm(SearchResultsView(2)), "the results of before are gone: the table reloads");
}

@("SearchViewFsm: a search cancelled or failed stays told so when the view is filtered: only a search ends that")
unittest
{
    foreach (result; [Result.Cancelled, Result.Failed])
    {
        auto f = Fixture.searching();
        f.finish(searchOperation, result, result == Result.Failed ? "x" : null);
        const stopped = f.sink.last;
        foreach (end; [Result.Completed, Result.Cancelled])
        {
            f.start(filterOperation);
            f.finish(filterOperation, end);
            assert(f.sink.last == stopped, "no results: the query of the bar found nothing yet");
        }
        f.start(searchOperation);
        f.finish(searchOperation, Result.Completed);
        assert(f.sink.last == vm(SearchResultsView(3)));
    }

    // The document cancels the search that runs before it starts a filter, and repeats it with it
    auto f = Fixture.searching();
    f.finish(searchOperation, Result.Cancelled);
    f.start(filterOperation);
    f.start(searchOperation);
    assert(f.sink.last == vm(SearchingView(0, 3)));
}

@("SearchViewFsm: a cancelled or failed filter leaves the view waiting")
unittest
{
    foreach (result; [Result.Cancelled, Result.Failed])
    {
        auto f = Fixture.ready();
        f.start(filterOperation);
        f.finish(filterOperation, result);
        assert(f.sink.last == vm(SearchWaitingView()), "the search stopped with the filter: no anchor listed");

        f.start(filterOperation);
        f.finish(filterOperation, Result.Completed);
        assert(f.sink.last == vm(SearchResultsView(4)), "the next filter completes the view");
    }

    // The document doesn't repeat the search after a cancelled filter, but the
    // user may start one: it runs over what the view has
    auto f = Fixture.ready();
    f.start(filterOperation);
    f.finish(filterOperation, Result.Cancelled);
    f.start(searchOperation);
    assert(f.sink.last == vm(SearchingView(0, 4)));
}

@("SearchViewFsm: cancel is ignored unless a search is running")
unittest
{
    auto waiting = Fixture.started();
    waiting.process(SearchCancelPressed());
    auto ready = Fixture.ready();
    ready.process(SearchCancelPressed());
    auto cancelled = Fixture.searching();
    cancelled.finish(searchOperation, Result.Cancelled);
    cancelled.process(SearchCancelPressed());

    assert(waiting.commands.cancelCalls == 0);
    assert(ready.commands.cancelCalls == 0);
    assert(cancelled.commands.cancelCalls == 0);
}

@("SearchViewFsm: the loss of the file is final from any state")
unittest
{
    Fixture[] fixtures = [Fixture.started(), Fixture.ready(), Fixture.searching()];
    auto cancelled = Fixture.searching();
    cancelled.finish(searchOperation, Result.Cancelled);
    auto failed = Fixture.searching();
    failed.finish(searchOperation, Result.Failed, "x");
    auto waiting = Fixture.started();
    waiting.finish(loadOperation, Result.Failed, "x");
    fixtures ~= [cancelled, failed, waiting];

    foreach (ref f; fixtures)
    {
        f.process(SourceLost());
        assert(f.sink.last == vm(SearchLostView()));

        const count = f.shownCount;
        const cancelCalls = f.commands.cancelCalls;
        f.start(searchOperation);
        f.finish(searchOperation, Result.Completed);
        f.start(filterOperation);
        f.process(SearchCancelPressed());
        f.process(SourceLost());
        assert(f.shownCount == count, "a lost document ignores everything");
        assert(f.commands.cancelCalls == cancelCalls);
    }
}

@("SearchViewModel: serializes the status, canCancel and the fields of each view")
unittest
{
    import std.json : parseJSON;

    void check(View)(View v, string expected)
    {
        const actual = toJson(SearchViewModel(v));
        assert(actual == parseJSON(expected), View.stringof ~ ": " ~ actual.toString);
    }

    check(SearchWaitingView(), `{"status": "waitingForView", "canCancel": false}`);
    check(SearchResultsView(3), `{"status": "ready", "canCancel": false, "dataVersion": 3}`);
    check(SearchingView(0.25, 2), `{"status": "searching", "canCancel": true, "progress": 0.25, "dataVersion": 2, "waiting": false}`);
    check(SearchCancelledView(), `{"status": "searchCancelled", "canCancel": false}`);
    check(SearchFailedView(plainText("e")), `{"status": "searchFailed", "canCancel": false, "error": "e"}`);
    check(SearchLostView(), `{"status": "sourceLost", "canCancel": false}`);
}

@("SearchViewFsm: joined to a document it shows the anchors complete once loaded, the loss of its source")
unittest
{
    import domain.document : DocumentState;

    DocumentState state;
    state.loaded = true;
    auto f = Fixture.started();
    f.process(SearchViewJoined(state));
    assert(f.sink.last == vm(SearchResultsView(1)));
    f.start(searchOperation); // the search the view is joined with: none, a new one starts
    assert(f.sink.last == vm(SearchingView(0, 2)));

    auto loading = Fixture.started();
    loading.process(SearchViewJoined(DocumentState.init));
    loading.start(searchOperation);
    assert(loading.sink.last == vm(SearchingView(0, 2)));

    state.sourceLost = true;
    auto lost = Fixture.started();
    lost.process(SearchViewJoined(state));
    assert(lost.sink.last == vm(SearchLostView()));
}
