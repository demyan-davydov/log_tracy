//! @brief State machine of the main view of one document: what the user sees
//! while the file loads, a filter waits for the change of the order (OperationWaits) or runs, after a
//! failure or the loss of the file, and why a stream with no record waits.
//!
//! Input: the operation events of the document (StreamWaitChanged too), where a document open for
//! long is when the view joins it (MainViewJoined), and the user's intents (CancelPressed).
//! Output: MainViewModel shown through MainViewSink, and requests to the document through
//! MainViewCommands. The machine knows nothing
//! about Sciter or the Document implementation, so it is tested in isolation.
//!
//! Transitions follow the facts reported by the document, not the requests:
//! a filter request may wait in the document's queue, so the view becomes
//! Filtering on OperationStarted, not when the user applies the filter; one that waits
//! for the change of the order is told so first (FilterWaits on OperationWaits).
module ui.main_view_fsm;

import utils.fsm : Fsm, NoTransition, To, Transition;
import domain.document : ContentGrown, Document, DocumentState, OperationFinished, OperationProgress, OperationStarted,
    OperationWaits, OrderReplaced,
    SourceLost, StreamWait, StreamWaitChanged;

import std.json : JSONValue;
import ui.reordering : Reorder, Reordering, reorderingOf;
import ui.view_state_json : ForTablesOnly, viewStateJson;
import utils.tr_text : plainText, TextForUser, TrText;
import std.sumtype : SumType, match;

// ─── Output ────────────────────────────────────────────────────────────────

/// The file is being loaded (indexed)
struct LoadingFileView
{
    enum status = "loadingFile";
    float progress = 0; // 0..1
    /// The content the view is being filled with, see ReadyView.dataVersion:
    /// the records found so far are shown, those a filter asked for meanwhile
    /// lets through
    uint dataVersion;
}

/// The file could not be loaded; the document can only be closed
struct LoadFailedView
{
    enum status = "loadFailed";
    TrText error; // for the user, see toJson
}

/// The view shows the messages
struct ReadyView
{
    enum status = "ready";
    /// The content of the view: changes when it is replaced (a load, a filter
    /// starts), the table reloads then. Under one version the content only
    /// grows: rows are appended, none moves or goes away but by the three changes below, so the table keeps
    /// its rows, scroll and selection and only counts the new ones. A view of
    /// a source that never ends stays ready and grows.
    /// Three changes come under the same version, each told to the tables by itself, before the views shown after it
    /// (ui/view_listeners): an anchor brings the row of its message in or takes it out, wherever it is
    /// (anchorChanged); so does more text of the last message (textGrown); the ring of a stream lets rows go
    /// from the top, the positions left stay (headTrimmed). So a version and a position don't name a record for good.
    uint dataVersion;
    /// How the content is that of the version before, its records in another order (a sort by time, or records
    /// merged into the order as the log grew: OrderReplaced): a table keeps its place and its current record by them.
    /// Not for the script
    @ForTablesOnly Reordering reordering;
}

/// A filter is being applied
struct FilteringView
{
    enum status = "filtering";
    enum canCancel = true;
    float progress = 0; // 0..1
    /// The content the view is being filled with, see ReadyView.dataVersion:
    /// the records the filter found so far are shown
    uint dataVersion;
    /// It waits for the change of the order to end (OperationWaits): the rows there were are shown, no progress yet
    bool waiting;
}

/// The filter was cancelled: the view has no complete content until the next one
struct FilterCancelledView
{
    enum status = "filterCancelled";
}

/// The filter failed: the view has no complete content until the next one
struct FilterFailedView
{
    enum status = "filterFailed";
    TrText error; // for the user, see toJson
}

/// A stream with no record: its server or port is not there yet, or gone (a local port that
/// can't be opened, for one had from a port), and is tried again
struct StreamConnectingView
{
    enum status = "streamConnecting";
    bool loading; /// the content under it is still being built (the load of the stream)
    bool byPort; /// the stream is had from a port (udp, serial), see MainViewContext
}

/// A stream with no record: connected (its port open, for one had from a port), no whole message came yet
struct StreamWaitingView
{
    enum status = "streamWaiting";
    bool loading; /// as StreamConnectingView.loading
    bool byPort; /// as StreamConnectingView.byPort
}

/// A stream with no record whose bytes can't be kept: the document has to be closed
struct StreamUnkeptView
{
    enum status = "streamUnkept";
    bool loading; /// as StreamConnectingView.loading
}

/// The file can't be read any more; the document has to be reopened or closed
struct SourceLostView
{
    enum status = "sourceLost";
}

/// What the main view shows: exactly one of the views above
alias MainViewModel = SumType!(LoadingFileView, LoadFailedView, ReadyView, FilteringView,
    FilterCancelledView, FilterFailedView, StreamConnectingView, StreamWaitingView, StreamUnkeptView, SourceLostView);

/// Receives the view to show each time it changes
interface MainViewSink
{
    void show(in MainViewModel vm);
}

/// Requests of the main view to its document
interface MainViewCommands
{
    /// Cancels the filter that runs, or drops the one that waits for the sort (Document.requestCancel). Returns: false if there was
    /// none
    bool cancelOperation();
}

/// Serializes the view for JS: {"status": "<name>", "canCancel": bool, <fields of the view>}
/// A text for the user (the error of a view) is put in by `text`: translated by the session,
/// english if none is given.
JSONValue toJson(in MainViewModel vm, scope TextForUser text = null)
{
    return vm.match!((v) => viewStateJson(v, text));
}

// ─── Machine ───────────────────────────────────────────────────────────────

/// The user pressed Cancel in the main view
struct CancelPressed
{
}

/// The view is shown over a document open for long (one an AI session held without a tab), right
/// after the machine starts: the events that told its state are gone, `state` tells it
struct MainViewJoined
{
    DocumentState state;
}

struct MainViewContext
{
    MainViewSink view;
    MainViewCommands commands;
    uint dataVersion; // see ReadyView.dataVersion
    // The version whose content is that of the version before, reordered (OrderReplaced), 0 if none: every view of it says so, the tables hear the
    // last one shown of a round (ReadyView.reordering)
    uint reorderedVersion;
    Reordering reordering; // of reorderedVersion: how (reorderingOf)
    float loadProgress = 0; // of the file being loaded, 0..1
    bool filterRuns; // a filter runs with the load of the file
    bool sameContent; // Filtering is entered for the filter that fills the view already
    TrText error; // of the failed operation, set before the transition to the failed state
    // The view a filter that waits for the change of the order (FilterWaits) came over: its cancel goes back to it, the
    // view as it was
    WaitsOver waitsOver;
    StreamWait wait; // why a stream shows no record, none otherwise (StreamWaitChanged)
    bool byPort; // the stream is had from a port: only carried to its views, which word it so
}

/// The view a filter that waits for the change of the order came over (MainViewContext.waitsOver)
enum WaitsOver
{
    ready, /// complete
    cancelled, /// left incomplete by a cancel (FilterCancelled)
    failed, /// left incomplete by a failure (FilterFailed, its error in the context)
}

// The content complete, as the context has it now
private ReadyView readyView(in MainViewContext c)
{
    return ReadyView(c.dataVersion, c.dataVersion == c.reorderedVersion ? c.reordering : Reordering.init);
}

alias MainViewFsm = Fsm!(MainViewContext, Loading, Ready, FilterWaits, Filtering, FilterCancelled, FilterFailed,
    LoadFailed, Lost);

/// Creates the machine of a document whose file is being loaded; call start() on it.
/// Params: byPort = the document is a stream had from a port (log_core.stream_address.byPort)
MainViewFsm makeMainViewFsm(MainViewSink view, MainViewCommands commands, bool byPort = false)
{
    auto context = MainViewContext(view, commands);
    context.byPort = byPort;
    return MainViewFsm(context);
}

private enum loadOperation = Document.Operation.BuildOffsetIndex;
private enum filterOperation = Document.Operation.BuildFilterIndex;

private void show(View)(ref MainViewContext c, View v)
{
    c.view.show(MainViewModel(v));
}

/// Shows `view`, the content of the view, or why a stream with no record waits instead of it
private void showContent(View)(ref MainViewContext c, View view)
{
    enum loading = is(View == LoadingFileView);
    final switch (c.wait)
    {
    case StreamWait.none:
        show(c, view);
        break;
    case StreamWait.connecting:
        show(c, StreamConnectingView(loading, c.byPort));
        break;
    case StreamWait.waiting:
        show(c, StreamWaitingView(loading, c.byPort));
        break;
    case StreamWait.unkept:
        show(c, StreamUnkeptView(loading));
        break;
    }
}

/// Initial state: the file is being loaded. The records found so far are shown
/// (the tab of the document shows the progress, closing it stops the load). A
/// filter asked for meanwhile runs with the load: the view is filled anew,
/// with the records it lets through.
struct Loading
{
    void onEnter(ref MainViewContext c)
    {
        ++c.dataVersion;
        showLoading(c);
    }

    void on(in OperationProgress e, ref MainViewContext c)
    {
        if (!e.has(loadOperation))
            return;
        c.loadProgress = e.of(loadOperation);
        showLoading(c);
    }

    void on(in OperationStarted e, ref MainViewContext c)
    {
        if (e.operation != filterOperation)
            return;
        c.filterRuns = true;
        ++c.dataVersion;
        showLoading(c);
    }

    private static void showLoading(ref MainViewContext c)
    {
        showContent(c, LoadingFileView(c.loadProgress, c.dataVersion));
    }

    void on(in StreamWaitChanged e, ref MainViewContext c)
    {
        c.wait = e.wait;
        showLoading(c);
    }

    Transition on(in OperationFinished e, ref MainViewContext c)
    {
        if (e.operation == filterOperation)
        {
            c.filterRuns = false;
            // Cancelled: replaced by the next filter, which starts at once.
            // Failed: what it let through must not pass for the whole view,
            // though the file goes on loading
            if (e.result != OperationFinished.Result.Failed)
                return NoTransition;
            c.error = e.error;
            return To!FilterFailed;
        }
        if (e.operation != loadOperation)
            return NoTransition;
        if (e.result == OperationFinished.Result.Completed)
        {
            // The file is loaded, the filter has records left: the view is
            // filled on, by the filter alone
            c.sameContent = c.filterRuns;
            return c.filterRuns ? To!Filtering : To!Ready;
        }
        c.error = e.error; // loading can't be cancelled: Cancelled is a failure as well
        return To!LoadFailed;
    }

    Transition on(in SourceLost e, ref MainViewContext c)
    {
        return To!Lost;
    }

    /// Where the document is: loaded, lost, done for, or still loading (its end is told yet)
    Transition on(in MainViewJoined e, ref MainViewContext c)
    {
        c.wait = e.state.streamWait;
        if (e.state.sourceLost)
            return To!Lost;
        if (!e.state.error.empty)
        {
            c.error = e.state.error;
            return To!LoadFailed;
        }
        if (e.state.loaded)
            return To!Ready;
        showLoading(c);
        return NoTransition;
    }
}

/// The content the load or the filter filled, complete
struct Ready
{
    void onEnter(ref MainViewContext c)
    {
        showContent(c, readyView(c));
    }

    void on(in StreamWaitChanged e, ref MainViewContext c)
    {
        c.wait = e.wait;
        showContent(c, readyView(c));
    }

    Transition on(in OperationStarted e, ref MainViewContext c)
    {
        return e.operation == filterOperation ? To!Filtering : NoTransition;
    }

    Transition on(in OperationWaits e, ref MainViewContext c)
    {
        if (e.operation != filterOperation)
            return NoTransition;
        c.waitsOver = WaitsOver.ready;
        return To!FilterWaits;
    }

    /// The source of the document got more: the view shows more rows
    void on(in ContentGrown e, ref MainViewContext c)
    {
        showContent(c, readyView(c));
    }

    /// The same records in another order (a sort by time, done only while the view is complete), or the rows from
    /// one on replaced as records were merged into the order by time: new content
    void on(in OrderReplaced e, ref MainViewContext c)
    {
        c.reorderedVersion = ++c.dataVersion;
        c.reordering = reorderingOf(e.tailMerged, e.mainFrom);
        showContent(c, readyView(c));
    }

    Transition on(in SourceLost e, ref MainViewContext c)
    {
        return To!Lost;
    }
}

// The filter waits for the change of the order: no share of it yet, the rows the view has
private FilteringView waitingView(in MainViewContext c)
{
    FilteringView view = {dataVersion: c.dataVersion, waiting: true};
    return view;
}

/// A filter asked while the order of the views changes waits for its end (OperationWaits): the rows the view had stay,
/// the change may show them in another order meanwhile; its Started fills the view anew. Its Cancel is asked as that of a
/// filter that runs, but leaves the view as it was (the filter never began): ready, or cancelled or failed (waitsOver);
/// its failure and the loss are as of one that runs
struct FilterWaits
{
    /// Kept for the view once this state is left
    void on(in StreamWaitChanged e, ref MainViewContext c)
    {
        c.wait = e.wait;
    }

    void onEnter(ref MainViewContext c)
    {
        c.show(waitingView(c));
    }

    /// The sort ended before it: the same records in another order, new content (Ready.on(OrderReplaced))
    void on(in OrderReplaced e, ref MainViewContext c)
    {
        c.reorderedVersion = ++c.dataVersion;
        c.reordering = reorderingOf(e.tailMerged, e.mainFrom);
        c.show(waitingView(c));
    }

    Transition on(in OperationStarted e, ref MainViewContext c)
    {
        return e.operation == filterOperation ? To!Filtering : NoTransition;
    }

    Transition on(in OperationFinished e, ref MainViewContext c)
    {
        if (e.operation != filterOperation)
            return NoTransition;
        if (e.result == OperationFinished.Result.Failed)
        {
            c.error = e.error;
            return To!FilterFailed;
        }
        if (e.result == OperationFinished.Result.Completed)
            return To!Ready; // done with no Started: not told so by LogDocument (Started first), the view complete
        // Cancelled: it never began, the view is as it was (ready: the rows of the filter before, no status; the user's,
        // 2026-12-16)
        final switch (c.waitsOver)
        {
        case WaitsOver.ready:
            return To!Ready;
        case WaitsOver.cancelled:
            return To!FilterCancelled;
        case WaitsOver.failed:
            return To!FilterFailed; // its error is still in the context
        }
    }

    /// The transition follows on OperationFinished(Cancelled)
    void on(in CancelPressed e, ref MainViewContext c)
    {
        c.commands.cancelOperation();
    }

    Transition on(in SourceLost e, ref MainViewContext c)
    {
        return To!Lost;
    }
}

struct Filtering
{
    /// Kept for the view once this state is left
    void on(in StreamWaitChanged e, ref MainViewContext c)
    {
        c.wait = e.wait;
    }

    void onEnter(ref MainViewContext c)
    {
        if (!c.sameContent)
            ++c.dataVersion; // the filter fills the view anew
        c.sameContent = false;
        c.filterRuns = false; // of the load only
        c.show(FilteringView(0, c.dataVersion));
    }

    void on(in OperationProgress e, ref MainViewContext c)
    {
        if (e.has(filterOperation))
            c.show(FilteringView(e.of(filterOperation), c.dataVersion));
    }

    Transition on(in OperationFinished e, ref MainViewContext c)
    {
        if (e.operation != filterOperation)
            return NoTransition;
        final switch (e.result)
        {
        case OperationFinished.Result.Completed:
            return To!Ready;
        case OperationFinished.Result.Cancelled:
            return To!FilterCancelled;
        case OperationFinished.Result.Failed:
            c.error = e.error;
            return To!FilterFailed;
        }
    }

    /// The transition follows on OperationFinished(Cancelled)
    void on(in CancelPressed e, ref MainViewContext c)
    {
        c.commands.cancelOperation();
    }

    Transition on(in SourceLost e, ref MainViewContext c)
    {
        return To!Lost;
    }
}

/// Left by the next filter only
struct FilterCancelled
{
    /// Kept for the view once this state is left
    void on(in StreamWaitChanged e, ref MainViewContext c)
    {
        c.wait = e.wait;
    }

    void onEnter(ref MainViewContext c)
    {
        c.show(FilterCancelledView());
    }

    /// Records merged into the order by time moved the rows the view keeps: shown again, its rows read anew
    void on(in OrderReplaced e, ref MainViewContext c)
    {
        ++c.dataVersion;
        c.show(FilterCancelledView());
    }

    Transition on(in OperationStarted e, ref MainViewContext c)
    {
        return e.operation == filterOperation ? To!Filtering : NoTransition;
    }

    Transition on(in OperationWaits e, ref MainViewContext c)
    {
        if (e.operation != filterOperation)
            return NoTransition;
        c.waitsOver = WaitsOver.cancelled;
        return To!FilterWaits;
    }

    Transition on(in SourceLost e, ref MainViewContext c)
    {
        return To!Lost;
    }
}

/// Left by the next filter only
struct FilterFailed
{
    /// Kept for the view once this state is left
    void on(in StreamWaitChanged e, ref MainViewContext c)
    {
        c.wait = e.wait;
    }

    void onEnter(ref MainViewContext c)
    {
        c.show(FilterFailedView(c.error));
    }

    /// As FilterCancelled.on(OrderReplaced)
    void on(in OrderReplaced e, ref MainViewContext c)
    {
        ++c.dataVersion;
        c.show(FilterFailedView(c.error));
    }

    Transition on(in OperationStarted e, ref MainViewContext c)
    {
        return e.operation == filterOperation ? To!Filtering : NoTransition;
    }

    Transition on(in OperationWaits e, ref MainViewContext c)
    {
        if (e.operation != filterOperation)
            return NoTransition;
        c.waitsOver = WaitsOver.failed;
        return To!FilterWaits;
    }

    Transition on(in SourceLost e, ref MainViewContext c)
    {
        return To!Lost;
    }
}

/// Final for the document, except for the loss of its file
struct LoadFailed
{
    void onEnter(ref MainViewContext c)
    {
        c.show(LoadFailedView(c.error));
    }

    Transition on(in SourceLost e, ref MainViewContext c)
    {
        return To!Lost;
    }
}

/// Final: reopening the file creates a new document with a new machine
struct Lost
{
    void onEnter(ref MainViewContext c)
    {
        c.show(SourceLostView());
    }
}

// ─── Tests ─────────────────────────────────────────────────────────────────

version (unittest) private
{
    class SinkMock : MainViewSink
    {
        MainViewModel[] shown;

        void show(in MainViewModel vm)
        {
            shown ~= vm;
        }

        MainViewModel last()
        {
            assert(shown.length, "nothing was shown");
            return shown[$ - 1];
        }
    }

    class CommandsMock : MainViewCommands
    {
        int cancelCalls;

        bool cancelOperation()
        {
            ++cancelCalls;
            return true;
        }
    }

    struct Fixture
    {
        SinkMock sink;
        CommandsMock commands;
        MainViewFsm fsm;

        static Fixture started(bool byPort = false)
        {
            Fixture f;
            f.sink = new SinkMock;
            f.commands = new CommandsMock;
            f.fsm = makeMainViewFsm(f.sink, f.commands, byPort);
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

        void finish(Document.Operation op, OperationFinished.Result result, string error = null)
        {
            process(OperationFinished(op, result, error is null ? TrText.init : plainText(error)));
        }

        /// Loads the file and shows the view
        static Fixture ready()
        {
            auto f = started();
            f.start(loadOperation);
            f.finish(loadOperation, OperationFinished.Result.Completed);
            return f;
        }

        /// A filter is running over the loaded file
        static Fixture filtering()
        {
            auto f = ready();
            f.start(filterOperation);
            return f;
        }
    }

    alias Result = OperationFinished.Result;
    enum searchOperation = Document.Operation.BuildSearchIndex;
}

@("MainViewFsm: shows the loading of the file on start")
unittest
{
    auto f = Fixture.started();
    assert(f.sink.shown == [MainViewModel(LoadingFileView(0, 1))]);
}

@("MainViewFsm: shows the loading progress, then the messages")
unittest
{
    auto f = Fixture.started();
    f.start(loadOperation);
    f.progress(loadOperation, 0.5);
    assert(f.sink.last == MainViewModel(LoadingFileView(0.5, 1)));

    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(ReadyView(1)), "the same content, complete: the table isn't reloaded");
}

@("MainViewFsm: a filter asked for while the file loads fills the view anew, with the load")
unittest
{
    auto f = Fixture.started();
    f.start(loadOperation);
    f.progress(loadOperation, 0.25);
    f.start(filterOperation);
    assert(f.sink.last == MainViewModel(LoadingFileView(0.25, 2)), "new content: the table reloads");
    f.progress(loadOperation, 0.5);
    assert(f.sink.last == MainViewModel(LoadingFileView(0.5, 2)));

    f.finish(filterOperation, Result.Cancelled); // replaced by another one
    f.start(filterOperation);
    assert(f.sink.last == MainViewModel(LoadingFileView(0.5, 3)));

    // The file is loaded before the filter has passed the last records: the
    // view goes on being filled, with the progress of the filter from now on
    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(FilteringView(0, 3)), "the same content: the table isn't reloaded");
    f.progress(filterOperation, 0.9);
    assert(f.sink.last == MainViewModel(FilteringView(0.9, 3)));
    f.finish(filterOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(ReadyView(3)));
}

@("MainViewFsm: a filter that ends with the load, or before it, leaves the view ready")
unittest
{
    auto f = Fixture.started();
    f.start(filterOperation);
    f.finish(filterOperation, Result.Completed); // nothing left for it, the load goes on
    assert(f.sink.last == MainViewModel(LoadingFileView(0, 2)));
    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(ReadyView(2)));
}

@("MainViewFsm: a filter that fails while the file loads is told at once, the next filter fills the view")
unittest
{
    auto f = Fixture.started();
    f.start(filterOperation);
    f.finish(filterOperation, Result.Failed, "bad regex");
    assert(f.sink.last == MainViewModel(FilterFailedView(plainText("bad regex"))),
        "the records it let through don't look like the whole view");

    const shownCount = f.sink.shown.length;
    f.finish(loadOperation, Result.Completed); // the file goes on loading
    assert(f.sink.shown.length == shownCount);

    f.start(filterOperation);
    f.finish(filterOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(ReadyView(3)));
}

@("MainViewFsm: a view that is ready shows the rows its source gets later")
unittest
{
    auto f = Fixture.ready();
    const shownCount = f.sink.shown.length;
    f.process(ContentGrown());
    assert(f.sink.shown.length == shownCount + 1, "the view is shown again: the table counts its rows");
    assert(f.sink.last == MainViewModel(ReadyView(1)), "the same content");
}

@("MainViewFsm: a failed load is final")
unittest
{
    auto f = Fixture.started();
    f.finish(loadOperation, Result.Failed, "bad file");
    assert(f.sink.last == MainViewModel(LoadFailedView(plainText("bad file"))));

    const shownCount = f.sink.shown.length;
    f.start(filterOperation);
    f.process(CancelPressed());
    assert(f.sink.shown.length == shownCount, "a failed document ignores everything but SourceLost");
    assert(f.commands.cancelCalls == 0);
}

@("MainViewFsm: cancel is ignored while the file loads")
unittest
{
    auto f = Fixture.started();
    f.start(loadOperation);
    const shownCount = f.sink.shown.length;
    f.process(CancelPressed());
    assert(f.sink.shown.length == shownCount);
    assert(f.commands.cancelCalls == 0, "loading the file is not cancellable: closing its tab stops it");
}

@("MainViewFsm: a completed filter shows the new content of the view")
unittest
{
    auto f = Fixture.filtering();
    assert(f.sink.last == MainViewModel(FilteringView(0, 2)), "new content: the table reloads");

    f.progress(filterOperation, 0.25);
    assert(f.sink.last == MainViewModel(FilteringView(0.25, 2)));

    f.finish(filterOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(ReadyView(2)), "the same content, complete");
}

@("MainViewFsm: cancelling a filter asks the document and waits for its result")
unittest
{
    auto f = Fixture.filtering();
    f.process(CancelPressed());
    assert(f.commands.cancelCalls == 1);
    assert(f.sink.last == MainViewModel(FilteringView(0, 2)), "the filter is still running");

    f.finish(filterOperation, Result.Cancelled);
    assert(f.sink.last == MainViewModel(FilterCancelledView()));

    f.start(filterOperation);
    assert(f.sink.last == MainViewModel(FilteringView(0, 3)), "the next filter starts over");
}

@("MainViewFsm: a cancelled or failed filter shows its view again when records merged by time moved its rows")
unittest
{
    import domain.document : OrderReplaced;

    foreach (result; [Result.Cancelled, Result.Failed])
    {
        auto f = Fixture.filtering();
        f.finish(filterOperation, result);
        const shown = f.sink.shown.length;
        const last = f.sink.last;
        f.process(OrderReplaced());
        assert(f.sink.shown.length == shown + 1 && f.sink.last == last, "the same view, its rows read anew");
        f.start(filterOperation);
        assert(f.sink.last.match!((FilteringView v) => !v.waiting, _ => false), "the next filter as before");
    }
}

@("MainViewFsm: a filter that waits for the change of the order shows its progress waiting over the rows there are, then runs")
unittest
{
    import domain.document : OperationWaits, OrderReplaced;

    auto f = Fixture.ready();
    const v = f.sink.last.match!((ReadyView r) => r.dataVersion, _ => uint.max);
    f.process(OperationWaits(filterOperation));
    assert(f.sink.last == MainViewModel(FilteringView(0, v, true)), "the rows there are stay");
    assert(toJson(f.sink.last)["waiting"].boolean, "the script is told it waits");
    f.process(OrderReplaced());
    assert(f.sink.last == MainViewModel(FilteringView(0, v + 1, true)), "the sort shown: new content, still waiting");
    f.start(filterOperation);
    assert(f.sink.last == MainViewModel(FilteringView(0, v + 2)), "it runs: it fills the view anew");
}

@("MainViewFsm: a filter cancelled while it waits leaves the rows as they were, ready; it fails or is lost as one that runs")
unittest
{
    import domain.document : OperationWaits;

    auto f = Fixture.ready();
    const v = f.sink.last.match!((ReadyView r) => r.dataVersion, _ => uint.max);
    f.process(OperationWaits(filterOperation));
    f.process(CancelPressed());
    assert(f.commands.cancelCalls == 1);
    f.finish(filterOperation, Result.Cancelled);
    assert(f.sink.last == MainViewModel(ReadyView(v)), "it never began: the rows are those of the filter before");
    f.process(OperationWaits(filterOperation));
    f.finish(filterOperation, Result.Failed, "no pass");
    assert(f.sink.last == MainViewModel(FilterFailedView(plainText("no pass"))));
    f.process(OperationWaits(filterOperation));
    f.process(SourceLost());
    assert(f.sink.last.match!((SourceLostView _) => true, _ => false));
}

@("MainViewFsm: a filter that waits over a view a cancel or a failure left goes back to it at its cancel")
unittest
{
    import domain.document : OperationWaits;

    auto f = Fixture.ready();
    f.start(filterOperation);
    f.finish(filterOperation, Result.Cancelled);
    f.process(OperationWaits(filterOperation));
    f.finish(filterOperation, Result.Cancelled);
    assert(f.sink.last == MainViewModel(FilterCancelledView()), "the view is still incomplete");

    f.start(filterOperation);
    f.finish(filterOperation, Result.Failed, "no pass");
    f.process(OperationWaits(filterOperation));
    f.finish(filterOperation, Result.Cancelled);
    assert(f.sink.last == MainViewModel(FilterFailedView(plainText("no pass"))));

    // Done with no Started (no Document tells it so now): the view is complete, whatever it came over
    f.process(OperationWaits(filterOperation));
    f.finish(filterOperation, Result.Completed);
    assert(f.sink.last.match!((ReadyView v) => true, _ => false));
}

@("MainViewFsm: a failed filter waits for the next one")
unittest
{
    auto f = Fixture.filtering();
    f.finish(filterOperation, Result.Failed, "bad regex");
    assert(f.sink.last == MainViewModel(FilterFailedView(plainText("bad regex"))));

    f.start(filterOperation);
    assert(f.sink.last == MainViewModel(FilteringView(0, 3)));
    f.finish(filterOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(ReadyView(3)));
}

@("MainViewFsm: search operations don't affect the main view")
unittest
{
    void searchCycle(ref Fixture f)
    {
        const shownCount = f.sink.shown.length;
        f.start(searchOperation);
        f.progress(searchOperation, 0.5);
        f.finish(searchOperation, Result.Completed);
        f.finish(searchOperation, Result.Failed, "x");
        assert(f.sink.shown.length == shownCount, "a search must not change the main view");
    }

    auto loading = Fixture.started();
    searchCycle(loading);
    auto ready = Fixture.ready();
    searchCycle(ready);
    auto filtering = Fixture.filtering();
    searchCycle(filtering);

    filtering.finish(filterOperation, Result.Cancelled);
    searchCycle(filtering);
}

@("MainViewFsm: the loss of the file is final from any state")
unittest
{
    Fixture[] fixtures = [Fixture.started(), Fixture.ready(), Fixture.filtering()];

    auto cancelled = Fixture.filtering();
    cancelled.finish(filterOperation, Result.Cancelled);
    auto failed = Fixture.filtering();
    failed.finish(filterOperation, Result.Failed, "x");
    auto loadFailed = Fixture.started();
    loadFailed.finish(loadOperation, Result.Failed, "x");
    fixtures ~= [cancelled, failed, loadFailed];

    foreach (i, ref f; fixtures)
    {
        f.process(SourceLost());
        assert(f.sink.last == MainViewModel(SourceLostView()));

        const shownCount = f.sink.shown.length;
        const cancelCalls = f.commands.cancelCalls;
        f.start(filterOperation);
        f.finish(filterOperation, Result.Completed);
        f.process(CancelPressed());
        f.process(SourceLost());
        assert(f.sink.shown.length == shownCount, "a lost document ignores everything");
        assert(f.commands.cancelCalls == cancelCalls);
    }
}

@("MainViewFsm: cancel is ignored while the view is ready")
unittest
{
    auto f = Fixture.ready();
    f.process(CancelPressed());
    assert(f.commands.cancelCalls == 0);
}

@("MainViewModel: serializes the status, canCancel and the fields of each view")
unittest
{
    import std.json : parseJSON;

    void check(View)(View v, string expected)
    {
        const actual = toJson(MainViewModel(v));
        assert(actual == parseJSON(expected), View.stringof ~ ": " ~ actual.toString);
    }

    check(LoadingFileView(0.5, 1), `{"status": "loadingFile", "canCancel": false, "progress": 0.5, "dataVersion": 1}`);
    check(LoadFailedView(plainText("e")), `{"status": "loadFailed", "canCancel": false, "error": "e"}`);
    check(ReadyView(3), `{"status": "ready", "canCancel": false, "dataVersion": 3}`);
    check(FilteringView(0.25, 2), `{"status": "filtering", "canCancel": true, "progress": 0.25, "dataVersion": 2, "waiting": false}`);
    check(FilterCancelledView(), `{"status": "filterCancelled", "canCancel": false}`);
    check(FilterFailedView(plainText("e")), `{"status": "filterFailed", "canCancel": false, "error": "e"}`);
    check(SourceLostView(), `{"status": "sourceLost", "canCancel": false}`);
}

@("MainViewModel: the error of a view is put in by the text given, its parameters as they are")
unittest
{
    import utils.tr_text : trText;

    const view = MainViewModel(LoadFailedView(trText("can't read the file: {reason}", "reason", "I/O error")));
    assert(toJson(view)["error"].str == "can't read the file: I/O error");
    string russian(const TrText t) @safe
    {
        import utils.tr_text : render;
        return render(t, (string s) => s == "can't read the file: {reason}" ? "не удалось прочитать файл: {reason}" : s);
    }
    assert(toJson(view, &russian)["error"].str == "не удалось прочитать файл: I/O error");
}

@("MainViewFsm: a stream with no record says so over its table, until its first records")
unittest
{
    import domain.document : StreamWait, StreamWaitChanged;

    auto f = Fixture.started();
    f.finish(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed);
    const ready = f.sink.last.match!((ReadyView v) => v.dataVersion, _ => uint.max);
    f.process(StreamWaitChanged(StreamWait.connecting));
    assert(f.sink.last.match!((StreamConnectingView v) => true, _ => false));
    f.process(StreamWaitChanged(StreamWait.waiting));
    assert(f.sink.last.match!((StreamWaitingView v) => true, _ => false));
    f.process(StreamWaitChanged(StreamWait.none));
    assert(f.sink.last.match!((ReadyView v) => v.dataVersion == ready, _ => false), "the same content");
}

@("MainViewFsm: records merged into the order as the log grew are reordered content whose tables keep their scroll")
unittest
{
    import domain.document : OrderReplaced;

    auto f = Fixture.ready();
    OrderReplaced merged = {tailMerged: true, mainFrom: 7, searchFrom: 3};
    f.process(merged);
    assert(f.sink.last.match!((ReadyView v) => v.reordering == Reordering(Reorder.tailMerged, 7), _ => false),
        "the rows of the main view from 7 on replaced");
    f.process(OrderReplaced());
    assert(f.sink.last.match!((ReadyView v) => v.reordering.how == Reorder.sameRows, _ => false), "a sort: the rows seen stay");
    assert("reordering" !in toJson(f.sink.last).object, "for the tables only");
}

@("MainViewFsm: the records shown in another order are a new content of the view")
unittest
{
    import domain.document : OrderReplaced;

    auto f = Fixture.ready();
    const before = f.sink.last.match!((ReadyView v) => v.dataVersion, _ => uint.max);
    f.process(OrderReplaced());
    assert(f.sink.last.match!((ReadyView v) => v.dataVersion == before + 1 && v.reordering.how == Reorder.sameRows, _ => false),
        "a new version, of the same records reordered");
    assert("reordering" !in toJson(f.sink.last).object, "for the tables only: the script is not told");
    f.process(ContentGrown());
    assert(f.sink.last.match!((ReadyView v) => v.dataVersion == before + 1 && v.reordering.how == Reorder.sameRows, _ => false),
        "shown again in the same round, the same version: still reordered (the tables hear the last one shown)");
}

@("MainViewFsm: a stream had from a port says so in both of its waits, others don't")
unittest
{
    import domain.document : StreamWait, StreamWaitChanged;

    foreach (byPort; [false, true])
    {
        auto f = Fixture.started(byPort);
        f.process(StreamWaitChanged(StreamWait.connecting));
        assert(f.sink.last.match!((StreamConnectingView v) => v.byPort == byPort, _ => false));
        assert(toJson(f.sink.last)["byPort"].boolean == byPort, "the script is told");
        f.process(StreamWaitChanged(StreamWait.waiting));
        assert(f.sink.last.match!((StreamWaitingView v) => v.byPort == byPort, _ => false));
    }
}

@("MainViewFsm: why a stream waits is kept through a load and a filter that leave it")
unittest
{
    import domain.document : StreamWait, StreamWaitChanged;

    auto f = Fixture.started();
    f.process(StreamWaitChanged(StreamWait.connecting));
    assert(f.sink.last.match!((StreamConnectingView v) => true, _ => false), "while it loads");
    f.finish(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed);
    assert(f.sink.last.match!((StreamConnectingView v) => true, _ => false), "and after");

    f.start(Document.Operation.BuildFilterIndex);
    f.finish(Document.Operation.BuildFilterIndex, OperationFinished.Result.Cancelled);
    f.process(StreamWaitChanged(StreamWait.waiting));
    assert(f.sink.last.match!((FilterCancelledView v) => true, _ => false), "the cancelled filter stays on top");
    f.start(Document.Operation.BuildFilterIndex);
    f.finish(Document.Operation.BuildFilterIndex, OperationFinished.Result.Completed);
    assert(f.sink.last.match!((StreamWaitingView v) => true, _ => false), "the wait told meanwhile");

    f.process(SourceLost());
    assert(f.sink.last.match!((SourceLostView v) => true, _ => false), "a lost source is above all");
}

@("MainViewFsm: why a stream waits is kept while a filter runs or has failed")
unittest
{
    import domain.document : StreamWait, StreamWaitChanged;

    auto f = Fixture.started();
    f.finish(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed);
    f.start(Document.Operation.BuildFilterIndex);
    f.process(StreamWaitChanged(StreamWait.connecting));
    assert(f.sink.last.match!((FilteringView v) => true, _ => false), "the filter stays on top");
    f.finish(Document.Operation.BuildFilterIndex, OperationFinished.Result.Failed, "bad");
    f.process(StreamWaitChanged(StreamWait.waiting));
    assert(f.sink.last.match!((FilterFailedView v) => true, _ => false));
    f.start(Document.Operation.BuildFilterIndex);
    f.finish(Document.Operation.BuildFilterIndex, OperationFinished.Result.Completed);
    assert(f.sink.last.match!((StreamWaitingView v) => true, _ => false), "the wait told meanwhile");
}

@("MainViewFsm: a stream whose bytes can't be kept covers its empty view, saying so")
unittest
{
    auto f = Fixture.started();
    f.process(StreamWaitChanged(StreamWait.unkept));
    assert(f.sink.last.match!((StreamUnkeptView v) => v.loading, _ => false));
    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last.match!((StreamUnkeptView v) => !v.loading, _ => false), "loaded");
}

@("MainViewFsm: a wait shown instead of a load says the content is still being built")
unittest
{
    import domain.document : StreamWait, StreamWaitChanged;

    auto f = Fixture.started();
    f.process(StreamWaitChanged(StreamWait.connecting));
    assert(f.sink.last.match!((StreamConnectingView v) => v.loading, _ => false));
    f.finish(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed);
    assert(f.sink.last.match!((StreamConnectingView v) => !v.loading, _ => false));
    f.process(StreamWaitChanged(StreamWait.waiting));
    assert(f.sink.last.match!((StreamWaitingView v) => !v.loading, _ => false));
}

@("MainViewFsm: joined to a document loaded long ago it shows the messages, or why its stream waits")
unittest
{
    DocumentState state;
    state.loaded = true;
    auto f = Fixture.started();
    f.process(MainViewJoined(state));
    assert(f.sink.last == MainViewModel(ReadyView(1)));
    f.start(filterOperation); // the filter applied to it: the view follows it
    assert(f.sink.last == MainViewModel(FilteringView(0, 2)));

    state.streamWait = StreamWait.waiting;
    auto stream = Fixture.started(true);
    stream.process(MainViewJoined(state));
    assert(stream.sink.last == MainViewModel(StreamWaitingView(false, true)));
}

@("MainViewFsm: joined to a document that loads it shows the load until its end")
unittest
{
    auto f = Fixture.started();
    f.process(MainViewJoined(DocumentState.init));
    assert(f.sink.last == MainViewModel(LoadingFileView(0, 1)));
    f.finish(loadOperation, Result.Completed);
    assert(f.sink.last == MainViewModel(ReadyView(1)));
}

@("MainViewFsm: joined to a document lost or failed it shows so")
unittest
{
    DocumentState lost;
    lost.loaded = true;
    lost.sourceLost = true;
    auto f = Fixture.started();
    f.process(MainViewJoined(lost));
    assert(f.sink.last == MainViewModel(SourceLostView()));

    DocumentState failed;
    failed.error = plainText("broken");
    auto g = Fixture.started();
    g.process(MainViewJoined(failed));
    assert(g.sink.last == MainViewModel(LoadFailedView(plainText("broken"))));
}
