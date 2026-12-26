//! The UI side of one open document: the machines of its main and search
//! views, the views they show (sent to the script from the idle loop), its
//! filters (the sets and the quick ones), what of it the script is to be told, and the mark of its tab if it is a stream (ui/stream_indicator).
module ui.document_ui;

import domain.document_store : DocumentStore;
import domain.document : Document;
import domain.document_id : DocumentId;
import std.sumtype : match;
import log_core.log_message : LogMessage;
import log_core.rule_filter : RuleId;
import log_core.stream_address : byPort, isStreamAddress;
import ui.stream_indicator : StreamMark;
import ui.view_listeners : OrderShown, UntoldView, versionOf;
import ui.filter_commands : DocumentFilters;
import ui.search_chips : SearchColors;
import domain.document : StreamStatusChanged, StreamWaitChanged;
import ui.main_view_fsm;
import ui.search_view_fsm;

/// UI side of one document: the machines of its main and search views and the
/// views they show. Lives as long as its document; a reopened document gets a new one.
final class DocumentUi : MainViewSink, MainViewCommands, SearchViewSink, SearchViewCommands
{
    private DocumentStore _documents;
    private DocumentId _docId;
    private MainViewFsm _mainView;
    private SearchViewFsm _searchView;
    private DocumentFilters _filters;
    // Of the cancel the machine asked (cancelOperation, cancelSearch), for pressMainCancel / pressSearchCancel: the
    // machine asks it synchronously inside process, the outcome comes back so
    private Document.CancelOutcome _filterCancel, _searchCancel;

    private bool _built; // the main view was built in this turn (builtNow) and nothing took it away since: eventsProcessed
    MainViewModel mainViewShown; // the latest view shown by the machine
    UntoldView mainViewUntold; // whether it was shown since it was last sent to JS, and what its tables are told of it
    SearchViewModel searchViewShown; // likewise for the search view
    UntoldView searchViewUntold;
    bool attachmentsChanged; // the files sent in the log changed since it was last told to JS
    bool fileInfoChanged; // what File Info shows of it (its format, descriptions, time range, order, the records by level and value) changed since it was last told to JS
    SearchColors searchColors; // the match colors of the chips of each search of the document (ui/search_chips)
    StreamMark streamMark; // what the tab shows if it is a stream: told to JS when changed
    // The order its views show is another one since its tables were told (AppSession.takeScriptCalls): set from the
    // start, so a document opened in a tab (a reopen too) tells its tables once
    bool orderChanged = true;
    OrderShown lastOrderShown; // what its tables were told last (ViewListener.orderChanged)

    this(DocumentStore documents, DocumentId docId)
    {
        _documents = documents;
        _docId = docId;
        const path = documents.sourcePath(docId);
        streamMark = StreamMark(isStreamAddress(path), byPort(path));
        _mainView = makeMainViewFsm(this, this, streamMark.byPort);
        _searchView = makeSearchViewFsm(this, this);
        _mainView.start();
        _searchView.start();
    }

    /// The UI side of a document open for long (an AI session held it without a tab): the views
    /// start from where it is, not from a load, the mark of a stream from what it told last
    static DocumentUi joined(DocumentStore documents, DocumentId docId)
    {
        auto ui = new DocumentUi(documents, docId);
        const state = documents.doc(docId).state;
        ui._mainView.process(MainViewJoined(state));
        ui._searchView.process(SearchViewJoined(state));
        if (state.streamStatusTold)
            ui.streamMark.take(state.streamStatus);
        return ui;
    }

    /// Feeds an event of the document to both machines
    void process(E)(in E e)
    {
        _mainView.process(e);
        _searchView.process(e);
    }

    /// The status of a stream: the mark of its tab (a document of a file has none)
    void process(in StreamStatusChanged e)
    {
        streamMark.take(e.status);
    }

    /// Why a stream has no record is said by the main view alone
    void process(in StreamWaitChanged e)
    {
        _mainView.process(e);
    }

    /// The filter sets of the main view of the document, created on first use
    DocumentFilters filters()
    {
        if (_filters is null)
        {
            auto doc = _documents.doc(_docId);
            // Sets back to the filter the view shows while another waits for the sort: that one is dropped
            _filters = new DocumentFilters(doc.format, (filter) { doc.applyViewFilter(filter); },
                    () => doc.dropWaitingFilter());
        }
        return _filters;
    }

    /// The first filter rule with a color a record of the document matches;
    /// called for every row shown, so it doesn't create the filters
    RuleId ruleOf(scope ref const(LogMessage!wchar) message) const
    {
        return _filters is null ? RuleId.init : _filters.ruleOf(message);
    }

    /// The color "#rrggbb" of a rule, empty if it has none
    string ruleColorOf(RuleId id) const
    {
        return _filters is null ? "" : _filters.colorOf(id);
    }

    /// Returns: what the cancel did, as the document tells it (none if the view had nothing to cancel): the
    /// filter sets go back to the view's, and only a view a stopped filter left incomplete is filtered anew
    Document.CancelOutcome pressMainCancel()
    {
        _filterCancel = Document.CancelOutcome.none;
        _mainView.process(CancelPressed());
        return _filterCancel;
    }

    /// Returns: what the cancel did, as the document tells it (none if the view had nothing to cancel)
    Document.CancelOutcome pressSearchCancel()
    {
        _searchCancel = Document.CancelOutcome.none;
        _searchView.process(SearchCancelPressed());
        return _searchCancel;
    }

    //! Whether `now` shows complete the content that `before` showed being built (a load, a
    //! filter): the boxes of the filters are then what the view has
    private static bool builtNow(in MainViewModel before, in MainViewModel now)
    {
        // A wait of a stream is shown instead of the content: it says whether that is built yet
        // A filter that waits for the sort builds nothing: dropped, the view is as it was
        const building = before.match!((in FilteringView v) => !v.waiting, (in LoadingFileView _) => true,
            (in StreamConnectingView v) => v.loading, (in StreamWaitingView v) => v.loading,
            (in StreamUnkeptView v) => v.loading, (in _) => false);
        return building && isComplete(now);
    }

    //! Whether `shown` is the content complete, the wait of a stream that has it shown instead too
    private static bool isComplete(in MainViewModel shown)
    {
        return shown.match!((in ReadyView _) => true, (in StreamConnectingView v) => !v.loading,
            (in StreamWaitingView v) => !v.loading, (in StreamUnkeptView v) => !v.loading, (in _) => false);
    }

    //! Whether `shown` is the content as it is while a filter waits for the sort
    private static bool isWaiting(in MainViewModel shown)
    {
        return shown.match!((in FilteringView v) => v.waiting, (in _) => false);
    }

    void show(in MainViewModel vm)
    {
        // A load or a filter that just ended: not a ready view that only grew, a switch may have
        // come since
        const built = builtNow(mainViewShown, vm);
        mainViewShown = vm;
        mainViewUntold.shown(versionOf(vm));
        _built = built || (_built && (isComplete(vm) || isWaiting(vm)));
    }

    /// The events of a turn of the loop were all processed: the boxes of the filters are what the view shows if it was built
    /// meanwhile and is complete still, another filter waiting over it or not (the boxes of the one it is of). Not at once as it
    /// is built: the start of a filter asked since may come next in the same turn
    void eventsProcessed()
    {
        if (_built && _filters !is null && !_filters.markShownBy(_documents.doc(_docId).viewFilter)
            && isComplete(mainViewShown))
            _filters.markShown();
        _built = false;
    }

    void show(in SearchViewModel vm)
    {
        searchViewShown = vm;
        searchViewUntold.shown(versionOf(vm));
    }

    // A search may run with a filter, over what it has found so far: the
    // filter is stopped with it, the search alone
    bool cancelOperation()
    {
        _filterCancel = _documents.doc(_docId).requestCancel(Document.Operation.BuildFilterIndex);
        return _filterCancel != Document.CancelOutcome.none;
    }

    bool cancelSearch()
    {
        _searchCancel = _documents.doc(_docId).requestCancel(Document.Operation.BuildSearchIndex);
        return _searchCancel != Document.CancelOutcome.none;
    }
}

@("DocumentUi.builtNow: a load or a filter that ends, a wait of a stream shown over it too")
unittest
{
    import ui.main_view_fsm : FilteringView, LoadingFileView, ReadyView, StreamConnectingView,
        StreamUnkeptView, StreamWaitingView;

    alias built = DocumentUi.builtNow;
    assert(built(MainViewModel(FilteringView()), MainViewModel(ReadyView(1))));
    assert(built(MainViewModel(LoadingFileView()), MainViewModel(ReadyView(1))));
    assert(built(MainViewModel(FilteringView()), MainViewModel(StreamWaitingView())), "a filter on an empty stream");
    assert(built(MainViewModel(StreamConnectingView(true)), MainViewModel(StreamConnectingView(false))),
        "the load of a stream that waits");
    assert(!built(MainViewModel(ReadyView(1)), MainViewModel(ReadyView(1))), "grown only");
    assert(!built(MainViewModel(StreamWaitingView()), MainViewModel(ReadyView(1))), "built before the wait");
    assert(!built(MainViewModel(LoadingFileView()), MainViewModel(StreamWaitingView(true))), "still loading");
    assert(built(MainViewModel(StreamUnkeptView(true)), MainViewModel(StreamUnkeptView(false))),
        "the load of a stream that can't be kept");
    assert(!built(MainViewModel(LoadingFileView()), MainViewModel(StreamUnkeptView(true))), "still loading");
    assert(!built(MainViewModel(FilteringView(0, 1, true)), MainViewModel(ReadyView(1))),
        "a filter that waited, dropped: the view is as it was, its boxes not those asked");
}
