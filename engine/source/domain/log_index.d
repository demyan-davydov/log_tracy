//! The indexes of a log and their building in the background: the holder of its records
//! (domain/index/record_store) and of the rows of its views (domain/index/views), which
//! brings them up to date a pass at a time on a worker thread and its task pool while the
//! UI thread reads them. It is what synchronizes its parts and decides their lifetime: the
//! parts themselves are not thread-safe.
module domain.log_index;

import utils.tr_text : trText, trTextOf, TrText, TrTextException;

import log_core.log_message;
import log_core.log_filter;
import log_core.log_format;
import log_core.byte_source;

import domain.index.statistics_counts : CountedRecords, LevelTally, StatisticsCounts, StatisticsTally;
import domain.index.match_scan : Found, RecordsOf, recordsArePositions, scanMatches;
import domain.index.order_growth : inOrderEnd, mergeIntoTail, MergedTail;
import domain.index.time_sort_run : OrderChangeEnd, OrderRun, orderOf,
    timesOfRecords, ViewOrder;
static import match_scan = domain.index.match_scan;
import domain.index.match_stage : MatchStage;
import domain.index.progress : PassProgress, ProgressReporter;
import domain.index.record_store : Records, RecordsLease, RecordStore, StoreTrim;
import domain.index.scan_window : ScanWindow;
import domain.index.time_summary : TimeSummaryOptions;
import domain.index.views : ViewIndexes;
import domain.ring_trim : RingRoom;
import domain.anchors;
import domain.attachments : Attachment, AttachmentBytes, attachmentOf, HeldAttachment;
import domain.index.transfers : Transfer, Transfers;
import utils.background_slot;
import utils.big_memory : BigBuffer;
import utils.fatal : dieOn;
import domain.document_item;
import domain.document : AttachmentsChanged, Document, DocumentState, GrownRow, OperationFinished, RecordRows, TextGrown, ViewCounts;

import utils.event_bus.event_bus_interface : SignalProducer;

import utils.lock_guard;

import std.typecons;

import core.time : Duration, MonoTime;

import core.sync.mutex : Mutex;
version (unittest) import utils.test_wait : testWaitLimit, waitUntil;

alias Filter = LogFilter!wchar;
alias Message = LogMessage!wchar;

//! A pass of LogIndex added rows its positions (PassProgress) don't tell of, after every
//! stage of a round added its own: the document tells the views that no operation running
//! counts them (ContentGrown). Published from the worker thread. Not overridable: of two in
//! a row, each tells its own rows
struct IndexGrown
{
    bool records; // a source loaded to its end once got more records: rows the views show
    bool anchors; // the search view listed anchors, with no search filter
    //! The order of sorted views had its tail replaced as records came (ViewIndexes.replaceOrderTail): the
    //! rows from a position on show other records. Told at once, whatever the pass does next
    bool tailMerged;
    size_t mainFrom, searchFrom; //!< of tailMerged: the first position of the main view and of the search view replaced
}

//! A pass read more text of the last record, shown while unfinished (RecordStore.findUnfinished): its rows read it from now
//! on. Told at once, before the stages after go on, however long they take: what the filter and the search make of the text
//! is checked once the pass ended (LogIndex.recheckGrown). Published from the worker thread
struct LastRecordGrown
{
    size_t record;
}

//! A pass of LogIndex ended (see LogIndex.runPass). Published from the worker
//! thread after its slot is idle: the next pass may be started at once.
struct PassFinished
{
    OperationFinished.Result result;
    TrText error; // set when result == Failed: for the user, translated where it is shown
    /// The operation that failed: the filter or the search, while what they are
    /// built over is sound. None: the source itself can't be read to its end
    Document.Operation failed;
    //! The time summary changed in the pass, however it ended: it got blocks, or stopped being usable
    //! (RecordStore.timesUsable)
    bool timesChanged;
    //! Records were counted for the statistics of the File Info page in the pass, however it ended (LogIndex.wantStatistics)
    bool statisticsChanged;
}

//! @brief The indexes of a log and the passes that bring them up to date.
//! Its own methods are called from the UI thread only; a file opened (openAttachment) and a lease
//! (leaseRecords) are read on any thread, under a hold of the log. A pass runs on the worker thread
//! of its BackgroundSlot and scans on the task pool; the mutex makes what it appends
//! (records, rows) safe to read from the UI thread meanwhile. What the parts are told
//! between passes (setViewFilter, ...) is told while no pass runs.
//! It lets the records go only once no pass reads them: the destructor stops and joins the
//! worker first, and a scan returns only once its blocks are done (utils/parallel_scan).
//! Another reader holds them (leaseRecords, openAttachment: a RecordHold): they are closed when
//! the last of the index and the holds lets them go, the index doesn't wait for the holds; a trim
//! cuts no further than the bytes held.
struct LogIndex
{
    private alias ScopedMutex = typeof(scoped!Mutex());

    private RecordStore _store; // the bytes, the format and the offsets of the records: closed by the destructor
    //! The bytes the offset index splits into records, read in blocks from a source that is read so (a file),
    //! served from the mapping of the others. It keeps its buffer within a pass and lets it go at its end: of the worker
    private ScanWindow _window;
    private ViewIndexes _views; // the rows of the main and the search view
    private MatchStage _view = MatchStage(false); // the filter of the main view
    private MatchStage _search = MatchStage(true); // the search: with no filter, it lists the anchors

    //! Records a thread filters or searches at a time (domain/index/match_scan)
    enum scanBlockLength = match_scan.scanBlockLength;

    //! Records a block scans between its checks of a cancel and of a lost file
    enum stopCheckRecords = match_scan.stopCheckRecords;

    //! Records a stage of a pass takes at a time while another stage follows
    //! it (partOf): the views of the stages after it get their rows that often, the time summary reads them
    //! while their pages are in the cache. A trial value
    enum followRecords = 16 * scanBlockLength;

    //! Records a pass counts for the statistics (wantStatistics) at most: between two of them the source is polled and a sort asked
    //! meanwhile starts, neither of which stops a pass. A trial value
    enum statisticsPortion = 64 * scanBlockLength;

    alias Operation = Document.Operation;

    // ── What a pass brings up to date (see runPass), besides the parts. Written by the UI
    // thread while no pass runs, and by the worker of a pass; read by both likewise ──

    private size_t _seenBytes; // the bytes the source had when a pass last caught up with it
    //! The tail of the bytes of the last pass, if it ended with a record cut by it, which waits
    //! for its rest where it is, maybe shown so far (RecordStore.findUnfinished); size_t.max if not. Written by the worker under the mutex
    private size_t _tailWaitedAt = size_t.max;
    private bool _loaded; // a pass reached the end of the source once: the load is over
    //! The first record held by the messages of ranges the next pass gives up (closeRanges),
    //! size_t.max: none asked. Of the UI thread while no pass runs, of the worker of a pass
    private size_t _closeRangesFrom = size_t.max;
    private enum noRecord = size_t.max;
    // The record whose text a pass read more of (LastRecordGrown), till the views follow it (recheckGrown). Of the worker of a
    // pass, of the UI thread while none runs
    private size_t _recordToRecheck = noRecord;
    private Anchors _anchors; // as they were when last told: the worker reads them
    private IndexGrown _grown; // rows its positions don't tell of were added, to be published
    private size_t _toldAttachments; // attachmentsState() AttachmentsChanged last told: of the worker
    private OrderRun _orderRun; // the change of the order of the views asked for (wantOrder): a pass of its own
    //! The records that wait (Unshown) are due to be merged into the sorted order (markBatchDue): set by
    //! the UI thread while no pass runs, cleared by the pass that merges them and by what changes the views
    private bool _batchDue;
    private Duration _lastMergeTime; // how long the last merge of a batch took (lastMergeTime): of the worker
    private StatisticsCounts _counts; // the records by level and by value, as far as counted: of the worker, under the mutex
    private bool _statisticsWanted; // wantStatistics: of the UI thread

    private BackgroundSlot _backgroundSlot;
    private ScopedMutex _mutex; // guards what a pass appends to the parts, against the UI thread
    private SignalProducer _events; // operation events, published from the worker thread

    @disable this(this); // copy constructor is disabled

    //! @param maxRecords - the records it numbers in its life at most (RecordStore); less for a test
    //! @param times - how the time summary of the records is built: the passes build it as they load them (runPass),
    //!   of a file of a timed format (RecordStore.timesUsable)
    this(ByteSource source, LogFormat format, SignalProducer events, size_t maxRecords = RecordStore.maxRecords,
        TimeSummaryOptions times = TimeSummaryOptions.init)
    {
        _events = events;
        _store = new RecordStore(source, format, maxRecords, times);
        _window = ScanWindow(_store.readableSource, ScanWindow.defaultBlock);

        _backgroundSlot = BackgroundSlot(null);

        _mutex = scoped!Mutex();
        restartCounts();

        runPass();
    }

    //! ditto
    this(ByteSource source, LogFormat format, SignalProducer events, TimeSummaryOptions times)
    {
        this(source, format, events, RecordStore.maxRecords, times);
    }

    ~this()
    {
        // Fields are destroyed in reverse declaration order, so _mutex would go
        // before _backgroundSlot joins the worker that uses it, and the records
        // must not be closed while it reads them. Stop the worker explicitly first.
        // The readers of leases aren't waited for: told to stop, the last one closes the
        // records. Waiting would hang the thread closing the document while a reader waits
        // for that thread.
        if (_store !is null) // null if the owner failed before constructing it
            _store.markClosing();
        _backgroundSlot.shutdown();
        if (_store !is null)
            _store.release();
    }

    private Mutex mutex() pure nothrow @nogc
    {
        return cast(Mutex) _mutex;
    }

    //! The format of the log
    const(LogFormat) format() const pure nothrow @nogc
    {
        return _store.format;
    }

    //! @brief Decodes the records by `format` from now on: a format of the same records
    //! (RecordStore.replaceFormat). The filter and search indexes, built by the format of
    //! before, are the caller's to build again. Asked while no pass runs
    void replaceFormat(LogFormat format)
    {
        assert(!busy, "a pass is running");
        synchronized (mutex)
        {
            _store.replaceFormat(format);
            // The descriptions of the format may tell the level of a record, and its app
            restartCounts();
        }
    }

    // The records are counted for the statistics anew, from the first one left
    private void restartCounts()
    {
        const format = _store.format;
        // A stream lets its earliest records go (trim), a file never does
        _counts = StatisticsCounts(format is null ? null : format.columns, _store.isStream, _store.first);
    }

    //! Asks the running pass to stop: it ends as cancelled, and what it brought
    //! up to date stays, so the next pass goes on from there
    void cancelCurrentOperation()
    {
        _backgroundSlot.cancel();
    }

    //! True while a pass runs: the indexes may be asked for nothing else
    bool busy()
    {
        return _backgroundSlot.busy();
    }

    // ── What the next pass builds. Asked while no pass runs: the rows of
    // before are dropped at once, not later by the worker, since the views
    // show their rows while a pass fills them ──

    //! @brief The main view shows the records `filter` matches (and the
    //! anchored ones), every record for null. The search view lists the
    //! anchors only, until a search is asked for again: it runs over the main view.
    void setViewFilter(Filter filter, Anchors anchors)
    {
        assert(!busy, "a pass is running");
        synchronized (mutex)
            _views.filterMain(filter !is null);
        _view.restart(filter, _store.first); // from the first record left
        _search.restart(null, _views.mainFirst); // the search asked for went with the view it ran over
        _recordToRecheck = noRecord; // a pass checks every record
        _anchors = anchors;
        _batchDue = false;
    }

    //! @brief The search view lists what `filter` finds in the main view (and
    //! the anchored messages), the anchors only for null
    void setSearchFilter(Filter filter, Anchors anchors)
    {
        assert(!busy, "a pass is running");
        synchronized (mutex)
            _views.clearSearch();
        _search.restart(filter, _views.mainFirst);
        _anchors = anchors;
        _batchDue = false;
    }

    //! @brief The views are to show the records by time (`ViewOrder.byTime`), or in the order of the file: a pass of
    //! its own builds the order and translates the views into it, once the views have nothing left to bring up
    //! to date (viewsBehind) and the time summary, while usable, covers the full blocks (timesBehind; runPass). The
    //! time summary may tell the records go by time already, and the sort takes the blocks it knows in order. The pass of
    //! the views builds it as its last stage, and a pass cancelled doesn't tell the bytes it took as seen, so the
    //! views stay behind after it while it had new bytes: the time summary is behind them only after a pass cut amid it
    //! whose records came with no new byte (the messages of ranges closed, the end of the source). A pass of the
    //! time summary goes first then.
    //! Records added while they are sorted join the order in the pass that loads them, or wait for a batch
    //! (Unshown says which). Asked while no pass runs
    void wantOrder(ViewOrder order)
    {
        assert(!busy, "a pass is running");
        assert(order == ViewOrder.file || !_store.isStream && _store.first == 0,
            "the records of a stream are never sorted");
        _orderRun.want(order);
        _batchDue = false;
    }

    //! @brief The records that wait (Unshown) are to be merged into the sorted order by the next pass (order_growth.mergeIntoTail), once the filter and the search cover the
    //! order: the rows from the first rank they go before show other records then (IndexGrown.tailMerged).
    //! The document asks it (domain/batch_wait) while neither runs for the user; what changes the views drops
    //! it. Asked while no pass runs
    void markBatchDue()
    {
        assert(!busy, "a pass is running");
        _batchDue = true;
    }

    //! @brief Whether the records are to be counted for the statistics of the File Info page: by their level
    //! and by the values of the columns of ColumnInfo.inStatistics (countedRecords), of a format with a column of the level only. Passes of their own count them, statisticsPortion records each, once nothing else is behind, so
    //! that a filter, a search or a sort never waits for more than the end of the one running. Not wanted any more, what was
    //! counted stays and is gone on from. Told at any time
    void wantStatistics(bool wanted) pure nothrow @nogc
    {
        _statisticsWanted = wanted;
    }

    //! The count is on, whether or not it is done: wanted, and the format has a level
    bool statisticsOn() const pure nothrow @nogc
    {
        import log_core.column_lookup : firstLevelColumn;

        return _statisticsWanted && _store.format !is null && firstLevelColumn(_store.format.columns) >= 0;
    }

    //! The records counted so far, by level and by the values of the columns summed up; none once the format is replaced.
    //! Told also while the count is not wanted, and while a pass runs
    //! @param all - set: every record found is counted, of the same moment as the numbers
    CountedRecords countedRecords(out bool all)
    {
        auto lock = LockGuard(mutex);
        all = everyFoundCounted;
        return _counts.countedRecords;
    }

    //! Every record found is counted. Also while a pass runs. With the numbers: countedRecords, which tells both of one moment
    bool foundCounted() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return everyFoundCounted;
    }

    // Under the mutex
    private bool everyFoundCounted() const pure nothrow @nogc
    {
        return _counts.covered >= _store.length;
    }

    //! Only records not counted are behind (wantStatistics). While no pass runs
    bool statisticsOnlyBehind()
    {
        return !_store.lost && !viewsBehind && !orderBehind && !timesBehind && statisticsBehind;
    }

    // Asked while no pass runs
    private bool statisticsBehind() const pure nothrow @nogc
    {
        return statisticsOn && _counts.covered < _store.length;
    }

    //! How long the last merge of a batch into the sorted order took, its work off the lock and its putting in under
    //! the lock together: the next batch waits by it (domain/batch_wait). Zero before one. Asked while no pass runs
    Duration lastMergeTime()
    {
        assert(!busy, "a pass is running");
        return _lastMergeTime;
    }

    //! @brief The records loaded that the sorted views don't show yet: they wait for a batch to be merged into the order
    //! (markBatchDue). The first of them goes back in time, or its day isn't told yet (Records.timesDecided), and those
    //! after it wait with it; or the day of records shown already turned out another (SortedTimes): then every record added
    //! waits, one that goes on in time too, and the next batch moves those shown. The records before `first` are shown, those last named not
    //! in their place yet. None waits in the order of the file
    struct Unshown
    {
        size_t first; //!< the first record not shown
        size_t count; //!< the records not shown: those from `first` on
    }

    //! ditto, read under one lock
    Unshown unshown() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        const first = _views.recordsInOrder(_store.length);
        return Unshown(first, _store.length - first);
    }

    //! @brief The pass of the order (buildsOrderOnly) gives up: the views stay as they were. Told from the UI
    //! thread while it runs; nothing once it has published the order
    void cancelOrder() nothrow @nogc
    {
        _orderRun.cancel();
    }

    //! The order asked for (wantOrder) is not the one shown. For the worker, or while no pass runs
    private bool orderBehind() const pure nothrow @nogc
    {
        return _orderRun.behind(_views);
    }

    //! @returns true if the pass running (or the last one) was started to change the order only (wantOrder).
    //!   While no pass runs, or right after runPass
    bool buildsOrderOnly() const pure nothrow @nogc
    {
        return _orderRun.ordersOnly;
    }

    //! @returns how the last pass of the order ended. While no pass runs
    OrderChangeEnd orderEnd() const pure nothrow @nogc
    {
        return _orderRun.end;
    }

    //! @returns true if the last change of the order shown moved the rows of the views (OrderRun.rowsMoved): read
    //!   once the pass ended
    bool orderMovedRows() const pure nothrow @nogc
    {
        return _orderRun.rowsMoved;
    }

    //! @returns how far the sort of the pass running has got, 0 to 1 (OrderRun.done): read on the UI thread
    //!   while it runs
    double orderDone() nothrow @nogc
    {
        return _orderRun.done(messageCount);
    }

    //! @returns the order the views show the records in
    ViewOrder shownOrder() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return orderOf(_views);
    }

    //! The time summary is usable and doesn't cover the full blocks of the records (RecordStore.timesBehind). For the
    //! worker, or while no pass runs
    private bool timesBehind() const pure nothrow @nogc
    {
        return _store.timesBehind;
    }

    //! The search was cancelled or failed: it leaves no partial results, and
    //! nothing is listed until a search is asked for
    void stopSearch()
    {
        assert(!busy, "a pass is running");
        synchronized (mutex)
            _views.clearSearch();
        _search.filter = null;
        _search.stop();
    }

    //! The filter was cancelled or failed: the main view is left with what
    //! was found, and no pass fills it until a filter is asked for. A filter
    //! that was stopped stops the search with it; a search asked for after
    //! that runs over what the main view has
    void stopViewFilter()
    {
        assert(!busy, "a pass is running");
        _view.stop();
        stopSearch();
    }

    //! @brief Asks the source for the bytes written since (PolledSource): a pass takes
    //! them, see behind(). While no pass runs
    void poll()
    {
        assert(!busy, "a pass is running");
        _store.poll();
    }

    //! @returns the first record of a file held back while messages of byte ranges are open
    //! (a file never says that no more bytes come), size_t.max if none is. While no pass runs
    size_t rangesHeldFrom()
    {
        assert(!busy, "a pass is running");
        const waits = _store.state.flow == ByteSource.Flow.idle && _store.holdsRanges;
        return waits ? _store.length : size_t.max;
    }

    //! @brief Asks the next pass to close the open messages of ranges if records are still
    //! held from `head` (rangesHeldFrom): their records are shown with what they got. While no
    //! pass runs
    void closeRanges(size_t head)
    {
        assert(!busy, "a pass is running");
        _closeRangesFrom = head;
    }

    //! The source is not the one its records were read from any more (PolledSource.truncated)
    bool sourceTruncated() const nothrow @nogc
    {
        return _store.truncated;
    }

    //! No byte will ever come to the log (ByteSource.State.ended)
    bool sourceEnded() const nothrow @nogc
    {
        return _store.state.ended;
    }

    //! Bytes of the source are on their way (ByteSource.State.expectsMore)
    bool sourceExpectsMore() const nothrow @nogc
    {
        return _store.state.expectsMore;
    }

    //! The live bytes of the source so far: from its head (the ring of a stream let those before
    //! it go, and nobody reads them)
    const(ubyte)[] liveBytes() const nothrow @nogc
    {
        return _store.liveBytes;
    }

    //! ByteSource.isStream
    bool isStream() const pure nothrow @nogc
    {
        return _store.isStream;
    }

    //! RecordStore.readsTimes: the records can be sorted by time (wantOrder)
    bool readsTimes() const pure nothrow @nogc
    {
        return _store.readsTimes;
    }

    //! The bytes the source keeps (RingSource.limit): 0, every one
    size_t ringLimit() const nothrow @nogc
    {
        return _store.ringLimit;
    }

    //! @brief What the policy of the ring decides by (domain/ring_trim), taken at once: where the live
    //! records begin (RecordStore.firstOffset), where trim() could cut now (RecordStore.trimBound:
    //! 0, nowhere; trimBoundUnleased), where the bytes the source counts end (ByteSource.State.tail). Also while a
    //! pass runs
    //! @param pastScanned - the bounds of a cut past what is split (RecordStore.trim)
    RingRoom ringRoom(bool pastScanned = false) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return RingRoom(_store.firstOffset, _store.trimBound(pastScanned), _store.trimBoundUnleased(pastScanned),
            _store.state.tail);
    }

    //! The leases of records before `offset` are asked to give their room (RecordStore.askRoom). Also
    //! while a pass runs
    void askRoom(size_t offset) nothrow
    {
        auto lock = LockGuard(mutex);
        _store.askRoom(offset);
    }

    //! The source takes no more bytes: its holder trims it no more (RingSource.stopTaking)
    void stopTaking() nothrow
    {
        _store.stopTaking();
    }

    //! @return true if a pass has something to do: the source has bytes not
    //! split into records, records held for the parts of a message that its
    //! end lets out, a load no byte will end (only of a source that is filling it waits for the next ones), an
    //! index doesn't cover what it is built over, the time summary doesn't cover the full blocks of the records, or
    //! the statistics are wanted (wantStatistics) and don't count every record yet
    bool behind()
    {
        assert(!busy, "a pass is running");
        return viewsBehind || !_store.lost && (orderBehind || timesBehind || statisticsBehind);
    }

    //! behind() without the order, the time summary and the count for the statistics: what the views and the load need. Not while a pass runs
    bool viewsBehind()
    {
        assert(!busy, "a pass is running");
        const state = _store.state;
        if (state.unreadable)
            return false;
        if (state.tail != _seenBytes || _closeRangesFrom != size_t.max)
            return true;
        // A source may tell its end without more bytes: the records held for the parts of a
        // message, and a record cut by the end of the data, are let out
        if (state.ended && !_store.full && (_store.holding || _store.scannedBytes < state.tail))
            return true;
        // The load isn't over, and no byte tells it: a source that was filling ended (its load, which went on till
        // then, is over or fails), or the pass of an empty file was cancelled before it began. While it is filling
        // the next bytes, or its end, bring a pass
        if (!_loaded && !state.filling)
            return true;
        if (_view.behind(_views.recordsInOrder(_store.length)))
            return true;
        // Sorted, records that wait for a batch the document said is due (markBatchDue)
        if (_batchDue && _views.recordsInOrder(_store.length) < _store.length)
            return true;
        return _search.behind(viewLength());
    }

    //! The rows of the main view. For the worker, or while no pass runs
    private size_t viewLength() const pure nothrow @nogc
    {
        return _views.mainLength(_store.length);
    }

    //! @brief Starts a pass in the background: it brings the indexes up to
    //! date with the source and with what was asked for (setViewFilter,
    //! setSearchFilter), each over the range it doesn't cover yet: the offset
    //! index over the new bytes, the filter index over the new records, the
    //! search index over the new rows of the main view. A stage takes a part
    //! at a time while another follows it (partOf), so the views grow as the
    //! pass goes: the filter and a search follow the load, a search follows the
    //! filter, and the anchors with no search follow the load but not a filter
    //! alone, listed at its end; a rebuild is the same pass from zero. The time
    //! summary (RecordStore.timesUsable) is the last stage of each round of the pass: it builds every full block
    //! the stages before added, so the load goes in parts while it follows (partOf) and the time summary has
    //! no pass of its own; a pass with only the time summary behind runs that stage alone, no operation. Sorted by time,
    //! the first stage of each round grows the order (growOrder: the records in time appended, a batch due merged
    //! into its tail). A change of the order asked for (wantOrder) runs as a pass of its own once nothing else is
    //! behind (buildsOrderOnly: decided as it starts), and records are counted for the statistics of the File Info page (wantStatistics) by passes of their
    //! own after that. Reports
    //! its own facts only, which operations they are of is the document's to say:
    //! PassProgress* (how far it got: throttled, and every time the load reaches the end
    //! of its bytes or the filter covers the records after it), IndexGrown when it added
    //! rows its positions don't tell of (a source that was loaded got more, anchors
    //! listed with no search, a batch merged: tailMerged, amid the pass), then PassFinished, after the slot is idle.
    //! A pass that was cancelled leaves what it did: the next one goes on. An Error in
    //! the pass or its end is fatal (utils/fatal): it may leave the mutex of the index held.
    //! @return false if a pass is running
    bool runPass()
    {
        // Called from the UI thread only, so the slot can't become busy
        // between this check and runTask() below.
        if (_backgroundSlot.busy())
            return false;
        // Decided before it starts: the worker reads it
        // The order after the views and the time summary (wantOrder): a time summary behind them alone is built first
        const ordersOnly = !viewsBehind && !timesBehind && orderBehind;
        const statisticsOnly = statisticsOnlyBehind;
        _orderRun.passStarts(ordersOnly);

        // Stays Failed unless the pass returns normally: an Error a test caught (utils/fatal) is a failure
        auto finished = PassFinished(OperationFinished.Result.Failed,
            trText("the operation was terminated unexpectedly"));
        auto events = _events;

        const bool started = _backgroundSlot.runTask((BackgroundSlot.Ctx* ctx) {
            auto progress = ProgressReporter(events);
            scope (exit)
                _window.release(); // a pass that is cancelled or fails lets the buffer go too
            Operation stage = Operation.None; // the one the pass is at
            const timesBefore = _store.timesCovered, usableBefore = _store.timesUsable;
            const countedBefore = _counts.covered;
            scope (exit)
                finished.statisticsChanged = _counts.covered != countedBefore;
            scope (exit)
                finished.timesChanged = _store.timesCovered != timesBefore || _store.timesUsable != usableBefore;
            try
            {
                if (ordersOnly)
                    orderPass();
                finished.result = ordersOnly || (statisticsOnly ? countStatistics(ctx) : pass(ctx, progress, stage))
                    ? OperationFinished.Result.Completed : OperationFinished.Result.Cancelled;
                finished.error = TrText.init;
            }
            catch (Exception e)
            {
                finished.result = OperationFinished.Result.Failed;
                finished.error = trTextOf(e); // its template: translated where it is shown
                // A lost source fails whatever stage reads it
                finished.failed = _store.lost ? Operation.None : stage;
            }
            // A bug (an assert, a range, the memory): the pass may have left the lock of the index held, and
            // the UI thread would hang on its next take without a word
            catch (Throwable e)
                dieOn("a pass of the index", e);
        }, () {
            // Not told, the end of the pass would be waited for for good
            try
                events.publish(finished);
            catch (Throwable e)
                dieOn("the end of a pass of the index", e);
        });

        if (!started) // slot is shutting down
        {
            _events.publish(PassFinished(OperationFinished.Result.Cancelled));
            return false;
        }
        return true;
    }

    //! @return true once the file can't be read any more (e.g. its disk was
    //! removed). Nothing read from it can be trusted from then on.
    bool sourceLost() nothrow @nogc
    {
        return _store.lost;
    }

    //! A pass reached the end of the source once: the load is over. While no pass runs
    bool loadReached() const pure nothrow @nogc
    {
        return _loaded;
    }

    //! @throws Exception if the file is lost: fails the running operation
    private void enforceSourceAvailable()
    {
        if (_store.lost)
            throw new TrTextException(sourceLostText(_store.isStream));
    }

    /// The error of an operation the loss of the file fails
    static TrText sourceLostText(bool stream = false) @safe
    {
        return stream ? trText("the stream is no longer available") : trText("the file is no longer available");
    }

    //! @return the size of the log in bytes, as its source has it now: kept
    //! once its file is lost
    ulong byteSize() const nothrow @nogc
    {
        return _store.state.tail;
    }

    //! @brief The head of the log before `upToOffset` goes (RecordStore.trim): its records, their
    //! rows from the top of the views, the files they opened. Not past the bytes held (a lease, a
    //! file opened): their readers read on. The numbers and the positions of what is left stay; a
    //! pass goes on from them. While no pass runs
    //! @param pastScanned - as RecordStore.trim takes it
    StoreTrim trim(size_t upToOffset, bool pastScanned = false)
    {
        assert(!busy, "a pass is running");
        synchronized (mutex)
        {
            const cut = _store.trim(upToOffset, pastScanned);
            if (cut.moved)
            {
                const first = _store.first;
                _views.trim(first);
                // What the stages are built over starts later: a pass goes on from there
                _view.dropBefore(first);
                _search.dropBefore(_views.mainFirst);
                _counts.dropBefore(first);
            }
            return cut;
        }
    }

    //! The first message left (trim): those before it are gone, the numbers stay
    size_t firstMessage() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _store.first;
    }

    //! @return the number of messages in the file (the offset index)
    size_t messageCount() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _store.length;
    }

    //! The files sent in the log found so far (domain/attachments): named by the records
    //! that opened them, read on the calling thread
    Attachment[] attachments()
    {
        const format = _store.transferring;
        if (format is null)
            return null;
        Transfer[] transfers;
        size_t[] firstPackets; // their offsets, Transfers.none for none
        bool loading;
        size_t first; // the transfers before it went with the head of the log (trim)
        synchronized (mutex)
        {
            const catalog = &_store.transfers();
            first = catalog.first;
            transfers = new Transfer[catalog.length - first];
            firstPackets = new size_t[transfers.length];
            foreach (i, ref t; transfers)
            {
                t = (*catalog)[first + i];
                firstPackets[i] = catalog.firstPacketOffset(first + i);
            }
            loading = !completeNow;
        }
        // On the UI thread, the one that trims: the records read stay meanwhile
        const data = _store.data;
        auto list = new Attachment[transfers.length];
        foreach (i, ref a; list)
        {
            const opening = format.transferOf(data, transfers[i].offset);
            const firstPacket = firstPackets[i] != Transfers.none
                ? format.transferOf(data, firstPackets[i]) : TransferMessage.init;
            a = attachmentOf(first + i, transfers[i], opening, firstPacket, loading);
        }
        return list;
    }

    //! @brief Opens the attachment `id` to be read on any thread (Document.openAttachment): its
    //! packets in turn as they are now, the head of the log held from the record that opened it
    //! (RecordHold), the ring of a stream cuts no further till it is closed. Throws
    //! TrTextException: no such file in the log, the log doesn't have its start (never had, or its
    //! ring let it go)
    AttachmentBytes openAttachment(size_t id)
    {
        synchronized (mutex)
        {
            const format = _store.transferring;
            const catalog = &_store.transfers();
            if (format is null || id >= catalog.length)
                throw new TrTextException(trText("no such file in the log"));
            if (id < catalog.first) // the ring of a stream let it go
                throw new TrTextException(trText("the start of this file is no longer in the log"));
            const t = (*catalog)[id];
            // Under the lock: a trim lets the head of the catalog go
            const offsets = catalog.inTurnOffsets(id);
            if (offsets.length == 0 && !t.complete) // complete with none: a file of no bytes
                throw new TrTextException(trText("the log doesn't have the start of this file"));
            // Its records stay till it is read: the ring of a stream would cut them meanwhile
            auto hold = _store.hold(t.offset);
            if (!hold.held)
                throw new TrTextException(trText("the start of this file is no longer in the log"));
            return new HeldAttachment(hold, offsets, t.started ? t.size : 0, t.complete, format);
        }
    }

    //! Every record the bytes taken hold is found: nothing is left to split but a record
    //! cut by the end, which waits for its rest where it is (`_tailWaitedAt`; the records held
    //! for the parts of a message that is still open wait the same way). A source that ended
    //! lets those out: they are found once a pass did it
    private bool allRecordsIndexed(in ByteSource.State state) const nothrow @nogc
    {
        if (_store.full)
            return true; // the rest is not taken (RecordStore.full), not waited for
        if (state.ended)
            return _store.scannedBytes == state.tail && !_store.holding;
        return _store.scannedBytes == state.tail || _tailWaitedAt == state.tail;
    }

    //! The log is loaded: no bytes are on their way and every record of the bytes taken is
    //! found. Not `_loaded`, which is once for good: a source that grows has records to come
    //! again. Of any thread; the worker, which holds the mutex, asks completeNow
    bool complete() nothrow @nogc
    {
        return state.complete;
    }

    //! `complete` of a caller that owns the indexes: the worker, or one that holds the mutex
    private bool completeNow() const nothrow @nogc
    {
        const state = _store.state;
        return !state.expectsMore && allRecordsIndexed(state);
    }

    //! What the files sent in the log were told as (AttachmentsChanged): the messages of
    //! transfers taken, and whether every record was found then; 0 while there are none.
    //! Of the worker thread, the writer of the catalog
    private size_t attachmentsState() const nothrow @nogc
    {
        const messages = _store.transfers.messages;
        return messages == 0 ? 0 : messages * 2 + (completeNow ? 1 : 0);
    }

    //! What the index has loaded now: the bytes split, the bytes, the records to read. The
    //! rest of DocumentState is the document's
    DocumentState state() nothrow @nogc
    {
        DocumentState state;
        auto lock = LockGuard(mutex);
        state.loadedBytes = _store.scannedBytes;
        state.records = _store.length;
        state.firstRecord = _store.first;
        const source = _store.state;
        state.totalBytes = source.tail;
        state.receivedBytes = source.received;
        state.head = source.head;
        state.expectsMore = source.expectsMore;
        state.link = source.link;
        state.spoolFailed = source.spoolFailed;
        state.damaged = source.damaged;
        state.indexed = allRecordsIndexed(source);
        state.attachments = _store.transferring is null ? 0
            : _store.transfers.length - _store.transfers.first;
        return state;
    }

    //! @brief A lease of the records found so far, to read on any thread (RecordsLease):
    //! they stay open while it is held, the index closed meanwhile marks them closing
    RecordsLease leaseRecords() nothrow
    {
        auto lock = LockGuard(mutex);
        return _store.lease();
    }

    //! The records found so far, to read on the calling thread or give to another one
    private Records records() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _store.records;
    }

    //! @brief Updates the filter and search indexes in place after an anchor
    //! change, without rebuilding them. An anchored message is listed in both;
    //! an un-anchored one stays only where it matches by itself. Only where an
    //! index covers the message: a pass lists it, or not, when it gets there,
    //! by `anchors`. The positions the search covers follow the rows of the
    //! main view it moved.
    //! Must be called from the UI thread while no pass is running.
    //! @param anchors - the anchors after the change: a later pass reads them
    //! @return the views its row came into or left
    RecordRows updateAnchor(size_t msgIndex, bool anchored, Anchors anchors)
    {
        assert(!_backgroundSlot.busy(), "indexes are being built");

        _anchors = anchors;
        if (msgIndex < _store.first)
            return RecordRows(msgIndex); // gone with the head of the log: no row shows it
        if (msgIndex >= _views.recordsInOrder(_store.length))
            return RecordRows(msgIndex); // added since the sort, waiting for a batch: shown once the order takes it
        auto main = Place.listed, search = Place.listed;
        if (!anchored)
        {
            // Whether the message stays in each view by its own match, worked out before the lock: it decodes. The
            // search runs over the main view: a message hidden by the view filter is not a search result either
            const inView = !_views.mainFiltered || (_view.filter !is null && messageMatches(_view.filter, msgIndex));
            const inSearch = inView && _search.filter !is null && messageMatches(_search.filter, msgIndex);
            main = inView ? Place.asIs : Place.unlisted;
            search = inSearch ? Place.asIs : Place.unlisted;
        }
        synchronized (mutex)
            return place(msgIndex, main, search);
    }

    //! @brief The views follow the text that came to the last record, shown while unfinished (LastRecordGrown):
    //! what a filter and the search made of the text before may be otherwise now. An anchored record stays; a filter or
    //! a search stopped keeps what it has. The record is remembered however the pass that read the text ended, till this
    //! call, which forgets it, or till the views are built anew (setViewFilter).
    //! Must be called from the UI thread while no pass is running.
    //! @param hasAnchor - the anchors of now: those set while the pass ran, not given yet by updateAnchor, among them
    //! @param grown - the record, the views its row came into or left, and where it is or was there
    //! @return false if no row came or went. So too of a record no view holds: gone with the head of the log, or waiting
    //!   for a batch of a sorted view, which checks it; and of a source lost, whose bytes tell nothing
    bool recheckGrown(scope bool delegate(size_t record) const pure nothrow @nogc hasAnchor, out TextGrown grown)
    {
        assert(!busy, "a pass is running");
        const record = _recordToRecheck;
        _recordToRecheck = noRecord;
        if (record == noRecord || record < _store.first || record >= _views.recordsInOrder(_store.length))
            return false;
        // Before the lock: it decodes
        auto main = Place.asIs, search = Place.asIs;
        const anchored = hasAnchor(record);
        if (_view.live)
            main = anchored || messageMatches(_view.filter, record) ? Place.listed : Place.unlisted;
        if (_search.live)
            search = anchored || main != Place.unlisted && _search.filter !is null && messageMatches(_search.filter, record)
                ? Place.listed : Place.unlisted;
        if (_store.lost)
            return false; // decoded of zeros
        synchronized (mutex)
        {
            const before = rowsOf(record);
            place(record, main, search);
            const after = rowsOf(record);
            grown = TextGrown(record, movedRow(before.main, after.main), movedRow(before.search, after.search));
        }
        return grown.moved;
    }

    //! @returns the rows of the last record, whose text grew, where the views show it now
    TextGrown grownInPlace(size_t record)
    {
        synchronized (mutex)
            return rowsOf(record);
    }

    // The rows of the record as the views are: stayed, or none. Under the mutex
    private TextGrown rowsOf(size_t record) const nothrow @nogc
    {
        auto grown = TextGrown(record);
        if (_views.mainPositionOf(record, _store.length, grown.main.position))
            grown.main.fate = GrownRow.Fate.stayed;
        if (_views.searchPositionOf(record, grown.search.position))
            grown.search.fate = GrownRow.Fate.stayed;
        return grown;
    }

    // What became of a row of a view, by where it was and where it is
    private static GrownRow movedRow(GrownRow before, GrownRow after) pure nothrow @nogc
    {
        if (before.fate == after.fate)
            return after;
        return after.fate == GrownRow.Fate.stayed ? GrownRow(GrownRow.Fate.came, after.position)
            : GrownRow(GrownRow.Fate.left, before.position);
    }

    //! What place() makes of a record in a view
    private enum Place
    {
        asIs, // it stays, or stays out; of the search too, but for a record the main view doesn't show: it is no result
        listed,
        unlisted,
    }

    //! @brief Puts the record in the main view and in the search, or takes it out, in place. Not where a stage that goes on
    //! hasn't got to it: it decides itself when it does. A main view whose filter was stopped is changed too, no pass
    //! would: a caller that is to leave it asks for `asIs`; a search stopped never is. The search runs over the main view: a record that
    //! isn't there is no result, and the rows it covers follow the row that came or went. A row the search takes next is
    //! taken now, as a pass would: `search` is what the search makes of it. Under the mutex, while no pass runs
    //! @param record - one the order of the views holds
    //! @return the views its row came into or left
    private RecordRows place(size_t record, Place main, Place search) nothrow @nogc
    {
        auto rows = RecordRows(record);
        size_t rank, position; // what the filter covers are ranks; where the main view shows the record, or would
        _views.rankOf(record, rank);
        bool shown = _views.mainPositionOf(record, _store.length, position);
        // No pass gets to the rows of a stopped filter any more: the record is put there, or taken out, here
        if (_views.mainFiltered && !_view.stopped && !_view.covers(rank))
            return rows;
        if (_views.mainFiltered && main != Place.asIs)
            rows.main = main == Place.listed ? _views.listMain(record, position) : _views.unlistMain(record, position);

        const searched = _search.covers(position);
        if (rows.main)
        {
            shown = main == Place.listed;
            _search.moved(position, shown); // it covers the same rows as before
        }
        if (!shown)
            search = Place.unlisted;
        if (search != Place.asIs && (searched || shown && _search.takeNext(position)))
            rows.search = search == Place.listed ? _views.listSearch(record) : _views.unlistSearch(record);
        return rows;
    }

    //! @brief The records a stage of a pass takes at a time: a part while a stage after it
    //! gets its rows as it goes, or the time summary follows the load (timesFollowLoad): followRecords; else all
    //! of them. The search does with a
    //! search of its own; without one it lists the anchors as the load goes, so the search
    //! view shows them before the end of the file, but not as a filter goes: a filter cut
    //! into parts scans slower, for at most a few rows a little sooner. For the worker, or
    //! while no pass runs
    private size_t partOf(Operation stage) const pure nothrow @nogc
    {
        const load = stage == Operation.BuildOffsetIndex;
        // live: the search stage lists the anchors when it has no search
        const follows = _search.wantsRows || load && (_view.wantsRows || _anchors.length > 0 && _search.live);
        return follows || load && timesFollowLoad ? followRecords : size_t.max;
    }

    //! @brief The time summary follows the load (RecordStore.timesUsable): it reads the records of a part while
    //! their pages are still in the cache, not the whole file once more after it. For the worker, or while no pass
    //! runs
    private bool timesFollowLoad() const pure nothrow @nogc
    {
        return _store.timesUsable;
    }

    private bool messageMatches(const(Filter) filter, size_t msgIndex)
    {
        Message msg;
        if (!records.decode(msgIndex, msg))
            return false;
        return filter.matches(msg);
    }

    // ── A pass, on the worker thread ──

    //! The bytes a pass splits into records and how far their load is
    private struct PassBytes
    {
        const(ubyte)[] data; // the bytes of this pass: a source that grows meanwhile is taken by the next one
        size_t head; // where its live ones begin: it moves only between passes
        bool final_; // no more bytes will come
        bool loading; // the end of the source wasn't reached yet
        bool grows; // a source that was loaded got more
        bool tailWaits; // the last bytes are the start of a record still to come, or of the unfinished one shown
        bool filling; // a file being made (ByteSource.State.filling): its load is over once it ended
        ulong expected; // the bytes it will have, as far as known (ByteSource.State.expected)
    }

    //! How far a pass has got, by its positions
    private PassProgress positions(ref const PassBytes bytes) const pure nothrow @nogc
    {
        PassProgress p;
        p.loadedBytes = _store.scannedBytes;
        // A file being made: its load goes as far as the bytes it will have
        p.bytes = bytes.filling && bytes.expected > bytes.data.length ? bytes.expected : bytes.data.length;
        p.loadBehind = (_store.scannedBytes < bytes.data.length && !bytes.tailWaits && !_store.full)
            || (bytes.loading && bytes.filling);
        p.records = _views.recordsInOrder(_store.length); // what the filter goes over
        p.filtered = _view.live ? _view.scanned : p.records;
        p.rows = viewLength();
        p.searched = _search.live ? _search.scanned : p.rows;
        p.head = bytes.head;
        p.firstRecord = _store.first;
        p.firstRow = _views.mainFirst;
        return p;
    }

    //! @brief Brings the indexes up to date, see runPass: a stage after
    //! another, each over what the one before it has added, until none has
    //! anything left
    //! @param stage - set to the filter or the search while the pass is at it,
    //!   None otherwise: tells which one a failure is of
    //! @return false if it was cancelled
    private bool pass(BackgroundSlot.Ctx* ctx, ref ProgressReporter progress, ref Operation stage)
    {
        // The state is taken once and the bytes cut at its tail: a source that got its last
        // ones in between would have the record cut by the end of `data` taken for a whole one
        PassBytes bytes;
        const source = _store.state;
        bytes.final_ = source.ended;
        bytes.data = _store.data[0 .. source.tail];
        bytes.head = source.head;
        bytes.loading = !_loaded;
        bytes.grows = _loaded;
        bytes.filling = source.filling;
        bytes.expected = source.expected;
        // A file of an archive that couldn't be unpacked to its end: the load fails with why
        if (source.ended && !source.failure.empty)
            throw new TrTextException(source.failure);
        scope void delegate() told = () { progress.report(positions(bytes)); };
        // Whatever it moved: the document decides the end of a stage by it
        scope void delegate() toldNow = () { progress.report(positions(bytes), true); };
        bool coveringTold = false; // the filter covers the records found: told since it last grew

        // Each stage sets `worked` when what it covers moved; the time summary, the last, builds all of its blocks
        for (;;)
        {
            if (ctx.cancelled)
                return false;
            stage = Operation.None;
            enforceSourceAvailable();
            bool worked = false;

            // The order of sorted views, over the records the rounds before added (their times are what it reads)
            if (_views.sorted && _views.recordsInOrder(_store.length) < _store.length)
            {
                const grown = growOrder(ctx, offsetsBehind(bytes), stage);
                if (grown == OrderGrowth.stopped)
                    return false;
                worked |= grown == OrderGrowth.grew;
            }

            // The offset index: over the bytes not split into records yet, and the
            // records held for the parts of a message once no more bytes will come
            if (offsetsBehind(bytes))
            {
                const before = _store.length;
                // All of them at once unless a stage follows
                const part = partOf(Operation.BuildOffsetIndex);
                if (!scanOffsets(ctx, bytes, part, told))
                    return false;
                worked = true;
                // Sorted, the rows grow by the order (growOrder)
                _grown.records |= bytes.grows && !_views.sorted && _store.length != before;
            }
            // The messages of ranges the document gives up, once the new bytes are split: they
            // may have closed the one waited for
            if (_closeRangesFrom != size_t.max && !offsetsBehind(bytes))
            {
                if (_store.holdsRanges && _store.length == _closeRangesFrom)
                {
                    synchronized (mutex)
                        _store.closeRanges();
                    worked = true;
                    _grown.records |= bytes.grows && !_views.sorted && _store.length != _closeRangesFrom;
                }
                _closeRangesFrom = size_t.max;
            }
            // The load is over, whatever follows it: told at once
            if (bytes.loading && !bytes.filling
                && (_store.scannedBytes == bytes.data.length || bytes.tailWaits || _store.full))
            {
                toldNow();
                bytes.loading = false;
                _loaded = true;
            }

            // The filter index: over the ranks of the records it doesn't cover (the records in the order of the
            // file, unless sorted). The blocks read the order off the lock: only a pass of its own changes it
            const records = _views.recordsInOrder(_store.length);
            if (_view.behind(records))
            {
                stage = Operation.BuildFilterIndex;
                const part = partOf(Operation.BuildFilterIndex);
                const from = _view.scanned;
                const to = records - from > part ? from + part : records;
                if (!collectMatches(ctx, false, from, to,
                        _views.sorted ? (size_t first, size_t[] into) => _views.recordsOfRanks(first, into)
                            : recordsArePositions, _view.filter,
                        (size_t done) { _view.scanned = done; told(); }))
                    return false;
                worked = true;
                coveringTold = false;
                stage = Operation.None;
            }
            // The filter covers the file, while a search may go on over its view: told at once
            if (!bytes.loading && !_view.behind(records) && !coveringTold)
            {
                toldNow();
                coveringTold = true;
            }

            // The search index: over the rows of the main view it doesn't cover
            const positions = viewLength();
            if (_search.behind(positions))
            {
                stage = Operation.BuildSearchIndex;
                const from = _search.scanned;
                if (_search.filter is null)
                    // A view shown as ready by now counts them by IndexGrown
                    _grown.anchors |= listAnchors(from, positions);
                // The blocks read the filter index off the lock: nothing writes it while they run (the
                // order and filter stages of this pass are done, the pass of the order is another pass, anchors and
                // filters change only with no pass running)
                else if (!collectMatches(ctx, true, from, positions,
                        (size_t first, size_t[] into) => _views.mainRecordsAt(first, into),
                        _search.filter, (size_t done) { _search.scanned = done; told(); }))
                    return false;
                worked = true;
                stage = Operation.None;
            }

            // The time summary, last: every full block the stages before added, after their ends were told.
            // It sets no `worked`: it builds all it has to, so the next round has nothing of it to do
            if (timesBehind && !buildTimes(ctx))
                return false;

            // Rows the positions don't tell of, after every stage has added its own:
            // a view shown as ready counts them on this. Kept for the next
            // pass if this one is stopped before
            if (_grown != IndexGrown.init)
            {
                _events.publish(_grown);
                _grown = IndexGrown.init;
            }
            const attachments = attachmentsState;
            if (attachments != _toldAttachments)
            {
                _toldAttachments = attachments;
                _events.publish(AttachmentsChanged());
            }
            if (!worked)
                break;
        }

        enforceSourceAvailable(); // the last step may have read zeros
        _seenBytes = bytes.data.length;
        synchronized (mutex)
            _tailWaitedAt = bytes.tailWaits ? bytes.data.length : size_t.max;
        // Every index covers what it is built over; the load of a file being made goes on
        assert(!bytes.loading || bytes.filling);
        toldNow();
        return true;
    }

    // What growOrder did
    private enum OrderGrowth
    {
        none, // the order is as it was
        grew, // records joined it
        stopped, // the pass was cancelled, or the index is closing
    }

    //! @brief The stage of the order of sorted views as the log grows (domain/index/order_growth): the records
    //! after it that go on in time after its last rank are appended to it at once (the filter and the search
    //! check their ranks in the stages after), up to the first whose day may still change (Records.timesDecided: times
    //! with no date); the rest, once due (markBatchDue) and the filter and the search cover
    //! the order, merged into its tail, the ranks of both indexes there with them, published at once
    //! (IndexGrown.tailMerged). Records of the order whose day turned out another since they were sorted
    //! (SortedTimes) are merged anew with them; none is appended till then, the order isn't by time. The order is
    //! read off the lock: only this thread writes it
    //! @param moreComes - the pass has bytes to split yet: a batch due waits for them, they may tell the day of records
    //!   added, which would be merged twice
    //! @param stage - set to the filter or the search while it checks the records merged, as their stages do
    //! @return grew if records joined the order: appended (_grown.records, published with the pass) or merged (an
    //! IndexGrown of its own published already); stopped if cancelled or closing
    private OrderGrowth growOrder(BackgroundSlot.Ctx* ctx, bool moreComes, ref Operation stage)
    {
        import core.exception : onOutOfMemoryError;
        import domain.index.order_tail : OrderTailPlan, planTail;
        import domain.index.record_order : RecordSpan;
        import std.algorithm.comparison : min;

        const records = _store.records;
        const times = timesOfRecords(records);
        const length = _views.recordsInOrder(_store.length);
        const kept = _views.recordsKept(times);
        size_t inOrder = length; // the records before it are in the order, or join it at once
        if (kept == length && times.decided > length)
            inOrder = min(inOrderEnd(times, _views.order), times.decided);
        enforceSourceAvailable(); // zeros of a lost file read as no time
        auto grew = OrderGrowth.none;
        if (inOrder > length)
        {
            RecordSpan[1] spans = [RecordSpan(cast(uint) length, cast(uint) inOrder)];
            OrderTailPlan plan; // worked out off the lock: under it the spans are put in
            if (!_views.order.planTail(length, spans[], plan))
                onOutOfMemoryError();
            synchronized (mutex)
                _views.appendOrderTail(plan);
            _grown.records = true;
            grew = OrderGrowth.grew;
        }
        if (inOrder == times.length || !_batchDue || moreComes || _view.behind(_views.recordsInOrder(_store.length))
            || _search.behind(viewLength()))
            return grew;

        const mergeStart = MonoTime.currTime;
        MergedTail tail;
        // None to take out: all of the order stays, with the records that joined it above
        const stay = kept < length ? kept : _views.recordsInOrder(_store.length);
        if (!mergeIntoTail(times, _views, stay, () => ctx.cancelled,
                (size_t from, size_t to, ref BigBuffer!uint filterRecords, ref BigBuffer!uint searchRecords) =>
                batchMatches(ctx, from, to, filterRecords, searchRecords, stage), tail))
        {
            if (!ctx.cancelled)
                enforceSourceAvailable();
            return OrderGrowth.stopped;
        }
        stage = Operation.None;
        enforceSourceAvailable();
        bool replaced;
        synchronized (mutex)
            replaced = _views.replaceOrderTail(tail.rank, tail.order, tail.filter, tail.search, tail.times);
        if (!replaced) // thrown off the lock
            onOutOfMemoryError();
        _batchDue = false;
        _lastMergeTime = MonoTime.currTime - mergeStart;
        // Both checked the records merged: they cover the order and the main view as they did before
        if (_view.live)
            _view.scanned = _views.recordsInOrder(_store.length);
        if (_search.live)
            _search.scanned = viewLength();
        _grown.records = true;
        _grown.tailMerged = true;
        _grown.mainFrom = _views.mainPositionOfRank(tail.rank); // of the worker, the only writer
        _grown.searchFrom = _views.searchPositionOfRank(tail.rank);
        _events.publish(_grown); // at once: the rows after the rank show other records now
        _grown = IndexGrown.init;
        return OrderGrowth.grew;
    }

    //! @brief The records [from, to) added after a sorted order (or merged into it anew), as its filter and search see them (BatchMatches):
    //! into `filterRecords` those the filter of the main view shows (filtered, the filter not stopped), into
    //! `searchRecords` those the search lists over the main view (none over a filter stopped). `stage` is the
    //! filter's or the search's while it checks them. The rules are those of the stages of the filter, the
    //! search and the anchors listed (runPass, collectMatches, listAnchors; ViewIndexes.listAnchors), checked
    //! here a batch at a time: the stages scan positions, the anchors alone by their sorted list, a batch its
    //! records. A filter or a search stopped checks none: the rows of its unfinished view merged anew go from it.
    //! The test "the views after a batch merged are those of the whole log sorted anew" holds both to
    //! one result. @return false if the pass was cancelled or the index is closing
    private bool batchMatches(BackgroundSlot.Ctx* ctx, size_t from, size_t to, ref BigBuffer!uint filterRecords,
        ref BigBuffer!uint searchRecords, ref Operation stage)
    {
        const filtered = _views.mainFiltered;
        if (filtered && _view.live)
        {
            stage = Operation.BuildFilterIndex;
            if (!scanFound(ctx, from, to, recordsArePositions, _view.filter, (size_t, const(uint)[] found) {
                    foreach (record; found)
                        filterRecords.append(record);
                    return true;
                }))
                return false;
        }
        if (!_search.live || filtered && !_view.live)
            return true;
        stage = Operation.BuildSearchIndex;
        // The records of the main view among them: the positions of the search over them
        const(uint)[] shown = filtered ? filterRecords[] : null;
        const count = filtered ? shown.length : to - from;
        size_t recordOf(size_t position) => filtered ? shown[position] : from + position;
        if (_search.filter is null)
        {
            // The anchors alone
            foreach (position; 0 .. count)
                if (_anchors.has(recordOf(position)))
                    searchRecords.append(cast(uint) recordOf(position));
            return true;
        }
        scope RecordsOf recordsOf = (size_t first, size_t[] into) {
            foreach (i, ref record; into)
                record = recordOf(first + i);
        };
        return scanFound(ctx, 0, count, recordsOf, _search.filter, (size_t, const(uint)[] positions) {
            foreach (position; positions)
                searchRecords.append(cast(uint) recordOf(position));
            return true;
        });
    }

    //! @brief Appends to the offset index the records of the bytes not split
    //! yet, `part` of them at most; the last one shown while unfinished once it is read so far (RecordStore.findUnfinished)
    //! @param bytes - its tailWaits is set if the bytes left are the start of a
    //!   record that isn't whole yet (a source that isn't complete): a later pass takes it
    //! @return false if the pass was cancelled
    private bool scanOffsets(BackgroundSlot.Ctx* ctx, ref PassBytes bytes, size_t part, scope void delegate() told)
    {
        size_t taken = 0;
        while (offsetsBehind(bytes) && taken < part)
        {
            if (ctx.cancelled)
                return false;
            enforceSourceAvailable();

            const bunch = _window.findRecords(_store, bytes.data.length, bytes.final_);
            enforceSourceAvailable(); // zeros of a lost file are no record waiting for its end
            if (_store.restWaits(bunch))
            {
                assert(!bytes.final_, "scanning must make progress");
                bytes.tailWaits = true;
            }
            const last = _store.length - 1; // the one bunch.lastChanged is of
            bool appended = true;
            synchronized (mutex)
            {
                // At once, not when the pass ends: the files told within the pass are of a log
                // that has it
                if (bytes.tailWaits)
                    _tailWaitedAt = bytes.data.length;
                if (_store.takes(bunch))
                    appended = _store.append(bunch);
            }
            // Of a store full too: the bunch refused closed it
            if (bunch.lastChanged)
            {
                _recordToRecheck = last;
                _events.publish(LastRecordGrown(last));
            }
            if (!appended)
            {
                if (_store.full)
                    break; // a stream that numbers no more ends with what it has (RecordStore.full)
                throw new TrTextException(trText("the offset index can't grow: too many records or not enough memory"));
            }
            taken += bunch.found.count;
            told(); // a tail that waits is the last: offsetsBehind
        }
        return true;
    }

    //! @returns true if the offset index has bytes to split into records, or records
    //! held for the parts of a message (RecordStore.holding) that the end of the data
    //! lets out
    private bool offsetsBehind(ref const PassBytes bytes) const nothrow @nogc
    {
        if (bytes.tailWaits || _store.full)
            return false;
        return _store.scannedBytes < bytes.data.length || bytes.final_ && _store.holding;
    }

    //! @brief Builds the order asked for (wantOrder) and the views in it (domain/index/time_sort_run), then
    //! shows them at once under the mutex; the old ones are let go after it. Gives up for cancelOrder, a lost
    //! file or the index closing (Records.givesUp), not for a cancel of the pass: what is asked meanwhile waits
    //! for it. How it ended is orderEnd; a lost file throws
    private void orderPass()
    {
        import domain.index.views : OrderedIndexes;

        enforceSourceAvailable();
        OrderedIndexes next; // the old order and indexes once shown: let go off the lock
        const records = _store.records; // the worker: no record is being appended
        const shown = _orderRun.build(records, _views, next);
        enforceSourceAvailable(); // its zeros read as no time: the order is of no use
        if (shown)
        {
            synchronized (mutex)
                _views.exchange(next);
            _batchDue = false; // every record is in it
        }
    }

    //! @brief Appends to the time summary the blocks of the full blocks of records it doesn't
    //! cover (domain/index/time_scan), a block at a time under the mutex. A summary that can't
    //! grow is of no use from then on (RecordStore.appendTimeBlock): the stage ends, the pass
    //! doesn't fail; only a lost file fails it
    //! @return false if the pass was cancelled
    private bool buildTimes(BackgroundSlot.Ctx* ctx)
    {
        import domain.index.time_scan : foldTimeBlocks;
        import domain.index.time_summary : TimeBlock;

        const records = _store.records; // the worker: no record is being appended
        const range = _store.timesToBuild;
        bool full = false;
        const done = foldTimeBlocks(records, range[0], range[1], _store.timeBlockLength, () => ctx.cancelled,
            (ref const TimeBlock block) {
                synchronized (mutex)
                    full = !_store.appendTimeBlock(block);
                return !full;
            });
        enforceSourceAvailable(); // its zeros are no time, nor a cancel
        return done || full;
    }

    //! @brief Counts the next records not counted (wantStatistics), statisticsPortion at most: what a block counted is added
    //! under the mutex as soon as it and those before it are done, and stays after a cancel
    //! @return false if the pass was cancelled or the index is closing
    private bool countStatistics(BackgroundSlot.Ctx* ctx)
    {
        import domain.index.record_fold : foldRecords;

        const records = _store.records; // the worker: no record is being appended
        const from = _counts.covered;
        const to = records.length - from > statisticsPortion ? from + statisticsPortion : records.length;
        const columns = _counts.columns;
        const done = foldRecords!StatisticsTally(records, from, to, (size_t position) => position,
            (ref StatisticsTally tally, size_t record, ref const(LogMessage!wchar) msg) { tally.add(columns, msg); },
            () => ctx.cancelled,
            (size_t end, ref StatisticsTally tally) {
                synchronized (mutex)
                    _counts.add(end, tally);
                return true;
            }, needsPayload: false);
        enforceSourceAvailable(); // it gave up for the lost file: no cancel
        return done;
    }

    //! @brief Appends to the search index the anchored messages the main view
    //! shows at the positions [from, to): what the search view lists without a search
    //! @return true if there were any. Memory not taken: an OutOfMemoryError (the app ends, utils/fatal)
    private bool listAnchors(size_t from, size_t to)
    {
        import core.exception : onOutOfMemoryError;
        import std.algorithm : sort;

        bool listed = false;
        auto anchored = _anchors.exportAnchors;
        sort(anchored);
        bool appended;
        synchronized (mutex)
            appended = _views.listAnchors(anchored, from, to, _store.length, listed);
        if (!appended) // thrown off the lock
            onOutOfMemoryError();
        _search.scanned = to;
        return listed;
    }

    //! @brief Appends to the rows of the main view (`search` false) or of the search view,
    //! in order, the messages of the positions [from, to) that are anchored or match
    //! `filter` (domain/index/match_scan): what a block found is appended under the mutex
    //! as soon as it and the blocks before it are scanned. The positions are the ranks of the
    //! records for the main view, the rows of the main view for the search: kept as their ranks.
    //! @param recordsOf - the message indexes of the positions, a run at a time (block_loop.RecordsOf)
    //! @param covered - told the position the index covers now, after every
    //!   block appended: a pass cancelled goes on from there
    //! @return false if the pass was cancelled or the index is closing. Memory not taken: an OutOfMemoryError (the
    //!   app ends, utils/fatal)
    private bool collectMatches(BackgroundSlot.Ctx* ctx, bool search, size_t from, size_t to,
        scope RecordsOf recordsOf, Filter filter,
        scope void delegate(size_t done) covered)
    {
        import core.exception : onOutOfMemoryError;

        // The ranks of the rows of the main view a block of the search found, if the main view is filtered (else
        // its rows are the ranks): a block finds at most its length
        const translates = search && _views.mainFiltered;
        auto ranks = translates ? new uint[scanBlockLength] : null;
        return scanFound(ctx, from, to, recordsOf, filter, (size_t done, const(uint)[] found) {
                // Off the lock: the filter index the search runs over has no writer but this thread, a stage of the
                // pass at a time (the filter's stage, the order's: its growth (replaceOrderTail) and its pass (exchange))
                assert(!translates || found.length <= ranks.length, "a block finds at most its length");
                if (translates)
                    _views.mainRanksOf(found, ranks[0 .. found.length]);
                const(uint)[] searchRanks = translates ? ranks[0 .. found.length] : found;
                bool appended;
                synchronized (mutex)
                    appended = search ? _views.appendSearch(searchRanks) : _views.appendMain(found);
                if (!appended) // thrown off the lock
                    onOutOfMemoryError();
                covered(done);
                return true;
            });
    }

    //! @brief Tells `deliver(done, found)` the positions [from, to) of `recordsOf` that are anchored or match
    //! `filter` (domain/index/match_scan), a block at a time in order, the positions done with it: what the
    //! stages of the filter and the search scan. A cancel and a lost file are checked before each.
    //! @return false if the pass was cancelled or the index is closing
    private bool scanFound(BackgroundSlot.Ctx* ctx, size_t from, size_t to, scope RecordsOf recordsOf, Filter filter,
        scope bool delegate(size_t done, const(uint)[] found) deliver)
    {
        // The worker appends the records itself: they are all there for the blocks it starts
        const completed = scanMatches!(uint, Found.offsets)(_store.records, from, to, recordsOf, filter, _anchors,
            () => ctx.cancelled,
            (size_t done, const(uint)[] found) {
                if (ctx.cancelled)
                    return false;
                enforceSourceAvailable();
                return deliver(done, found);
            });
        if (!completed)
        {
            // Cancelled: a file lost meanwhile doesn't make it a failure. Else the scan
            // gave up for the lost file (or the index is closing)
            if (!ctx.cancelled)
                enforceSourceAvailable();
            return false;
        }
        enforceSourceAvailable(); // the last block may have read zeros
        return true;
    }

    // ── The main view ──

    //! How many records the views list, read under one lock: the passes go on between two reads
    ViewCounts viewCounts() nothrow @nogc
    {
        static size_t rows(size_t end, size_t first) { return end > first ? end - first : 0; }

        auto lock = LockGuard(mutex);
        ViewCounts counts;
        counts.total = rows(_store.length, _store.first);
        counts.shown = rows(_views.mainLength(_store.length), _views.mainFirst);
        counts.found = rows(_views.searchLength, _views.searchFirst);
        counts.filtered = _views.mainFiltered;
        counts.unshown = _store.length - _views.recordsInOrder(_store.length);
        return counts;
    }

    //! Memory the rows of the main and the search view take, in bytes: what scripts/utils/bench_index reports
    size_t viewRowsBytes() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.reservedBytes;
    }

    size_t mainViewItemsCount() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.mainLength(_store.length);
    }

    //! The first position of the main view: those before it went with the head of the log
    size_t mainViewFirst() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.mainFirst;
    }

    //! The first position of the search view
    size_t searchViewFirst() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.searchFirst;
    }

    //! @brief The record the main view shows at `position`, as fetchMainViewItem finds it but not decoded: cheap
    //! @return false past its rows, or for a row gone with the head of the log
    bool mainViewRecordAt(size_t position, out size_t record) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        if (position >= _views.mainLength(_store.length) || position < _views.mainFirst)
            return false;
        record = _views.mainRecordAt(position);
        return true;
    }

    //! @brief The records of the rows [positionFirst, positionLast] of the main view as runs
    //! (ViewIndexes.mainRecordRuns), told under the lock; the rows gone or past the view are skipped
    void mainViewRecordRuns(size_t positionFirst, size_t positionLast,
        scope bool delegate(size_t record, size_t count) nothrow run) nothrow
    {
        auto lock = LockGuard(mutex);
        size_t first, last;
        if (clipRows(positionFirst, positionLast, _views.mainFirst, _views.mainLength(_store.length), first, last))
            _views.mainRecordRuns(first, last, run);
    }

    //! mainViewRecordRuns of the search view
    void searchViewRecordRuns(size_t positionFirst, size_t positionLast,
        scope bool delegate(size_t record, size_t count) nothrow run) nothrow
    {
        auto lock = LockGuard(mutex);
        size_t first, last;
        if (clipRows(positionFirst, positionLast, _views.searchFirst, _views.searchLength, first, last))
            _views.searchRecordRuns(first, last, run);
    }

    // The rows [positionFirst, positionLast] within those of a view, [viewFirst, viewLength): false if none
    private static bool clipRows(size_t positionFirst, size_t positionLast, size_t viewFirst, size_t viewLength,
        out size_t first, out size_t last) pure nothrow @nogc
    {
        first = positionFirst > viewFirst ? positionFirst : viewFirst;
        last = positionLast < viewLength ? positionLast : viewLength - 1;
        return viewLength > 0 && first <= last && first < viewLength;
    }

    //! @brief The positions of the main view that show the records [recordFirst, recordLast] as runs
    //! (ViewIndexes.mainPositionRuns), told under the lock
    void mainViewPositionRuns(size_t recordFirst, size_t recordLast,
        scope bool delegate(size_t position, size_t count) nothrow run) nothrow
    {
        auto lock = LockGuard(mutex);
        _views.mainPositionRuns(recordFirst, recordLast, _store.length, run);
    }

    //! mainViewPositionRuns of the search view
    void searchViewPositionRuns(size_t recordFirst, size_t recordLast,
        scope bool delegate(size_t position, size_t count) nothrow run) nothrow
    {
        auto lock = LockGuard(mutex);
        _views.searchPositionRuns(recordFirst, recordLast, _store.length, run);
    }

    //! @brief The record the search view shows at `position`, not decoded
    //! @return false past its rows, or for a row gone with the head of the log
    bool searchViewRecordAt(size_t position, out size_t record) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        if (position >= _views.searchLength || position < _views.searchFirst)
            return false;
        record = _views.searchRecordAt(position);
        return true;
    }

    //! @brief The position in the main view of the message `realIndex`
    //! @return false if the view doesn't show it
    bool mainViewPositionOf(size_t realIndex, out size_t position) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.mainPositionOf(realIndex, _store.length, position);
    }

    //! @brief The position in the search view of the message `realIndex`
    //! @return false if the view doesn't show it
    bool searchViewPositionOf(size_t realIndex, out size_t position) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.searchPositionOf(realIndex, position);
    }

    //! @brief The row of the main view nearest to the message `realIndex`: its own, or of
    //! the first message after it the view shows, else the last row
    //! @return false if the view is empty
    bool mainViewNearestPositionOf(size_t realIndex, out size_t position) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.mainNearestOf(realIndex, _store.length, position);
    }

    //! The row of the search view nearest to the message `realIndex`, as of the main view
    bool searchViewNearestPositionOf(size_t realIndex, out size_t position) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.searchNearestOf(realIndex, position);
    }

    //! Decodes the record at `index` of the main view into `item`, on the UI thread: the one that trims the log (trim)
    //! @returns false past the rows, gone with the head of the log, or no record there (e.g. the file was read as zeros)
    bool fetchMainViewItem(size_t index, scope ref DocumentItem item)
    {
        bool inSearch;
        return fetchMainViewItem(index, item, inSearch);
    }

    //! @brief fetchMainViewItem, telling if the search view shows the record too (`inSearch`): by the rank of the
    //! row, under the same lock, no search of the record
    bool fetchMainViewItem(size_t index, scope ref DocumentItem item, out bool inSearch)
    {
        Records records;
        size_t message;
        {
            auto lock = LockGuard(mutex);
            if (index >= _views.mainLength(_store.length) || index < _views.mainFirst)
                return false; // past the rows, or gone with the head of the log
            message = _views.mainRecordAt(index); // position in the view -> message index
            inSearch = _views.mainRowInSearch(index);
            records = _store.records;
        }
        return fetched(records, message, item);
    }

    // ── The search view ──

    size_t searchViewItemsCount() nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _views.searchLength;
    }

    //! As fetchMainViewItem, of the search view
    bool fetchSearchViewItem(size_t index, scope ref DocumentItem item)
    {
        Records records;
        size_t message;
        {
            auto lock = LockGuard(mutex);
            if (index >= _views.searchLength || index < _views.searchFirst)
                return false;
            message = _views.searchRecordAt(index);
            records = _store.records;
        }
        return fetched(records, message, item);
    }

    // The count of packets the start of the transfer told if the record at `offset` is a packet in turn of one
    // (Transfers.packetsOfTransferAt), 0 if not known: takes the lock itself, the catalog is read under it
    private uint packetsOfPacketAt(size_t offset) nothrow @nogc
    {
        auto lock = LockGuard(mutex);
        return _store.transfers().packetsOfTransferAt(offset);
    }

    // Decodes the message `message` of `records` into `item`, and what it is to a file sent in the log, outside the lock; of a
    // packet the count of packets of its transfer, under the lock once more (packetsOfPacketAt). Between the two the catalog
    // only grows: it is trimmed on this thread (trim), the indexing thread appends to it
    private bool fetched(Records records, size_t message, scope ref DocumentItem item)
    {
        import log_core.log_format : TransferKind;

        if (!records.decode(message, item._message) || records.lost)
            return false; // no record there: e.g. the file was read as zeros
        item.realIndex = message;
        item.anchored = false;
        item.found = false;
        const transfer = records.transferOf(message); // only the table fetches items: the rows it reads pay
        item.takeTransfer(transfer, transfer.kind == TransferKind.data ? packetsOfPacketAt(records.offsetOf(message)) : 0);
        return true;
    }
}

version (unittest)
{
    //! Asks for a filter of the main view and starts the pass that builds it
    //! @return false if a pass is running
    private bool runBuildFilterIndex(ref LogIndex index, Filter filter, Anchors anchors)
    {
        if (index.busy)
            return false;
        index.setViewFilter(filter, anchors);
        return index.runPass();
    }

    //! Likewise for a search
    private bool runBuildSearchIndex(ref LogIndex index, Filter filter, Anchors anchors)
    {
        if (index.busy)
            return false;
        index.setSearchFilter(filter, anchors);
        return index.runPass();
    }

    //! Runs the pass `run` starts and waits for it to finish
    private void waitForOperation(ref LogIndex index, scope bool delegate() run)
    {
        import core.thread : Thread;
        import core.time : msecs;

        while (!run()) // the offset index may still be building
            Thread.sleep(1.msecs);
        waitUntil(() => !index._backgroundSlot.busy, "the end of the operation");
    }

    //! Writes a log of `lines` lines, given by `line` without their end, to a
    //! file named after the test and the process
    //! @return its path
    private string writeLines(string name, size_t lines, scope string delegate(size_t) line)
    {
        import std.array : appender;
        import std.file : tempDir, write;
        import std.format : format;
        import std.path : buildPath;
        import std.process : thisProcessID;

        auto text = appender!string;
        foreach (i; 0 .. lines)
        {
            text ~= line(i);
            text ~= '\n';
        }
        const path = buildPath(tempDir(), format("%s-%s.log", name, thisProcessID));
        write(path, text[]);
        return path;
    }

    //! How a pass ended, by its events
    private struct Ending
    {
        OperationFinished.Result result;
        PassProgress last; // the last positions it reported (an event that overrides the earlier ones)
        bool timesChanged; // PassFinished.timesChanged
        bool statisticsChanged; // PassFinished.statisticsChanged
    }

    //! @return how the last pass the events of `events` tell of ended, with its last positions
    private Ending endingOf(EventBusAsync)(EventBusAsync events)
    {
        Ending ending;
        bool seen = false;
        auto finished = events.subscribe((const PassFinished e) {
            ending.result = e.result;
            ending.timesChanged = e.timesChanged;
            ending.statisticsChanged = e.statisticsChanged;
            seen = true;
        });
        auto progress = events.subscribe((const PassProgress e) { ending.last = e; });
        scope (exit)
        {
            events.unsubscribe(finished);
            events.unsubscribe(progress);
        }
        // The slot is idle before the end is published: it may not be there yet
        waitUntil(() { events.dispatch(); return seen; }, "the end of the operation");
        return ending;
    }

    //! Matches nothing; on its first call does `stop`. Counts the calls each
    //! thread makes after that: a block stopped in time makes few.
    //! Breaks the contract of LogFilter on purpose (`matches` changes it, with
    //! atomics and a mutex) to count: not a pattern for a real filter

    //! Accepts the lines "line <i>" of an even i; holds the threads that ask it about the lines from
    //! `held` on until it is opened (after 10 seconds by itself: a test that never opens it fails
    //! instead of hanging). Tells the lowest line asked about since forget()
    private final class HalfFilter : Filter
    {
        private size_t _held;
        private shared bool _open;
        private shared size_t _lowest = size_t.max;

        this(size_t held)
        {
            _held = held;
        }

        void open()
        {
            import core.atomic : atomicStore;

            atomicStore(_open, true);
        }

        void forget()
        {
            import core.atomic : atomicStore;

            atomicStore(_lowest, size_t.max);
        }

        size_t lowestAsked() const
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_lowest);
        }

        override bool matches(scope ref const(Message) item) const
        {
            import core.atomic : atomicLoad, cas;
            import core.thread : Thread;
            import core.time : MonoTime, msecs, seconds;
            import std.conv : to;

            auto self = cast() this;
            const line = item.payloadText["line ".length .. $].to!size_t;
            for (size_t lowest = atomicLoad(self._lowest); line < lowest; lowest = atomicLoad(self._lowest))
                if (cas(&self._lowest, lowest, line))
                    break;
            const deadline = MonoTime.currTime + 10.seconds;
            while (line >= _held && !atomicLoad(self._open) && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            return line % 2 == 0;
        }

        override Nullable!uint matchIndex(scope ref const(Message) item) const
        {
            return Nullable!uint.init;
        }

        override bool needsPayload() const pure nothrow @nogc => true;

        override immutable(Filter) idup() const pure
        {
            assert(false);
        }

        override Filter dup() const pure
        {
            assert(false);
        }
    }

    private final class CountingFilter : Filter
    {
        import core.sync.mutex : Mutex;
        import core.thread : Thread;

        private void delegate() _stop;
        private shared bool _stopped;
        private shared size_t _calls;
        private Mutex _mutex;
        private size_t[Thread] _callsAfterStop;

        this(void delegate() stop)
        {
            _stop = stop;
            _mutex = new Mutex();
        }

        //! The most calls a thread made after the stop
        size_t mostCallsAfterStop()
        {
            import std.algorithm : maxElement;

            synchronized (_mutex)
                return _callsAfterStop.length ? _callsAfterStop.byValue.maxElement : 0;
        }

        override bool matches(scope ref const(Message) item) const
        {
            import core.atomic : atomicLoad, atomicOp, atomicStore;

            auto self = cast() this;
            if (atomicLoad(_stopped))
            {
                synchronized (self._mutex)
                    ++self._callsAfterStop.require(Thread.getThis(), 0);
            }
            else if (atomicOp!"+="(self._calls, 1) == 1)
            {
                self._stop();
                atomicStore(self._stopped, true);
            }
            return false;
        }

        override Nullable!uint matchIndex(scope ref const(Message) item) const
        {
            return Nullable!uint.init;
        }

        override bool needsPayload() const pure nothrow @nogc => true;

        override immutable(Filter) idup() const pure
        {
            assert(false);
        }

        override Filter dup() const pure
        {
            assert(false);
        }
    }

    //! Lines of text that come in parts: a source being written. Its bytes
    //! don't move as it grows
    private class GrowingSource : ByteSource
    {
        override bool isStream() const pure nothrow @nogc => false;

        private ubyte[] _room;
        private shared size_t _length;
        private shared bool _complete;
        private shared bool _disconnected;
        shared bool isLost; //!< the file is no longer there: it can't be read

        this(size_t room)
        {
            _room = new ubyte[room];
        }

        //! Of `text` written already, room for as much again
        this(string text)
        {
            this(2 * text.length);
            write(text);
        }

        //! The connection was closed for good: the bytes read stay readable, no more come
        void disconnect() nothrow
        {
            import core.atomic : atomicStore;

            atomicStore(_complete, true);
            atomicStore(_disconnected, true);
        }

        void write(string text)
        {
            import core.atomic : atomicLoad, atomicStore;

            const length = atomicLoad(_length);
            _room[length .. length + text.length] = cast(const(ubyte)[]) text;
            atomicStore(_length, length + text.length);
        }

        void finish()
        {
            import core.atomic : atomicStore;

            atomicStore(_complete, true);
        }

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            import core.atomic : atomicLoad;

            return _room[0 .. atomicLoad(_length)];
        }

        override State state() const nothrow @nogc
        {
            import core.atomic : atomicLoad;

            const ended = atomicLoad(_complete), lost = atomicLoad(isLost);
            return State(data.length, ended || lost ? Flow.ended : Flow.expectsMore,
                atomicLoad(_disconnected) || lost ? Link.disconnected : Link.online, lost);
        }

        override void close() nothrow @nogc
        {
        }
    }

    //! A file of no bytes, not ended (as a real one: it may grow). Another thread than its maker's, asking its state,
    //! waits till it is opened (after 10 seconds by itself: a test that never opens it fails instead of hanging)
    private final class HeldSource : ByteSource
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.thread : Thread;
        import core.time : MonoTime, msecs, seconds;

        private Thread _maker;
        private shared bool _open, _held;

        this()
        {
            _maker = Thread.getThis;
        }

        void open()
        {
            atomicStore(_open, true);
        }

        //! Waits till a thread waits for it to open
        void waitHeld()
        {
            waitUntil(() => atomicLoad(_held), "a pass asks for its state");
        }

        override bool isStream() const pure nothrow @nogc => false;

        override const(ubyte)[] data() const pure nothrow @nogc => null;

        override State state() const nothrow @nogc
        {
            if (Thread.getThis !is _maker)
            {
                atomicStore(*cast(shared(bool)*) &_held, true);
                const deadline = MonoTime.currTime + 10.seconds;
                while (!atomicLoad(_open) && MonoTime.currTime < deadline)
                    Thread.sleep(1.msecs);
            }
            return State(0, Flow.idle, Link.online);
        }

        override void close() nothrow @nogc
        {
        }
    }

    //! GrowingSource that can be read into a buffer (ReadableSource, as a file is), and counts the reads
    private final class ReadingSource : GrowingSource, ReadableSource
    {
        private shared size_t _reads;

        this(size_t room)
        {
            super(room);
        }

        size_t reads() const nothrow @nogc
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_reads);
        }

        override bool readsInParallel() const pure nothrow @nogc => true;

        override size_t readAt(size_t offset, scope ubyte[] into) nothrow @nogc
        {
            import core.atomic : atomicOp;

            const bytes = data;
            if (offset >= bytes.length)
                return 0;
            const count = into.length < bytes.length - offset ? into.length : bytes.length - offset;
            into[0 .. count] = bytes[offset .. offset + count];
            atomicOp!"+="(_reads, 1);
            return count;
        }
    }

    //! GrowingSource that keeps only some of its bytes: told to take no more, it is disconnected
    private final class RingGrowing : GrowingSource, RingSource
    {
        override bool isStream() const pure nothrow @nogc => true;

        this(size_t room)
        {
            super(room);
        }

        override size_t limit() const nothrow @nogc => 1;
        size_t released; // the head

        override void release(size_t head) nothrow @nogc { released = head; }
        override void stopTaking() nothrow { disconnect(); }

        override State state() const nothrow @nogc
        {
            auto state = super.state;
            state.head = released;
            return state;
        }
    }

    //! A file that can be lost on demand
    private final class LosableSource : ByteSource
    {
        override bool isStream() const pure nothrow @nogc => false;

        private FileSource _file;
        shared bool isLost;

        this(string path)
        {
            _file = new FileSource(path);
        }

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            return _file.data;
        }

        override State state() const nothrow @nogc
        {
            import core.atomic : atomicLoad;

            const lost = atomicLoad(isLost);
            return State(_file.data.length, Flow.ended, lost ? Link.disconnected : Link.online, lost);
        }

        override void close() nothrow @nogc
        {
            _file.close();
        }
    }
}

@("LogIndex.sourceLostText: of a stream it is another text than of a file")
unittest
{
    import std.algorithm.searching : canFind;
    import utils.tr_text : english;

    const stream = english(LogIndex.sourceLostText(true)), file = english(LogIndex.sourceLostText());
    assert(stream.canFind("stream") && !file.canFind("stream") && stream != file, stream ~ " | " ~ file);
}

@("LogIndex: the indexes take memory as they fill, not for the whole file")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import std.array : replicate;
    import std.file : remove;

    // 16 MB of text in 1600 lines: a reserve for a record per byte would be
    // 16M entries per index
    const line = "x".replicate(10 * 1024 - 1);
    const path = writeLines("log_index_memory", 1600, (size_t i) => line);
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), new EventBusAsync());
    waitForOperation(index, () => true); // the offset index is being built
    assert(index.messageCount == 1600);

    const used = index._store.reservedBytes + index._views.reservedBytes;
    assert(used < 4 * 1024 * 1024, "indexes reserve memory for the whole file");
}

@("LogIndex: filter and search over many blocks keep the order of the log")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : filter, map;
    import std.array : array;
    import std.file : remove;
    import std.format : format;
    import std.range : iota;

    // Enough lines for many blocks of every thread
    enum lines = 300_000;
    const path = writeLines("log_index_order", lines, (size_t i) => format("line %s%s%s",
        i, i % 7 == 0 ? " seven" : "", i % 5 == 0 ? " five" : ""));
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), new EventBusAsync());
    Anchors anchors;
    anchors.set(3, true); // shown whatever the filter

    auto sevens = SearchFilter.fromChips([SearchChip("seven")]);
    waitForOperation(index, () => index.runBuildFilterIndex(sevens, anchors));
    const expectedView = iota(lines).filter!(i => i % 7 == 0 || i == 3).array;
    assert(index.mainViewItemsCount == expectedView.length);
    assert(iota(expectedView.length).map!(p => index._views.mainRecordAt(p)).array == expectedView);

    // The search runs over the filtered view
    auto fives = SearchFilter.fromChips([SearchChip("five")]);
    waitForOperation(index, () => index.runBuildSearchIndex(fives, anchors));
    const expectedFound = expectedView.filter!(i => i % 5 == 0 || i == 3).array;
    assert(index.searchViewItemsCount == expectedFound.length);
    assert(iota(expectedFound.length).map!(p => index._views.searchRecordAt(p)).array == expectedFound);
}

@("LogIndex.viewRowsBytes: the rows a filter found take less than 4 bytes each, none once the filter goes")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.file : remove;
    import std.format : format;

    enum lines = 200_000; // over three buckets of 65 536 rows
    const path = writeLines("log_index_rows_bytes", lines, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), new EventBusAsync());
    assert(index.viewRowsBytes == 0, "no filter, no search: no rows kept");
    waitForOperation(index, () => index.runBuildFilterIndex(SearchFilter.fromChips([SearchChip("line")]),
        Anchors.init));
    assert(index.mainViewItemsCount == lines);
    const bytes = index.viewRowsBytes;
    assert(bytes > 0 && bytes < lines / 4, "about a bit a row, not 4 bytes");
    waitForOperation(index, () => index.runBuildFilterIndex(null, Anchors.init));
    assert(index.viewRowsBytes == 0, "the filter gone: its rows too");
}

@("LogIndex: a filter or a search asked for leaves no row of the content before, at once")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.file : remove;
    import std.format : format;

    enum lines = 50_000;
    const path = writeLines("log_index_replaced", lines, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.mainViewItemsCount == lines);

    // The views show their rows while an operation fills them: what is there
    // when it is started must be its own, not what the worker hasn't cleared yet
    auto nothing = SearchFilter.fromChips([SearchChip("no such text")]);
    index.setViewFilter(nothing, Anchors.init); // asked, no pass started yet
    assert(index.mainViewItemsCount == 0, "the view shows the rows of before while the filter starts");
    waitForOperation(index, () => index.runPass());

    // Over the rows of another filter too
    auto every = SearchFilter.fromChips([SearchChip("line")]);
    waitForOperation(index, () => index.runBuildFilterIndex(every, Anchors.init));
    assert(index.mainViewItemsCount == lines);
    index.setViewFilter(nothing, Anchors.init);
    assert(index.mainViewItemsCount == 0, "the view shows the rows of the filter before");
    waitForOperation(index, () => index.runPass());

    waitForOperation(index, () => index.runBuildFilterIndex(null, Anchors.init));
    waitForOperation(index, () => index.runBuildSearchIndex(every, Anchors.init));
    assert(index.searchViewItemsCount == lines);
    index.setSearchFilter(null, Anchors.init);
    assert(index.searchViewItemsCount == 0, "the results of before are listed while the search is reset");
}

@("LogIndex: a file with a line cut by its end is complete, the line goes on when its rest comes")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.stdio : File;

    import std.conv : to;
    import std.process : thisProcessID;
    const path = buildPath(tempDir(), "log_index_cut_tail_" ~ thisProcessID.to!string ~ ".log");
    write(path, "one\ntwo\nth");
    scope (exit)
        remove(path);
    auto source = new FileSource(path);
    auto index = LogIndex(source, new PlainTextFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.messageCount == 3, "the line cut by the end of the file is shown so far");
    assert(!index.sourceExpectsMore);
    assert(index.complete, "nothing is on its way and what can be split is");
    assert(!index.behind);

    File(path, "ab").rawWrite("ree\n");
    index.poll();
    assert(!index.complete, "the file grew: its new bytes are not split yet");
    assert(index.behind);
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 3 && index.complete);
}

@("LogIndex: a source that can be read into a buffer is split through the window, in every pass")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;

    auto source = new ReadingSource(1024);
    source.write("one\ntwo\nthree\n");
    auto index = LogIndex(source, new PlainTextFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.messageCount == 3);
    const first = source.reads;
    assert(first > 0, "the first pass reads by readAt, not through data()");

    // A later pass starts with the window let go, at a place that is not the start of the file
    source.write("four\nfive\n");
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 5);
    assert(source.reads > first, "a later pass reads by readAt too");
}

@("LogIndex: a stream closed for good is not a lost file: what it gave is read, its cut line let out")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.access_log : AccessLogFormat; // its cut line waits

    auto source = new GrowingSource(1024);
    source.write("one\ntw");
    auto index = LogIndex(source, new AccessLogFormat(AccessLogFormat.Variant.init), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.messageCount == 1);

    source.disconnect();
    assert(!index.sourceLost, "the data is whole, only the connection is gone");
    assert(index.behind, "ended: the cut line is to be let out");
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 2 && index.complete);
    assert(!index.sourceLost);
}

@("LogIndex: a source with bytes on their way is not complete, its end lets the cut line out")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.access_log : AccessLogFormat; // its cut line waits

    auto source = new GrowingSource(1024);
    source.write("one\ntw");
    auto index = LogIndex(source, new AccessLogFormat(AccessLogFormat.Variant.init), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.messageCount == 1 && index.sourceExpectsMore);
    assert(!index.complete, "all that came is split, but more may come");

    source.finish();
    assert(!index.sourceExpectsMore && !index.complete, "the end is not taken yet");
    assert(index.behind);
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 2, "ended: the cut line is a record");
    assert(index.complete);
}

@("LogIndex: a StreamSource polled by the index: the cut line grows, the end of the stream makes it whole")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs;
    import formats.plain_text : PlainTextFormat;
    import log_core.stream_source : FakeTransport, StreamSource;
    import utils.event_bus.event_bus_async : EventBusAsync;

    // Polls and runs the passes until `until` holds, as the document does while it is open
    static void settle(ref LogIndex index, scope bool delegate() until)
    {
        const deadline = MonoTime.currTime + testWaitLimit;
        for (;;)
        {
            waitForOperation(index, () => true);
            if (until())
                return;
            assert(MonoTime.currTime < deadline, "the index didn't follow the stream");
            index.poll();
            if (index.behind)
                waitForOperation(index, () => index.runPass());
            Thread.sleep(1.msecs);
        }
    }

    auto transport = new FakeTransport;
    auto index = LogIndex(new StreamSource(transport), new PlainTextFormat(),
        new EventBusAsync());
    scope (exit)
        transport.end();

    transport.feed("one\ntw");
    settle(index, () => index.messageCount == 2 && index.liveBytes.length == 6);
    assert(index.sourceExpectsMore && !index.complete, "the rest of the cut line may come");

    transport.feed("o\n");
    settle(index, () => index.liveBytes.length == 8 && !index.behind);
    assert(index.messageCount == 2 && !index.complete, "more may come");

    transport.feed("thr");
    transport.end();
    settle(index, () => index.complete);
    assert(index.messageCount == 3, "the stream ended: the cut line is a record");
    assert(!index.sourceExpectsMore && !index.sourceLost);
}

@("LogIndex: the files told at the end of a pass are those of a log whose last record is cut")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : VerboseArgs, buildDltMessage;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(7).str("a.bin").u32(7).str("today").u32(3).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    const cut = VerboseArgs().str("FLDA").u32(7).u32(2).raw([4, 5, 6]).str("FLDA").record();
    data ~= cut[0 .. $ - 3]; // the last record is cut by the end of the file
    import std.conv : to;
    import std.process : thisProcessID;
    const path = buildPath(tempDir(), "log_index_attachments_cut_" ~ thisProcessID.to!string ~ ".dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto events = new EventBusAsync();
    size_t told;
    events.subscribe((const AttachmentsChanged e) { ++told; });
    auto index = LogIndex(new FileSource(path), new DltFormat(), events);
    waitForOperation(index, () => true);
    endingOf(events);
    assert(index.messageCount == 3, "the cut record waits");
    assert(index.complete);
    assert(index.attachments.length == 1 && told > 0, "the file was told");
    assert(index.attachmentsState != 0);
    assert(index._toldAttachments == index.attachmentsState,
        "what the files were told as is what the log is at the end of the pass");
}

@("LogIndex: a source that grows is taken by the next pass: every index gets what was added")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : map;
    import std.array : array;
    import std.range : iota;

    auto source = new GrowingSource(1024);
    source.write("one seven\ntwo\nthree seven five\nfo");
    auto events = new EventBusAsync();
    size_t grown;
    events.subscribe((const IndexGrown e) {
        assert(!e.anchors);
        grown += e.records;
    });

    auto index = LogIndex(source, new PlainTextFormat(), events);
    Anchors anchors;
    auto sevens = SearchFilter.fromChips([SearchChip("seven")]);
    auto fives = SearchFilter.fromChips([SearchChip("five")]);
    waitForOperation(index, () => index.runBuildFilterIndex(sevens, anchors));
    waitForOperation(index, () => index.runBuildSearchIndex(fives, anchors));
    assert(index.messageCount == 4, "the line cut by the end of the data is read so far");
    assert(index.mainViewItemsCount == 2 && index.searchViewItemsCount == 1);
    assert(!index.behind);
    events.dispatch();
    assert(grown == 0, "the load tells its progress, not a growth");

    // The rest of the cut line and more: only they are scanned, the rows of
    // before stay where they are
    source.write("ur seven five\nfive\nsix seven\n");
    assert(index.behind);
    waitForOperation(index, () => index.runPass());
    TextGrown moved;
    assert(index.recheckGrown(&anchors.has, moved), "the cut line has its row now");
    assert(index.messageCount == 6);
    assert(iota(index.mainViewItemsCount).map!(p => index._views.mainRecordAt(p)).array == [0, 2, 3, 5]);
    assert(iota(index.searchViewItemsCount).map!(p => index._views.searchRecordAt(p)).array == [2, 3]);
    assert(!index.behind);
    events.dispatch();
    assert(grown == 1);

    // A record of its own from the start, the end of the source changes nothing of it
    source.write("seven five");
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 7 && index.mainViewItemsCount == 5 && index.searchViewItemsCount == 3);
    source.finish();
    assert(index.behind, "complete, with no more bytes: the record cut by the end is let out");
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 7 && index.mainViewItemsCount == 5 && index.searchViewItemsCount == 3);
}

@("LogIndex: the numbered parts of a DLT message are one record, the end of the source lets the last one out")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : BuildV1, argument, bytesOf;
    import std.conv : to;

    string record(string text, ubyte counter)
    {
        BuildV1 r;
        r.counter = counter;
        r.numberOfArguments = 1;
        r.payload = argument(0x200, bytesOf(cast(ushort) text.length) ~ cast(const(ubyte)[]) text);
        return cast(string) r.bytes();
    }

    auto source = new GrowingSource(1024);
    source.write(record("one", 1) ~ record("1/2: he", 2));
    auto index = LogIndex(source, new DltFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.messageCount == 1, "the first part waits for the rest of its message");

    source.write(record("2/2: llo", 3) ~ record("1/2: cut", 4));
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 2);
    Message msg;
    assert(index.records.decode(1, msg) && msg.payloadText.to!string == "hello");

    source.finish();
    assert(index.behind, "no more bytes, but the records held wait for the end");
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 3, "every byte was split before, the end lets the part out");
    assert(!index.behind);
    assert(index.records.decode(2, msg) && msg.payloadText.to!string == "1/2: cut");
}

@("LogIndex: the anchors listed after the filter covers the records are told after it: a view shown by then counts them")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : canFind, countUntil;
    import std.file : remove;
    import std.format : format;

    const path = writeLines("log_index_anchors_told", 1000, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);

    auto events = new EventBusAsync();
    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
    waitForOperation(index, () => true);
    events.dispatch();

    string[] told;
    events.subscribe((const PassProgress e) {
        if (!e.loadBehind && e.filtered == e.records && !told.canFind("filter done"))
            told ~= "filter done";
    });
    events.subscribe((const IndexGrown e) {
        if (e.anchors)
            told ~= "grown";
    });
    Anchors anchors;
    anchors.set(5, true);
    auto every = SearchFilter.fromChips([SearchChip("line")]);
    waitForOperation(index, () => index.runBuildFilterIndex(every, anchors));
    events.dispatch();
    assert(index.searchViewItemsCount == 1);
    // The search view is shown as ready once the filter is done: what it
    // lists after that must be told, or its table never counts it
    assert(told.canFind("filter done") && told.countUntil("grown") > told.countUntil("filter done"), format("%s", told));
}

@("LogIndex: an anchor in indexes a stopped pass left half built goes only where they cover it")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.file : remove;
    import std.format : format;

    const path = writeLines("log_index_anchor_partial", 100, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);
    auto events = new EventBusAsync();
    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
    waitForOperation(index, () => true);

    // As a pass stopped half way leaves them: the filter (the lines with a 0: 0, 10 ... 90)
    // got to record 50, the search (every line) to row 3 of the main view
    auto zeros = SearchFilter.fromChips([SearchChip("0")]);
    auto every = SearchFilter.fromChips([SearchChip("line")]);
    index.setViewFilter(zeros, Anchors.init);
    index.setSearchFilter(every, Anchors.init);
    synchronized (index.mutex)
        assert(index._views.appendMain([0u, 10, 20, 30, 40]) && index._views.appendSearch([0u, 10, 20]));
    index._view.scanned = 50;
    index._search.scanned = 3;

    Anchors anchors;
    RecordRows anchor(size_t message, bool value)
    {
        anchors.set(message, value);
        return index.updateAnchor(message, value, Anchors(anchors));
    }
    size_t[] mainRows() { size_t[] r; foreach (i; 0 .. index._views.mainLength(100)) r ~= index._views.mainRecordAt(i); return r; }
    size_t[] searchRows() { size_t[] r; foreach (i; 0 .. index._views.searchLength) r ~= index._views.searchRecordAt(i); return r; }

    assert(anchor(65, true) == RecordRows(65, false, false), "past the filter: the pass lists it");
    assert(mainRows == [0, 10, 20, 30, 40] && index._search.scanned == 3);

    assert(anchor(15, true) == RecordRows(15, true, true), "in both, searched");
    assert(mainRows == [0, 10, 15, 20, 30, 40] && searchRows == [0, 10, 15, 20]);
    assert(index._search.scanned == 4, "the rows the search covered moved down");

    assert(anchor(45, true) == RecordRows(45, true, false), "past the search: the pass lists it");
    assert(index._search.scanned == 4);

    assert(anchor(25, true) == RecordRows(25, true, true), "the row the search takes next");
    assert(searchRows == [0, 10, 15, 20, 25] && index._search.scanned == 5);

    assert(anchor(15, false) == RecordRows(15, true, true), "it matches neither");
    assert(mainRows == [0, 10, 20, 25, 30, 40, 45] && searchRows == [0, 10, 20, 25]);
    assert(index._search.scanned == 4, "the rows the search covered moved up");

    // The pass goes on from there: the views are those of a pass with these anchors
    waitForOperation(index, () => index.runPass());
    assert(mainRows == [0, 10, 20, 25, 30, 40, 45, 50, 60, 65, 70, 80, 90]);
    assert(searchRows == mainRows, "every row once");
}

@("LogIndex: a stage takes a part at a time while one after it lists as it goes")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.file : remove;
    import std.format : format;

    const path = writeLines("log_index_parts", 10, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);
    auto events = new EventBusAsync();
    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
    waitForOperation(index, () => true);
    enum all = size_t.max, load = LogIndex.Operation.BuildOffsetIndex, filter = LogIndex.Operation.BuildFilterIndex;
    auto chips = SearchFilter.fromChips([SearchChip("line")]);

    assert(index.partOf(load) == all && index.partOf(filter) == all, "nothing follows: plain text has no time");
    Anchors anchors;
    anchors.set(3, true);
    index.updateAnchor(3, true, Anchors(anchors));
    assert(index.partOf(load) == LogIndex.followRecords, "the search view lists the anchors as the file loads");
    assert(index.partOf(filter) == all, "a filter alone goes at full speed");
    index.setViewFilter(chips, Anchors(anchors));
    assert(index.partOf(load) == LogIndex.followRecords && index.partOf(filter) == all);
    index.setSearchFilter(chips, Anchors(anchors));
    assert(index.partOf(load) == LogIndex.followRecords && index.partOf(filter) == LogIndex.followRecords,
        "the search finds as they go");
}

@("LogIndex: a pass that was cancelled leaves what it did, the next one goes on from there")
unittest
{
    import domain.index.block_loop : scanBlockLength;
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.file : remove;
    import std.format : format;

    enum lines = 400_000;
    const path = writeLines("log_index_resume", lines, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);

    auto events = new EventBusAsync();
    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
    waitForOperation(index, () => true);

    // Cancelled half way: the first block of records is delivered, the others are held
    auto filter = new HalfFilter(scanBlockLength);
    scope (exit)
        filter.open();
    while (!index.runBuildFilterIndex(filter, Anchors.init))
    {
    }
    waitUntil(() => index.mainViewItemsCount != 0, "a record shown");
    index.cancelCurrentOperation();
    filter.open();
    waitForOperation(index, () => true);
    assert(endingOf(events).result == OperationFinished.Result.Cancelled);
    assert(index.behind, "the filter doesn't cover the file");
    const covered = index._view.scanned;
    assert(covered > 0 && covered < lines);
    assert(index.mainViewItemsCount == (covered + 1) / 2, "the even lines of what it covered stay");

    // A search is asked for meanwhile: the pass goes on with both
    auto every = SearchFilter.fromChips([SearchChip("line")]);
    filter.forget();
    waitForOperation(index, () => index.runBuildSearchIndex(every, Anchors.init));
    assert(endingOf(events).result == OperationFinished.Result.Completed);
    assert(filter.lowestAsked >= covered, "asked again about the records it had covered");
    assert(index.mainViewItemsCount == lines / 2 && index.searchViewItemsCount == lines / 2);
    assert(index._view.scanned == lines && !index.behind);
}

@("LogIndex: an empty file whose first pass was cancelled before it began is loaded by the next one")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;

    auto source = new HeldSource();
    auto events = new EventBusAsync();
    auto index = LogIndex(source, new PlainTextFormat(), events);
    scope (exit)
        source.open();
    source.waitHeld(); // its pass has asked nothing yet but the state of the source
    index.cancelCurrentOperation();
    source.open();
    waitForOperation(index, () => true);
    assert(endingOf(events).result == OperationFinished.Result.Cancelled && !index.loadReached);

    assert(index.viewsBehind, "no byte to split, but its load is not over");
    waitForOperation(index, () => index.runPass());
    assert(index.loadReached && !index.viewsBehind, "over, and no pass after it");
}

@("LogIndex: a cancel or a lost file stops the blocks being scanned, not only the next ones")
unittest
{
    import core.atomic : atomicStore;
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import std.file : remove;
    import std.format : format;

    const path = writeLines("log_index_stop", 400_000, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);
    // A thread goes on to the next check of its block at most: what a block
    // would scan without the checks is a whole block
    static assert(LogIndex.stopCheckRecords * 2 < LogIndex.scanBlockLength);

    {
        auto events = new EventBusAsync();
        auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
        auto indexPtr = &index;
        auto filter = new CountingFilter(() { indexPtr.cancelCurrentOperation(); });
        waitForOperation(index, () => index.runBuildFilterIndex(filter, Anchors.init));
        assert(filter.mostCallsAfterStop < LogIndex.stopCheckRecords * 2, "a cancelled block goes on");
        assert(endingOf(events).result == OperationFinished.Result.Cancelled);
    }
    {
        auto events = new EventBusAsync();
        auto source = new LosableSource(path);
        auto index = LogIndex(source, new PlainTextFormat(), events);
        auto filter = new CountingFilter(() { atomicStore(source.isLost, true); });
        waitForOperation(index, () => index.runBuildSearchIndex(filter, Anchors.init));
        assert(filter.mostCallsAfterStop < LogIndex.stopCheckRecords * 2, "a block of a lost file goes on");
        const ending = endingOf(events);
        assert(ending.result == OperationFinished.Result.Failed);
        assert(ending.last.searched == 0, "blocks are delivered after the file is lost");
    }
}

@("LogIndex: a cancel ends as a cancel even when the file is lost meanwhile")
unittest
{
    import core.atomic : atomicStore;
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import std.file : remove;
    import std.format : format;

    const path = writeLines("log_index_cancel_lost", 100_000, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);

    auto events = new EventBusAsync();
    auto source = new LosableSource(path);
    auto index = LogIndex(source, new PlainTextFormat(), events);
    auto indexPtr = &index;
    auto filter = new CountingFilter(() {
        indexPtr.cancelCurrentOperation();
        atomicStore(source.isLost, true);
    });
    waitForOperation(index, () => index.runBuildFilterIndex(filter, Anchors.init));
    assert(endingOf(events).result == OperationFinished.Result.Cancelled);
}

@("LogIndex.trim: the head goes from the views, the rows left stay where they were, the next pass goes on")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : map;
    import std.array : array;
    import std.range : iota;

    auto source = new GrowingSource(1024);
    source.write("a seven\nb\nc seven five\nd seven\ne five\n"); // 0, 8, 10, 23, 31
    auto index = LogIndex(source, new PlainTextFormat(), new EventBusAsync());
    Anchors anchors;
    waitForOperation(index, () => index.runBuildFilterIndex(SearchFilter.fromChips([SearchChip("seven")]), anchors));
    waitForOperation(index, () => index.runBuildSearchIndex(SearchFilter.fromChips([SearchChip("five")]), anchors));
    assert(index.mainViewItemsCount == 3 && index.searchViewItemsCount == 1);

    const rows = index.trim(9);
    assert(rows == StoreTrim(2, false, true), "a record at the offset or after it is the first left");
    assert(index.mainViewFirst == 1 && index.searchViewFirst == 0, "the row of the first record gone from the main view");
    assert(index.firstMessage == 2 && index.messageCount == 5);
    assert(index.mainViewItemsCount == 3, "the positions stay");
    DocumentItem item;
    assert(!index.fetchMainViewItem(0, item), "a row gone");
    assert(index.fetchMainViewItem(1, item) && item.realIndex == 2);
    size_t record;
    assert(!index.mainViewRecordAt(0, record) && index.mainViewRecordAt(1, record) && record == 2,
        "the record of a row, as fetched, without decoding it");
    assert(index.mainViewRecordAt(2, record) && record == 3 && !index.mainViewRecordAt(3, record), "past the rows: none");
    assert(index.searchViewRecordAt(0, record) && record == 2 && !index.searchViewRecordAt(1, record));
    size_t position;
    assert(index.mainViewNearestPositionOf(0, position) && position == 1);

    source.write("f seven five\n");
    waitForOperation(index, () => index.runPass());
    assert(iota(1, index.mainViewItemsCount).map!(p => index._views.mainRecordAt(p)).array == [2, 3, 5]);
    assert(iota(index.searchViewItemsCount).map!(p => index._views.searchRecordAt(p)).array == [2, 5]);

    // Asked for again: from the first record left
    waitForOperation(index, () => index.runBuildFilterIndex(SearchFilter.fromChips([SearchChip("five")]), anchors));
    assert(iota(index.mainViewItemsCount).map!(p => index._views.mainRecordAt(p)).array == [2, 4, 5]);
    waitForOperation(index, () => index.runBuildFilterIndex(null, anchors));
    waitForOperation(index, () => index.runBuildSearchIndex(SearchFilter.fromChips([SearchChip("seven")]), anchors));
    assert(iota(index.searchViewItemsCount).map!(p => index._views.searchRecordAt(p)).array == [2, 3, 5]);
}

@("LogIndex.trim: an anchor of a record gone changes no row")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;

    auto source = new GrowingSource(1024);
    source.write("a\nb\nc\n");
    auto index = LogIndex(source, new PlainTextFormat(), new EventBusAsync());
    waitForOperation(index, () => index.runBuildFilterIndex(SearchFilter.fromChips([SearchChip("c")]), Anchors.init));
    index.trim(4);
    Anchors anchors;
    anchors.set(0, true);
    const rows = index.updateAnchor(0, true, anchors);
    assert(!rows.moved && index.mainViewItemsCount == 1);
}

@("LogIndex: a row read is what its record is to a file sent in the log: the name copied, a packet with the count its start told")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : VerboseArgs, buildDltMessage;
    import log_core.log_format : TransferKind;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(7).str("a.bin").u32(5).str("today").u32(2).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(2).raw([4, 5]).str("FLDA").record();
    data ~= VerboseArgs().str("FLFI").u32(7).str("FLFI").record();
    data ~= VerboseArgs().str("FLER").i32(-400).i32(-2).str("/no/such").str("FLER").record();
    data ~= VerboseArgs().str("FLDA").u32(9).u32(4).raw([6]).str("FLDA").record(); // of a transfer begun before the log
    const path = buildPath(tempDir(), "log_index_row_transfer_" ~ thisProcessID.to!string ~ ".dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new DltFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    DocumentItem item;
    assert(index.fetchMainViewItem(1, item));
    assert(item.transfer.kind == TransferKind.start && item.transfer.fileSize == 5 && item.transfer.packets == 2);
    assert(item.transferName == "a.bin" && item.transferDate == "today");
    assert(index.fetchMainViewItem(3, item));
    assert(item.transfer.kind == TransferKind.data && item.transfer.packet == 2 && item.transfer.packetSize == 2
        && item.transfer.packets == 2, "the count its start told");
    assert(item.transferName.length == 0 && item.transferDate.length == 0, "a packet names no file and no date");
    assert(index.fetchMainViewItem(4, item) && item.transfer.kind == TransferKind.end);
    assert(index.fetchMainViewItem(5, item) && item.transfer.kind == TransferKind.error && item.transfer.error == -400
        && item.transferName == "/no/such");
    assert(index.fetchMainViewItem(6, item) && item.transfer.kind == TransferKind.data && item.transfer.packets == 0,
        "its start is not in the log: not known");
    assert(index.fetchMainViewItem(0, item) && item.transfer.kind == TransferKind.none && item.transferName.length == 0,
        "a usual record, after one of a transfer");
}

@("LogIndex.trim: the files the records gone opened go, the others keep their numbers")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : VerboseArgs, buildDltMessage;
    import std.algorithm : canFind;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(7).str("a.bin").u32(3).str("today").u32(1).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    data ~= VerboseArgs().str("FLFI").u32(7).str("FLFI").record();
    const second = data.length;
    data ~= VerboseArgs().str("FLST").u32(8).str("b.bin").u32(3).str("today").u32(1).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(8).u32(1).raw([4, 5, 6]).str("FLDA").record();
    data ~= VerboseArgs().str("FLFI").u32(8).str("FLFI").record();
    const path = buildPath(tempDir(), "log_index_trim_attachments_" ~ thisProcessID.to!string ~ ".dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new DltFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.attachments.length == 2);

    const rows = index.trim(second);
    assert(rows.transfers && index.firstMessage == 4);
    const list = index.attachments;
    assert(list.length == 1 && list[0].id == 1 && list[0].name == "b.bin");
    ubyte[] written;
    auto file = index.openAttachment(1);
    file.write((const(ubyte)[] bytes) { written ~= bytes; });
    file.close();
    assert(written == [4, 5, 6]);
    string refused;
    try
        index.openAttachment(0);
    catch (TrTextException e)
        refused = e.msg;
    assert(refused.canFind("no longer in the log"), "a file the ring let go: " ~ refused);
    refused = null;
    try
        index.openAttachment(7);
    catch (TrTextException e)
        refused = e.msg;
    assert(refused.canFind("no such file"), "a number no file has: " ~ refused);
}

@("LogIndex.openAttachment: the head of the log from the start of the file stays till it is closed; its packets as they were")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : VerboseArgs, buildDltMessage;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    ubyte[] data = buildDltMessage() ~ buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(7).str("a.bin").u32(6).str("today").u32(2).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(2).raw([4, 5, 6]).str("FLDA").record();
    data ~= buildDltMessage() ~ buildDltMessage();
    const path = buildPath(tempDir(), "log_index_open_attachment_" ~ thisProcessID.to!string ~ ".dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new DltFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    auto file = index.openAttachment(0);
    assert(file.packets == 2);
    index.trim(data.length); // the ring of a stream cuts meanwhile
    assert(index.firstMessage == 2, "not past the start of the file");
    ubyte[] written;
    assert(file.write((const(ubyte)[] bytes) { written ~= bytes; }) == 6);
    assert(written == [1, 2, 3, 4, 5, 6]);
    file.close();
    index.trim(data.length);
    assert(index.firstMessage == 6, "let go once closed: the last record stays");
}

@("LogIndex.openAttachment: a complete file of no bytes opens, without its end too; one its writer couldn't send doesn't")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import domain.attachments : AttachmentState;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : VerboseArgs;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.exception : assertThrown;
    import utils.tr_text : TrTextException;

    const data = VerboseArgs().str("FLST").u32(7).str("empty").u32(0).str("today").u32(0).u32(3).str("FLST").record()
        ~ VerboseArgs().str("FLST").u32(8).str("refused").u32(0).str("today").u32(0).u32(3).str("FLST").record()
        ~ VerboseArgs().str("FLER").i32(-400).i32(-5).u32(8).str("refused").u32(0).str("today").u32(0).str("FLER").record();
    const path = buildPath(tempDir(), "log_index_open_empty_" ~ thisProcessID.to!string ~ ".dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new DltFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.attachments[0].state == AttachmentState.complete);
    auto file = index.openAttachment(0);
    scope (exit)
        file.close();
    assert(file.write((const(ubyte)[] bytes) { assert(bytes.length == 0); }) == 0);
    assert(index.attachments[1].state == AttachmentState.failed);
    assertThrown!TrTextException(index.openAttachment(1));
}

@("LogIndex.openAttachment: a file opened is read after its index is gone")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : VerboseArgs, buildDltMessage;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(7).str("a.bin").u32(3).str("today").u32(1).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    const path = buildPath(tempDir(), "log_index_open_attachment_gone_" ~ thisProcessID.to!string ~ ".dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto index = new LogIndex(new FileSource(path), new DltFormat(), new EventBusAsync());
    waitForOperation(*index, () => true);
    auto file = index.openAttachment(0);
    destroy(*index); // its document closed, or replaced (Retry, Open as)
    ubyte[] written;
    file.write((const(ubyte)[] bytes) { written ~= bytes; });
    file.close();
    assert(written == [1, 2, 3]);
}

@("LogIndex: a stream that numbers no more records ends its pass and the load, takes no more, is complete")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;

    auto source = new RingGrowing(1024);
    source.write("one\ntwo\n");
    auto events = new EventBusAsync();
    auto index = LogIndex(source, new PlainTextFormat(), events, 3);
    waitForOperation(index, () => true);
    assert(index.messageCount == 2);
    events.dispatch();

    source.write("three\nfour\n");
    assert(index.behind);
    waitForOperation(index, () => index.runPass());
    const ending = endingOf(events);
    assert(ending.result == OperationFinished.Result.Completed, "not a failure: a limit of the log's life");
    assert(!ending.last.loadBehind);
    assert(index.messageCount == 2);
    assert(!index.behind, "nothing more for a pass to do");

    index.poll();
    assert(!index.sourceExpectsMore && index.complete, "the stream ends with what it has");
}

@("LogIndex: the counts of the views: every record, those the filter shows, those found with the anchored ones")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.file : remove;
    import std.format : format;

    enum lines = 1000;
    const path = writeLines("log_index_counts", lines, (size_t i) => format("line %s%s", i, i % 10 == 0 ? " ten" : ""));
    scope (exit)
        remove(path);

    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    assert(index.viewCounts == ViewCounts(lines, lines, 0, false));

    Anchors anchors;
    anchors.set(3, true); // listed by the filter and the search whatever they match
    waitForOperation(index, () => index.runBuildFilterIndex(SearchFilter.fromChips([SearchChip("ten")]), anchors));
    assert(index.viewCounts == ViewCounts(lines, 101, 1, true), "no search yet: the anchor is listed in the search view");
    waitForOperation(index, () => index.runBuildSearchIndex(SearchFilter.fromChips([SearchChip("00 ten")]), anchors));
    assert(index.viewCounts == ViewCounts(lines, 101, 10, true), "lines 100, 200, ... 900 and the anchor");
}

// ─── The time summary ───────────────────────────────────────────────────────

version (unittest)
{
    //! `count` lines of candump from the second `from` on, one a second: a Time column
    private string canLines(size_t from, size_t count)
    {
        import std.format : format;

        string text;
        foreach (i; from .. from + count)
            text ~= format!"(%s.000000) can0 123#00\n"(i);
        return text;
    }

    //! The blocks of the time summary a lease of the records of `index` reads
    private size_t timeBlocksOf(ref LogIndex index)
    {
        return index.leaseRecords.records.timeBlocks.length;
    }
}

@("LogIndex: the pass of the load builds the time summary as it loads, and as the log grows")
unittest
{
    import formats.can.candump : CandumpFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto source = new GrowingSource(4096);
    source.write(canLines(1, 5));
    auto index = LogIndex(source, new CandumpFormat(), events, TimeSummaryOptions(2));
    const load = endingOf(events); // of the load the constructor started
    assert(load.result == OperationFinished.Result.Completed && load.timesChanged);
    assert(timeBlocksOf(index) == 2 && !index.behind, "the full blocks of 5 records, no pass after");

    source.write(canLines(6, 4));
    assert(index.runPass());
    assert(endingOf(events).timesChanged && index.messageCount == 9 && timeBlocksOf(index) == 4 && !index.behind,
        "the pass of the new bytes builds their blocks");
    source.write(canLines(10, 1));
    assert(index.runPass());
    assert(endingOf(events).timesChanged && timeBlocksOf(index) == 5);
    source.write(canLines(11, 1));
    assert(index.runPass());
    assert(!endingOf(events).timesChanged && index.messageCount == 11 && timeBlocksOf(index) == 5, "no block full");
}

@("LogIndex: the load goes in parts while the time summary follows it, whole of a log of no time")
unittest
{
    import formats.can.candump : CandumpFormat;
    import formats.plain_text : PlainTextFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    enum all = size_t.max, load = LogIndex.Operation.BuildOffsetIndex, filter = LogIndex.Operation.BuildFilterIndex;
    auto timed = LogIndex(new GrowingSource(canLines(1, 3)), new CandumpFormat(), new EventBusAsync());
    waitForOperation(timed, () => true);
    assert(timed.partOf(load) == LogIndex.followRecords && timed.partOf(filter) == all,
        "the summary follows the load only");
    auto plain = LogIndex(new GrowingSource("a\nb\n"), new PlainTextFormat(), new EventBusAsync());
    waitForOperation(plain, () => true);
    assert(plain.partOf(load) == all);
}

version (unittest)
{
    import domain.index.test_store : GatedTimes;
    import utils.event_bus.event_bus_async : EventBusAsync;

    //! @returns an index over `records` candump lines in time order, its summary of blocks of 2 records held in the
    //!   pass of the load by the times of `format` (GatedTimes: the load reads no time), then cancelled: the pass ends
    //!   with the load done and the summary behind it (the next pass still a pass of the views: a cancelled one
    //!   doesn't tell the bytes it took as seen)
    private LogIndex cancelledAmidSummary(GatedTimes format, EventBusAsync events, size_t records)
    {
        import core.thread : Thread;
        import core.time : msecs;

        format.arm();
        auto index = LogIndex(new GrowingSource(canLines(1, records)), format, events, TimeSummaryOptions(2));
        while (!format.reached)
            Thread.sleep(1.msecs);
        index.cancelCurrentOperation();
        format.open();
        assert(endingOf(events).result == OperationFinished.Result.Cancelled);
        assert(index.messageCount == records && index.behind, "the load done, the summary behind");
        return index;
    }
}

@("LogIndex: a pass cancelled amid the time summary leaves its blocks, the next one builds the rest")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto index = cancelledAmidSummary(new GatedTimes(), events, 2001);
    const built = timeBlocksOf(index);
    assert(built < 1000);
    assert(index.runPass());
    const ending = endingOf(events);
    assert(ending.result == OperationFinished.Result.Completed && ending.timesChanged);
    assert(timeBlocksOf(index) == 1000 && !index.behind, "the summary alone, no operation");
}

@("LogIndex: a time summary that can't grow stops being built, the pass doesn't fail nor goes round")
unittest
{
    import formats.can.candump : CandumpFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto source = new GrowingSource(4096);
    source.write(canLines(1, 6));
    auto index = LogIndex(source, new CandumpFormat(), events, TimeSummaryOptions(2, 1));
    const ending = endingOf(events); // of the load the constructor started
    assert(ending.result == OperationFinished.Result.Completed && ending.timesChanged, "it stopped being usable");
    assert(!index.behind, "of no use: nothing more to build");
    assert(!index.leaseRecords.records.timeBlocks.exists);
    assert(index.partOf(LogIndex.Operation.BuildOffsetIndex) == size_t.max, "nothing follows the load");
}

version (unittest)
{
    //! Lines of candump with the seconds `seconds`, one a line: a Time column out of order. The payload of a
    //! line is a byte: A and the second, odd seconds; B and the second, even ones
    private string canAt(const(size_t)[] seconds)
    {
        import std.format : format;

        string text;
        foreach (s; seconds)
            text ~= format!"(%s.000000) can0 123#%X%X\n"(s, s % 2 ? 0xA : 0xB, s % 16);
        return text;
    }

    private size_t[] mainRecords(ref LogIndex index)
    {
        size_t[] r;
        size_t record;
        foreach (p; index.mainViewFirst .. index.mainViewItemsCount)
            if (index.mainViewRecordAt(p, record))
                r ~= record;
        return r;
    }
}

@("LogIndex.wantOrder: a pass of its own shows the records by time, the filter and the search with them, and back")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([5, 3, 1, 4, 2, 6])); // by time: records 2 4 1 3 0 5
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    // The odd seconds 5, 3, 1: records 0, 1, 2; the search, second 3
    waitForOperation(index, () => runBuildFilterIndex(index, SearchFilter.fromChips([SearchChip("A")]),
        Anchors.init));
    waitForOperation(index, () => runBuildSearchIndex(index, SearchFilter.fromChips([SearchChip("A3")]),
        Anchors.init));
    assert(index.mainViewItemsCount == 3 && index.searchViewItemsCount == 1);
    assert(!index.behind);

    index.wantOrder(ViewOrder.byTime);
    assert(index.behind && !index.viewsBehind);
    waitForOperation(index, () => index.runPass());
    assert(index.buildsOrderOnly && index.orderEnd == OrderChangeEnd.shown && !index.behind);
    assert(index.shownOrder == ViewOrder.byTime);
    assert(mainRecords(index) == [2, 1, 0]);
    size_t record;
    assert(index.searchViewItemsCount == 1 && index.searchViewRecordAt(0, record) && record == 1);
    size_t position;
    assert(index.mainViewPositionOf(1, position) && position == 1);
    DocumentItem item;
    bool found;
    assert(index.fetchMainViewItem(1, item, found) && item.realIndex == 1 && found, "by the rank of the row");
    assert(index.fetchMainViewItem(0, item, found) && item.realIndex == 2 && !found);

    index.wantOrder(ViewOrder.file);
    waitForOperation(index, () => index.runPass());
    assert(index.shownOrder == ViewOrder.file && mainRecords(index) == [0, 1, 2]);
    assert(index.searchViewRecordAt(0, record) && record == 1);
}

@("LogIndex.wantOrder: the order waits for the pass of the views, and records added while sorted that go back wait for a batch")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.setViewFilter(SearchFilter.fromChips([SearchChip("A"), SearchChip("B")]), Anchors.init);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(!index.buildsOrderOnly && index.shownOrder == ViewOrder.file, "the filter first");
    waitForOperation(index, () => index.runPass());
    assert(index.buildsOrderOnly && mainRecords(index) == [1, 2, 0]);

    source.write(canAt([0]));
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 4 && !index.behind, "loaded, not shown till a batch is due: no pass after pass");
    assert(mainRecords(index) == [1, 2, 0]);
}

@("LogIndex: sorted, records added in time order after the last rank are shown by the pass that loads them")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [1, 2, 0]);
    // The odd seconds; the search, second 5
    waitForOperation(index, () => runBuildFilterIndex(index, SearchFilter.fromChips([SearchChip("A")]),
        Anchors.init));
    waitForOperation(index, () => runBuildSearchIndex(index, SearchFilter.fromChips([SearchChip("A5")]),
        Anchors.init));
    assert(mainRecords(index) == [1, 0]);

    source.write(canAt([4, 5, 5]));
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 6 && index.unshown.count == 0 && !index.behind);
    assert(mainRecords(index) == [1, 0, 4, 5]);
    size_t record;
    assert(index.searchViewItemsCount == 2 && index.searchViewRecordAt(1, record) && record == 5);
}

@("LogIndex: sorted, records added that go back in time wait; once a batch is due the views are as if sorted anew")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    Anchors anchors;
    anchors.set(3, true); // a record still to come
    // The odd seconds and the anchor; the search, second 7 and the anchor
    waitForOperation(index, () => runBuildFilterIndex(index, SearchFilter.fromChips([SearchChip("A")]), anchors));
    waitForOperation(index, () => runBuildSearchIndex(index, SearchFilter.fromChips([SearchChip("A7")]), anchors));
    assert(mainRecords(index) == [1, 0]);

    // Records 3 4 5; second 0 is no time: record 3 takes that of record 2. By time 1 2 3 0 5 4
    source.write(canAt([0, 7, 6]));
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 6 && index.unshown == LogIndex.Unshown(3, 3), "they wait");
    assert(index.viewCounts.unshown == 3);
    assert(!index.behind && mainRecords(index) == [1, 0]);

    assert(index.lastMergeTime == Duration.zero, "none merged yet");
    index.markBatchDue();
    assert(index.viewsBehind);
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 0 && !index.behind);
    assert(index.lastMergeTime > Duration.zero, "how long the merge took: the next batch waits by it");
    assert(mainRecords(index) == [1, 3, 0, 4], "the odd seconds and the anchor by time");
    size_t record;
    assert(index.searchViewItemsCount == 2);
    assert(index.searchViewRecordAt(0, record) && record == 3 && index.searchViewRecordAt(1, record) && record == 4);

    // A batch due is dropped by a filter asked for: the next waits again
    source.write(canAt([1]));
    index.markBatchDue();
    index.setViewFilter(null, Anchors.init);
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 1 && !index.behind);
}

@("LogIndex: sorted, the views after a batch merged are those of the whole log sorted anew, filter, search and anchors")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.format : format;
    import std.random : Random, uniform;
    import utils.event_bus.event_bus_async : EventBusAsync;

    // The rules of the stages of the filter, the search and the anchors listed against those of a batch
    // (batchMatches): every way they combine while they run
    size_t[] searchRecords(ref LogIndex index)
    {
        size_t[] r;
        size_t record;
        foreach (p; 0 .. index.searchViewItemsCount)
            if (index.searchViewRecordAt(p, record))
                r ~= record;
        return r;
    }

    auto rnd = Random(5);
    size_t merged;
    foreach (round; 0 .. 60)
    {
        size_t[] head, added;
        foreach (i; 0 .. uniform(3, 12, rnd))
            head ~= uniform(1, 30, rnd);
        foreach (i; 0 .. uniform(1, 8, rnd))
            added ~= uniform(0, 30, rnd); // 0: no time
        const filterKind = uniform(0, 2, rnd), searchKind = uniform(0, 3, rnd);
        // The payloads with an A; the search: every record (A or B), some, or the anchors alone
        Filter filter = filterKind ? SearchFilter.fromChips([SearchChip("A")]) : null;
        Filter search = searchKind == 2 ? SearchFilter.fromChips([SearchChip("A"), SearchChip("B")])
            : searchKind == 1 ? SearchFilter.fromChips([SearchChip("A1")]) : null;
        Anchors anchors;
        foreach (i; 0 .. uniform(0, 4, rnd))
            anchors.set(uniform(0, head.length + added.length, rnd), true);

        auto source = new GrowingSource(1 << 16);
        source.write(canAt(head));
        auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
        waitForOperation(index, () => true);
        index.wantOrder(ViewOrder.byTime);
        waitForOperation(index, () => index.runPass());
        if (index.shownOrder != ViewOrder.byTime)
            continue; // in order by time already: not sorted (OrderChangeEnd.inOrder), nothing to merge into
        waitForOperation(index, () => runBuildFilterIndex(index, filter, anchors));
        waitForOperation(index, () => runBuildSearchIndex(index, search, anchors));
        source.write(canAt(added));
        waitForOperation(index, () => index.runPass());
        index.markBatchDue();
        waitForOperation(index, () => index.runPass());

        auto whole = new GrowingSource(1 << 16);
        whole.write(canAt(head ~ added));
        auto anew = LogIndex(whole, new CandumpFormat(), new EventBusAsync());
        waitForOperation(anew, () => true);
        waitForOperation(anew, () => runBuildFilterIndex(anew, filter, anchors));
        waitForOperation(anew, () => runBuildSearchIndex(anew, search, anchors));
        anew.wantOrder(ViewOrder.byTime);
        waitForOperation(anew, () => anew.runPass());

        const what = format("round %s: %s + %s, filter %s, search %s", round, head, added, filterKind, searchKind);
        assert(index.unshown.count == 0, what);
        assert(mainRecords(index) == mainRecords(anew), format("%s: main %s, not %s", what, mainRecords(index),
            mainRecords(anew)));
        assert(searchRecords(index) == searchRecords(anew), format("%s: search %s, not %s", what,
            searchRecords(index), searchRecords(anew)));
        ++merged;
    }
    assert(merged > 20, "most rounds sorted");
}

version (unittest)
{
    // Lines of times of a day with no date (custom text), at `minutes` of it: the payload "A<n>" of an odd one, "B<n>" else.
    // The last line of a log that grows is a record too, unfinished: the next one may go on with it
    private string clockAt(const(size_t)[] minutes)
    {
        import std.format : format;

        string text;
        foreach (m; minutes)
            text ~= format!"%02d:%02d:00 %s%s\n"(m / 60, m % 60, m % 2 ? 'A' : 'B', m);
        return text;
    }

    private LogIndex clockIndex(GrowingSource source)
    {
        import formats.registry : createFormat;
        import log_core.log_format : FormatChoice;
        import utils.event_bus.event_bus_async : EventBusAsync;

        auto choice = FormatChoice("custom-text");
        choice.lineTemplate = "{time:clock} {rest}";
        return LogIndex(source, createFormat(choice, null), new EventBusAsync());
    }
}

@("LogIndex: sorted, records shown as of the next day that turn out late are put in their place by the next batch")
unittest
{
    enum size_t at10 = 600;
    auto source = new GrowingSource(4096);
    // 08:30 after 10:03: of the next day until the records after it tell
    source.write(clockAt([at10 + 2, at10 + 1, at10 + 3, 510, 511]));
    auto index = clockIndex(source);
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [1, 0, 2, 3, 4], "the next day, as far as is known");

    source.write(clockAt([at10 + 4, at10 + 5])); // back to where it was: 08:30 and 08:31 came late
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [1, 0, 2, 3, 4] && index.unshown == LogIndex.Unshown(5, 2), "the rows stay till a batch");
    assert(!index.behind);
    index.markBatchDue();
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [3, 4, 1, 0, 2, 5, 6] && index.unshown.count == 0);
}

@("LogIndex: sorted, a batch due as bytes come is merged once they are split: by the days they tell")
unittest
{
    enum size_t at10 = 600;
    auto source = new GrowingSource(4096);
    source.write(clockAt([at10 + 2, at10 + 1, at10 + 3]));
    auto index = clockIndex(source);
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    source.write(clockAt([at10 + 3, 510, 511]));
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count > 0, "the day of 08:30 isn't told");

    source.write(clockAt([at10 + 4, at10 + 5])); // it came late
    index.markBatchDue();
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 0, "merged once, by the days known at the end of the pass");
    assert(mainRecords(index)[0 .. 2] == [4, 5], "in their place at once");
}

@("LogIndex: sorted, records added whose day isn't told yet wait for a batch, or till it is told")
unittest
{
    enum size_t at10 = 600;
    auto source = new GrowingSource(4096);
    source.write(clockAt([at10 + 2, at10 + 1, at10 + 3, at10 + 4]));
    auto index = clockIndex(source);
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());

    source.write(clockAt([510, 511, 512]));
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [1, 0, 2, 3] && index.unshown == LogIndex.Unshown(4, 3), "the day of three isn't told");
    index.markBatchDue(); // the log may never go on: they are shown as known
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [1, 0, 2, 3, 4, 5, 6] && index.unshown.count == 0);

    // The next day indeed: enough records of it (ClockDays.soon), all shown at once
    size_t[] day;
    foreach (i; 0 .. 20)
        day ~= 513 + i;
    source.write(clockAt(day));
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 0 && index.mainViewItemsCount == 27);
}

@("LogIndex: sorted, a log of times with no date grown by batches is shown as sorted anew, filter, search and anchors")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.format : format;
    import std.random : Random, uniform;

    size_t[] searchRecords(ref LogIndex index)
    {
        size_t[] r;
        size_t record;
        foreach (p; 0 .. index.searchViewItemsCount)
            if (index.searchViewRecordAt(p, record))
                r ~= record;
        return r;
    }

    auto rnd = Random(7);
    size_t compared;
    foreach (round; 0 .. 60)
    {
        // A clock that goes on, some records minutes late, some hours late: one or a few in a row, the clock back after
        size_t clock = 600, late;
        size_t[] next(size_t count)
        {
            size_t[] r;
            foreach (i; 0 .. count)
            {
                if (late == 0 && uniform(0, 5, rnd) == 0)
                    late = uniform(1, 4, rnd);
                if (late)
                {
                    --late;
                    r ~= clock - uniform(90, 200, rnd);
                }
                else
                {
                    clock += uniform(0, 2, rnd);
                    r ~= clock - uniform(0, 2, rnd);
                }
            }
            return r;
        }

        const filterKind = uniform(0, 2, rnd), searchKind = uniform(0, 3, rnd);
        Filter filter = filterKind ? SearchFilter.fromChips([SearchChip("A")]) : null;
        Filter search = searchKind == 2 ? SearchFilter.fromChips([SearchChip("A"), SearchChip("B")])
            : searchKind == 1 ? SearchFilter.fromChips([SearchChip("A5")]) : null;
        Anchors anchors;
        foreach (i; 0 .. uniform(0, 4, rnd))
            anchors.set(uniform(0, 30, rnd), true);

        auto all = next(uniform(3, 12, rnd));
        auto source = new GrowingSource(1 << 16);
        source.write(clockAt(all));
        auto index = clockIndex(source);
        waitForOperation(index, () => true);
        index.wantOrder(ViewOrder.byTime);
        waitForOperation(index, () => index.runPass());
        if (index.shownOrder != ViewOrder.byTime)
            continue;
        waitForOperation(index, () => runBuildFilterIndex(index, filter, anchors));
        waitForOperation(index, () => runBuildSearchIndex(index, search, anchors));
        foreach (step; 0 .. 5)
        {
            const added = next(uniform(1, 5, rnd));
            all ~= added;
            source.write(clockAt(added));
            waitForOperation(index, () => index.runPass());
            if (step < 4 && uniform(0, 2, rnd))
                continue;
            index.markBatchDue();
            waitForOperation(index, () => index.runPass());

            auto whole = new GrowingSource(1 << 16);
            whole.write(clockAt(all));
            auto anew = clockIndex(whole);
            waitForOperation(anew, () => true);
            waitForOperation(anew, () => runBuildFilterIndex(anew, filter, anchors));
            waitForOperation(anew, () => runBuildSearchIndex(anew, search, anchors));
            anew.wantOrder(ViewOrder.byTime);
            waitForOperation(anew, () => anew.runPass());

            const what = format("round %s, step %s: %s, filter %s, search %s", round, step, all, filterKind, searchKind);
            assert(index.unshown.count == 0, what);
            assert(mainRecords(index) == mainRecords(anew), format("%s: main %s, not %s", what, mainRecords(index),
                mainRecords(anew)));
            assert(searchRecords(index) == searchRecords(anew), format("%s: search %s, not %s", what,
                searchRecords(index), searchRecords(anew)));
            ++compared;
        }
    }
    assert(compared > 60, "most rounds sorted");
}

@("LogIndex: sorted, a batch due is dropped by a search asked for and by an order asked for: the next waits again")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    source.write(canAt([1]));
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 1);

    index.markBatchDue();
    waitForOperation(index, () => runBuildSearchIndex(index, SearchFilter.fromChips([SearchChip("A")]), Anchors.init));
    waitForOperation(index, () => index.runPass()); // a pass after the search's: no batch due
    assert(index.unshown.count == 1 && !index.behind, "dropped by the search");

    index.markBatchDue();
    index.wantOrder(ViewOrder.byTime); // the order shown: no pass of it
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 1 && !index.behind, "dropped by the order asked for");
}

@("LogIndex: sorted, a batch due before the sort is dropped by it: a record that goes back after it waits")
unittest
{
    import formats.can.candump : CandumpFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    index.markBatchDue(); // of the order of the file: nothing waits
    waitForOperation(index, () => index.runPass());
    assert(index.shownOrder == ViewOrder.byTime);
    source.write(canAt([1]));
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 1, "the sort took every record: no batch is due after it");
}

@("LogIndex: sorted, a batch over a stopped filter only moves its rows; a search over it lists none of the batch")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    // The odd seconds, stopped: the main view keeps what it found; a search over it
    waitForOperation(index, () => runBuildFilterIndex(index, SearchFilter.fromChips([SearchChip("A")]), Anchors.init));
    index.stopViewFilter();
    waitForOperation(index, () => runBuildSearchIndex(index, SearchFilter.fromChips([SearchChip("A")]), Anchors.init));
    assert(mainRecords(index) == [1, 0] && index.searchViewItemsCount == 2);

    source.write(canAt([1])); // record 3: odd, goes back; by time 1 3 2 0
    waitForOperation(index, () => index.runPass());
    index.markBatchDue();
    waitForOperation(index, () => index.runPass());
    assert(index.unshown.count == 0 && !index.behind);
    assert(mainRecords(index) == [1, 0], "the stopped filter checks no record merged");
    size_t record;
    assert(index.searchViewItemsCount == 2 && index.searchViewRecordAt(0, record) && record == 1
        && index.searchViewRecordAt(1, record) && record == 0, "nor does the search over it");
}

@("LogIndex: sorted, a batch with the search stopped is checked by the filter alone")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    waitForOperation(index, () => runBuildFilterIndex(index, SearchFilter.fromChips([SearchChip("A")]), Anchors.init));
    waitForOperation(index, () => runBuildSearchIndex(index, SearchFilter.fromChips([SearchChip("A")]), Anchors.init));
    index.stopSearch();

    source.write(canAt([1]));
    waitForOperation(index, () => index.runPass());
    index.markBatchDue();
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [1, 3, 0], "the filter checked the record merged");
    assert(index.searchViewItemsCount == 0, "the search stopped lists none");
}

version (unittest)
{
    // A filter that, once armed (`armed`), calls `onArmed` and then matches as `inner` does
    private final class ArmedFilter : Filter
    {
        private Filter _inner;
        private void delegate() _onArmed;
        shared bool armed;

        this(Filter inner, void delegate() onArmed)
        {
            _inner = inner;
            _onArmed = onArmed;
        }

        override bool matches(scope ref const(Message) item) const
        {
            import core.atomic : atomicLoad;

            if (atomicLoad(armed))
                (cast() this)._onArmed();
            return _inner.matches(item);
        }

        override Nullable!uint matchIndex(scope ref const(Message) item) const
        {
            return _inner.matchIndex(item);
        }

        override bool needsPayload() const pure nothrow @nogc => true;

        override immutable(Filter) idup() const pure
        {
            assert(false);
        }

        override Filter dup() const pure
        {
            assert(false);
        }
    }
}

@("LogIndex: sorted, the filter failing on a batch fails the filter; the file lost amid it fails the source")
unittest
{
    import core.atomic : atomicStore;
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    foreach (lose; [false, true])
    {
        auto events = new EventBusAsync();
        auto source = new GrowingSource(4096);
        source.write(canAt([3, 1, 2]));
        auto index = LogIndex(source, new CandumpFormat(), events);
        endingOf(events);
        index.wantOrder(ViewOrder.byTime);
        assert(index.runPass());
        endingOf(events);
        auto filter = new ArmedFilter(SearchFilter.fromChips([SearchChip("A")]), () {
            if (lose)
                atomicStore(source.isLost, true);
            else
                throw new Exception("the filter broke");
        });
        assert(runBuildFilterIndex(index, filter, Anchors.init));
        endingOf(events);
        source.write(canAt([1]));
        assert(index.runPass());
        endingOf(events);
        assert(index.unshown.count == 1);

        PassFinished finished;
        events.subscribe((const PassFinished e) { finished = e; });
        index.markBatchDue();
        atomicStore(filter.armed, true);
        assert(index.runPass());
        assert(endingOf(events).result == OperationFinished.Result.Failed);
        assert(finished.failed == (lose ? Document.Operation.None : Document.Operation.BuildFilterIndex), lose ? "the source" : "the filter");
        assert(index.unshown.count == 1 && mainRecords(index) == [1, 0], "the views as they were");
    }
}

@("LogIndex: sorted, records added while the sort runs join the order after it: at once in time, else in a batch")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import domain.index.test_store : GatedTimes;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto format = new GatedTimes();
    auto index = LogIndex(source, format, events);
    endingOf(events);
    index.wantOrder(ViewOrder.byTime);
    format.arm(); // the sort waits at its first time
    assert(index.runPass());
    while (!format.reached)
        Thread.sleep(1.msecs);
    source.write(canAt([5, 4]));
    format.open();
    endingOf(events);
    assert(index.shownOrder == ViewOrder.byTime && mainRecords(index) == [1, 2, 0]);

    assert(index.runPass()); // loads them: 5 goes on in time, 4 goes back
    endingOf(events);
    assert(mainRecords(index) == [1, 2, 0, 3] && index.unshown.count == 1);
    index.markBatchDue();
    assert(index.runPass());
    endingOf(events);
    assert(mainRecords(index) == [1, 2, 0, 4, 3] && index.unshown.count == 0);
}

@("LogIndex: sorted, a pass cancelled amid a batch leaves the views as they were; the next one merges it")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import domain.index.test_store : GatedTimes;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto format = new GatedTimes();
    auto index = LogIndex(source, format, events);
    endingOf(events); // of the load the constructor started
    index.wantOrder(ViewOrder.byTime);
    assert(index.runPass());
    endingOf(events);
    source.write(canAt([2, 1]));
    assert(index.runPass());
    endingOf(events);
    assert(index.unshown.count == 2 && mainRecords(index) == [1, 2, 0]);

    index.markBatchDue();
    format.arm(); // the first time the pass reads: the order's, before the merge
    assert(index.runPass());
    while (!format.reached)
        Thread.sleep(1.msecs);
    index.cancelCurrentOperation();
    format.open();
    assert(endingOf(events).result == OperationFinished.Result.Cancelled);
    assert(index.unshown.count == 2 && mainRecords(index) == [1, 2, 0] && index.viewsBehind, "as they were");

    assert(index.runPass());
    assert(endingOf(events).result == OperationFinished.Result.Completed);
    assert(index.unshown.count == 0 && mainRecords(index) == [1, 4, 2, 3, 0]);
}

@("LogIndex: sorted, memory not taken by a batch merged into the order is fatal (utils/fatal): the app ends")
unittest
{
    import core.exception : OutOfMemoryError;
    import formats.can.candump : CandumpFormat;
    import utils.big_memory : withAllocationsFailing;
    import utils.event_bus.event_bus_async : EventBusAsync;
    import utils.fatal : fatalsOf;

    auto events = new EventBusAsync();
    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), events);
    endingOf(events); // of the load the constructor started
    index.wantOrder(ViewOrder.byTime);
    assert(index.runPass());
    endingOf(events);
    source.write(canAt([0]));
    assert(index.runPass());
    endingOf(events);
    index.markBatchDue();
    const fatals = fatalsOf({
        withAllocationsFailing({
            assert(index.runPass());
            endingOf(events);
        });
    });
    assert(fatals.length == 1 && cast(OutOfMemoryError) fatals[0].error !is null);
}

@("LogIndex.wantOrder: by time, after the time summary the load built; of records in order the order is not shown")
unittest
{
    import formats.can.candump : CandumpFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([1, 2, 3, 4, 5, 6]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync(), TimeSummaryOptions(2));
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(index.buildsOrderOnly && index.orderEnd == OrderChangeEnd.inOrder);
    assert(index.shownOrder == ViewOrder.file && !index.behind, "not shown, asked for no more");

    // Records added after the ask: their pass, of the views, builds their summary; the order comes after
    index.wantOrder(ViewOrder.byTime);
    source.write(canAt([7, 8, 9, 10]));
    waitForOperation(index, () => index.runPass());
    assert(!index.buildsOrderOnly && index.messageCount == 10 && timeBlocksOf(index) == 5);
    waitForOperation(index, () => index.runPass());
    assert(index.buildsOrderOnly);
}

@("LogIndex.wantOrder: by time, a summary cut by a cancel is built by the next pass of the views, the sort after it")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto index = cancelledAmidSummary(new GatedTimes(), events, 2001);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(!index.buildsOrderOnly && timeBlocksOf(index) == 1000);
    waitForOperation(index, () => index.runPass());
    assert(index.buildsOrderOnly && index.orderEnd == OrderChangeEnd.inOrder);
}

@("LogIndex.wantOrder: by time, a summary cut by a cancel after the end let a record out, no new bytes: the summary first")
unittest
{
    auto events = new EventBusAsync();
    auto index = cancelledAfterEnd([1, 2, 3, 4], events);
    assert(timeBlocksOf(index) == 1);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(!index.buildsOrderOnly && timeBlocksOf(index) == 2, "a pass of the summary first");
    waitForOperation(index, () => index.runPass());
    assert(index.buildsOrderOnly && index.orderEnd == OrderChangeEnd.inOrder);
}

@("LogIndex.wantOrder: by time, a summary gone back already and cut by a cancel holds the sort too: the summary first")
unittest
{
    auto events = new EventBusAsync();
    auto index = cancelledAfterEnd([3, 4, 1, 2, 5, 6], events);
    assert(timeBlocksOf(index) == 2 && !index.leaseRecords.records.timeBlocks.ordered);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(!index.buildsOrderOnly && timeBlocksOf(index) == 3, "a pass of the summary first");
    waitForOperation(index, () => index.runPass());
    assert(index.buildsOrderOnly && index.shownOrder == ViewOrder.byTime);
}

version (unittest)
{
    //! @returns an index over candump lines of the `seconds`, its summary of blocks of 2 records, whose last line
    //!   has no line break: it waits for the end of the file, which lets it out with no byte more. The pass of that
    //!   end is held amid the summary (GatedTimes) and cancelled: the views caught up (the bytes the same, the load
    //!   over), the summary behind them by the last block. `seconds` of an even count
    private LogIndex cancelledAfterEnd(const(size_t)[] seconds, EventBusAsync events)
    {
        import core.thread : Thread;
        import core.time : msecs;

        auto source = new GrowingSource(4096);
        const lines = canAt(seconds);
        source.write(lines[0 .. $ - 1]);
        auto format = new GatedTimes();
        auto index = LogIndex(source, format, events, TimeSummaryOptions(2));
        assert(endingOf(events).result == OperationFinished.Result.Completed);
        assert(index.messageCount == seconds.length - 1);

        format.arm();
        source.finish();
        assert(index.runPass());
        while (!format.reached)
            Thread.sleep(1.msecs);
        index.cancelCurrentOperation();
        format.open();
        assert(endingOf(events).result == OperationFinished.Result.Cancelled);
        assert(index.messageCount == seconds.length && timeBlocksOf(index) == seconds.length / 2 - 1
            && !index.viewsBehind && index.behind, "the views caught up, the summary behind");
        return index;
    }
}

@("LogIndex.updateAnchor: sorted, an anchor is listed in the filtered view at its rank")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([5, 3, 1, 4, 2, 6])); // by time: records 2 4 1 3 0 5
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    waitForOperation(index, () => runBuildFilterIndex(index, SearchFilter.fromChips([SearchChip("A")]),
        Anchors.init));
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [2, 1, 0]);

    Anchors anchors;
    anchors.set(4, true);
    const rows = index.updateAnchor(4, true, Anchors(anchors));
    assert(rows.main && mainRecords(index) == [2, 4, 1, 0], "second 2: between seconds 1 and 3");
    assert(index.searchViewItemsCount == 1, "the search view lists the anchors");
    const back = index.updateAnchor(4, false, Anchors.init);
    assert(back.main && mainRecords(index) == [2, 1, 0]);

    source.write(canAt([3])); // before the last rank: it waits for a batch
    waitForOperation(index, () => index.runPass());
    anchors.set(6, true);
    const added = index.updateAnchor(6, true, Anchors(anchors));
    assert(!added.main && !added.search && mainRecords(index) == [2, 1, 0], "added since the sort: not shown");
}

@("LogIndex.updateAnchor: sorted, a filter partway covers ranks, not records")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([5, 3, 1, 4, 2, 6])); // by time: records 2 4 1 3 0 5
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    // A filter of the even seconds (records 4 3 5: ranks 1 3 5) asked for after the sort,
    // as if its pass had stopped after the ranks 0 and 1
    index.setViewFilter(SearchFilter.fromChips([SearchChip("B")]), Anchors.init);
    index._views.appendMain([1]);
    index._view.scanned = 2;

    Anchors anchors;
    anchors.set(0, true);
    const rows = index.updateAnchor(0, true, Anchors(anchors)); // record 0: rank 4, not scanned yet
    assert(!rows.main && mainRecords(index) == [4], "the pass lists it when it gets there");
    anchors.set(2, true);
    const listed = index.updateAnchor(2, true, Anchors(anchors)); // record 2: rank 0, scanned
    assert(listed.main && mainRecords(index) == [2, 4]);
}

@("LogIndex.mainViewRecordRuns: the rows are clipped to the view; sorted, the runs go in the order of the rows")
unittest
{
    import formats.can.candump : CandumpFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 4, 1, 2, 5])); // by time: records 2 3 0 1 4
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    size_t[2][] runs;
    bool collect(size_t record, size_t count) nothrow
    {
        runs ~= [record, count];
        return true;
    }

    index.mainViewRecordRuns(3, 100, &collect);
    assert(runs == [[3, 2]], "past the rows: up to the last");
    runs = null;
    index.mainViewRecordRuns(4, 2, &collect);
    index.searchViewRecordRuns(0, 9, &collect);
    assert(runs.length == 0, "no rows between, an empty view");

    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    index.mainViewRecordRuns(0, 4, &collect);
    assert(runs == [[2, 2], [0, 2], [4, 1]]);
    runs = null;
    index.mainViewPositionRuns(1, 2, &collect);
    assert(runs == [[3, 1], [0, 1]], "the rows of records 1 and 2, in the order of the records");

    waitForOperation(index, () => runBuildFilterIndex(index, SearchFilter.fromChips([SearchChip("A")]),
        Anchors.init)); // the odd seconds 3, 1, 5: records 0 2 4, by time 2 0 4
    runs = null;
    index.mainViewRecordRuns(0, 9, &collect);
    assert(runs == [[2, 1], [0, 1], [4, 1]]);
}

@("LogIndex.cancelOrder: the pass ends without the order, the views stay as they were")
unittest
{
    import formats.can.candump : CandumpFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(canAt([3, 1, 2]));
    auto index = LogIndex(source, new CandumpFormat(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    index.cancelOrder(); // as if told the moment the pass starts
    waitForOperation(index, () => index.runPass());
    assert(index.orderEnd == OrderChangeEnd.cancelled && index.shownOrder == ViewOrder.file && !index.behind);
    assert(mainRecords(index) == [0, 1, 2]);
}

@("LogIndex: an Error in a pass is fatal (utils/fatal): caught in a test, the pass ends failed")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import std.algorithm : canFind;
    import std.file : remove;
    import std.format : format;
    import utils.event_bus.event_bus_async : EventBusAsync;
    import utils.fatal : fatalsOf;

    // A filter with a bug. Its Error comes outside the lock of the index (parallel_scan gives it back
    // to the pass before the block is delivered): this tests the catch, not a lock left held
    static final class Broken : Filter
    {
        override bool matches(scope ref const(Message) item) const
        {
            throw new Error("a bug");
        }

        override Nullable!uint matchIndex(scope ref const(Message) item) const
        {
            return Nullable!uint.init;
        }

        override bool needsPayload() const pure nothrow @nogc => true;

        override immutable(Filter) idup() const pure
        {
            assert(false);
        }

        override Filter dup() const pure
        {
            assert(false);
        }
    }

    const path = writeLines("log_index_error", 100, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);
    auto events = new EventBusAsync();
    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
    endingOf(events); // of the load the constructor started

    Ending ending;
    const fatals = fatalsOf({
        assert(index.runBuildFilterIndex(new Broken, Anchors.init));
        ending = endingOf(events);
    });
    assert(fatals.length == 1 && fatals[0].error.msg == "a bug");
    assert(fatals[0].where.canFind("pass") && !fatals[0].where.canFind("end"), fatals[0].where);
    assert(ending.result == OperationFinished.Result.Failed);
}

@("LogIndex: an Error telling the end of a pass is fatal (utils/fatal): not told, it would be waited for for good")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import formats.plain_text : PlainTextFormat;
    import std.algorithm : canFind;
    import std.file : remove;
    import std.format : format;
    import utils.event_bus.event_bus_interface : EventOps;
    import utils.fatal : fatalsOf;

    // Fails to tell the end of a pass once armed; tells the rest as it is
    static final class Breaking : SignalProducer
    {
        shared bool armed;

        protected override void publishRaw(EventOps ops, scope const(void)* data)
        {
            if (ops.ti is typeid(PassFinished) && atomicLoad(armed))
                throw new Error("a bug");
        }
    }

    const path = writeLines("log_index_error_end", 100, (size_t i) => format("line %s", i));
    scope (exit)
        remove(path);
    auto events = new Breaking;
    auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
    const fatals = fatalsOf({
        waitUntil(() => !index.busy, "the load the constructor started");
        atomicStore(events.armed, true);
        waitForOperation(index, () => index.runPass());
        index._backgroundSlot.shutdown(); // the end is told after the slot is idle: its thread joined
    });
    assert(fatals.length == 1 && fatals[0].error.msg == "a bug");
    assert(fatals[0].where.canFind("pass") && fatals[0].where.canFind("end"), fatals[0].where);
}

@("LogIndex: memory not taken by the filter, the search or the anchors listed is fatal (utils/fatal): the app ends")
unittest
{
    import core.exception : OutOfMemoryError;
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.file : remove;
    import std.format : format;
    import utils.big_memory : withAllocationsFailing;
    import utils.event_bus.event_bus_async : EventBusAsync;
    import utils.fatal : fatalsOf;

    const path = writeLines("log_index_no_memory", 100, (size_t i) => format("line %s%s", i, i % 2 ? " odd" : ""));
    scope (exit)
        remove(path);
    Anchors anchors;
    anchors.set(4, true);
    auto odd = SearchFilter.fromChips([SearchChip("odd")]);

    // A fresh index each (indexes keep the room they took), its pass `before` run (if any), then the pass `run`
    // with no memory to take
    void failsOn(string what, bool delegate(ref LogIndex) before, bool delegate(ref LogIndex) run)
    {
        auto events = new EventBusAsync();
        auto index = LogIndex(new FileSource(path), new PlainTextFormat(), events);
        endingOf(events); // of the load the constructor started
        if (before !is null)
        {
            assert(before(index));
            assert(endingOf(events).result == OperationFinished.Result.Completed);
        }
        const fatals = fatalsOf({
            withAllocationsFailing({
                assert(run(index));
                endingOf(events);
            });
        });
        assert(fatals.length == 1 && fatals[0].where == "a pass of the index"
            && cast(OutOfMemoryError) fatals[0].error !is null, what);
    }

    auto filtered = (ref LogIndex index) => index.runBuildFilterIndex(odd, Anchors.init);
    auto searched = (ref LogIndex index) => index.runBuildSearchIndex(odd, anchors);
    failsOn("the filter", null, filtered);
    failsOn("a search", null, searched);
    failsOn("a search over the filter", filtered, searched);
    failsOn("the anchors alone", null, (ref LogIndex index) => index.runBuildSearchIndex(null, anchors));
}

// ─── The records counted for the statistics ───────────────────────────────────────────────────

version (unittest)
{
    //! `count` lines of logcat (brief), the levels E, W, I in turn
    private string leveledLines(size_t count)
    {
        import std.format : format;

        string text;
        foreach (i; 0 .. count)
            text ~= format!"%s/Tag( 12): line %s\n"("EWI"[i % 3], i);
        return text;
    }

    //! The numbers alone of countedRecords
    private CountedRecords counted(ref LogIndex index)
    {
        bool all;
        return index.countedRecords(all);
    }

    //! `each` records of Error, of Warn and of Info
    private LevelTally ofEach(size_t each)
    {
        import log_core.log_level : LogLevel;

        LevelTally tally;
        tally.byLevel[LogLevel.Error] = tally.byLevel[LogLevel.Warn] = tally.byLevel[LogLevel.Info] = each;
        return tally;
    }
}

@("LogIndex.wantStatistics: the records are counted once wanted, by a pass of their own after the others, and as the log grows")
unittest
{
    import formats.logcat : LogcatFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write(leveledLines(30));
    auto events = new EventBusAsync();
    auto index = LogIndex(source, new LogcatFormat(LogcatFormat.Variant.Brief), events);
    endingOf(events);
    assert(!index.behind && index.counted.levels == LevelTally.init && !index.foundCounted, "not wanted: not counted");

    index.wantStatistics(true);
    assert(index.behind && index.statisticsOnlyBehind && !index.viewsBehind);
    assert(index.runPass() && endingOf(events).statisticsChanged);
    assert(index.counted.levels == ofEach(10) && index.foundCounted && !index.behind);
    bool all;
    assert(index.countedRecords(all).levels == ofEach(10) && all);

    source.write(leveledLines(6));
    assert(index.behind && !index.statisticsOnlyBehind, "the load first");
    assert(index.runPass() && !endingOf(events).statisticsChanged);
    assert(index.counted.levels == ofEach(10) && !index.foundCounted && index.statisticsOnlyBehind);
    assert(index.countedRecords(all).levels == ofEach(10) && !all, "more came");
    index.wantStatistics(false);
    assert(!index.behind);
    index.wantStatistics(true);
    assert(index.runPass() && endingOf(events).statisticsChanged);
    assert(index.counted.levels == ofEach(12) && index.foundCounted, "gone on from what was counted");
}

@("LogIndex.wantStatistics: a pass takes a part of the records, the next one goes on")
unittest
{
    import formats.logcat : LogcatFormat;
    import std.algorithm : sum;
    import utils.event_bus.event_bus_async : EventBusAsync;

    enum over = 5;
    auto text = new char[]((LogIndex.statisticsPortion + over) * 8);
    foreach (i; 0 .. LogIndex.statisticsPortion + over)
        text[i * 8 .. (i + 1) * 8] = "E/T(1):\n";
    auto events = new EventBusAsync();
    auto index = LogIndex(new GrowingSource(cast(string) text), new LogcatFormat(LogcatFormat.Variant.Brief), events);
    endingOf(events);
    assert(index.messageCount == LogIndex.statisticsPortion + over);
    index.wantStatistics(true);
    index.runPass();
    endingOf(events);
    assert(index.counted.levels.byLevel[].sum == LogIndex.statisticsPortion && !index.foundCounted && index.statisticsOnlyBehind);
    index.runPass();
    endingOf(events);
    assert(index.counted.levels.byLevel[].sum == LogIndex.statisticsPortion + over && index.foundCounted);
}

@("LogIndex.wantStatistics: a format with no level has nothing to count")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto index = LogIndex(new GrowingSource("a line\n"), new PlainTextFormat(), events);
    endingOf(events);
    index.wantStatistics(true);
    assert(!index.statisticsOn && !index.behind);
}

@("LogIndex.replaceFormat: the records are counted by level anew: the descriptions of a format may tell it")
unittest
{
    import formats.logcat : LogcatFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto events = new EventBusAsync();
    auto index = LogIndex(new GrowingSource(leveledLines(9)), new LogcatFormat(LogcatFormat.Variant.Brief), events);
    endingOf(events);
    index.wantStatistics(true);
    index.runPass();
    endingOf(events);
    assert(index.counted.levels == ofEach(3) && index.foundCounted);
    index.replaceFormat(new LogcatFormat(LogcatFormat.Variant.Brief));
    assert(index.counted.levels == LevelTally.init && !index.foundCounted && index.behind);
}

@("LogIndex.countedRecords: the records of DLT by ECU, app and type with the levels, those of no app apart; what a stream let go taken out")
unittest
{
    import domain.index.statistics_counts : ColumnCounts, inOrder, ValueCount;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : BuildV1;
    import std.algorithm : map, sum;
    import std.array : array, replicate;
    import utils.event_bus.event_bus_async : EventBusAsync;

    BuildV1 log, control, bare; // the bare one names no app: it has no extended header, and is a LOG
    control.appId = "DA1\0";
    control.type = 3;
    bare.extended = false;
    enum span = StatisticsCounts.spanLength;
    const head = log.bytes().replicate(span);
    auto source = new RingGrowing(1 << 24);
    source.write(cast(string) head.idup);
    auto events = new EventBusAsync();
    auto index = LogIndex(source, new DltFormat(), events);
    void countAll()
    {
        endingOf(events);
        while (index.behind)
        {
            index.runPass();
            endingOf(events);
        }
    }

    ColumnCounts[] told() => index.counted.columns.map!(column => inOrder(column)).array;
    index.wantStatistics(true);
    countAll();
    assert(told[1] == ColumnCounts("app", 0, 0, [ValueCount("APP1", span)]));
    source.write(cast(string)(control.bytes().replicate(span) ~ bare.bytes().replicate(2)).idup);
    index.runPass();
    countAll();
    assert(told[0].columnId == "ecu" && told[0].values.map!(counted => counted.count).sum == 2 * span + 2);
    assert(told[1] == ColumnCounts("app", 2, 0, [ValueCount("APP1", span), ValueCount("DA1", span)]));
    assert(told[2] == ColumnCounts("type", 0, 0, [ValueCount("LOG", span + 2), ValueCount("CTRL", span)]));
    index.trim(head.length);
    assert(index.firstMessage == span);
    assert(told[1] == ColumnCounts("app", 2, 0, [ValueCount("DA1", span)]) && told[2].values == [ValueCount("CTRL", span), ValueCount("LOG", 2)]);
    assert(index.counted.levels.byLevel[].sum == span + 2, "the levels are of the same records");
}

@("LogIndex.replaceFormat: the records are counted by value anew: the descriptions tell the app of a record without one")
unittest
{
    import domain.index.statistics_counts : ValueCount;
    import formats.dlt.format : DltFormat;
    import formats.dlt.fibex : fibexOf, logFrame, parseFibex, textPdu;
    import formats.dlt.testing_utils : BuildV1, bytesOf;
    import std.array : replicate;
    import utils.event_bus.event_bus_async : EventBusAsync;

    BuildV1 bare; // names no app, but the message 3
    bare.extended = false;
    bare.payload = bytesOf(3u);
    auto events = new EventBusAsync();
    auto index = LogIndex(new GrowingSource(cast(string) bare.bytes().replicate(3).idup), new DltFormat(), events);
    endingOf(events);
    index.wantStatistics(true);
    index.runPass();
    endingOf(events);
    assert(index.counted.columns[1].noValue == 3 && index.counted.columns[1].values.length == 0);
    index.replaceFormat(new DltFormat(true, parseFibex(fibexOf(textPdu("P_T", "Started"), logFrame("ID_3", "APP1", "CON1", "P_T")))));
    assert(index.counted.columns.length == 3 && index.counted.columns[1].noValue == 0 && index.behind);
    index.runPass();
    endingOf(events);
    assert(index.counted.columns[1].values == [ValueCount("APP1", 3)] && index.counted.columns[1].noValue == 0, "each once");
}

@("LogIndex.trim: records gone before they were counted by level are not waited for")
unittest
{
    import formats.logcat : LogcatFormat;
    import utils.event_bus.event_bus_async : EventBusAsync;

    const text = leveledLines(9);
    auto source = new RingGrowing(1 << 20);
    source.write(text);
    source.write(leveledLines(30_000)); // room after the last record left (RecordStore.lastRecordRoom)
    auto events = new EventBusAsync();
    auto index = LogIndex(source, new LogcatFormat(LogcatFormat.Variant.Brief), events);
    endingOf(events);
    index.trim(text.length);
    assert(index.firstMessage == 9);
    index.wantStatistics(true);
    index.runPass();
    endingOf(events);
    assert(index.counted.levels == ofEach(10_000) && index.foundCounted);
}

version (unittest)
{
    import domain.index.test_store : ContinuedLines, PayloadFilter;

    //! An index of "one", "two" (records 0 and 1, the last unfinished), shown by `filter` and searched by `search`
    private LogIndex unfinishedIndex(GrowingSource source, PayloadFilter filter, PayloadFilter search,
        Anchors anchors = Anchors.init)
    {
        import utils.event_bus.event_bus_async : EventBusAsync;

        source.write("10:00 one\n10:01 two\n");
        auto index = LogIndex(source, new ContinuedLines(), new EventBusAsync());
        waitForOperation(index, () => true);
        index.setViewFilter(filter, anchors);
        index.setSearchFilter(search, anchors);
        waitForOperation(index, () => index.runPass());
        return index;
    }

    //! recheckGrown with the anchors the index has
    private bool recheck(ref LogIndex index, out TextGrown grown)
    {
        return index.recheckGrown(&index._anchors.has, grown);
    }

    //! The records whose text the passes read more of since the last call (LastRecordGrown)
    private size_t[] textsRead(ref LogIndex index)
    {
        import utils.event_bus.event_bus_async : EventBusAsync;

        size_t[] records;
        auto events = cast(EventBusAsync) index._events;
        events.subscribe((const LastRecordGrown e) { records ~= e.record; });
        events.dispatch();
        return records;
    }

    private size_t[] foundRecords(ref LogIndex index)
    {
        size_t[] all;
        size_t record;
        foreach (position; 0 .. index.searchViewItemsCount)
            if (index.searchViewRecordAt(position, record))
                all ~= record;
        return all;
    }
}

@("LogIndex: the unfinished last record is shown as any, the log is loaded and nothing is behind")
unittest
{
    auto source = new GrowingSource(4096);
    auto index = unfinishedIndex(source, null, new PayloadFilter("two"));
    assert(index.messageCount == 2 && index.state.indexed && !index.behind);
    assert(foundRecords(index) == [1]);
    TextGrown grown;
    assert(!recheck(index, grown), "it came, it didn't grow");
}

@("LogIndex.recheckGrown: the row of a record comes into the views and leaves them by the text that came")
unittest
{
    foreach (bySearch; [false, true])
    {
        auto source = new GrowingSource(4096);
        auto index = unfinishedIndex(source, bySearch ? null : new PayloadFilter("more"),
            bySearch ? new PayloadFilter("more") : new PayloadFilter("two"));
        assert(foundRecords(index) == []);
        source.write(" more\n");
        waitForOperation(index, () => index.runPass());
        TextGrown grown;
        assert(recheck(index, grown));
        assert(grown == (bySearch ? TextGrown(1, GrownRow(GrownRow.Fate.stayed, 1), GrownRow(GrownRow.Fate.came, 0))
            : TextGrown(1, GrownRow(GrownRow.Fate.came, 0), GrownRow(GrownRow.Fate.came, 0))));
        assert(mainRecords(index) == (bySearch ? [0, 1] : [1]) && foundRecords(index) == [1]);
        assert(!index.behind, "the search took the row that came: no pass is left to find it untold");
        assert(!recheck(index, grown), "once");
    }

    auto source = new GrowingSource(4096);
    auto index = unfinishedIndex(source, new PayloadFilter("more", lacks: true), new PayloadFilter("o"));
    assert(mainRecords(index) == [0, 1] && foundRecords(index) == [0, 1]);
    source.write(" more\n10:02 oh\n");
    waitForOperation(index, () => index.runPass());
    TextGrown grown;
    assert(recheck(index, grown) && grown == TextGrown(1, GrownRow(GrownRow.Fate.left, 1), GrownRow(GrownRow.Fate.left, 1)), "where it was");
    assert(mainRecords(index) == [0, 2] && foundRecords(index) == [0, 2] && !index.behind);
}

@("LogIndex: more text of the last record is told as it is read (LastRecordGrown), nothing to follow if it moves no row; closed with no more text, nothing is")
unittest
{
    auto source = new GrowingSource(4096);
    auto index = unfinishedIndex(source, null, new PayloadFilter("one"));
    source.write(" more\n");
    waitForOperation(index, () => index.runPass());
    TextGrown grown;
    assert(textsRead(index) == [1] && !recheck(index, grown));
    source.write("10:02 three\n");
    waitForOperation(index, () => index.runPass());
    assert(index.messageCount == 3 && textsRead(index) == [] && !recheck(index, grown));
}

@("LogIndex.recheckGrown: an anchored record stays, whatever its text is now")
unittest
{
    Anchors anchors;
    anchors.set(1, true);
    auto source = new GrowingSource(4096);
    auto index = unfinishedIndex(source, new PayloadFilter("more", lacks: true), new PayloadFilter("more", lacks: true), anchors);
    source.write(" more\n");
    waitForOperation(index, () => index.runPass());
    TextGrown grown;
    assert(!recheck(index, grown) && mainRecords(index) == [0, 1] && foundRecords(index) == [0, 1]);
}

@("LogIndex.recheckGrown: the views of a stopped filter or search are left as they are")
unittest
{
    auto source = new GrowingSource(4096);
    auto index = unfinishedIndex(source, new PayloadFilter("more", lacks: true), new PayloadFilter("two"));
    index.stopViewFilter();
    source.write(" more\n");
    waitForOperation(index, () => index.runPass());
    TextGrown grown;
    assert(!recheck(index, grown) && mainRecords(index) == [0, 1]);

    auto other = new GrowingSource(4096);
    auto searched = unfinishedIndex(other, null, new PayloadFilter("more"));
    searched.stopSearch();
    other.write(" more\n");
    waitForOperation(searched, () => searched.runPass());
    assert(!recheck(searched, grown) && foundRecords(searched) == []);
}

@("LogIndex.recheckGrown: a filter that hasn't got to the record decides when it does")
unittest
{
    auto source = new GrowingSource(4096);
    auto index = unfinishedIndex(source, new PayloadFilter("more"), null);
    source.write(" more\n");
    waitForOperation(index, () => index.runPass());
    index._view.scanned = 1; // as if the pass had been stopped once it read the text, the filter before the record
    TextGrown grown;
    assert(!recheck(index, grown) && mainRecords(index) == []);
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [1]);
}

@("LogIndex.recheckGrown: sorted, the row goes to the rank of its record; one that waits for a batch has none")
unittest
{
    import utils.event_bus.event_bus_async : EventBusAsync;

    auto source = new GrowingSource(4096);
    source.write("10:05 a\n10:09 b\n10:07 c\n"); // by time: records 0 2 1
    auto index = LogIndex(source, new ContinuedLines(), new EventBusAsync());
    waitForOperation(index, () => true);
    index.wantOrder(ViewOrder.byTime);
    waitForOperation(index, () => index.runPass());
    index.setViewFilter(new PayloadFilter("more", lacks: true), Anchors.init);
    waitForOperation(index, () => index.runPass());
    assert(mainRecords(index) == [0, 2, 1]);

    source.write(" more\n");
    waitForOperation(index, () => index.runPass());
    TextGrown grown;
    assert(recheck(index, grown) && grown.main == GrownRow(GrownRow.Fate.left, 1) && mainRecords(index) == [0, 1]);

    source.write("10:06 late\n"); // before the last rank: it waits
    waitForOperation(index, () => index.runPass());
    source.write(" more\n");
    waitForOperation(index, () => index.runPass());
    assert(!recheck(index, grown) && mainRecords(index) == [0, 1]);
}
