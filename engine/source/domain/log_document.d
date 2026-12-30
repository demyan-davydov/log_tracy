//! LogDocument: a log file opened in a format (chosen before or detected) with the
//! descriptions of the choice if it takes them, its main and search views over its
//! indexes, the filter, search and format requests given to the passes of the index (a
//! format replaced keeps the records and builds the views again), the operations they
//! run as its events tell them, and its anchors. It follows a file being written: polls
//! it (a record cut by its end waits for its rest, the last one of a text format shown so far: TextGrown), and asks its holder to open it anew when
//! it is truncated or written anew, or its first bytes tell another format (ReopenWanted); one told by a few lines is
//! detected again as more come (FormatRecheck), a better one offered (BetterFormatFound). A stream that keeps
//! only some of its bytes (RingSource) has the head of its log trimmed between passes
//! (domain/ring_trim: when and how far). The order its views show the records in (the order
//! of the file, or by time: startTimeSort, showFileOrder) is changed by a pass of its own,
//! which waits for the filter and the search and is waited for by them (domain/order_request). Sorted, it decides
//! when the records not shown yet (LogIndex.Unshown) are merged a batch at a time (domain/batch_wait: polled, not while the
//! user's filter or search runs or the views are held, holdMerges). While wanted, its records are counted by
//! level and by value once nothing else is to be done (wantStatistics, statistics: LogIndex counts, it tells how far that is).
module domain.log_document;

import domain.document;
import domain.document_item;
import domain.document_id;

import log_core.log_message;
import log_core.log_filter;

import domain.anchors;
import core.time : MonoTime;
import domain.attachments : Attachment, AttachmentBytes, AttachmentState, keepWhatWasRead;
import domain.log_index;
import domain.index.progress : PassProgress;
import domain.index.record_store : RecordsLease;
import domain.order_request : OrderRequest, OrderStep, PassNow;
import domain.shown_order : ShownOrder;
import domain.time_search : TimeOrder;
import domain.operation_progress : filterOver, loadOver, progressOf, ProgressThrottle, Running;
import formats.registry : choiceFor, createFormat, DetectedFormat, detectFormat, detectionHeadSize, linesToTell, takesDescriptions, withDescriptions, withVariantOf;
static import formats.registry;
import domain.first_bytes : FirstBytes;
import domain.batch_wait : BatchWait;
import domain.format_recheck : FormatRecheck;
import domain.held_wait : HeldWait;
import domain.detected_stream_format : DetectedStreamFormat;
import domain.ring_trim : RingCut, ringCut, roomWanted;
import domain.stream_report : StreamReport;
import log_core.byte_source;
import log_core.shared_source : SharedSource;
import log_core.source_open : openByteSource;
import log_core.log_format : ChoiceOrigin, ColumnInfo, FormatChoice, LogFormat, LinesToTell;

import utils.lock_guard;

import utils.event_bus.event_bus_async : EventBusAsync;
import utils.event_bus.event_bus_interface : SignalConsumer;
import utils.archive.archive : withoutGz;
import utils.background_slot : BackgroundSlot;
import utils.tr_text : trText, TrText, trTextOf;

import core.time : Duration, MonoTime, msecs;
version (unittest) import utils.test_wait : waitUntil;

//! A read of descriptions ended (LogDocument.loadDescriptions): published from the worker of
//! the descriptions slot once it is idle, whatever the end
private struct DescriptionsLoaded
{
    uint request; // the loadDescriptions it was asked by
    string path;
    LogFormat format; // read; null if it failed or was given up
    bool folder; // `path` is a folder
    TrText problem; // why it failed; empty if given up
    TrText leftOut; // what of the folder was left out (DescriptionsState.leftOut)
}

//! A log document: a log of any format with its main and search views
class LogDocument : Document
{
    private MainDocumentView _mainView;
    private SearchDocumentView _searchView;

    private LogFilter!wchar _viewFilter;
    private LogFilter!wchar _searchFilter;
    private LogFilter!wchar _stoppedSearch; // stoppedSearch: goes when _searchStopped does
    // The search was cleared, told started as any other, and has not completed: the next filter repeats it as one with a
    // query, or the search view would stay told cancelled with nothing to run again
    private bool _clearingSearch;
    private Anchors _anchors;
    private const(Attachment)[] _attachmentsRead; // the list attachments() gave last while the source could be read

    private FormatChoice _formatChoice;
    private DescriptionsState _descriptions;
    // A format asked for (replaceFormat), given to the index once no pass runs: a request of
    // its own, which a cancel of the filter or the search doesn't drop
    private LogFormat _pendingFormat;
    private FormatChoice _pendingChoice; // of the format asked for: told with it
    // Of its descriptions, as DescriptionsState tells them once taken
    private bool _pendingFolder;
    private TrText _pendingLeftOut;

    // The number of the last loadDescriptions: a read of another one is dropped
    private uint _descriptionsRequest;
    private string _queuedRead; // asked while the slot still ran a read given up; empty: none

    private EventBusAsync _events; // must outlive _index and the slot: their workers publish here
    private LogIndex _index;
    // Reads descriptions (loadDescriptions): the slot of the index is busy with its passes
    private BackgroundSlot _descriptionsSlot;

    //! A filter request waiting for the running pass to stop. Only the
    //! latest request of each kind is kept; `filter` may be null (reset).
    private struct PendingRequest
    {
        LogFilter!wchar filter;
        bool requested;
        bool quiet; // only the anchors are listed anew: no operation is told
        // Told waiting for the change of the order (OperationWaits, tellWaiting): dropped with the request, kept when
        // it is asked anew in its place (anew)
        bool told;
    }

    // `next` asked in place of the request `was`: a wait told of it stays told (OperationWaits once)
    private static PendingRequest anew(in PendingRequest was, PendingRequest next) pure nothrow @nogc
    {
        next.told = was.requested && was.told;
        return next;
    }

    private PendingRequest _pendingViewFilter;
    private PendingRequest _pendingSearch;
    // A cancel or a failure left the main view incomplete (stopViewFilter), the search view
    // empty (stopSearch): no pass fills them until a filter, or a search, is asked for
    private bool _viewStopped, _searchStopped;
    // The messages whose anchor was set or cleared while a pass ran: _anchors has them
    // already, the index gets them once the pass stops (applyPending), each once
    private size_t[] _pendingAnchors;
    // When each operation started, for the time OperationFinished tells
    private MonoTime[Operation.max + 1] _started;
    private PassNow _pass; // what pass of the index runs
    // The change of the order asked for (startTimeSort, showFileOrder, cancelOrderChange). Its pass running is
    // PassNow.order
    private OrderRequest _order;
    private ShownOrder _shownOrder; // the order as orderState tells it: the index may be ahead of it
    // The operations started and not finished yet: they overlap, see the
    // events in domain.document
    private bool _loading = true;
    private bool _filtering;
    private bool _searching;
    private ProgressThrottle _progress; // what of the progress of the running pass was told
    private bool _failed; // the index can't be brought up to date: nothing more is asked of it
    private bool _loadCompleted; // the load reached the end of the source once
    private float _loadShare = 0; // how far the load got (passProgress)
    private bool _statisticsCounted; // every record was counted once (LogStatistics.State.complete), by the format it has
    private TrText _failure; // why the document is done for: its load or a later pass failed
    // The user asked to stop it: told when the pass it stopped ends
    private bool _cancelFilter;
    private bool _cancelSearch;
    private bool _sourceLost; // SourceLost was published
    private StreamReport _report; // what was told of the stream, and when to tell more
    private bool _openedTrimmed; // the head of its source had gone when it was opened

    // ── Following a file being written (PolledSource) ──
    //! How often the source is asked for its new bytes
    enum pollInterval = 250.msecs;
    //! The bytes a file empty when opened waits for before its format is told anew (FirstBytes)
    enum detectBytes = FirstBytes.detectBytes;
    //! ...or the time its first bytes are waited with, when they come slower
    enum detectWait = FirstBytes.detectWait;
    private MonoTime function() nothrow @nogc @safe _clock = &currentTime; // tests move it
    private MonoTime _polledAt; // the last poll of the source
    private FirstBytes _firstBytes; // of a source empty when opened: what its first bytes tell
    private HeldWait _heldWait; // when a message of ranges has held the rows too long
    private BatchWait _batchWait; // when the records a sorted view does not show yet (LogIndex.Unshown) are to be merged
    private size_t _pressesHeld; // by the holders of the views (holdMerges): no batch is merged meanwhile
    private string _path; // the "path" the document was opened by
    // How the format was told: byNothing, _firstBytes tells it; chosenByNothing, _firstBytes confirms it, or leaves it so; byFewLines and
    // chosenByFewLines, _recheck tells it (of the latter its columns only), over only if no format reads the log any more
    private FormatTold _told;
    private bool _outdone; // a better one was found by more lines (BetterFormatFound): as told still, told no more
    private FormatRecheck _recheck; // of a format told byFewLines, chosenByFewLines
    private uint _offerRounds; // the rounds of dispatchEvents no pass starts in: BetterFormatFound is being answered
    private DetectedStreamFormat _detectedStream; // what detectedStreamFormat tells
    private SharedSource _shared; // the source of a stream or of a file unpacked, which a document opened anew may hold too
    private bool _reopenWanted; // ReopenWanted was published: nothing more is polled nor built

    // ── The ring of a stream (RingSource) ──
    //! The bytes over the limit a trim waits for (ringCut). A trial value, not a decision
    enum size_t trimPortion = 64 << 20;
    private const size_t _trimPortion; // of this document: tests give a smaller one
    private bool _stoppedTaking; // told the source to take no more: it trims no more
    private bool _givenUp; // its holder follows it no more (giveUp): lost from then on
    private bool _trimCancelAsked; // the running pass was asked to stop for a trim
    private bool _tellInRound; // rows gone or moved in this round (a trim, a text grown) are to be told in it (dispatchEvents)

    this() @disable;

    //! @brief Opens the file in the format chosen before, or detects it
    //! @param choice - the format to open with; unset: detect it
    //! @param origin - where `choice` comes from: picked by the user (its id only), the variant and
    //! the encoding are chosen by the file, and a format that can't read it is an error
    //! @throws Exception if the file can't be opened or its format is unknown
    this(string path, FormatChoice choice = FormatChoice.init, ChoiceOrigin origin = ChoiceOrigin.given)
    {
        auto source = openByteSource(path);
        // Bytes that are made as they are read, a stream or a file being unpacked from an archive: kept
        // for a document opened anew over them (reopenedOver), its first bytes telling another format
        // or another format picked, which then neither loses them nor unpacks them again
        if (source.isStream || source.state.filling)
            source = new SharedSource(source);
        this(path, source, choice, origin);
    }

    //! As the public one, over the source of `path` already made, which it owns
    private this(string path, ByteSource source, FormatChoice choice, ChoiceOrigin origin)
    {
        scope (failure)
            source.close();
        // From the head: a capture opened anew over a ring has let the bytes before it go
        const live = log_core.byte_source.liveBytes(source);
        // The name its format is known by: of a gz, its log's (`trace.dlt.gz`)
        const name = withoutGz(path);
        // Told by its name only, or a format chosen (by hand, or remembered) that no byte told a
        // variant of yet: the first bytes written to it tell it again
        const detectLater = live.length == 0;
        bool detected; // the format is detected: no choice, or one this build can't make
        // A choice this build can't make (a format it doesn't know, a broken
        // variant) is detected again instead of locking the file out
        LogFormat format;
        const descriptions = choice.descriptions;
        const templateGiven = origin != ChoiceOrigin.picked && choice.lineTemplate.length != 0;
        if (choice.isSet && origin == ChoiceOrigin.picked)
        {
            // Picked by the user: the variant and the encoding are the file's for that format, and no
            // other format stands in its place if it can't read the file
            choice = choiceFor(choice.id, name, live);
            format = createFormat(choice, live);
        }
        else if (choice.isSet)
        {
            try
            {
                // Chosen, its columns not known (KnownFormat.columnsGuess): told by the lines there are now
                if (!templateGiven && !detectLater && formats.registry.formatInfo(choice.id).columnsByLog)
                    choice = choiceFor(choice.id, name, live);
                else if (origin == ChoiceOrigin.remembered)
                    choice = withVariantOf(choice, name, live);
                format = createFormat(choice, live);
            }
            catch (Exception)
                format = null;
        }
        if (format is null)
        {
            format = detectFormat(name, live, choice);
            detected = true;
        }
        choice.descriptions = descriptions; // not detected: kept for the format detected too
        // A format that takes no descriptions (a log detected anew) isn't named any
        if (descriptions.length && !takesDescriptions(format))
            choice.descriptions = null;
        this(source, format);
        _path = path;
        if (detectLater)
            _firstBytes = FirstBytes(name, detected ? FormatChoice.init : choice);
        if (!detected && origin != ChoiceOrigin.detected) // what detected it before: detected
        {
            _told = detectLater ? FormatTold.chosenByNothing : FormatTold.chosen;
            if (!detectLater && !templateGiven && choice.lineTemplate.length && linesToTell(choice, live) != LinesToTell.enough)
                recheckFormat(FormatTold.chosenByFewLines);
        }
        else if (detectLater)
            _told = FormatTold.byNothing;
        else if (linesToTell(choice, live) == LinesToTell.enough)
            _told = FormatTold.settled;
        else
            recheckFormat(FormatTold.byFewLines);
        // Opened at once, decoded by them once read. The choice names them meanwhile, and if
        // they can't be read too: the next open tries again
        _formatChoice = choice;
        if (choice.descriptions.length)
            loadDescriptions(choice.descriptions);
    }

    //! @brief Whether the bytes wait for the format their first ones tell before they are split,
    //! which have started to come (FirstBytes.holdsSplit: a format chosen splits them meanwhile)
    private bool detectPending()
    {
        return _firstBytes.holdsSplit && _index.liveBytes.length > 0;
    }

    // The format shown is told by few lines from now on, or by what may not be enough: _recheck tells.
    // `told`: byFewLines, or chosenByFewLines (its columns only)
    private void recheckFormat(FormatTold told)
    {
        _told = told;
        _recheck = FormatRecheck(withoutGz(_path), told == FormatTold.chosenByFewLines);
    }

    override KnownFormat knownFormat() const pure nothrow @nogc
    {
        return KnownFormat(_formatChoice, _told, _outdone);
    }

    override DetectedFormat detectedStreamFormat()
    {
        // Asked at every progress of the File Info
        return _index.isStream ? _detectedStream.of(_path, _index.liveBytes, _index.state.head) : DetectedFormat.init;
    }

    override void giveUp()
    {
        _givenUp = true;
        stopTakingIfDone();
    }

    override bool isSameLog(Document other)
    {
        if (_shared !is null)
            return true; // opened over the same source (reopenedOver)
        auto another = cast(LogDocument) other;
        if (another is null)
            return false;
        const mine = _index.liveBytes, its = another._index.liveBytes;
        const head = mine.length < detectionHeadSize ? mine.length : detectionHeadSize;
        return its.length >= mine.length && its[0 .. head] == mine[0 .. head];
    }

    override Document reopenedOver(FormatChoice choice, ChoiceOrigin origin)
    {
        return _shared is null ? null : new LogDocument(_path, _shared.another(), choice, origin);
    }

    override DescriptionsState descriptions() const
    {
        return _descriptions;
    }

    override void loadDescriptions(string path)
    {
        if (!takesDescriptions(_index.format))
            return;
        ++_descriptionsRequest; // the read running, if any, is of another one from now on
        _descriptionsSlot.cancel();
        _queuedRead = null;
        dropReadFormat();
        if (!path.length)
        {
            dropDescriptions();
            return;
        }
        _descriptions.read = path;
        _descriptions.reading = true;
        _descriptions.problem = TrText.init;
        // A read given up still runs until it sees it: this one starts once it has ended
        if (_descriptionsSlot.busy)
            _queuedRead = path;
        else
            startRead(path);
        _events.publish(DescriptionsChanged());
    }

    //! The descriptions dropped (loadDescriptions of none): the records decoded without them
    private void dropDescriptions()
    {
        const told = _descriptions.read.length > 0;
        _descriptions.read = null;
        _descriptions.reading = false;
        _descriptions.problem = TrText.init;
        if (_descriptions.taken.length)
            replaceFormat(withDescriptions(_index.format, ""), "");
        else if (_formatChoice.descriptions.length)
        {
            // Remembered, never taken: the records stay as they are decoded
            _formatChoice.descriptions = null;
            _events.publish(FormatReplaced(false));
        }
        if (told)
            _events.publish(DescriptionsChanged());
    }

    //! A format read and waiting for a pass to be taken is of a request given up
    private void dropReadFormat()
    {
        if (_pendingFormat !is null && _pendingChoice.descriptions.length)
            _pendingFormat = null;
    }

    //! Reads the descriptions at `path` on the slot of the descriptions; the end of the read
    //! is told by DescriptionsLoaded, whatever it was
    private void startRead(string path)
    {
        import std.file : isDir;

        const base = _index.format; // never changed once made: read on the other thread too
        auto events = _events;
        // Stays a failure unless the read returns: a worker killed by an Error must not
        // leave the read running for good
        auto loaded = DescriptionsLoaded(_descriptionsRequest, path, null, false,
            trText("the operation was terminated unexpectedly"));
        _descriptionsSlot.runTask((BackgroundSlot.Ctx* ctx) {
            try
            {
                TrText leftOut;
                loaded.format = withDescriptions(base, path, () => ctx.cancelled, &leftOut);
                loaded.problem = TrText.init;
                loaded.leftOut = leftOut;
                if (loaded.format !is null)
                {
                    try
                        loaded.folder = isDir(path);
                    catch (Exception)
                        loaded.folder = false;
                }
            }
            catch (Exception e)
                loaded.problem = trTextOf(e);
        }, () { events.publish(loaded); });
    }

    //! A read of descriptions ended (on the UI thread): taken if it is of the last request
    private void descriptionsLoaded(const DescriptionsLoaded e)
    {
        if (e.request != _descriptionsRequest)
        {
            // Given up; the slot is free now for the one asked after it
            if (_queuedRead.length)
            {
                const queued = _queuedRead;
                _queuedRead = null;
                startRead(queued);
            }
            return;
        }
        if (e.format is null)
        {
            // Failed: a read given up is never of the last request
            _descriptions.reading = false;
            _descriptions.problem = e.problem;
            _events.publish(DescriptionsChanged());
            return;
        }
        // Still read until the format is taken, once no pass runs
        replaceFormat(cast() e.format, e.path, e.folder, e.leftOut);
    }

    //! @brief Decodes the records by `format`, the format of the document with the
    //! descriptions at `descriptions` (none for empty), once no pass runs: the views are
    //! built again, formatChoice takes `descriptions` then (FormatReplaced). A document
    //! that can't be read keeps its format and takes the choice at once
    //! @param folder, leftOut - as DescriptionsState tells them, once taken
    private void replaceFormat(LogFormat format, string descriptions, bool folder = false, const TrText leftOut = TrText.init)
    {
        FormatChoice choice = _formatChoice;
        choice.descriptions = descriptions;
        // The choice goes with the format, once it is replaced: formatChoice never names
        // descriptions the records aren't decoded by but those of an open
        _pendingFormat = format;
        _pendingChoice = choice;
        _pendingFolder = folder;
        _pendingLeftOut = TrText(leftOut.tupleof);
        if (sourceLost || _failed)
            giveUpPendingFormat();
        else
            applyPending();
    }

    //! The read of the descriptions at `path` is over: their format taken, or never to be
    //! @returns false if it wasn't being read (nothing told)
    private bool endRead(string path)
    {
        if (!_descriptions.reading || _descriptions.read != path)
            return false;
        _descriptions.read = null;
        _descriptions.reading = false;
        _events.publish(DescriptionsChanged());
        return true;
    }

    //! @param source - owned by the document from now on
    //! @param portion - the bytes over the limit of a stream's ring a trim waits for
    this(ByteSource source, LogFormat format, size_t portion = trimPortion)
    {
        _trimPortion = portion;
        _events = new EventBusAsync();
        // Subscribed before anyone else: the document is up to date before
        // external subscribers see the events that follow
        _events.subscribe((const PassProgress e) { passProgress(e); });
        _events.subscribe((const IndexGrown e) { indexGrown(e); });
        _events.subscribe((const LastRecordGrown e) { lastRecordGrown(e.record); });
        _events.subscribe((const PassFinished e) { passFinished(e); });
        _events.subscribe((const DescriptionsLoaded e) { descriptionsLoaded(e); });
        _descriptionsSlot = BackgroundSlot(null);
        // Before the index starts its first pass, so it precedes any progress event
        _started[Operation.BuildOffsetIndex] = MonoTime.currTime;
        _events.publish(OperationStarted(Operation.BuildOffsetIndex));
        _shared = cast(SharedSource) source;
        _report = StreamReport(source.isStream, source.state.received);
        _openedTrimmed = source.state.head > 0;
        _index = LogIndex(source, format, _events); // starts the pass that loads the file
        _pass = PassNow.views;
        _mainView = new MainDocumentView();
        _searchView = new SearchDocumentView();
    }

    override SignalConsumer events()
    {
        return _events;
    }

    override void dispatchEvents()
    {
        // A failed read is only flagged by the fault handler; report it once,
        // from here, on the UI thread
        if (!_sourceLost && (_givenUp || _index.sourceLost))
        {
            _sourceLost = true;
            _pendingViewFilter = PendingRequest.init;
            _pendingSearch = PendingRequest.init;
            _pendingAnchors = null;
            giveUpPendingFormat();
            _events.publish(SourceLost());
            stopTakingIfDone();
            // A filter or search put off till the first bytes are told has no pass to end it;
            // one a pass runs ends with it (passFinished)
            if (!passRunning)
                endRunning(LogIndex.sourceLostText(_index.isStream));
        }
        _events.dispatch();
        pollSource();
        trimRing();
        // A trim, here or at the end of a pass, is told in its round, as is a row a text grown moved: the tables don't draw the rows
        // gone meanwhile, nor does the script take positions the tables don't have yet. Again while
        // one is told: a pass that ended meanwhile may trim at its end, in the dispatch that tells it
        while (_tellInRound)
        {
            _tellInRound = false;
            _events.dispatch();
        }
        // A source that got more bytes since the last pass (a file being
        // written, a stream): the next pass takes them
        startPassIfBehind();
        if (_offerRounds)
            --_offerRounds;
        tellStreamWait();
        tellStreamStatus();
        tellOrderState();
    }

    //! The status of the stream (what its tab shows), told when it changes and the first time
    //! (StreamStatusChanged): delivered by the next dispatch
    private void tellStreamStatus()
    {
        StreamStatus status;
        if (_report.takeStatus(state, _clock(), status))
            _events.publish(StreamStatusChanged(status));
    }

    //! Why a stream shows no record, told when it changes (StreamWaitChanged): delivered by
    //! the next dispatch
    private void tellStreamWait()
    {
        StreamWait wait;
        if (_report.takeWait(state, passRunning || (detectPending && !_firstBytes.again), wait))
            _events.publish(StreamWaitChanged(wait));
    }

    //! @brief The head of the log of a stream that keeps only some of its bytes goes, once they
    //! outgrew its limit (ringCut): between passes, with the anchors of its records; told by
    //! HeadTrimmed (and AttachmentsChanged if files sent in it went), before the view events of
    //! the round, delivered in it. A pass that runs is stopped once they outgrew it by much and the trim frees
    //! something: the trim is made when it ends (passFinished). A document that trims no more
    //! tells its source to take no more. One that did, while another holder of its source takes on,
    //! goes after that one's head instead of its own policy, past what it split too
    //! (SharedSource.followPoint): or it would keep every byte since
    private void trimRing()
    {
        if (_reopenWanted || (passRunning && _trimCancelAsked))
            return;
        const follow = _shared is null ? 0 : _shared.followPoint;
        if (follow == 0 && trimsNoMore)
            return;
        const limit = _index.ringLimit;
        if (limit == 0)
            return;
        // From the first live record, not the head of the source: a source another holds too keeps
        // its bytes, and a cut by its head would stop every pass for nothing
        const room = _index.ringRoom(follow != 0);
        // The leases keeping what would go are asked for it: it goes at a later poll, once they let go
        if (const wanted = roomWanted(limit, room, _trimPortion))
            _index.askRoom(follow && follow < wanted ? follow : wanted);
        auto cut = ringCut(limit, room.head, room.bound, room.tail, _trimPortion);
        if (follow)
        {
            const upTo = follow < room.bound ? follow : room.bound;
            cut.upTo = upTo > room.head ? upTo : 0;
        }
        if (cut.upTo == 0)
            return;
        if (passRunning)
        {
            if (cut.stopPass)
            {
                _trimCancelAsked = true; // once: the pass sees it at its next check
                _index.cancelCurrentOperation(); // its operations go on in the next pass
            }
            return;
        }
        const rows = _index.trim(cut.upTo, follow != 0);
        if (!rows.moved)
            return; // leased, or nothing to cut: a view may lose no row while its bytes go
        _anchors.dropBefore(_index.firstMessage);
        _events.publish(HeadTrimmed());
        _tellInRound = true;
        if (rows.transfers)
            _events.publish(AttachmentsChanged());
    }

    //! A pass read more text of the last record: its row, where a view shows it, is told in the round to be read again. The
    //! pass goes on; whether it is still in the views is for recheckGrown
    private void lastRecordGrown(size_t record)
    {
        _events.publish(_index.grownInPlace(record));
        _tellInRound = true;
    }

    //! @brief The views follow the text of the last record that grew (LogIndex.recheckGrown): a row it moved is told by
    //! TextGrown in the round. Between passes. Not a view to be built anew by what was asked meanwhile: it reads the text itself
    private void recheckGrown()
    {
        if (_pendingViewFilter.requested || _pendingFormat !is null)
            return;
        TextGrown grown;
        if (!_index.recheckGrown(&_anchors.has, grown))
            return;
        if (_pendingSearch.requested)
        {
            // The rows of a search asked for go with its old results
            grown.search = GrownRow.init;
            if (!grown.moved)
                return;
        }
        _events.publish(grown);
        _tellInRound = true;
    }

    //! The document trims its log by its own policy no more: it failed, or its source is lost (given
    //! up by its holder too, giveUp). One waiting to be opened anew (ReopenWanted) doesn't trim
    //! meanwhile, but its source goes on: the document opened anew takes it over
    private bool trimsNoMore()
    {
        return _failed || sourceLost;
    }

    //! The document will trim its source no more (it failed, the source is lost): a stream takes no
    //! more bytes, or its spool would grow with no limit; its files still sending are incomplete from now on
    //! (attachments), which is told. Once
    private void stopTakingIfDone()
    {
        if (_stoppedTaking || !trimsNoMore)
            return;
        _stoppedTaking = true;
        _index.stopTaking();
        if (_index.state.attachments)
            _events.publish(AttachmentsChanged());
    }

    //! @brief Asks the source for the bytes written since, every pollInterval while no
    //! pass runs (LogIndex.poll): a file being written grows, its record cut by the end waits
    //! for its rest. A file truncated or written anew in place, or empty when opened and of a format its first bytes
    //! tell, is to be opened anew (ReopenWanted); a format told by few lines is detected again by
    //! those that came (detectByMoreLines). A pass of the time summary that runs over a source
    //! not ended is stopped for it
    private void pollSource()
    {
        if (_failed || sourceLost || _reopenWanted)
            return;
        const now = _clock();
        if (now - _polledAt < pollInterval)
            return;
        if (passRunning)
            return;
        _polledAt = now;
        _index.poll();
        if (_index.sourceTruncated)
        {
            wantReopen(ReopenWanted.Why.truncated);
            return;
        }
        if (_firstBytes.active)
            detectAnew(now);
        // Not once detectAnew asked to open the log anew: the new document detects it again
        if (_recheck.active && !_reopenWanted)
            detectByMoreLines(now);
        const held = _index.rangesHeldFrom;
        if (held != size_t.max && _heldWait.due(held, now))
            _index.closeRanges(held);
        // Sorted, the records that go back wait to be merged a batch at a time; not while the user's filter or
        // search runs, or a holder holds the views (holdMerges): the merge would move their positions under them
        if (!_filtering && !_searching && _pressesHeld == 0)
        {
            const waiting = _index.unshown;
            if (_batchWait.due(waiting.first, waiting.count, _index.lastMergeTime, now))
                _index.markBatchDue();
        }
    }

    //! @brief The format of a file empty when opened, by its first bytes, before a pass
    //! splits them: once enough came, or they came slower than detectWait. Another format than
    //! its name told opens it anew by that format (ReopenWanted): its holders know the columns
    //! of the format they opened it with. So does the same one if its creation reads the head
    //! (FormatInfo.readsHead): opened anew, its descriptions are read the usual way. A format
    //! detected that they confirm is told for good by the lines (_recheck from then on)
    private void detectAnew(MonoTime now)
    {
        const bytes = _index.liveBytes;
        if (bytes.length == 0)
            return;
        FormatChoice choice;
        const step = _firstBytes.step(bytes, now, choice);
        // Whether they were enough, or only confirmed what a log before had (a file emptied), the recheck tells
        if (step != FirstBytes.Step.wait && _told == FormatTold.byNothing)
            recheckFormat(FormatTold.byFewLines);
        // A format chosen stays, whatever the bytes are, but one whose columns the lines tell: it found none in them, so the
        // log is opened by another one next
        if (step == FirstBytes.Step.gaveUp && _told == FormatTold.chosenByNothing
            && !formats.registry.formatInfo(_formatChoice.id).columnsByLog)
            _told = FormatTold.chosen;
        if (step == FirstBytes.Step.wait || step == FirstBytes.Step.gaveUp)
            return; // more may tell, or nothing does: the format it was opened with stays
        // The descriptions are no part of what the bytes tell: those of the user stay
        choice.descriptions = _formatChoice.descriptions;
        // Records are shown, and may have anchors or be held by an agent: the holder may leave it as it is
        if (step == FirstBytes.Step.toldByLines && choice != _formatChoice)
        {
            offer(choice);
            return;
        }
        // A format whose creation reads the head (FormatInfo.readsHead) is made anew by it: the
        // one this document has was made with none
        if (choice == _formatChoice && !formats.registry.formatInfo(choice.id).readsHead)
        {
            if (_told == FormatTold.chosenByNothing)
            {
                _told = FormatTold.chosen;
                _events.publish(FormatReplaced(false)); // a variant told is the one it has
            }
            return;
        }
        // This document goes on as it is, a guess still, so that its holder sees the format
        // change and remembers none if opening anew fails
        wantReopen(ReopenWanted.Why.formatTold, choice);
    }

    //! The format told by few lines, detected again by those that came since: settled, to be remembered, or a better one,
    //! which the holder may open the log anew by. It is asked once; if it doesn't, the format stays a guess. No pass
    //! starts till it answered: the new lines read by the old format would be read for nothing, and it would wait for the pass
    private void detectByMoreLines(MonoTime now)
    {
        FormatChoice choice;
        final switch (_recheck.step(_index.liveBytes, _formatChoice, now, _index.sourceEnded, choice))
        {
        case FormatRecheck.Step.wait:
        case FormatRecheck.Step.gaveUp:
            break;
        case FormatRecheck.Step.settled:
            _told = knownFormat.detected ? FormatTold.settled : FormatTold.chosen;
            _events.publish(FormatReplaced(false));
            break;
        case FormatRecheck.Step.better:
            offer(choice);
            break;
        }
    }

    // No pass starts till the holder answered
    private void offer(FormatChoice choice)
    {
        _outdone = true;
        _offerRounds = 2; // this one publishes it, the next one delivers it
        _events.publish(BetterFormatFound(choice));
    }

    //! The file is to be opened anew by its holder (ReopenWanted): this document builds
    //! nothing more meanwhile, the filter and the search running end as they are (Completed).
    //! Asked only while no pass runs (pollSource)
    private void wantReopen(ReopenWanted.Why why, FormatChoice told = FormatChoice.init)
    {
        _reopenWanted = true;
        _pendingViewFilter = PendingRequest.init;
        _pendingSearch = PendingRequest.init;
        endWithNoPass(); // a filter or search put off till the first bytes are told
        _events.publish(ReopenWanted(why, told));
    }

    override bool sourceLost()
    {
        return _sourceLost || _givenUp || _index.sourceLost;
    }

    override DocumentView mainView()
    {
        return _mainView;
    }

    override DocumentView searchView()
    {
        return _searchView;
    }

    override const(LogFormat) format()
    {
        return _index.format;
    }

    override size_t messageCount() nothrow @nogc
    {
        return _index.messageCount;
    }

    override ulong byteSize() nothrow @nogc
    {
        return _index.byteSize;
    }

    override void startTimeSort()
    {
        askOrder(ViewOrder.byTime);
    }

    override void showFileOrder()
    {
        askOrder(ViewOrder.file);
    }

    private void askOrder(ViewOrder order)
    {
        const unavailable = orderUnavailable;
        // Asked from a menu opened before the summary told it (none is asked then): not silently
        if (order == ViewOrder.byTime && unavailable == OrderUnavailable.alreadyByTime)
            return endAtOnce(OrderChangeEnd.inOrder);
        if (order == ViewOrder.byTime && unavailable == OrderUnavailable.noTimeRead)
            return endAtOnce(OrderChangeEnd.noTimes);
        if (unavailable != OrderUnavailable.none)
            return;
        doOrderStep(_order.ask(order, _index.shownOrder, _pass));
        startPassIfBehind();
        tellOrderState();
    }

    //! The sort asked of records whose end is known already (the time summary tells they go by time, or have none):
    //! it ends so at once, as the pass of the order would end it (OrderChangeEnd.inOrder, noTimes), the views in the
    //! order of the file
    private void endAtOnce(OrderChangeEnd end)
    {
        _order.endedAtOnce(end);
        _events.publish(OrderChangeEnded(end));
    }

    override void cancelOrderChange()
    {
        doOrderStep(_order.cancel(_index.shownOrder, _pass));
        tellOrderState();
    }

    //! The order of the views, told when it changes and the first time (OrderStateChanged): compared with what was told
    //! last, whatever changed it. Delivered by the next dispatch, after an OrderReplaced of this round
    private void tellOrderState()
    {
        if (_shownOrder.tells(_order.asked(shownOrder), orderUnavailable))
            _events.publish(OrderStateChanged());
    }

    override void holdMerges()
    {
        ++_pressesHeld;
    }

    override void releaseMerges()
    {
        assert(_pressesHeld > 0, "a release for each hold");
        if (--_pressesHeld == 0)
            _batchWait.restart();
    }

    // Does what OrderRequest answered; starts no pass
    private void doOrderStep(OrderStep step)
    {
        final switch (step.kind)
        {
        case OrderStep.Kind.nothing:
            break;
        case OrderStep.Kind.tell:
            _index.wantOrder(step.order);
            break;
        case OrderStep.Kind.cancelOrderPass:
            _index.cancelOrder(); // its end tells what is shown
            break;
        }
    }

    override ViewOrder shownOrder()
    {
        return _shownOrder.shown;
    }

    override OrderState orderState()
    {
        OrderState state;
        state.unavailable = orderUnavailable;
        state.shown = shownOrder;
        state.asked = _order.asked(state.shown);
        state.phase = _order.phase(state.shown, _pass);
        if (state.phase == OrderChangePhase.waitsForPass)
            state.waitsFor = _filtering ? OrderWait.filter : _searching ? OrderWait.search
                : OrderWait.otherPass;
        if (state.phase == OrderChangePhase.runs)
            state.done = _index.orderDone;
        state.lastEnd = _order.lastEnd;
        return state;
    }

    //! @brief Why no change of the order is offered (OrderState.unavailable), none if one is: the records can't be
    //! sorted, or go by time already. The latter only while no change is asked (its strip polls the state): a sort
    //! found them in order and the log has no more records (OrderRequest.inOrderIn), else their times tell it (ShownOrder.times)
    private OrderUnavailable orderUnavailable()
    {
        if (_failed || sourceLost)
            return OrderUnavailable.lost;
        if (_index.isStream)
            return OrderUnavailable.stream;
        if (!_loadCompleted)
            return OrderUnavailable.loading;
        if (!_index.readsTimes)
            return OrderUnavailable.noTimeColumn;
        if (_order.noTimeIn(messageCount))
            return OrderUnavailable.noTimeRead;
        if (_order.idle && shownOrder == ViewOrder.file)
        {
            if (_order.inOrderIn(messageCount))
                return OrderUnavailable.alreadyByTime; // the summary may not tell it: no read
            const order = _shownOrder.times(messageCount, () => _index.leaseRecords);
            if (order == TimeOrder.inOrder)
                return OrderUnavailable.alreadyByTime;
            if (order == TimeOrder.noTime)
                return OrderUnavailable.noTimeRead; // the summary tells it before a sort would
        }
        return OrderUnavailable.none;
    }

    //! @brief The pass of the order ended (PassNow.order): it ran no operation. Tells OrderReplaced if the rows of
    //! the views moved (not of records in order already), then OrderChangeEnded; a lost file ends what waits, as for any pass, and a pass that
    //! failed so drops the change (endRunning). It fails only so (LogIndex.orderPass: enforceSourceAvailable), which
    //! the tab tells: the change ends cancelled, with no notice of its own. Then what was asked meanwhile goes on
    private void orderPassFinished(const PassFinished e)
    {
        const failed = e.result == OperationFinished.Result.Failed;
        const lost = failed || sourceLost;
        const end = lost ? OrderChangeEnd.cancelled : _index.orderEnd;
        _order.passEnded(true, end, messageCount);
        _shownOrder.replaced(_index.shownOrder);
        if (lost)
            endRunning(failed ? e.error : LogIndex.sourceLostText(_index.isStream));
        else if (end == OrderChangeEnd.shown && _index.orderMovedRows)
            _events.publish(OrderReplaced()); // not of records in order already: their rows stay
        _events.publish(OrderChangeEnded(end));
        applyPending();
        tellOrderPending();
        startPassIfBehind();
    }

    //! The order asked for while a pass ran (or dropped back to the one shown) is told to the index, once none runs
    private void tellOrderPending()
    {
        if (!passRunning)
            doOrderStep(_order.tellPending(_index.shownOrder));
    }

    override RecordsLease leaseRecords()
    {
        return _index.leaseRecords;
    }

    override DocumentState state()
    {
        auto state = _index.state;
        state.loaded = _loadCompleted;
        state.loadShare = _loadShare;
        state.sourceLost = sourceLost;
        state.error = _failure;
        state.openedTrimmed = _openedTrimmed;
        state.streamWait = _report.toldWait;
        state.streamStatusTold = _report.toldStatus(state.streamStatus);
        return state;
    }

    override void wantStatistics(bool wanted)
    {
        _index.wantStatistics(wanted);
    }

    override LogStatistics statistics()
    {
        LogStatistics statistics;
        if (!_index.statisticsOn)
            return statistics;
        bool ofFound; // every record found is counted; of the log only once it is loaded, as allCounted tells
        statistics.records = _index.countedRecords(ofFound);
        statistics.state = _loadCompleted && ofFound ? LogStatistics.State.complete
            : _failed || sourceLost ? LogStatistics.State.stopped
            : _statisticsCounted ? LogStatistics.State.catchingUp : LogStatistics.State.counting;
        return statistics;
    }

    //! Every record the log has is counted, wanted now or not, the log loaded
    private bool allCounted()
    {
        return _loadCompleted && _index.foundCounted;
    }

    override Attachment[] attachments()
    {
        auto list = _index.attachments; // by its source: more of a file may come
        const now = state;
        // Asked after the read, which may be the one that finds the loss: what is read then may be zeros
        if (_index.sourceLost)
            keepWhatWasRead(list, _attachmentsRead);
        else
            _attachmentsRead = list.dup;
        if (now.sourceLost || now.doneFor) // but no more is taken here
            foreach (ref a; list)
                if (a.state == AttachmentState.sending)
                    a.state = AttachmentState.incomplete;
        return list;
    }

    override AttachmentBytes openAttachment(size_t id)
    {
        return _index.openAttachment(id);
    }

    //! @brief Rebuilds the main view with `filter`. A pass that runs is stopped
    //! first and goes on with the request: the file goes on loading, with the
    //! filter over what is loaded and then over every part loaded after.
    //! The search runs over the main view, so the running or completed search
    //! is repeated with the filter. A search that was cancelled or failed is
    //! not, and a newer search request waiting for its turn replaces it. Asked
    //! while the records are sorted by time (startTimeSort), it waits for the
    //! sort and runs over the records in the new order.
    override void applyViewFilter(LogFilter!wchar filter)
    {
        if (sourceLost || _failed)
            return;
        _pendingViewFilter = anew(_pendingViewFilter, PendingRequest(filter, true));
        applyPending();
    }

    //! @brief Rebuilds the search view with `filter`, over what the main view
    //! shows and then over every row it gets after. A pass that runs is
    //! stopped first and goes on with the request; the sort by time
    //! (startTimeSort) is not stopped: the search waits for it, as the filter.
    override void applySearchFilter(LogFilter!wchar filter)
    {
        if (sourceLost || _failed)
            return;
        _pendingSearch = anew(_pendingSearch, PendingRequest(filter, true));
        applyPending();
    }

    override bool filterAnew(LogFilter!wchar viewFilter, const(size_t)[] anchors)
    {
        if (sourceLost || _failed)
            return false;
        const had = _anchors.length;
        _anchors.importAnchors(anchors); // taken by the passes asked below, as many as fit
        const anchored = _anchors.length > had; // one it hadn't: to be listed
        // As it will be once what is asked already is applied; a view a cancel or a failure left
        // stopped is built anew too
        const filtered = _viewStopped
            || (_pendingViewFilter.requested ? _pendingViewFilter.filter !is null : _viewFilter !is null);
        const searched = _searchStopped
            || (_pendingSearch.requested ? _pendingSearch.filter !is null : _searchFilter !is null);
        const main = viewFilter !is null || filtered;
        if (main)
        {
            // Its pass lists the anchors, the search view restarts with none: the search of before
            // is not repeated over it
            _pendingViewFilter = anew(_pendingViewFilter, PendingRequest(viewFilter, true));
            _pendingSearch = PendingRequest.init; // told waiting: its view is built anew (the filter's Started)
            _searchFilter = _stoppedSearch = null;
            _clearingSearch = false;
        }
        else if (searched)
        {
            // Results of before are replaced: told, so the view is shown anew. A view left empty
            // only grows by the anchors: quietly
            const replaced = _pendingSearch.requested ? _pendingSearch.filter !is null : _searchFilter !is null;
            _pendingSearch = PendingRequest(null, true, !replaced && !_searching);
        }
        else if (anchored)
            rebuildViews(false, true); // the search view lists them, no operation told
        applyPending();
        // Failed or lost meanwhile (applyPending ended what it asked): nothing is built
        return main && !_failed && !sourceLost;
    }

    override const(LogFilter!wchar) searchFilter()
    {
        return _searchFilter;
    }

    override const(LogFilter!wchar) searchAsked()
    {
        return _pendingSearch.requested ? _pendingSearch.filter : _searchFilter;
    }

    override const(LogFilter!wchar) viewFilter()
    {
        return _viewFilter;
    }

    override const(LogFilter!wchar) stoppedSearch()
    {
        return _stoppedSearch;
    }

    override ViewCounts viewCounts()
    {
        return _index.viewCounts();
    }

    //! @brief Gives the pending requests to the index and starts a pass: the
    //! view filter first, since the search runs over the (filtered) main view.
    //! While a pass runs it is only asked to stop: its PassFinished comes here. The sort by time
    //! is not stopped so (only its own cancel or the closing stops it): what it was asked waits,
    //! told so (tellWaiting, OperationWaits).
    //! With no pass started, the filter and the search asked end Completed (nothing to build,
    //! or ReopenWanted), wait for the pass put off till the first bytes are told or for the next bytes of a file
    //! being made, or fail when
    //! the source got lost meanwhile (endRunning: the document is not marked failed)
    private void applyPending()
    {
        if (!_pendingViewFilter.requested && !_pendingSearch.requested && _pendingFormat is null
            && _pendingAnchors.length == 0)
            return;
        if (passRunning)
        {
            if (_pass == PassNow.order)
                tellWaiting();
            _index.cancelCurrentOperation();
            return;
        }

        // The format first: the views are built again by it, in this same call, so that no
        // cancel of the filter comes between and leaves them built by the format of before
        if (_pendingFormat !is null)
        {
            _index.replaceFormat(_pendingFormat);
            _statisticsCounted = false; // they are counted from the start
            _pendingFormat = null;
            applyPendingChoice();
            rebuildViews(true);
            _events.publish(FormatReplaced(true));
            endRead(_descriptions.taken);
        }

        applyPendingAnchors();
        if (_pendingViewFilter.requested)
        {
            auto filter = _pendingViewFilter.filter;
            _pendingViewFilter = PendingRequest.init;
            // _searchFilter: the running or completed search. Its results go
            // with the view it ran over
            if (!_pendingSearch.requested && (_searchFilter !is null || _clearingSearch))
                _pendingSearch = PendingRequest(_searchFilter, true);
            finish(Operation.BuildSearchIndex, OperationFinished.Result.Cancelled);
            finish(Operation.BuildFilterIndex, OperationFinished.Result.Cancelled); // replaced before its end
            _index.setViewFilter(filter, Anchors(_anchors)); // a snapshot for the worker
            _viewStopped = false;
            _searchStopped = _stoppedSearch !is null; // one stopped is not repeated: it stays so till another search
            _viewFilter = filter;
            _searchFilter = null;
            start(Operation.BuildFilterIndex);
        }
        if (_pendingSearch.requested)
        {
            auto filter = _pendingSearch.filter;
            const quiet = _pendingSearch.quiet;
            _pendingSearch = PendingRequest.init;
            if (!quiet)
                finish(Operation.BuildSearchIndex, OperationFinished.Result.Cancelled); // replaced before its end
            _index.setSearchFilter(filter, Anchors(_anchors));
            _searchStopped = false;
            _stoppedSearch = null;
            _searchFilter = filter;
            if (!quiet)
                start(Operation.BuildSearchIndex);
            _clearingSearch = filter is null && _searching;
        }
        // The count for the statistics tells the end of no operation: one with nothing to build doesn't wait for it
        if (_index.statisticsOnlyBehind && !_loading)
            endWithNoPass();
        startPassIfBehind();
        if (passRunning)
            return;
        // No pass started: the source was lost after the caller last looked (on another thread;
        // a pass that ended, or a request past its check), the views given are never built
        if (sourceLost)
        {
            endRunning(LogIndex.sourceLostText(_index.isStream));
            return;
        }
        // Put off while the first bytes are told (detectPending, the only wait with the views
        // behind): the pass that dispatchEvents starts after builds them and tells their end
        if (_index.viewsBehind && !_reopenWanted)
            return;
        // Caught up while the load goes on: of a file being made (of any other viewsBehind is true till its load is
        // over). They go on with it (passFinished)
        if (_loading && !_reopenWanted)
            return;
        // Nothing to bring up to date (no record, no row to search), or no pass comes
        endWithNoPass();
    }

    //! The filter and the search running end as they are (Completed): no pass is to tell their
    //! end, there is nothing to build or this document builds nothing more (ReopenWanted)
    private void endWithNoPass()
    {
        assert(!passRunning, "a pass tells the end of what it builds");
        finish(Operation.BuildFilterIndex, OperationFinished.Result.Completed);
        finish(Operation.BuildSearchIndex, OperationFinished.Result.Completed);
    }

    //! @brief Gives the index the anchors set or cleared while a pass ran (no pass runs
    //! now) and tells the rows they changed. A main view built anew (a filter or a format
    //! asked for) takes them all from _anchors: nothing to give then, no row to tell; the
    //! rows of a search asked for go with its old results
    private void applyPendingAnchors()
    {
        auto messages = _pendingAnchors;
        _pendingAnchors = null;
        if (_pendingViewFilter.requested)
            return;
        foreach (message; messages)
        {
            auto rows = _index.updateAnchor(message, _anchors.has(message), Anchors(_anchors));
            if (_pendingSearch.requested)
                rows.search = false;
            if (rows.moved)
                _events.publish(AnchorApplied(rows));
        }
    }

    //! A pass of the index runs
    private bool passRunning() const pure nothrow @nogc
    {
        return _pass != PassNow.none;
    }

    //! The source is to be polled (pollSource) in the next round, if no pass runs
    private bool pollDue()
    {
        return !_failed && !sourceLost && !_reopenWanted && _clock() - _polledAt >= pollInterval;
    }

    //! Starts a pass of the index if it has something to bring up to date. Puts it off while
    //! the first bytes are told (detectPending), a better format is offered (_offerRounds) or a
    //! poll goes first; none after a failure, a loss or a ReopenWanted
    private void startPassIfBehind()
    {
        if (passRunning || _failed || sourceLost || !_index.behind)
            return;
        if (_reopenWanted || detectPending || _offerRounds)
            return; // not split by the format its name tells, while its bytes may tell another
        // The passes that count for the statistics follow one another: the new bytes are asked for between them
        if (pollDue && _index.statisticsOnlyBehind)
            return;
        if (!_index.runPass())
            return;
        _pass = _index.buildsOrderOnly ? PassNow.order : PassNow.views;
        _progress.reset(); // its first progress is told
    }

    private ref bool running(Operation operation) return
    {
        final switch (operation)
        {
        case Operation.BuildOffsetIndex:
            return _loading;
        case Operation.BuildFilterIndex:
            return _filtering;
        case Operation.BuildSearchIndex:
            return _searching;
        case Operation.None:
            assert(false);
        }
    }

    private void start(Operation operation)
    {
        running(operation) = true;
        _started[operation] = MonoTime.currTime;
        _events.publish(OperationStarted(operation));
    }

    //! Reports the end of `operation`, if it runs
    private void finish(Operation operation, OperationFinished.Result result, TrText error = TrText.init)
    {
        if (!running(operation))
            return;
        running(operation) = false;
        if (operation == Operation.BuildSearchIndex && result == OperationFinished.Result.Completed)
            _clearingSearch = false;
        _loadCompleted |= operation == Operation.BuildOffsetIndex && result == OperationFinished.Result.Completed;
        _events.publish(OperationFinished(operation, result, error, MonoTime.currTime - _started[operation]));
    }

    //! A search that didn't complete leaves no results: nothing is found, and
    //! a new filter doesn't repeat it
    private void dropSearch(OperationFinished.Result result, TrText error = TrText.init)
    {
        if (!_searching)
            return;
        _index.stopSearch();
        _searchStopped = true;
        _stoppedSearch = _searchFilter;
        _searchFilter = null;
        finish(Operation.BuildSearchIndex, result, error);
    }

    //! @brief The running pass got further: tells the progress of the operations that run,
    //! and the end of the load or the filter as soon as they have nothing left, while the
    //! pass goes on with what follows them
    private void passProgress(const PassProgress e)
    {
        const values = progressOf(e, Running(_loading, _filtering, _searching));
        if (_loading)
            _loadShare = values[Operation.BuildOffsetIndex];
        if (_progress.take(values))
            _events.publish(OperationProgress(values));
        if (loadOver(e))
            finish(Operation.BuildOffsetIndex, OperationFinished.Result.Completed);
        if (filterOver(e, _loading))
            finish(Operation.BuildFilterIndex, OperationFinished.Result.Completed);
    }

    //! The index added rows its positions don't tell of: a view no operation fills counts
    //! them. Anchors listed with no search are told by the search, if it runs. Sorted, records merged into the
    //! order replaced the rows from a position on (IndexGrown.tailMerged): OrderReplaced, after the rows added
    private void indexGrown(const IndexGrown e)
    {
        if (e.records || e.anchors && !_searching)
            _events.publish(ContentGrown());
        if (e.tailMerged)
        {
            OrderReplaced replaced = {tailMerged: true, mainFrom: e.mainFrom, searchFrom: e.searchFrom};
            _events.publish(replaced);
        }
    }

    //! @brief A pass of the index ended: tells the end of the operations it
    //! ran, then goes on with what waits. A pass stopped for a request reports
    //! nothing: its operations go on in the next one, unless the source is lost (they fail).
    private void passFinished(const PassFinished e)
    {
        alias Result = OperationFinished.Result;

        const ofOrder = _pass == PassNow.order;
        _pass = PassNow.none;
        _shownOrder.passEnded();
        _trimCancelAsked = false;
        // First, however it ended: the blocks it built before a stop are kept
        if (e.timesChanged)
            _events.publish(TimeSummaryChanged());
        if (e.statisticsChanged)
            _events.publish(LogStatisticsChanged());
        if (ofOrder)
            return orderPassFinished(e);
        // First: HeadTrimmed and TextGrown go before the ends of the operations this pass ends with
        trimRing();
        recheckGrown();
        const bool cancelFilter = _cancelFilter, cancelSearch = _cancelSearch;
        _cancelFilter = false;
        _cancelSearch = false;

        final switch (e.result)
        {
        case Result.Completed:
            // The file first: the views are told it is whole before their own end. Not a file
            // being made that the pass caught up with: its load goes on till it ended
            if (_index.loadReached)
                finish(Operation.BuildOffsetIndex, Result.Completed);
            // Nor are the filter and the search over it: a view told ready counts no more rows of the load
            if (!_loading)
            {
                finish(Operation.BuildFilterIndex, Result.Completed);
                finish(Operation.BuildSearchIndex, Result.Completed);
            }
            // Lost after its last read, seen by dispatchEvents while this pass still counted as
            // running: no pass comes, the load of a file being made is over
            if (sourceLost)
                endRunning(LogIndex.sourceLostText(_index.isStream));
            break;
        case Result.Cancelled:
            if (cancelFilter && _filtering)
                endCancelled(true);
            else if (cancelSearch)
                endCancelled(false);
            // Any pass stopped with its source lost: no pass runs again (the requests waiting
            // were dropped with the loss), what this one ran is over. What the user stopped has
            // ended Cancelled above, before: it stays so
            if (sourceLost)
                endRunning(LogIndex.sourceLostText(_index.isStream));
            break;
        case Result.Failed:
            TrText error = e.error;
            // A search that failed leaves the file and the main view as they
            // are; a filter that failed stops the search over its view too.
            // Whatever else is running goes on with the next pass
            if (e.failed == Operation.BuildSearchIndex)
            {
                dropSearch(Result.Failed, error);
                break;
            }
            if (e.failed == Operation.BuildFilterIndex)
            {
                dropSearch(Result.Failed, error);
                _index.stopViewFilter(); // the view keeps what was found, incomplete
                _viewStopped = _searchStopped = true;
                finish(Operation.BuildFilterIndex, Result.Failed, error);
                break;
            }
            // The source can't be taken to its end (the load, or what it got later)
            failForGood(error);
            break;
        }
        // Also if the count is wanted no more by now. An empty log has nothing counted
        if (allCounted && _index.messageCount)
            _statisticsCounted = true;

        applyPending();
        tellOrderPending();
        // A pass stopped for a request, or to drop the search, goes on
        startPassIfBehind();
    }

    //! @brief Gives the document up: it is marked failed (state.error is `error`, so
    //! DocumentState.doneFor), no pass runs again, the source is taken no more once nothing
    //! trims it (stopTakingIfDone); what runs ends as endRunning ends it
    private void failForGood(TrText error)
    {
        _failed = true;
        _failure = error;
        stopTakingIfDone();
        endRunning(error);
    }

    //! @brief No pass is to come (the document failed, or its source is lost; not marked failed
    //! by this, so a lost one is retried): the requests waiting are dropped, the operations
    //! still running fail with `error`; the filter's view keeps what was found
    private void endRunning(TrText error)
    {
        alias Result = OperationFinished.Result;

        // What waited for the change of the order and was told so ends as the operations that run
        if (_pendingViewFilter.told)
            _events.publish(OperationFinished(Operation.BuildFilterIndex, OperationFinished.Result.Failed, error));
        if (_pendingSearch.told)
            _events.publish(OperationFinished(Operation.BuildSearchIndex, OperationFinished.Result.Failed, error));
        _pendingViewFilter = PendingRequest.init;
        _pendingSearch = PendingRequest.init;
        _pendingAnchors = null;
        giveUpPendingFormat();
        // The index is told so once no pass runs: it asks for no pass of the order
        if (_order.drop(_index.shownOrder))
            _events.publish(OrderChangeEnded(OrderChangeEnd.cancelled));
        finish(Operation.BuildOffsetIndex, Result.Failed, error);
        dropSearch(Result.Failed, error);
        if (_filtering)
        {
            _index.stopViewFilter();
            _viewStopped = _searchStopped = true;
            finish(Operation.BuildFilterIndex, Result.Failed, error);
        }
    }

    //! @brief Sets or clears the anchor of a message. An anchored message is
    //! always listed in the main view and in the search results; the views are
    //! updated in place. While a pass runs it builds the indexes by a snapshot
    //! of the anchors: the change is taken at once (anchored rows show it), the
    //! pass is stopped and the views take it before the pass goes on, as with a
    //! filter asked for (AnchorChange.pending, AnchorApplied).
    //! @param index - message index in the file (DocumentItem.realIndex)
    //! @return true if done; refused (nothing changed) as unavailable when the
    //! document can't change (its source is lost, the index is out of range);
    //! as limit when there is no room for another anchor
    override AnchorChange setAnchor(size_t index, bool value)
    {
        import std.algorithm : canFind;

        if (sourceLost || index >= _index.messageCount)
            return AnchorChange(AnchorRefusal.unavailable);
        if (index < _index.firstMessage)
            return AnchorChange(AnchorRefusal.gone); // with the head of the log
        if (_anchors.has(index) == value)
            return AnchorChange.init;
        if (!_anchors.set(index, value))
            return AnchorChange(AnchorRefusal.limit);

        AnchorChange change;
        if (!passRunning)
        {
            change.rows = _index.updateAnchor(index, value, Anchors(_anchors));
            return change;
        }
        if (!_pendingAnchors.canFind(index))
            _pendingAnchors ~= index;
        change.pending = true;
        applyPending(); // stops the pass: its PassFinished gives the index the change
        return change;
    }

    override bool anchorsFull() const
    {
        return _anchors.length == Anchors.MaxAnchors;
    }

    size_t[] exportAnchors() const pure
    {
        return _anchors.exportAnchors();
    }

    //! The views list the anchored messages: they are built again with them
    void importAnchors(const(size_t[]) anchors)
    {
        _anchors.importAnchors(anchors);
        if (sourceLost || _failed)
            return;
        // No search was asked for: the anchors are listed as the load goes, with no operation
        // told, so the search view shows them as they come
        rebuildViews(false, _searchFilter is null);
        applyPending();
    }

    //! The choice of the format that waited (replaceFormat) is the one of the document, its descriptions those taken; what is
    //! told of those read or not read stays: they may have been asked for since (endRead)
    private void applyPendingChoice()
    {
        _formatChoice = _pendingChoice;
        _descriptions.taken = _pendingChoice.descriptions;
        _descriptions.folder = _pendingFolder;
        _descriptions.leftOut = _pendingLeftOut;
    }

    //! The file can't be read any more: a format that waits (replaceFormat) has nothing to decode and is let go, but its
    //! choice is taken at once, so a Retry opens the file by it, and its descriptions are told taken as a Retry would
    //! take them
    private void giveUpPendingFormat()
    {
        if (_pendingFormat is null)
            return;
        _pendingFormat = null;
        applyPendingChoice();
        _events.publish(FormatReplaced(false));
        if (!endRead(_pendingChoice.descriptions))
            _events.publish(DescriptionsChanged());
    }

    //! @brief Asks for the views to be built again as they are: the filter (and the search it
    //! repeats), or the search only. A filter asked for already builds both
    //! @param main - the main view too when it has no filter: its rows are read anew
    //! @param quiet - the search view only lists the anchors anew: no operation is told for it
    private void rebuildViews(bool main, bool quiet = false)
    {
        if (_pendingViewFilter.requested)
            return;
        if (main || _viewFilter !is null)
            _pendingViewFilter = PendingRequest(_viewFilter, true);
        else if (!_pendingSearch.requested)
            _pendingSearch = PendingRequest(_searchFilter, true, quiet);
    }

    //! A filter or a search asked while the order of the views changes waits for it (the change isn't stopped by them):
    //! told so once (OperationWaits; a quiet search, the anchors only, not). Its wait ends by its Started once the sort
    //! ended, Finished(Cancelled) at its cancel (cancelWaiting), Finished(Failed) if no pass comes (endRunning); a
    //! search dropped with the view it would run over (filterAnew) by the Started of the filter
    private void tellWaiting()
    {
        if (_pendingViewFilter.requested && !_pendingViewFilter.told)
        {
            _pendingViewFilter.told = true;
            _events.publish(OperationWaits(Operation.BuildFilterIndex));
        }
        if (_pendingSearch.requested && !_pendingSearch.quiet && !_pendingSearch.told)
        {
            _pendingSearch.told = true;
            _events.publish(OperationWaits(Operation.BuildSearchIndex));
        }
    }

    //! Drops the filter or the search `operation` that waits for the change of the order (told, tellWaiting) alone and
    //! tells it cancelled at once (Document.requestCancel): the views as they were. A search dropped leaves the one
    //! before it; a filter dropped leaves a search asked with it, which runs after the sort over the view the filter
    //! left. False if `operation` waits for nothing
    private bool cancelWaiting(Operation operation)
    {
        if (operation == Operation.BuildFilterIndex)
        {
            if (!_pendingViewFilter.told)
                return false;
            _pendingViewFilter = PendingRequest.init;
            _events.publish(OperationFinished(Operation.BuildFilterIndex, OperationFinished.Result.Cancelled));
            return true;
        }
        if (!_pendingSearch.told)
            return false;
        _pendingSearch = PendingRequest.init; // the search before stays: its results, repeated by a filter asked
        _events.publish(OperationFinished(Operation.BuildSearchIndex, OperationFinished.Result.Cancelled));
        return true;
    }

    override bool dropWaitingFilter()
    {
        return !_viewStopped && cancelWaiting(Operation.BuildFilterIndex);
    }

    override CancelOutcome requestCancel(Operation operation)
    {
        const bool filter = operation == Operation.BuildFilterIndex;
        if (!filter && operation != Operation.BuildSearchIndex)
            return CancelOutcome.none; // the load is not cancelled
        if (cancelWaiting(operation))
            return CancelOutcome.dropped;

        const cleared = _pendingSearch.requested && _pendingSearch.filter is null;
        _pendingSearch = PendingRequest.init; // a search goes with the view it would run over
        if (filter)
        {
            _pendingViewFilter = PendingRequest.init;
            // A filter that runs with the load isn't stopped: the main view
            // would be left incomplete while the file still loads
            if (!_filtering || _loading)
                return CancelOutcome.none;
            _cancelFilter = true;
        }
        else
        {
            if (!_searching)
                return CancelOutcome.none;
            _cancelSearch = true;
        }
        if (cleared && _searching)
        {
            // What is stopped is no more the search of the bar, cleared since: there is no query to run again
            _searchFilter = null;
            _clearingSearch = true;
        }
        if (!passRunning)
        {
            // Put off till the first bytes are told, or waiting for more of a file being made (applyPending): no pass
            // to stop, it ends here
            _cancelFilter = _cancelSearch = false;
            endCancelled(filter);
            return CancelOutcome.stopped;
        }
        _index.cancelCurrentOperation();
        return CancelOutcome.stopped;
    }

    //! @brief A cancel asked for ends (no pass runs now): the filter (running), if `filter`,
    //! with the search over its view; else the search. The view keeps what was found, incomplete, and a
    //! filterAnew builds it again
    private void endCancelled(bool filter)
    {
        alias Result = OperationFinished.Result;

        dropSearch(Result.Cancelled);
        if (!filter)
            return;
        _index.stopViewFilter();
        _viewStopped = _searchStopped = true;
        finish(Operation.BuildFilterIndex, Result.Cancelled);
    }

    //! @brief Whether the search found `item`, a message the search view lists:
    //! an anchored message is listed there whether it matches or not, so it is
    //! matched again (anchors are few); any other one was found
    private bool searchFound(ref const(DocumentItem) item) const
    {
        if (_searchFilter is null)
            return false; // no search, or it left no results
        return !item.anchored || _searchFilter.matches(item.message);
    }

    /// Views

    private class MainDocumentView : DocumentView
    {
        override size_t itemsCount() nothrow @nogc
        {
            return this.outer._index.mainViewItemsCount();
        }

        override bool fetchItem(size_t index, scope ref DocumentItem item)
        {
            bool listed; // by the search view
            if (!this.outer._index.fetchMainViewItem(index, item, listed))
                return false;
            item.anchored = this.outer._anchors.has(item.realIndex);
            item.found = listed && this.outer.searchFound(item);
            return true;
        }

        override bool recordAt(size_t index, out size_t record) nothrow
        {
            return this.outer._index.mainViewRecordAt(index, record);
        }

        override bool recordsRise() nothrow
        {
            return this.outer._index.shownOrder == ViewOrder.file;
        }

        override void recordRunsOf(size_t positionFirst, size_t positionLast,
            scope bool delegate(size_t record, size_t count) nothrow run)
        {
            this.outer._index.mainViewRecordRuns(positionFirst, positionLast, run);
        }

        override void positionRunsOf(size_t recordFirst, size_t recordLast,
            scope bool delegate(size_t position, size_t count) nothrow run)
        {
            this.outer._index.mainViewPositionRuns(recordFirst, recordLast, run);
        }

        override bool positionOf(size_t realIndex, out size_t position)
        {
            return this.outer._index.mainViewPositionOf(realIndex, position);
        }

        override bool nearestPositionOf(size_t realIndex, out size_t position)
        {
            return this.outer._index.mainViewNearestPositionOf(realIndex, position);
        }

        override size_t firstPosition() nothrow @nogc
        {
            return this.outer._index.mainViewFirst();
        }
    }

    private class SearchDocumentView : DocumentView
    {
        override size_t itemsCount() nothrow @nogc
        {
            return this.outer._index.searchViewItemsCount();
        }

        override bool fetchItem(size_t index, scope ref DocumentItem item)
        {
            if (!this.outer._index.fetchSearchViewItem(index, item))
                return false;
            item.anchored = this.outer._anchors.has(item.realIndex);
            item.found = this.outer.searchFound(item);
            return true;
        }

        override bool recordAt(size_t index, out size_t record) nothrow
        {
            return this.outer._index.searchViewRecordAt(index, record);
        }

        override bool recordsRise() nothrow
        {
            return this.outer._index.shownOrder == ViewOrder.file;
        }

        override void recordRunsOf(size_t positionFirst, size_t positionLast,
            scope bool delegate(size_t record, size_t count) nothrow run)
        {
            this.outer._index.searchViewRecordRuns(positionFirst, positionLast, run);
        }

        override void positionRunsOf(size_t recordFirst, size_t recordLast,
            scope bool delegate(size_t position, size_t count) nothrow run)
        {
            this.outer._index.searchViewPositionRuns(recordFirst, recordLast, run);
        }

        override bool positionOf(size_t realIndex, out size_t position)
        {
            return this.outer._index.searchViewPositionOf(realIndex, position);
        }

        override bool nearestPositionOf(size_t realIndex, out size_t position)
        {
            return this.outer._index.searchViewNearestPositionOf(realIndex, position);
        }

        override size_t firstPosition() nothrow @nogc
        {
            return this.outer._index.searchViewFirst();
        }
    }
}

// =============================================================================
// Unit tests
// =============================================================================

version (unittest)
{
    import formats.custom_text.template_guess : enoughLines, minLines;
    import formats.dlt.testing_utils : buildDltMessage;
    import formats.dlt.fields : ecuId;

    /// DLT messages whose seconds are their index
    private ubyte[] testDlt(size_t messageCount, const(char)[4] ecuId = "ECU1")
    {
        ubyte[] data;
        foreach (i; 0 .. messageCount)
            data ~= buildDltMessage(ecuId, cast(uint) i, 0, 0, cast(ubyte) i, [0xAA, 0xBB]);
        return data;
    }

    private string writeTestDlt(string name, size_t messageCount, const(char)[4] ecuId = "ECU1")
    {
        import std.file : write, tempDir;
        import std.path : buildPath;

        auto path = buildPath(tempDir(), name);
        write(path, testDlt(messageCount, ecuId));
        return path;
    }

    /// Bytes in memory: all of them at once, or written in parts: a stream or a file being made
    /// (`filling`), which expect more, or else a file being written (`stream` false), idle as a
    /// real one. Tells when it is closed; lost when the test says so
    private final class MemorySource : ByteSource
    {
        bool stream; /// what isStream() tells: one written in parts is
        size_t uncounted; /// the last bytes of data() that state() doesn't count yet
        override bool isStream() const pure nothrow @nogc => stream;

        private ubyte[] _room;
        private shared size_t _length;
        private bool _complete;
        private shared bool _closed;
        shared bool isLost;
        shared bool spoolLost; /// once ended: it ended because its spool can't be written
        bool filling; /// a file being made (State.filling) while it isn't ended
        ulong expected; /// State.expected
        TrText failure; /// once ended: why it ended before its bytes were all there

        /// All the bytes there will be
        this(const(ubyte)[] data)
        {
            _room = data.dup;
            _length = data.length;
            _complete = true;
        }

        /// None yet, `room` of them at most: write() gives them
        this(size_t room)
        {
            _room = new ubyte[room];
            stream = true;
        }

        void write(string text)
        {
            import core.atomic : atomicLoad, atomicStore;

            assert(!_complete);
            const length = atomicLoad(_length);
            _room[length .. length + text.length] = cast(const(ubyte)[]) text;
            atomicStore(_length, length + text.length);
        }

        /// No more bytes will come: it is ended
        void end()
        {
            _complete = true;
        }

        bool closed() const
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_closed);
        }

        override const(ubyte)[] data() const pure nothrow @nogc
        {
            import core.atomic : atomicLoad;

            return _room[0 .. atomicLoad(_length)];
        }

        override State state() const nothrow @nogc
        {
            import core.atomic : atomicLoad;

            // The flow before the length (ByteSource.state): bytes that came in between are not
            // taken for the end of the source
            const flow = _complete ? Flow.ended : stream || filling ? Flow.expectsMore : Flow.idle;
            const lost = atomicLoad(isLost);
            if (flow == Flow.ended && atomicLoad(spoolLost))
                return State.spoolLost(data.length);
            auto state = State(data.length - uncounted, flow, lost ? Link.disconnected : Link.online, lost);
            state.filling = filling && flow != Flow.ended;
            state.expected = expected;
            if (flow == Flow.ended)
                state.failure = failure;
            return state;
        }

        override void close() nothrow @nogc
        {
            import core.atomic : atomicStore;

            atomicStore(_closed, true);
        }
    }

    /// Filter of the main view by the ECU ID of DLT messages
    private LogFilter!wchar ecuFilter(string ecuId)
    {
        import formats.dlt.format : DltFormat;
        import log_core.rule_filter : Check, ColumnFilter, Condition, FilterRule, FilterSet;

        FilterSet set;
        set.rules = [FilterRule("", FilterRule.init.kind, true, "",
                [Condition("ecu", Check.Equals, ecuId)])];
        return ColumnFilter.compile(new DltFormat().columns, [set]);
    }

    /// What the views of a document show, as its operation events tell (the
    /// machines of the UI see the same). Subscribed when made: make it before
    /// the events are dispatched.
    private final class Views
    {
        enum State
        {
            NotReady, // its index isn't built: loading, or the build was cancelled
            Ready,
            Building,
            Failed,
        }

        State main; // NotReady: the file is loading
        State search = State.Ready; // an empty result until a search runs

        /// @param main - what the main view shows now: Ready for a loaded document
        this(Document doc, State main = State.NotReady)
        {
            this.main = main;
            doc.events.subscribe((const OperationStarted e) { stateOf(e.operation) = State.Building; });
            doc.events.subscribe((const OperationFinished e) {
                stateOf(e.operation) = e.result == OperationFinished.Result.Completed ? State.Ready
                    : e.result == OperationFinished.Result.Cancelled ? State.NotReady : State.Failed;
            });
        }

        bool mainReady() const { return main == State.Ready; }
        bool searchReady() const { return search == State.Ready; }

        private ref State stateOf(Document.Operation operation) return
        {
            return isSearchOperation(operation) ? search : main;
        }
    }

    /// Accepts every message; holds the threads that ask it about the messages
    /// from `held` on (of writeTestDlt: its seconds are its index) until it is
    /// opened: what is being built with it stays unfinished meanwhile, with
    /// the blocks before that message done. It opens itself after 10 seconds: a
    /// test that never opens it fails instead of hanging
    private final class GateFilter : LogFilter!wchar
    {
        import std.typecons : Nullable;

        private size_t _held;
        private shared bool _open;
        private shared bool _reached;
        private shared size_t _asked;

        this(size_t held)
        {
            _held = held;
        }

        void open()
        {
            import core.atomic : atomicStore;

            atomicStore(_open, true);
        }

        bool isOpen() const
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_open);
        }

        /// The messages it was asked about
        size_t asked() const
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_asked);
        }

        /// A thread was held by it
        bool reached() const
        {
            import core.atomic : atomicLoad;

            return atomicLoad(_reached);
        }

        bool matches(scope ref const(LogMessage!wchar) item) const
        {
            import core.atomic : atomicLoad, atomicOp, atomicStore;
            import core.thread : Thread;
            import core.time : MonoTime, msecs, seconds;
            import formats.dlt.fields : timestampSeconds;

            atomicOp!"+="(*cast(shared(size_t)*) &_asked, 1);
            if (item.timestampSeconds < _held)
                return true;
            atomicStore(*cast(shared(bool)*) &_reached, true);
            const deadline = MonoTime.currTime + 10.seconds;
            while (!atomicLoad(_open) && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            return true;
        }

        Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
        {
            return Nullable!uint(0);
        }

        bool needsPayload() const pure nothrow @nogc => true;

        immutable(LogFilter!wchar) idup() const pure
        {
            assert(false);
        }

        LogFilter!wchar dup() const pure
        {
            assert(false);
        }
    }

    /// Fails on the first message it is asked about
    private final class FailingFilter : LogFilter!wchar
    {
        import std.typecons : Nullable;

        bool matches(scope ref const(LogMessage!wchar) item) const
        {
            throw new Exception("the filter is broken");
        }

        Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
        {
            return Nullable!uint.init;
        }

        bool needsPayload() const pure nothrow @nogc => true;

        immutable(LogFilter!wchar) idup() const pure
        {
            assert(false);
        }

        LogFilter!wchar dup() const pure
        {
            assert(false);
        }
    }

    /// Test filter that accepts all or no messages
    private final class ConstFilter : LogFilter!wchar
    {
        import std.typecons : Nullable;

        private bool _result;

        this(bool result) pure
        {
            _result = result;
        }

        bool matches(scope ref const(LogMessage!wchar) item) const
        {
            return _result;
        }

        Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
        {
            return _result ? Nullable!uint(0) : Nullable!uint.init;
        }

        bool needsPayload() const pure nothrow @nogc => true;

        immutable(LogFilter!wchar) idup() const pure
        {
            return cast(immutable) new ConstFilter(_result);
        }

        LogFilter!wchar dup() const pure
        {
            return new ConstFilter(_result);
        }
    }

    /// Accepts the messages (of writeTestDlt: its seconds are its index) whose index is a
    /// multiple of `step`
    private final class EveryFilter : LogFilter!wchar
    {
        import std.typecons : Nullable;

        private size_t _step;

        this(size_t step) pure
        {
            _step = step;
        }

        bool matches(scope ref const(LogMessage!wchar) item) const
        {
            import formats.dlt.fields : timestampSeconds;

            return item.timestampSeconds % _step == 0;
        }

        Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
        {
            return matches(item) ? Nullable!uint(0) : Nullable!uint.init;
        }

        bool needsPayload() const pure nothrow @nogc => true;

        immutable(LogFilter!wchar) idup() const pure
        {
            return cast(immutable) new EveryFilter(_step);
        }

        LogFilter!wchar dup() const pure
        {
            return new EveryFilter(_step);
        }
    }

    /// Pumps document events like MainWindow.onIdle() until `done`; the test fails when that doesn't come
    private void dispatchUntil(Document doc, scope bool delegate() done, string file = __FILE__, size_t line = __LINE__)
    {
        waitUntil(done, "what the document is to come to", () { doc.dispatchEvents(); }, file, line);
    }
}

@("LogDocument.knownFormat: opened with no choice, detected; by a choice, not")
unittest
{
    import std.file : remove;

    auto path = writeTestDlt("dlt_document_detected.dlt", 10);
    scope (exit)
        remove(path);
    auto detected = new LogDocument(path);
    scope (exit)
        detected.destroy();
    assert(detected.knownFormat.detected);
    auto chosen = new LogDocument(path, detected.formatChoice);
    scope (exit)
        chosen.destroy();
    assert(!chosen.knownFormat.detected);
    auto told = new LogDocument(path, detected.formatChoice, ChoiceOrigin.detected);
    scope (exit)
        told.destroy();
    assert(told.knownFormat.detected, "detected before (told by its first bytes): detected");
}

@("LogDocument: a format picked by hand opens the file in it, the variant and the encoding the file has")
unittest
{
    import formats.dlt.format : DltDetector;
    import formats.dlt.testing_utils : BuildV1;
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import std.file : remove, write, tempDir;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "document_by_hand.log");
    write(path, "11-03 14:22:01.123  1234  1250 I Tag: text\n");
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path, FormatChoice("text"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    assert(doc.formatChoice == FormatChoice("text"), "not logcat, which detection would pick");
    auto detected = new LogDocument(path);
    scope (exit)
        detected.destroy();
    assert(detected.formatChoice.id == "logcat");

    // The variant is the file's: DLT with no storage header
    const headerless = buildPath(tempDir(), "document_by_hand_headerless.dlt");
    BuildV1 one;
    one.storage = false;
    write(headerless, one.bytes());
    scope (exit)
        remove(headerless);
    auto dlt = new LogDocument(headerless, FormatChoice("dlt"), ChoiceOrigin.picked);
    scope (exit)
        dlt.destroy();
    assert(dlt.formatChoice == FormatChoice("dlt", DltDetector.Variant.noStorageHeader), "not the first variant");

    // And the encoding: a byte order mark of UTF-16
    const utf16 = buildPath(tempDir(), "document_by_hand_utf16.log");
    write(utf16, utf16Bytes("notes\n", TextEncoding.utf16le, true));
    scope (exit)
        remove(utf16);
    auto wide = new LogDocument(utf16, FormatChoice("text"), ChoiceOrigin.picked);
    scope (exit)
        wide.destroy();
    assert(wide.formatChoice.encoding == TextEncoding.utf16le);
}

@("LogDocument: a format picked by hand that can't read the file is an error, not a detection in its place")
unittest
{
    import log_core.log_format : FormatException;
    import std.exception : collectException;
    import std.file : remove, write, tempDir;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "document_by_hand_unknown.log");
    write(path, "notes\n");
    scope (exit)
        remove(path);

    auto e = collectException!FormatException(new LogDocument(path, FormatChoice("nope"), ChoiceOrigin.picked));
    assert(e !is null && e.kind == FormatException.Kind.unreadable);
    // A format of this build that finds nothing to read it by: not the one detection would pick
    auto columns = collectException!FormatException(new LogDocument(path, FormatChoice("custom-text"),
        ChoiceOrigin.picked));
    assert(columns !is null && columns.kind == FormatException.Kind.unreadable);
    // The one saved before that this build can't make is detected again: not locked out
    auto saved = new LogDocument(path, FormatChoice("nope"), ChoiceOrigin.given);
    scope (exit)
        saved.destroy();
    assert(saved.formatChoice.id == "text");
}

@("LogDocument: opening reports Started, Progress, Finished in order")
unittest
{
    import std.file : remove;

    enum messageCount = 2000;
    auto path = writeTestDlt("dlt_document_events.dlt", messageCount);
    scope (exit)
        remove(path);

    import core.thread : Thread;
    import core.time : MonoTime, msecs;

    const opened = MonoTime.currTime;
    auto doc = new LogDocument(path);
    Thread.sleep(20.msecs); // the load can't be reported before it

    string[] log;
    float lastProgress = -1;
    OperationFinished finished;
    size_t countOnFinish;

    // Subscribing after construction is fine: nothing is delivered before dispatchEvents()
    doc.events.subscribe((const OperationStarted e) {
        assert(e.operation == Document.Operation.BuildOffsetIndex);
        log ~= "started";
    });
    doc.events.subscribe((const OperationProgress e) {
        const progress = e.of(Document.Operation.BuildOffsetIndex);
        assert(progress >= lastProgress, "progress must not go backwards");
        lastProgress = progress;
        if (log.length == 0 || log[$ - 1] != "progress")
            log ~= "progress";
    });
    doc.events.subscribe((const OperationFinished e) {
        finished = e;
        // Finished is published after the slot is idle: the index is complete
        countOnFinish = doc.mainView.itemsCount;
        log ~= "finished";
    });

    dispatchUntil(doc, () => log.length > 0 && log[$ - 1] == "finished");

    assert(log == ["started", "progress", "finished"], "unexpected event order");
    assert(finished.operation == Document.Operation.BuildOffsetIndex);
    assert(finished.result == OperationFinished.Result.Completed);
    assert(lastProgress == 1.0f, "last progress event must report completion");
    assert(countOnFinish == messageCount);
    assert(finished.elapsed >= 20.msecs && finished.elapsed <= MonoTime.currTime - opened,
        "how long it took, from the opening");
}

@("LogDocument: destroy while indexing cancels and joins the worker")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.file : remove;

    enum messageCount = 200_000;
    auto path = writeTestDlt("dlt_document_destroy.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);
    // The load goes on with a filter, held in the first part of the file
    auto filter = new GateFilter(1000);
    doc.applyViewFilter(filter);
    dispatchUntil(doc, () => filter.reached);
    assert(filter.reached, "the filter never got to the gate");

    // Opened while destroy waits for the worker, which it has told to stop by then
    auto opener = new Thread({ Thread.sleep(200.msecs); filter.open(); });
    opener.start();
    scope (exit)
        opener.join();
    destroy(doc);
    assert(filter.isOpen, "destroy didn't wait for the worker");
    assert(filter.asked < messageCount, "not cancelled: the worker went on to the end of the file");
}

@("LogDocument: records leased are read on another thread after the document is closed, a scan of them stops")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, seconds;
    import domain.index.match_scan : scanMatches;
    import formats.dlt.format : DltFormat;

    enum messageCount = 200_000;
    auto source = new MemorySource(testDlt(messageCount));
    auto doc = new LogDocument(source, new DltFormat());
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    assert(views.mainReady);

    auto lease = doc.leaseRecords();
    assert(lease.records.length == messageCount);
    // The scan reads a few blocks, then its threads wait at message 50000 until the
    // document is closed; they read on to their next check after it
    auto gate = new GateFilter(50_000);
    size_t delivered;
    shared bool completed = true;
    auto reader = new Thread({
        Anchors anchors;
        const all = scanMatches!uint(lease.records, 0, lease.records.length, (size_t p) => p, gate, anchors,
            () => false,
            (size_t done, const(uint)[] found) { delivered = done; return true; });
        atomicStore(completed, all);
    });
    reader.start();
    const held = MonoTime.currTime + 10.seconds;
    while (!gate.reached && MonoTime.currTime < held)
        Thread.yield();
    assert(gate.reached, "the scan never got to the gate");

    const start = MonoTime.currTime;
    destroy(doc); // the reader waits at the gate meanwhile: closing must not wait for it
    assert(MonoTime.currTime - start < 1.seconds, "closing the document waited for the lease");
    assert(!source.closed, "the records are leased");
    assert(lease.closing);

    gate.open(); // the held blocks read records of the closed document
    reader.join();
    assert(!atomicLoad(completed) && delivered < messageCount, "the scan went on after the document closed");
    assert(!source.closed, "the lease is still held");
    destroy(lease);
    assert(source.closed, "the last lease closes the records");
}

@("LogDocument: its state tells what was loaded, the end of the load and its failure")
unittest
{
    import formats.dlt.format : DltFormat;

    enum messageCount = 1000;
    const data = testDlt(messageCount);
    auto doc = new LogDocument(new MemorySource(data), new DltFormat());
    scope (exit)
        destroy(doc);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    const loaded = doc.state;
    assert(loaded.loaded && loaded.error.empty && !loaded.sourceLost);
    assert(loaded.records == messageCount && loaded.records == doc.leaseRecords.records.length);
    assert(loaded.loadedBytes == data.length && loaded.totalBytes == data.length);

    // A pass after the load fails: the file is lost while a filter runs
    auto laterSource = new MemorySource(data);
    auto later = new LogDocument(laterSource, new DltFormat());
    scope (exit)
        destroy(later);
    auto laterViews = new Views(later);
    dispatchUntil(later, () => laterViews.mainReady);
    auto gate = new GateFilter(0);
    later.applyViewFilter(gate);
    dispatchUntil(later, () => gate.reached);
    laterSource.isLost = true;
    gate.open();
    dispatchUntil(later, () => laterViews.main == Views.State.Failed);
    const failedLater = later.state;
    assert(failedLater.loaded, "the load was over before");
    assert(failedLater.sourceLost && !failedLater.error.empty, "the document is done for");

    auto source = new MemorySource(data);
    source.isLost = true; // its disk is gone before the load
    auto lost = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(lost);
    auto lostViews = new Views(lost);
    dispatchUntil(lost, () => lostViews.main == Views.State.Failed);
    const failed = lost.state;
    assert(!failed.loaded && failed.sourceLost && !failed.error.empty);
    assert(failed.records == 0 && failed.loadedBytes == 0);
}

@("LogDocument: a search and a filter requested while loading run with the load, latest request wins")
unittest
{
    import std.algorithm : count, countUntil;
    import std.file : remove;

    enum messageCount = 200_000;
    auto path = writeTestDlt("dlt_document_with_load.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    string[] log;
    doc.events.subscribe((const OperationStarted e) {
        import std.conv : to;
        log ~= e.operation.to!string ~ " started";
    });
    doc.events.subscribe((const OperationFinished e) {
        import std.conv : to;
        log ~= e.operation.to!string ~ " " ~ e.result.to!string;
    });

    // They arrive while the file loads: the load goes on with them, only the
    // latest of each kind runs
    doc.applySearchFilter(new ConstFilter(false));
    doc.applySearchFilter(new ConstFilter(true));
    doc.applyViewFilter(ecuFilter("ECU1"));

    dispatchUntil(doc, () => log.length > 0 && log[$ - 1] == "BuildSearchIndex Completed");

    assert(log == [
        "BuildOffsetIndex started", "BuildFilterIndex started", "BuildSearchIndex started",
        "BuildOffsetIndex Completed", "BuildFilterIndex Completed", "BuildSearchIndex Completed"
    ], "unexpected operations order");
    assert(views.mainReady && views.searchReady);
    assert(doc.mainView.itemsCount == messageCount, "every message has ECU1");
    assert(doc.searchView.itemsCount == messageCount, "the latest (match-all) search must have run");
}

@("LogDocument: a view gets its rows while the file loads, a search over them too")
unittest
{
    import std.file : remove;

    enum messageCount = 400_000;
    auto path = writeTestDlt("dlt_document_rows_with_load.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);
    auto views = new Views(doc);
    // Held after the first part of the file: the load can't end meanwhile
    auto search = new GateFilter(100_000);
    scope (exit)
        search.open(); // a failed test must not leave the worker held
    doc.applySearchFilter(search);

    dispatchUntil(doc, () => doc.searchView.itemsCount > 0);
    const mainRows = doc.mainView.itemsCount, foundRows = doc.searchView.itemsCount;
    doc.dispatchEvents();
    assert(!views.mainReady, "the file is still loading");
    assert(mainRows > 0 && mainRows < messageCount, "the main view shows nothing until the file is loaded");
    assert(foundRows > 0 && foundRows < messageCount, "the search waits for the end of the load");

    search.open();
    dispatchUntil(doc, () => views.mainReady && views.searchReady);
    assert(doc.searchView.itemsCount == messageCount);
}

@("LogDocument: a filter that runs with the load of the file can't be cancelled, a search can")
unittest
{
    import std.file : remove;

    enum messageCount = 400_000;
    auto path = writeTestDlt("dlt_document_cancel_with_load.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);
    auto views = new Views(doc);
    auto started = recordStarted(doc);
    auto filter = new GateFilter(1000); // held in the first part of the file
    scope (exit)
        filter.open();
    doc.applyViewFilter(filter);
    doc.applySearchFilter(new ConstFilter(true));
    dispatchUntil(doc, () => started.operations.length == 3);

    assert(!doc.requestCancel(Document.Operation.BuildOffsetIndex), "the load is not cancelled");
    assert(!doc.requestCancel(Document.Operation.BuildFilterIndex),
        "the main view would be left incomplete while the file loads");
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex));
    filter.open();
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc);
    assert(doc.mainView.itemsCount == messageCount, "the load and the filter went on");
    assert(views.search == Views.State.NotReady && doc.searchFilter is null, "the search alone was cancelled");
}

@("LogDocument.filterAnew: no filter asked while the file loads drops the filter and the search, the load goes on")
unittest
{
    import std.file : remove;

    enum messageCount = 400_000;
    auto path = writeTestDlt("dlt_document_unfilter_with_load.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);
    auto views = new Views(doc);
    auto started = recordStarted(doc);
    auto filter = new GateFilter(1000); // held in the first part of the file
    scope (exit)
        filter.open();
    doc.applyViewFilter(filter);
    doc.applySearchFilter(new ConstFilter(true));
    dispatchUntil(doc, () => started.operations.length == 3);

    // What a tab that went filtered and searched, while another holder keeps the document
    assert(doc.filterAnew(null, null), "the main view is built anew");
    filter.open();
    dispatchUntil(doc, () => views.mainReady && !doc._loading);
    waitIdle(doc);
    assert(doc._viewFilter is null && doc.searchFilter is null, "no filter, no search left");
    assert(doc.mainView.itemsCount == messageCount, "the load went on");
}

@("LogDocument: a search cancelled while a filter runs leaves the filter running")
unittest
{
    import std.file : remove;

    enum messageCount = 200_000;
    string path;
    auto doc = openLoaded("dlt_document_cancel_search_only.dlt", messageCount, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    auto started = recordStarted(doc);
    auto filter = new GateFilter(1000);
    scope (exit)
        filter.open();
    doc.applyViewFilter(filter);
    doc.applySearchFilter(new ConstFilter(true));
    dispatchUntil(doc, () => started.operations.length == 2);

    assert(doc.requestCancel(Document.Operation.BuildSearchIndex));
    filter.open();
    dispatchUntil(doc, () => views.mainReady && doc.mainView.itemsCount == messageCount);
    waitIdle(doc);
    assert(views.mainReady && doc.mainView.itemsCount == messageCount, "the filter must complete");
    assert(views.search == Views.State.NotReady && doc.searchView.itemsCount == 0);
}

@("LogDocument: a filter or a search that fails leaves the file as it is")
unittest
{
    import std.file : remove;

    enum messageCount = 2000;
    string path;
    auto doc = openLoaded("dlt_document_stage_failed.dlt", messageCount, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    runAndWait(doc, () => doc.applySearchFilter(new FailingFilter()));
    assert(views.search == Views.State.Failed && views.mainReady);
    assert(doc.searchView.itemsCount == 0 && doc.searchFilter is null, "a failed search leaves no results");

    runAndWait(doc, () => doc.applyViewFilter(new FailingFilter()));
    assert(views.main == Views.State.Failed);

    // The document goes on working
    runAndWait(doc, () => doc.applyViewFilter(null));
    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(true)));
    assert(views.mainReady && views.searchReady);
    assert(doc.mainView.itemsCount == messageCount && doc.searchView.itemsCount == messageCount);
}

@("LogDocument: a filter that fails while the file loads doesn't stop the load")
unittest
{
    import std.algorithm : canFind;
    import std.file : remove;

    enum messageCount = 400_000;
    auto path = writeTestDlt("dlt_document_filter_failed_with_load.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);
    string[] log;
    doc.events.subscribe((const OperationFinished e) {
        import std.conv : to;
        log ~= e.operation.to!string ~ " " ~ e.result.to!string;
    });
    doc.applyViewFilter(new FailingFilter());

    dispatchUntil(doc, () => log.canFind("BuildOffsetIndex Completed") || log.canFind("BuildOffsetIndex Failed"));
    assert(log.canFind("BuildFilterIndex Failed"), "the filter must fail");
    assert(log.canFind("BuildOffsetIndex Completed"), "the file must load: the user can change the filters");
    assert(doc.messageCount == messageCount);

    runAndWait(doc, () => doc.applyViewFilter(null));
    assert(doc.mainView.itemsCount == messageCount);
}

@("LogDocument: a source that gets more is followed: the views grow, a growth is told")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;

    auto source = new MemorySource(1024);
    source.write("one seven\ntwo\n");
    auto doc = new LogDocument(source, new PlainTextFormat());
    auto views = new Views(doc);
    size_t grown;
    doc.events.subscribe((const ContentGrown e) { ++grown; });
    dispatchUntil(doc, () => views.mainReady);

    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("seven")]));
    waitIdle(doc);
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("five")]));
    waitIdle(doc);
    assert(doc.messageCount == 2 && doc.mainView.itemsCount == 1 && doc.searchView.itemsCount == 0);

    Document.Operation[] started;
    doc.events.subscribe((const OperationStarted e) { started ~= e.operation; });
    source.write("three seven five\nfour five\n");
    dispatchUntil(doc, () => doc.messageCount == 4 && !doc.passRunning);
    doc.dispatchEvents();
    assert(realIndexes(doc.mainView) == [0, 2] && realIndexes(doc.searchView) == [2]);
    assert(grown >= 1, "the views are told to count their rows");
    assert(started.length == 0, "no operation: the views stay ready");
    assert(views.mainReady && views.searchReady);
}

@("LogDocument: anchors listed with no search after the end of a filter are told after it")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : canFind, countUntil;
    import std.array : appender;
    import std.format : format;

    auto text = appender!string;
    foreach (i; 0 .. 1000)
        text ~= format("line %s\n", i);
    auto doc = new LogDocument(new MemorySource(cast(const(ubyte)[]) text[]), new PlainTextFormat());
    waitIdle(doc);
    assert(doc.setAnchor(5, true).rows.search);

    string[] told;
    doc.events.subscribe((const OperationFinished e) {
        if (e.operation == Document.Operation.BuildFilterIndex)
            told ~= "filter done";
    });
    doc.events.subscribe((const ContentGrown e) { told ~= "grown"; });
    runAndWait(doc, () => doc.applyViewFilter(SearchFilter.fromChips([SearchChip("line")])));
    assert(doc.searchView.itemsCount == 1);
    // The search view is shown as ready once the filter is done: what it lists after that
    // must be told, or its table never counts it
    assert(told.canFind("filter done") && told.countUntil("grown") > told.countUntil("filter done"), format("%s", told));
}

@("LogDocument: anchors listed while a search runs are told by its progress, not as a growth")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.array : appender;
    import std.format : format;

    auto text = appender!string;
    foreach (i; 0 .. 1000)
        text ~= format("line %s\n", i);
    auto doc = new LogDocument(new MemorySource(cast(const(ubyte)[]) text[]), new PlainTextFormat());
    waitIdle(doc);
    doc.setAnchor(5, true);

    size_t grown;
    doc.events.subscribe((const ContentGrown e) { ++grown; });
    runAndWait(doc, () => doc.applySearchFilter(null)); // the anchors only, as a search
    assert(doc.searchView.itemsCount == 1);
    assert(grown == 0, "the search tells its rows");
}

@("LogDocument: a filter is told complete while the search over its view goes on")
unittest
{
    import std.algorithm : canFind;
    import std.conv : to;
    import std.file : remove;

    auto path = writeTestDlt("dlt_document_filter_before_search.dlt", 50_000);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    waitIdle(doc);

    string[] finished; // completed
    doc.events.subscribe((const OperationFinished e) {
        if (e.result == OperationFinished.Result.Completed)
            finished ~= e.operation.to!string;
    });
    auto search = new GateFilter(10); // holds the search after its first rows
    scope (exit)
        search.open(); // a failed test must not leave the worker held
    // Given to the index together, when the running pass stops: a filter that covers
    // every record from the start, no position to tell before the search is held
    doc.applySearchFilter(new ConstFilter(true));
    doc.applyViewFilter(null);
    doc.applySearchFilter(search);
    dispatchUntil(doc, () => finished.canFind("BuildFilterIndex"));
    assert(finished.canFind("BuildFilterIndex"), "the main view is filtered: not told till the pass ends");
    assert(!finished.canFind("BuildSearchIndex"), "the search is held");
    search.open();
    dispatchUntil(doc, () => finished.canFind("BuildSearchIndex"));
    assert(finished.canFind("BuildSearchIndex"));
}

//! The time of a poll of the source, when no test sets the clock
private MonoTime currentTime() nothrow @nogc @trusted
{
    return MonoTime.currTime;
}

version (unittest)
{
    // The clock of the documents of a test (LogDocument._clock): moved by the test
    private __gshared MonoTime testNow;

    // A time by which a poll is due
    private enum pastPoll = LogDocument.pollInterval + 50.msecs;

    private MonoTime testClock() nothrow @nogc @trusted
    {
        return testNow;
    }

    //! Opens the file at `path` with the test clock, set to now: after the file was opened
    private LogDocument openWithTestClock(string path, FormatChoice choice = FormatChoice.init,
        ChoiceOrigin origin = ChoiceOrigin.given)
    {
        auto doc = new LogDocument(path, choice, origin);
        testNow = MonoTime.currTime;
        doc._clock = &testClock;
        return doc;
    }

    //! Appends `text` to the file at `path`
    private void appendTo(string path, string text)
    {
        import std.stdio : File;

        File(path, "ab").rawWrite(text);
    }

    //! Moves the test clock by `time`, lets the document poll its file and waits for what
    //! it starts
    private void pollAfter(LogDocument doc, Duration time)
    {
        testNow += time;
        doc.dispatchEvents();
        waitIdle(doc);
    }
}

@("LogDocument: a file being written grows in the views, its cut line in its row")
unittest
{
    import core.time : msecs;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_growing.log");
    write(path, "one\ntw");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    auto views = new Views(doc);
    size_t grown;
    doc.events.subscribe((const ContentGrown e) { ++grown; });
    waitIdle(doc);
    assert(doc.messageCount == 2, "the cut line is shown so far");

    pollAfter(doc, pastPoll);

    appendTo(path, "o\nthree\n");
    pollAfter(doc, pastPoll);
    assert(doc.messageCount == 3 && realIndexes(doc.mainView) == [0, 1, 2]);
    import std.conv : to;

    DocumentItem item;
    assert(doc.mainView.fetchItem(1, item) && item.message.payloadText.to!string == "two",
        "the same line, whole");
    assert(grown >= 1, "the views are told to count their rows");
    assert(views.mainReady, "no operation: the view stays ready");
}

version (unittest)
{
    //! A record of a capture, `n` its microsecond and the identification of its datagram: a
    //! datagram whole, or the first fragment of one whose rest never comes
    private ubyte[] datagramRecord(uint n, bool lone = false)
    {
        import formats.net.testing_utils : ethernet, etherIpv4, ipv4, protoUdp, udp;
        import formats.pcap.testing_utils : pcapRecord;

        const datagram = udp(5000, 5001, new ubyte[64]);
        return pcapRecord(ethernet(etherIpv4, ipv4(protoUdp, [10, 0, 0, 1], [10, 0, 0, 2],
            lone ? datagram[0 .. 32] : datagram, lone ? 0x2000 : 0, cast(ushort) n)), 1000, n);
    }

    //! A capture of 5 records at `name` of the temporary folder, the second a lone fragment
    private string captureWithLoneFragment(string name)
    {
        import formats.pcap.testing_utils : pcapHeader;
        import std.file : tempDir, write;
        import std.path : buildPath;

        ubyte[] data = pcapHeader();
        foreach (n; 0 .. 5)
            data ~= datagramRecord(n, n == 1);
        const path = buildPath(tempDir(), name);
        write(path, data);
        return path;
    }
}

@("LogDocument: a message of ranges holding the rows for a second is given up, the rows after it show")
unittest
{
    import std.file : remove;

    const path = captureWithLoneFragment("log_document_lone_fragment.pcap");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    auto views = new Views(doc);
    waitIdle(doc);
    assert(doc.messageCount == 1, "the fragment waits for the rest of its datagram");

    pollAfter(doc, pastPoll); // first seen held
    pollAfter(doc, HeldWait.most / 2);
    assert(doc.messageCount == 1, "not waited long enough");
    pollAfter(doc, HeldWait.most);
    assert(doc.messageCount == 5 && realIndexes(doc.mainView) == [0, 1, 2, 3, 4]);
    assert(views.mainReady, "no operation: the view stays ready");
}

@("LogDocument: a capture that keeps growing gives up a message of ranges after a second too")
unittest
{
    import std.file : remove;

    const path = captureWithLoneFragment("log_document_growing_capture.pcap");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    auto views = new Views(doc);
    waitIdle(doc);
    // New bytes at every poll, past the time the rows are held at most
    const polls = cast(uint)(HeldWait.most / pastPoll) + 2;
    foreach (n; 0 .. polls)
    {
        appendTo(path, cast(string) datagramRecord(5 + n));
        pollAfter(doc, pastPoll);
    }
    assert(doc.messageCount == 5 + polls);
}

@("LogDocument: a file being written: no pause lets out a cut line that waits for its end")
unittest
{
    import core.time : msecs;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const path = buildPath(tempDir(), "log_document_waiting_line_" ~ thisProcessID.to!string ~ ".log");
    write(path, "one\ntw");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("access-log"));
    waitIdle(doc);
    pollAfter(doc, pastPoll);
    pollAfter(doc, 10_000.msecs);
    assert(doc.messageCount == 1, "a file is never ended");

    appendTo(path, "o\n");
    pollAfter(doc, pastPoll);
    assert(doc.messageCount == 2);
}

@("LogDocument: a tcp stream is a document: its lines are records, a cut one too, a sender gone doesn't end it")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;
    import std.file : exists;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    const address = "tcp://127.0.0.1:" ~ server.port.to!string;
    auto doc = new LogDocument(address, FormatChoice("text"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    auto client = server.accept();
    send(client, "one\ntw");
    dispatchUntil(doc, () => doc.messageCount == 2);
    DocumentItem item;
    assert(doc.mainView.fetchItem(1, item) && item.message.payloadText.to!string == "tw", "the cut line is shown so far");
    assert(doc.state.expectsMore && !doc.state.complete);

    send(client, "o\nthree\n");
    dispatchUntil(doc, () => doc.messageCount == 3);
    assert(doc.messageCount == 3);
    assert(doc.mainView.fetchItem(1, item) && item.message.payloadText.to!string == "two");

    send(client, "fo");
    client.close(); // the server goes away, and the transport goes on trying: not the end
    Thread.sleep(300.msecs);
    doc.dispatchEvents();
    dispatchUntil(doc, () => doc.messageCount == 4);
    assert(doc.state.expectsMore, "a stream that reconnects is not ended");
}

version (unittest)
{
    // A document over `source` with the test clock, and the stream statuses it tells
    private LogDocument streamDocument(ByteSource source, ref StreamStatus[] told)
    {
        import formats.plain_text : PlainTextFormat;

        auto doc = new LogDocument(source, new PlainTextFormat());
        testNow = MonoTime.currTime;
        doc._clock = &testClock;
        StreamStatus[]* into = &told;
        doc.events.subscribe((const StreamStatusChanged e) { *into ~= e.status; });
        return doc;
    }

    // Moves the test clock by `time` and lets the document tick until `done`; the test fails when that doesn't come
    private void tickUntil(LogDocument doc, Duration time, scope bool delegate() done,
        string file = __FILE__, size_t line = __LINE__)
    {
        testNow += time;
        dispatchUntil(doc, done, file, line);
    }
}

@("LogDocument: a source that is filling is loading till it ended, its progress by the bytes it expects")
unittest
{
    import std.math : isClose;

    StreamStatus[] told;
    auto source = new MemorySource(64);
    source.stream = false;
    source.filling = true;
    source.expected = 16;
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();
    OperationFinished.Result[] loads;
    float load = 0;
    doc.events.subscribe((const OperationFinished e) {
        if (e.operation == Document.Operation.BuildOffsetIndex)
            loads ~= e.result;
    });
    doc.events.subscribe((const OperationProgress e) {
        const v = e.values[Document.Operation.BuildOffsetIndex];
        if (v == v) // not NaN: the load runs
            load = v;
    });

    source.write("one\ntwo\n");
    tickUntil(doc, pastPoll, () => doc.messageCount == 2 && load > 0);
    assert(doc.messageCount == 2, "its records are there while it fills");
    assert(loads.length == 0 && !doc.state.loaded, "loading till it ended");
    assert(isClose(load, 0.5f), "half of what it expects");

    source.write("three\nfo");
    source.end();
    tickUntil(doc, pastPoll, () => loads.length != 0);
    assert(loads == [OperationFinished.Result.Completed] && doc.state.loaded);
    assert(doc.messageCount == 4, "the last line let out at its end");
}

@("LogDocument: a search over a file being unpacked runs till it is unpacked: the rows it finds later are told")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    StreamStatus[] told;
    auto source = new MemorySource(64);
    source.stream = false;
    source.filling = true;
    source.write("x one\ntwo\n");
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();
    size_t[] foundAtEnd; // the rows a table counts at the end of the search
    doc.events.subscribe((const OperationFinished e) {
        if (e.operation == Document.Operation.BuildSearchIndex)
            foundAtEnd ~= doc.searchView.itemsCount;
    });
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("x")]));
    tickUntil(doc, pastPoll, () => doc.searchView.itemsCount == 1);
    waitIdle(doc);
    doc.dispatchEvents();
    assert(foundAtEnd.length == 0, "what is unpacked is searched, more is to come");

    source.write("x three\nx four\n");
    source.end();
    tickUntil(doc, pastPoll, () => foundAtEnd.length != 0);
    waitIdle(doc);
    assert(foundAtEnd == [3], "ended once, with every row: " ~ foundAtEnd.to!string);
}

@("LogDocument: a filter over a file being unpacked ends after its last records, not at the end of the load")
unittest
{
    import formats.dlt.format : DltFormat;
    import std.conv : to;

    auto source = new MemorySource(4096);
    source.stream = false;
    source.filling = true;
    const all = testDlt(5);
    const first = testDlt(2).length;
    source.write(cast(string) all[0 .. first].idup);
    auto doc = new LogDocument(source, new DltFormat());
    testNow = MonoTime.currTime;
    doc._clock = &testClock;
    auto gate = new GateFilter(2); // holds the records unpacked last
    scope (exit)
    {
        gate.open();
        doc.destroy();
    }
    size_t[] shownAtEnd; // the rows a table counts at the end of the filter
    doc.events.subscribe((const OperationFinished e) {
        if (e.operation == Document.Operation.BuildFilterIndex)
            shownAtEnd ~= doc.mainView.itemsCount;
    });
    doc.applyViewFilter(gate);
    tickUntil(doc, pastPoll, () => doc.mainView.itemsCount == 2);
    waitIdle(doc);
    doc.dispatchEvents();
    assert(shownAtEnd.length == 0, "what is unpacked is filtered, more is to come");

    source.write(cast(string) all[first .. $].idup);
    source.end();
    tickUntil(doc, pastPoll, () => doc.state.loaded);
    assert(shownAtEnd.length == 0, "the load is over, the filter holds its last records");
    gate.open();
    tickUntil(doc, pastPoll, () => shownAtEnd.length != 0);
    waitIdle(doc);
    assert(shownAtEnd == [5], "ended once, with every row: " ~ shownAtEnd.to!string);
}

@("LogDocument: a search asked while the filter shows no row of a file being unpacked yet waits for the rows to come")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    StreamStatus[] told;
    auto source = new MemorySource(64);
    source.stream = false;
    source.filling = true;
    source.write("one\ntwo\n");
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("x")]));
    tickUntil(doc, pastPoll, () => doc.messageCount == 2);
    waitIdle(doc);
    doc.dispatchEvents();
    assert(doc.mainView.itemsCount == 0);
    size_t[] foundAtEnd;
    doc.events.subscribe((const OperationFinished e) {
        if (e.operation == Document.Operation.BuildSearchIndex)
            foundAtEnd ~= doc.searchView.itemsCount;
    });
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("four")])); // no row to search: no pass starts
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(foundAtEnd.length == 0, "more is to come");

    source.write("x three\nx four\n");
    source.end();
    tickUntil(doc, pastPoll, () => foundAtEnd.length != 0);
    waitIdle(doc);
    assert(foundAtEnd == [1], "ended once, with every row: " ~ foundAtEnd.to!string);
}

@("LogDocument: a search over a file being unpacked is cancelled between its passes")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;

    StreamStatus[] told;
    auto source = new MemorySource(64);
    source.stream = false;
    source.filling = true;
    source.write("x one\ntwo\n");
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();
    OperationFinished.Result[] ends;
    doc.events.subscribe((const OperationFinished e) {
        if (e.operation == Document.Operation.BuildSearchIndex)
            ends ~= e.result;
    });
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("x")]));
    tickUntil(doc, pastPoll, () => doc.searchView.itemsCount == 1);
    waitIdle(doc);
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex), "it runs till the file is unpacked");
    source.write("x three\n");
    source.end();
    tickUntil(doc, pastPoll, () => doc.state.loaded);
    waitIdle(doc);
    assert(ends == [OperationFinished.Result.Cancelled] && doc.searchView.itemsCount == 0);
}

@("LogDocument: a source that ended with a failure fails its load with it")
unittest
{
    StreamStatus[] told;
    auto source = new MemorySource(64);
    source.stream = false;
    source.filling = true;
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();
    OperationFinished[] loads;
    doc.events.subscribe((const OperationFinished e) {
        if (e.operation == Document.Operation.BuildOffsetIndex)
            loads ~= e;
    });
    source.write("one\n");
    tickUntil(doc, pastPoll, () => doc.messageCount == 1);
    source.failure = trText("the archive is damaged");
    source.end();
    tickUntil(doc, pastPoll, () => loads.length != 0);
    assert(loads.length == 1 && loads[0].result == OperationFinished.Result.Failed);
    assert(loads[0].error == trText("the archive is damaged") && doc.state.error == trText("the archive is damaged"));
}

@("LogDocument: the status of a stream is told from its start, receiving while bytes come and for the hold after")
unittest
{
    import std.conv : to;

    StreamStatus[] told;
    auto source = new MemorySource(64);
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();

    tickUntil(doc, pastPoll, () => told.length >= 1);
    assert(told == [StreamStatus(ByteSource.Link.online)], "online, nothing came: told too: " ~ told.to!string);

    source.write("one\n");
    tickUntil(doc, pastPoll, () => told[$ - 1].receiving);
    assert(told[$ - 1].receiving, told.to!string);
    const receivingAt = told.length;
    source.write("two\n");
    tickUntil(doc, pastPoll, () => doc.messageCount == 2);
    assert(told.length == receivingAt, "more bytes while receiving tell nothing new: " ~ told.to!string);

    tickUntil(doc, StreamReport.receivingHold + pastPoll, () => !told[$ - 1].receiving);
    assert(told[$ - 1] == StreamStatus(ByteSource.Link.online), "quiet after the hold: " ~ told.to!string);

    source.end();
    tickUntil(doc, pastPoll, () => told[$ - 1].ended);
    assert(told[$ - 1].ended && !told[$ - 1].failed, told.to!string);
}

@("LogDocument: the bytes a stream had when it was opened (a capture opened anew) are not receiving")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.conv : to;

    StreamStatus[] told;
    auto source = new MemorySource(64);
    source.write("one\ntwo\n");
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();
    tickUntil(doc, pastPoll, () => doc.messageCount == 2 && told.length >= 1);
    testNow += pastPoll;
    foreach (look; 0 .. 50) // what would be told wrongly comes with the next poll: some looks are enough
    {
        doc.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    assert(told.length >= 1 && !told[0].receiving, "nothing came since it was opened: " ~ told.to!string);
    foreach (status; told)
        assert(!status.receiving, told.to!string);
}

@("LogDocument: a stream whose spool can't be written is told failed")
unittest
{
    import std.conv : to;

    StreamStatus[] told;
    auto source = new MemorySource(64);
    auto doc = streamDocument(source, told);
    scope (exit)
        doc.destroy();
    tickUntil(doc, pastPoll, () => told.length >= 1);
    source.spoolLost = true;
    source.end();
    tickUntil(doc, pastPoll, () => told[$ - 1].failed);
    assert(told[$ - 1].failed && told[$ - 1].ended, told.to!string);
}

@("LogDocument: a stream with no record tells why: no server, then connected and silent, then none")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;

    StreamWait[] told;

    auto server = new LocalServer(false); // refused
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string, FormatChoice("text"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    doc.events.subscribe((const StreamWaitChanged e) { told ~= e.wait; });
    dispatchUntil(doc, () => told.length >= 1);
    assert(told == [StreamWait.connecting], told.to!string);
    assert(streamWaitOf(doc.state) == StreamWait.connecting);

    server.listen();
    auto client = server.accept();
    dispatchUntil(doc, () => told.length >= 2);
    assert(told == [StreamWait.connecting, StreamWait.waiting], told.to!string);

    send(client, "one\n");
    dispatchUntil(doc, () => told.length >= 3);
    assert(told[$ - 1] == StreamWait.none && doc.messageCount == 1, told.to!string);
}

@("LogDocument.state: what was told of the stream last, its status and why it waits")
unittest
{
    import log_core.tcp_transport : LocalServer;
    import std.conv : to;

    auto server = new LocalServer(false); // refused
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string, FormatChoice("text"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    assert(!doc.state.streamStatusTold, "nothing told before the first dispatch");
    StreamWait[] waits;
    StreamStatus[] statuses;
    doc.events.subscribe((const StreamWaitChanged e) { waits ~= e.wait; });
    doc.events.subscribe((const StreamStatusChanged e) { statuses ~= e.status; });
    dispatchUntil(doc, () => waits.length >= 1 && statuses.length >= 1);
    const state = doc.state;
    assert(state.streamWait == waits[$ - 1] && state.streamWait == StreamWait.connecting);
    assert(state.streamStatusTold && state.streamStatus == statuses[$ - 1]);
}

@("LogDocument: bytes with no whole record leave why a stream waits as it is, told once")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string, FormatChoice("access-log"), ChoiceOrigin.picked); // it waits for a whole line
    scope (exit)
        doc.destroy();
    StreamWait[] told;
    doc.events.subscribe((const StreamWaitChanged e) { told ~= e.wait; });
    auto client = server.accept();
    dispatchUntil(doc, () => told.length >= 1 && told[$ - 1] == StreamWait.waiting);
    const before = told.length;
    foreach (i; 0 .. 4)
    {
        send(client, "no end of line");
        foreach (_; 0 .. pastPoll.total!"msecs" / 10) // past a poll: a pass starts for the new bytes
        {
            doc.dispatchEvents();
            Thread.sleep(10.msecs);
        }
    }
    assert(told.length == before, "the wait flapped: " ~ told.to!string);
}

@("LogDocument: a stream opened anew by a format keeps what was captured, a file has nothing to keep")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string, FormatChoice("text"), ChoiceOrigin.picked);
    auto client = server.accept();
    send(client, "one\ntwo\n");
    client.close(); // the server sends once and goes: what it sent can't be had again
    dispatchUntil(doc, () => doc.messageCount == 2);

    auto anew = cast(LogDocument) doc.reopenedOver(FormatChoice("text"), ChoiceOrigin.picked);
    assert(anew !is null);
    doc.destroy(); // the one before lets the capture go, the new one holds it
    scope (exit)
        anew.destroy();
    waitIdle(anew);
    DocumentItem item;
    assert(anew.messageCount == 2 && anew.mainView.fetchItem(1, item) && item.message.payloadText.to!string == "two");

    const path = buildPath(tempDir(), "log_document_over_" ~ thisProcessID.to!string ~ ".log");
    write(path, "one\n");
    scope (exit)
        remove(path);
    auto file = new LogDocument(path);
    scope (exit)
        file.destroy();
    assert(file.reopenedOver(FormatChoice("text"), ChoiceOrigin.picked) is null, "a file is opened by its path");
}

@("LogDocument.reopenedOver: over the bytes of a file of an archive, not unpacked again")
unittest
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : textOf, zipOf;

    const folder = testFolder("log_document_archive");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf("a.log", textOf(1000)));
    auto doc = new LogDocument(archiveMemberPath(zip, "a.log"));
    dispatchUntil(doc, () => !doc._shared.state.filling);
    assert(doc._shared.data.length == textOf(1000).length, "unpacked");
    auto anew = cast(LogDocument) doc.reopenedOver(FormatChoice("text"), ChoiceOrigin.picked);
    assert(anew !is null, "the bytes unpacked are kept for it");
    assert(anew._shared !is null && anew._shared.data.ptr is doc._shared.data.ptr, "unpacked again");
    doc.destroy();
    anew.destroy();
}

@("LogDocument: a file of an archive whose bytes aren't those archived is loaded whole, told damaged")
unittest
{
    import std.algorithm.searching : count, countUntil;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : textOf, zipOf;

    const folder = testFolder("log_document_damaged");
    scope (exit)
        rmdirRecurse(folder);
    const text = textOf(200_000);
    auto bytes = zipOf(["a.log"], [text], false); // stored
    const at = cast(size_t) bytes.countUntil(text[0 .. 100]) + text.length - 1;
    bytes[at] = 'x'; // the last byte, of no end of line
    const zip = buildPath(folder, "a.zip");
    write(zip, bytes);
    auto doc = new LogDocument(archiveMemberPath(zip, "a.log"));
    scope (exit)
        doc.destroy();
    dispatchUntil(doc, () => doc.state.loaded || doc.state.doneFor);
    assert(doc.state.loaded && doc.state.error.empty && doc.state.damaged);
    assert(doc.messageCount == (cast(const(char)[]) text)[0 .. $ - 1].count('\n') + 1, "all its records");
}

@("LogDocument.reopenedOver: a stream read beside the document still held, both take what comes after")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string, FormatChoice("text"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    auto client = server.accept();
    scope (exit)
        client.close();
    send(client, "one\ntwo\n");
    dispatchUntil(doc, () => doc.messageCount == 2);

    auto anew = cast(LogDocument) doc.reopenedOver(FormatChoice("text"), ChoiceOrigin.picked);
    assert(anew !is null);
    scope (exit)
        anew.destroy();
    dispatchUntil(anew, () => anew.messageCount == 2);
    assert(anew.messageCount == 2, "the capture so far: " ~ anew.messageCount.to!string);

    send(client, "three\n");
    dispatchUntil(doc, () => doc.messageCount == 3);
    dispatchUntil(anew, () => anew.messageCount == 3);
    assert(doc.messageCount == 3, "the one before goes on: " ~ doc.messageCount.to!string);
    assert(anew.messageCount == 3, "the one beside it too: " ~ anew.messageCount.to!string);
    DocumentItem item;
    waitIdle(doc);
    waitIdle(anew);
    assert(doc.mainView.fetchItem(2, item) && item.message.payloadText.to!string == "three");
    assert(anew.mainView.fetchItem(2, item) && item.message.payloadText.to!string == "three");
}

@("LogDocument.reopenedOver: a file of an archive still unpacking, read beside the document still held, both whole")
unittest
{
    import std.conv : to;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : textOf, zipOf;

    const folder = testFolder("log_document_archive_beside");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    const text = textOf(8 << 20);
    size_t lines;
    foreach (b; text)
        lines += b == '\n';
    write(zip, zipOf("a.log", text));
    auto doc = new LogDocument(archiveMemberPath(zip, "a.log"));
    scope (exit)
        doc.destroy();
    assert(doc._shared.state.filling, "still unpacking: a bigger file");
    auto anew = cast(LogDocument) doc.reopenedOver(FormatChoice("text"), ChoiceOrigin.picked);
    assert(anew !is null, "the bytes unpacked are kept for it");
    scope (exit)
        anew.destroy();
    const whole = lines + 1; // the last line has no end
    foreach (_; 0 .. 5)
    {
        dispatchUntil(doc, () => doc.messageCount == whole);
        dispatchUntil(anew, () => anew.messageCount == whole);
    }
    assert(doc.messageCount == whole, "the one before: " ~ doc.messageCount.to!string ~ " of " ~ whole.to!string);
    assert(anew.messageCount == whole, "the one beside it: " ~ anew.messageCount.to!string ~ " of " ~ whole.to!string);
}

@("LogDocument: a gz is detected by the name of its log")
unittest
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import formats.dlt.testing_utils : buildDltMessage;
    import utils.anon_file : testFolder;
    import utils.archive.samples : gzipped;

    const folder = testFolder("log_document_gz");
    scope (exit)
        rmdirRecurse(folder);
    const gz = buildPath(folder, "trace.dlt.gz");
    write(gz, gzipped(buildDltMessage()));
    auto doc = new LogDocument(gz);
    scope (exit)
        doc.destroy();
    assert(doc.formatChoice.id == "dlt", doc.formatChoice.id);
}

@("LogDocument: a short log in a gz is told for good once it is unpacked: no more lines come")
unittest
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.samples : gzipped;

    const folder = testFolder("log_document_gz_short");
    scope (exit)
        rmdirRecurse(folder);
    const gz = buildPath(folder, "notes.log.gz");
    write(gz, gzipped(cast(const(ubyte)[]) "a note\nof two lines\n"));
    auto doc = new LogDocument(gz);
    scope (exit)
        doc.destroy();
    dispatchUntil(doc, () => !doc.knownFormat.guess && doc.messageCount == 2);
    assert(!doc.knownFormat.guess && doc.formatChoice.id == "text" && !doc.knownFormat.outdone);
}

@("LogDocument.detectedStreamFormat: by the bytes taken, whatever the stream is open as, none for a file")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    enum line = "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string, FormatChoice("text"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    assert(doc.detectedStreamFormat.id == "", "nothing to tell it by");
    auto client = server.accept();
    send(client, line);
    dispatchUntil(doc, () => doc.messageCount == 1);
    assert(doc.detectedStreamFormat.id == "logcat", doc.detectedStreamFormat.id);

    const path = buildPath(tempDir(), "log_document_detected_" ~ thisProcessID.to!string ~ ".log");
    write(path, line);
    scope (exit)
        remove(path);
    auto file = new LogDocument(path);
    scope (exit)
        file.destroy();
    assert(file.detectedStreamFormat.id == "", "a file is detected by its path");
}

@("LogDocument: first bytes that confirm the guessed format tell it, to be remembered")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string);
    scope (exit)
        doc.destroy();
    size_t replaced;
    doc.events.subscribe((const FormatReplaced e) { ++replaced; });
    auto client = server.accept();
    foreach (i; 0 .. enoughLines)
        send(client, "a line of plain text " ~ i.to!string ~ "\n");
    dispatchUntil(doc, () => replaced > 0);
    assert(replaced == 1 && !doc.knownFormat.guess, "told by its bytes: no longer a guess");
}

@("LogDocument: a stream of lines with columns is to be opened anew by their template")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string);
    scope (exit)
        doc.destroy();
    FormatChoice told;
    doc.events.subscribe((const ReopenWanted e) { told = e.told; });
    auto client = server.accept();
    string lines;
    foreach (i; 0 .. enoughLines)
        lines ~= "2026-01-01 10:00:00 INFO line " ~ i.to!string ~ "\n";
    send(client, lines);
    dispatchUntil(doc, () => told.isSet);
    assert(told.id == "custom-text" && told.lineTemplate.length, told.id);
}

@("LogDocument: the format of a file of a few lines is a guess, detected; of enough lines, or chosen, it is not")
unittest
{
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_too_short.log");
    scope (exit)
        remove(path);
    foreach (text, tentative; ["2026-01-01 10:00:00 INFO a\n": true, "a note\nof a few\nlines\n": true,
            "a note\n".replicate(2 * enoughLines): false])
    {
        write(path, text);
        auto doc = new LogDocument(path);
        scope (exit)
            doc.destroy();
        assert(doc.formatChoice.id == "text" && doc.knownFormat.guess == tentative && doc.knownFormat.detected, text);
        auto chosen = new LogDocument(path, FormatChoice("text"), ChoiceOrigin.picked);
        scope (exit)
            chosen.destroy();
        assert(!chosen.knownFormat.guess && !chosen.knownFormat.detected, "picked by hand: remembered");
        auto anew = new LogDocument(path, FormatChoice("text"), ChoiceOrigin.detected);
        scope (exit)
            anew.destroy();
        assert(anew.knownFormat.guess == tentative && anew.knownFormat.detected, "opened anew by a format detected: a guess as before");
    }
}

version (unittest)
{
    // What a document told of its format: how many times it was settled, and the better ones found
    private final class FormatNews
    {
        size_t settled;
        FormatChoice[] better;

        this(LogDocument doc)
        {
            doc.events.subscribe((const FormatReplaced e) { ++settled; });
            doc.events.subscribe((const BetterFormatFound e) { better ~= e.choice; });
        }
    }

    private enum string columnsLine = "2026-01-01 10:00:00 INFO [net] a line\n";
}

@("LogDocument: a growing file is detected again by enough lines, once, and grows on if its holder leaves it so")
unittest
{
    import core.time : hours;
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_recheck_grows.log");
    write(path, columnsLine);
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    auto news = new FormatNews(doc);
    pollAfter(doc, 1.hours);
    pollAfter(doc, 1.hours);
    assert(!news.better.length && !news.settled, "one line, however long");
    appendTo(path, columnsLine.replicate(2 * enoughLines));
    testNow += pastPoll;
    doc.dispatchEvents(); // published
    doc.dispatchEvents(); // delivered: the holder may open the log anew now, no pass it would wait for
    assert(news.better.length == 1 && news.better[0].id == "custom-text" && !news.settled);
    assert(doc.knownFormat.outdone && !doc.passRunning && doc.messageCount == 1);
    doc.dispatchEvents();
    waitIdle(doc);
    assert(doc.messageCount == 1 + 2 * enoughLines, "left as it is: the lines are read");
    appendTo(path, columnsLine);
    pollAfter(doc, pastPoll);
    pollAfter(doc, 1.hours);
    assert(doc.messageCount == 2 + 2 * enoughLines && news.better.length == 1 && doc.formatChoice.id == "text", "it grows on as it is");
    assert(doc.knownFormat.guess, "not to be remembered");
}

@("LogDocument: a quiet file of a few lines is offered its columns; opened anew by them, it is detected again by enough")
unittest
{
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_recheck_quiet.log");
    write(path, columnsLine);
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    auto news = new FormatNews(doc);
    appendTo(path, columnsLine.replicate(minLines));
    pollAfter(doc, pastPoll);
    assert(!news.better.length, "just come");
    pollAfter(doc, FormatRecheck.quiet);
    doc.dispatchEvents();
    assert(news.better.length == 1);

    auto anew = openWithTestClock(path, news.better[0], ChoiceOrigin.detected);
    scope (exit)
        anew.destroy();
    waitIdle(anew);
    assert(doc.isSameLog(anew) && anew.knownFormat.guess);
    auto later = new FormatNews(anew);
    appendTo(path, columnsLine.replicate(2 * enoughLines));
    pollAfter(anew, pastPoll);
    anew.dispatchEvents();
    assert(later.settled == 1 && !later.better.length && !anew.knownFormat.guess, "the same: for good");
}

@("LogDocument: a format chosen, or one with signs of its own, is not detected again")
unittest
{
    import core.time : hours;
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_recheck_chosen.log");
    scope (exit)
        remove(path);
    foreach (first, choice; ["one\n": FormatChoice("text"), "11-03 14:22:01.123  1234  1250 I Tag: text\n": FormatChoice.init])
    {
        write(path, first);
        auto doc = openWithTestClock(path, choice);
        scope (exit)
            doc.destroy();
        waitIdle(doc);
        assert(!doc.knownFormat.guess);
        auto news = new FormatNews(doc);
        appendTo(path, columnsLine.replicate(2 * enoughLines));
        pollAfter(doc, 1.hours);
        doc.dispatchEvents();
        assert(!news.better.length && !news.settled);
    }
}

@("LogDocument: custom text chosen for an empty file is offered its columns once it has the lines, chosen still")
unittest
{
    import core.time : hours;
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_custom_slow.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("custom-text"));
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    auto news = new FormatNews(doc);
    appendTo(path, columnsLine);
    pollAfter(doc, pastPoll);
    pollAfter(doc, 1.hours);
    waitIdle(doc);
    assert(doc.messageCount == 1 && !news.better.length, "shown meanwhile");
    assert(!doc.knownFormat.forGood, "its columns are to come");
    appendTo(path, columnsLine.replicate(minLines - 1));
    pollAfter(doc, pastPoll);
    doc.dispatchEvents();
    assert(news.better.length == 1 && news.better[0].id == "custom-text" && news.better[0].lineTemplate.length);
    assert(!doc.knownFormat.detected && !doc.knownFormat.guess, "chosen, as it was");
    assert(doc.knownFormat.outdone, "shown with no columns");
    assert(!doc.knownFormat.forGood);
}

@("LogDocument: custom text chosen for an empty file is not told for good by lines with no columns, nor with columns to be opened anew by")
unittest
{
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_custom_unconfirmed.log");
    scope (exit)
        remove(path);
    // Opened next, the notes are plain text, and the columns are those of the lines: another kind of logs either way
    foreach (line; ["a note\n", columnsLine])
    {
        write(path, "");
        auto doc = openWithTestClock(path, FormatChoice("custom-text"));
        scope (exit)
            doc.destroy();
        waitIdle(doc);
        size_t wanted;
        doc.events.subscribe((const ReopenWanted e) { ++wanted; });
        const lines = line.replicate(LogDocument.detectBytes / line.length + 1); // enough to tell at once
        appendTo(path, lines);
        pollAfter(doc, pastPoll);
        doc.dispatchEvents();
        assert(wanted == (line == columnsLine), line);
        assert(!doc.knownFormat.guess && !doc.knownFormat.outdone && !doc.knownFormat.forGood, line);
    }
}

@("LogDocument: custom text detected before the file was emptied is a guess, not a format chosen to be confirmed")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_custom_emptied.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("custom-text"), ChoiceOrigin.detected);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    assert(doc.knownFormat.guess && doc.knownFormat.detected);
}

@("LogDocument: a format chosen for an empty file is told for good once its first bytes confirm it")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_chosen_confirmed.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("dlt"));
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    assert(!doc.knownFormat.forGood);
    appendTo(path, cast(string) testDlt(20));
    pollAfter(doc, pastPoll);
    pollAfter(doc, LogDocument.detectWait);
    assert(doc.knownFormat.forGood);
}

@("LogDocument: custom text chosen for a short log is chosen for good, its columns only by enough lines")
unittest
{
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_custom_short.log");
    scope (exit)
        remove(path);
    enum first = "2026-01-01 10:00:00 INFO [net] link: up\n";
    // Picked now, or remembered so with no columns
    foreach (origin; [ChoiceOrigin.picked, ChoiceOrigin.given])
    {
        write(path, first.replicate(minLines));
        auto doc = openWithTestClock(path, FormatChoice("custom-text"), origin);
        scope (exit)
            doc.destroy();
        waitIdle(doc);
        assert(doc.formatChoice.lineTemplate.length && doc.knownFormat.columnsGuess && !doc.knownFormat.detected && !doc.knownFormat.guess);
        auto news = new FormatNews(doc);
        appendTo(path, columnsLine.replicate(2 * enoughLines));
        pollAfter(doc, pastPoll);
        doc.dispatchEvents();
        assert(news.better.length == 1 && news.better[0].id == "custom-text" && doc.knownFormat.outdone && doc.knownFormat.columnsGuess);
        assert(news.better[0].lineTemplate != doc.formatChoice.lineTemplate);
    }

    // Closed before the file is written again: Windows lets nobody write a file a document holds
    FormatChoice remembered;
    write(path, columnsLine.replicate(minLines));
    {
        auto same = openWithTestClock(path, FormatChoice("custom-text"), ChoiceOrigin.picked);
        scope (exit)
            same.destroy();
        waitIdle(same);
        auto settled = new FormatNews(same);
        appendTo(path, columnsLine.replicate(2 * enoughLines));
        pollAfter(same, pastPoll);
        same.dispatchEvents();
        assert(settled.settled == 1 && !settled.better.length && !same.knownFormat.columnsGuess && !same.knownFormat.detected);
        remembered = same.formatChoice;
    }

    // Its columns remembered (with an anchor, or told by enough lines): not told anew
    write(path, first.replicate(minLines));
    auto known = openWithTestClock(path, remembered);
    scope (exit)
        known.destroy();
    assert(!known.knownFormat.columnsGuess && !known.knownFormat.detected);
    assert(known.knownFormat.forGood);
}

@("LogDocument: a slow stream is offered its columns once it has the lines, over the same capture")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.array : replicate;
    import std.conv : to;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string);
    scope (exit)
        doc.destroy();
    auto news = new FormatNews(doc);
    auto client = server.accept();
    send(client, columnsLine);
    dispatchUntil(doc, () => doc.messageCount == 1);
    assert(doc.formatChoice.id == "text" && doc.knownFormat.guess && !news.settled, "by one line: no more than a guess");
    send(client, columnsLine.replicate(2 * enoughLines));
    dispatchUntil(doc, () => news.better.length > 0);
    auto anew = cast(LogDocument) doc.reopenedOver(news.better[0], ChoiceOrigin.detected);
    scope (exit)
        anew.destroy();
    assert(doc.isSameLog(anew));
    dispatchUntil(anew, () => anew.messageCount == 1 + 2 * enoughLines);
    send(client, columnsLine); // brought by the same capture
    dispatchUntil(anew, () => anew.messageCount == 2 + 2 * enoughLines);
    assert(!anew.knownFormat.guess && anew.knownFormat.detected);
}

@("LogDocument: a file emptied and opened anew by its format takes it for a guess when its first bytes confirm it")
unittest
{
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_recheck_emptied.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("text"), ChoiceOrigin.detected);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    auto news = new FormatNews(doc);
    appendTo(path, columnsLine);
    pollAfter(doc, pastPoll);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(doc.knownFormat.guess && !news.settled);
    appendTo(path, columnsLine.replicate(2 * enoughLines));
    pollAfter(doc, pastPoll);
    doc.dispatchEvents();
    assert(news.better.length == 1);
}

@("LogDocument.isSameLog: a file that begins alike and has no fewer bytes; not another at the path")
unittest
{
    import std.file : remove, rename, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_same.log"), moved = path ~ ".1";
    write(path, "one\ntwo\n");
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    foreach (content, same; ["one\ntwo\nthree\n": true, "one\n": false, "one\nTWO\nthree\n": false])
    {
        write(moved, content);
        scope (exit)
            remove(moved);
        auto other = new LogDocument(moved);
        scope (exit)
            other.destroy();
        assert(doc.isSameLog(other) == same, content);
    }
}

@("LogDocument: the format of a stream with no byte yet is a guess, not one to remember")
unittest
{
    import log_core.tcp_transport : LocalServer, send;
    import std.conv : to;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto doc = new LogDocument("tcp://127.0.0.1:" ~ server.port.to!string);
    scope (exit)
        doc.destroy();
    assert(doc.knownFormat.guess, "told by nothing yet");
    auto client = server.accept();
    foreach (i; 0 .. enoughLines)
        send(client, "a line of plain text " ~ i.to!string ~ "\n");
    dispatchUntil(doc, () => doc.messageCount == enoughLines);
    assert(!doc.knownFormat.guess, "its first bytes told");
}

@("LogDocument: a file is complete once it is loaded, a line cut by its end doesn't change that")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    import std.conv : to;
    import std.process : thisProcessID;
    const path = buildPath(tempDir(), "log_document_complete_file_" ~ thisProcessID.to!string ~ ".log");
    write(path, "one\ntwo\n");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);
    assert(doc.state.complete, "no bytes are on their way, all of them are split");

    appendTo(path, "th");
    pollAfter(doc, pastPoll);
    assert(doc.messageCount == 3 && doc.state.complete, "the cut line is shown so far");
    appendTo(path, "ree\n");
    pollAfter(doc, pastPoll);
    assert(doc.messageCount == 3 && doc.state.complete);
}

@("LogDocument: a source with bytes on their way is not complete until it ends, then its cut line is let out")
unittest
{
    import formats.access_log : AccessLogFormat; // its cut line waits

    auto source = new MemorySource(1024);
    source.write("one\ntw");
    auto doc = new LogDocument(source, new AccessLogFormat(AccessLogFormat.Variant.init));
    waitIdle(doc);
    assert(doc.messageCount == 1);
    assert(!doc.state.complete && doc.state.indexed && doc.state.expectsMore);

    source.end();
    assert(!doc.state.complete && !doc.state.indexed, "ended: the cut line is not let out yet");
    waitIdle(doc);
    assert(doc.messageCount == 2 && doc.state.complete);
}

@("LogDocument: a file made shorter is told truncated, once")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.stdio : File;

    const path = buildPath(tempDir(), "log_document_truncated.log");
    write(path, "one\ntwo\n");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    size_t truncated;
    doc.events.subscribe((const ReopenWanted e) {
        assert(e.why == ReopenWanted.Why.truncated);
        ++truncated;
    });
    waitIdle(doc);

    // A rotation by copying empties it; not by std.file.write, which opens it shared with no
    // one and Windows refuses while it is open here
    File(path, "wb");
    pollAfter(doc, pastPoll);
    pollAfter(doc, pastPoll);
    doc.dispatchEvents();
    assert(truncated == 1);
}

@("LogDocument: a file empty when opened is to be opened anew by the format its first bytes tell")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty_then_dlt.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);
    assert(doc.format.info.id != "dlt", "detected by its name: a text log");

    size_t wanted;
    FormatChoice told;
    const guess = doc.formatChoice;
    doc.events.subscribe((const ReopenWanted e) {
        assert(e.why == ReopenWanted.Why.formatTold);
        told = e.told;
        ++wanted;
    });
    const bytes = testDlt(20);
    assert(bytes.length < LogDocument.detectBytes, "fewer bytes than are enough to tell at once");
    appendTo(path, cast(string) bytes);
    pollAfter(doc, pastPoll); // the first bytes: waited for a while, more may come
    assert(wanted == 0 && doc.messageCount == 0, "not split by the format its name told");
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 1);
    assert(told.id == "dlt", "the choice it is opened anew by");
    assert(doc.formatChoice == guess, "this document goes on as it is: its holder sees the format change");
    assert(doc.knownFormat.guess, "still a guess till it is opened anew: not to be remembered, if that fails too");
    assert(doc.messageCount == 0, "nothing built meanwhile");
}

@("LogDocument: a filter asked while the first bytes are told waits for the pass that splits them")
unittest
{
    import std.algorithm : canFind, filter;
    import std.array : array;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_filter_while_detected.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    appendTo(path, "one\ntwo\nthree\n");
    pollAfter(doc, pastPoll); // the first bytes: waited for a while, more may come
    assert(doc.messageCount == 0, "not split yet");

    doc.applyViewFilter(new ConstFilter(true));
    doc.dispatchEvents();
    assert(!finished.canFind!(e => e.operation == Document.Operation.BuildFilterIndex),
        "nothing built yet: not told over an empty view");

    pollAfter(doc, LogDocument.detectWait); // told, or given up: split by the pass after
    dispatchUntil(doc, () => finished.canFind!(e => e.operation == Document.Operation.BuildFilterIndex));
    const ends = finished.filter!(e => e.operation == Document.Operation.BuildFilterIndex).array;
    assert(ends.length == 1 && ends[0].result == OperationFinished.Result.Completed);
    assert(doc.messageCount == 3 && doc.mainView.itemsCount == 3, "told once the view is built");
}

@("LogDocument: a filter asked while the first bytes are told ends as it is when they tell another format")
unittest
{
    import std.algorithm : canFind, filter;
    import std.array : array;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_filter_then_reopened.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) { ++wanted; });
    appendTo(path, cast(string) testDlt(20));
    pollAfter(doc, pastPoll);

    doc.applyViewFilter(new ConstFilter(true));
    doc.dispatchEvents();
    assert(!finished.canFind!(e => e.operation == Document.Operation.BuildFilterIndex), "waits for the bytes");

    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 1);
    const ends = finished.filter!(e => e.operation == Document.Operation.BuildFilterIndex).array;
    assert(ends.length == 1 && ends[0].result == OperationFinished.Result.Completed,
        "no pass comes: ended as it is, not left building");
}

@("LogDocument: a filter waiting for the first bytes is cancelled at once, the pass after doesn't end it")
unittest
{
    import std.algorithm : canFind, filter;
    import std.array : array;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_filter_cancelled_while_detected.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    appendTo(path, "one\ntwo\nthree\n");
    pollAfter(doc, pastPoll);
    doc.applyViewFilter(new ConstFilter(true));
    doc.dispatchEvents();

    assert(doc.requestCancel(Document.Operation.BuildFilterIndex));
    doc.dispatchEvents();
    auto ends = finished.filter!(e => e.operation == Document.Operation.BuildFilterIndex).array;
    assert(ends.length == 1 && ends[0].result == OperationFinished.Result.Cancelled, "no pass to wait for");

    pollAfter(doc, LogDocument.detectWait); // the bytes are split by the pass after
    dispatchUntil(doc, () => doc.messageCount == 3 && !doc.passRunning);
    doc.dispatchEvents();
    ends = finished.filter!(e => e.operation == Document.Operation.BuildFilterIndex).array;
    assert(ends.length == 1, "told once, as the user asked");
}

@("LogDocument: a filter waiting for the first bytes fails when the source is lost meanwhile")
unittest
{
    import std.algorithm : canFind, filter;
    import std.array : array;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_filter_lost_while_detected.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    appendTo(path, "one\ntwo\nthree\n");
    pollAfter(doc, pastPoll);
    doc.applyViewFilter(new ConstFilter(true));
    doc.dispatchEvents();

    doc.giveUp(); // lost from now on, as a file whose disk is gone
    doc.dispatchEvents();
    const ends = finished.filter!(e => e.operation == Document.Operation.BuildFilterIndex).array;
    assert(ends.length == 1 && ends[0].result == OperationFinished.Result.Failed,
        "no pass comes: not left building");
    assert(doc.state.sourceLost && doc.state.error.empty, "lost, not failed");
}

@("LogDocument: a slow stream of DLT without storage header is told by its first message")
unittest
{
    import formats.dlt.format : DltDetector;
    import formats.dlt.testing_utils : BuildV1;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty_then_headerless_dlt.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);

    FormatChoice told;
    doc.events.subscribe((const ReopenWanted e) { told = e.told; });
    BuildV1 one;
    one.storage = false;
    appendTo(path, cast(string) one.bytes());
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(told == FormatChoice("dlt", DltDetector.Variant.noStorageHeader));
}

@("LogDocument: a stream whose first bytes tell no format yet is detected again as more come")
unittest
{
    import formats.dlt.format : DltDetector;
    import formats.dlt.testing_utils : BuildV1;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_cut_then_headerless_dlt.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);

    size_t wanted;
    FormatChoice told;
    doc.events.subscribe((const ReopenWanted e) {
        told = e.told;
        ++wanted;
    });
    BuildV1 one;
    one.storage = false;
    const bytes = one.bytes();
    appendTo(path, cast(string) bytes[0 .. $ - 1]); // a slow serial port: the first message is cut
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 0, "no format in them yet");

    appendTo(path, cast(string) bytes[$ - 1 .. $]);
    pollAfter(doc, LogDocument.pollInterval);
    doc.dispatchEvents();
    assert(wanted == 1 && told == FormatChoice("dlt", DltDetector.Variant.noStorageHeader));
}

@("LogDocument: a stream whose first bytes tell no format gives up when they stop coming")
unittest
{
    import formats.dlt.testing_utils : BuildV1;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_cut_and_stalled.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path);
    waitIdle(doc);
    const guess = doc.formatChoice;

    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) { ++wanted; });
    BuildV1 one;
    one.storage = false;
    const bytes = one.bytes();
    appendTo(path, cast(string) bytes[0 .. $ - 1]);
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait); // tried: nothing reads them
    pollAfter(doc, LogDocument.detectWait); // nothing more came: given up
    appendTo(path, cast(string) bytes[$ - 1 .. $]);
    pollAfter(doc, LogDocument.pollInterval);
    doc.dispatchEvents();
    assert(wanted == 0 && doc.formatChoice == guess, "the format by its name stays, not detected again");
}

@("LogDocument: a format picked by hand splits the first bytes at once, even when no format reads them")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_noise_by_hand.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("logcat"), ChoiceOrigin.picked);
    waitIdle(doc);

    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) { ++wanted; });
    appendTo(path, "\x01\x00abc\n\x01\x00def\n"); // binary noise: no format reads it
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 0 && doc.messageCount == 2, "split by the format the user picked");
}

@("LogDocument: a format picked by hand for a file empty when opened gets its variant by its first bytes")
unittest
{
    import formats.dlt.format : DltDetector;
    import formats.dlt.testing_utils : BuildV1;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty_dlt_by_hand.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("dlt"), ChoiceOrigin.picked);
    waitIdle(doc);
    assert(doc.formatChoice == FormatChoice("dlt", DltDetector.Variant.storageHeader), "no byte tells another yet");

    FormatChoice told;
    doc.events.subscribe((const ReopenWanted e) { told = e.told; });
    BuildV1 one;
    one.storage = false;
    appendTo(path, cast(string) one.bytes());
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(told == FormatChoice("dlt", DltDetector.Variant.noStorageHeader), "the format the user picked, its variant by the bytes");
}

@("LogDocument: a format remembered for a source empty when opened gets its variant by its first bytes")
unittest
{
    import formats.dlt.format : DltDetector;
    import formats.dlt.testing_utils : BuildV1;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty_dlt_remembered.log");
    write(path, "");
    scope (exit)
        remove(path);
    // As the recent list keeps it: picked by hand once, before any byte told its variant
    auto doc = openWithTestClock(path, FormatChoice("dlt", DltDetector.Variant.storageHeader));
    waitIdle(doc);

    FormatChoice told;
    doc.events.subscribe((const ReopenWanted e) { told = e.told; });
    BuildV1 one;
    one.storage = false;
    appendTo(path, cast(string) one.bytes());
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(told == FormatChoice("dlt", DltDetector.Variant.noStorageHeader));
}

@("LogDocument: a format whose creation reads the head is opened anew by first bytes that confirm it, its descriptions kept")
unittest
{
    import formats.net.testing_utils : ethernet, etherIpv4, ipv4, protoUdp, udp;
    import formats.pcap.format : PcapDetector, PcapField;
    import formats.pcap.testing_utils : enhancedPacket, interfaceDescription, sectionHeader;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty_pcapng.pcapng");
    write(path, "");
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("log_document_empty_pcapng.xml");
    scope (exit)
        remove(fibexPath);
    // Interface 1 of another link than interface 0: its frames are read only by the table of the head
    const frame = ethernet(etherIpv4, ipv4(protoUdp, [10, 0, 0, 1], [10, 0, 0, 2], udp(30_501, 30_502, [1])));
    const head = sectionHeader() ~ interfaceDescription(113) ~ interfaceDescription(1) ~ enhancedPacket(frame, 1, 1);
    auto chosen = FormatChoice("pcap", new PcapDetector().detect(path, head).variant);
    chosen.descriptions = fibexPath; // still read while the first bytes come
    auto doc = openWithTestClock(path, chosen);
    scope (exit)
        doc.destroy();
    waitIdle(doc);

    FormatChoice told;
    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) {
        assert(e.why == ReopenWanted.Why.formatTold);
        told = e.told;
        ++wanted;
    });
    appendTo(path, cast(string) head);
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 1 && told == chosen, "the same choice, its descriptions too");

    auto reopened = new LogDocument(path, told);
    scope (exit)
        reopened.destroy();
    waitIdle(reopened);
    DocumentItem item;
    assert(reopened.mainView.fetchItem(0, item) && item._message.text(PcapField.Protocol) == "UDP"w,
        "interface 1 by its own link");
}

@("LogDocument: a format remembered with its variant stays so when its first bytes are of another format")
unittest
{
    import formats.dlt.format : DltDetector;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty_dlt_banner.log");
    write(path, "");
    scope (exit)
        remove(path);
    const remembered = FormatChoice("dlt", DltDetector.Variant.noStorageHeader);
    auto doc = openWithTestClock(path, remembered);
    waitIdle(doc);

    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) { ++wanted; });
    appendTo(path, "Booting the ECU\nversion 1.2\n"); // a banner before the DLT
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 0 && doc.formatChoice == remembered, "the variant remembered, not the first one");
}

@("LogDocument: a format picked by hand that its first bytes don't show stays as it was picked")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty_logcat_by_hand.log");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("logcat"), ChoiceOrigin.picked);
    waitIdle(doc);
    const picked = doc.formatChoice;

    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) { ++wanted; });
    appendTo(path, "just notes\nnothing else\n");
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 0 && doc.formatChoice == picked, "never another format than the user's");
    assert(doc.messageCount > 0, "split by it, not waited for: the bytes are of a format, another one");
}

@("LogDocument: a new search cancels the running one and replaces it")
unittest
{
    import std.algorithm : canFind, filter;
    import std.array : array;
    import std.file : remove;

    enum messageCount = 200_000;
    auto path = writeTestDlt("dlt_document_restart.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    string[] log;
    doc.events.subscribe((const OperationStarted e) {
        import std.conv : to;
        log ~= e.operation.to!string ~ " started";
    });
    doc.events.subscribe((const OperationFinished e) {
        import std.conv : to;
        log ~= e.operation.to!string ~ " " ~ e.result.to!string;
    });
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc); // the pass of the load ended: its time summary built

    auto first = new GateFilter(1000); // the first search is held in the first part of the file
    scope (exit)
        first.open();
    doc.applySearchFilter(first);
    dispatchUntil(doc, () => first.reached);
    assert(first.reached, "the first search runs");
    doc.applySearchFilter(new ConstFilter(true)); // cancels it and waits for its Finished
    first.open();

    auto searches() => log.filter!(l => l.canFind("BuildSearchIndex")).array;
    dispatchUntil(doc, () => searches.length == 4);
    assert(searches == ["BuildSearchIndex started", "BuildSearchIndex Cancelled",
            "BuildSearchIndex started", "BuildSearchIndex Completed"]);
    assert(doc.searchView.itemsCount == messageCount, "the result must be the latest search's");
}

@("LogDocument.filterAnew: the views anew in one request with the anchors, filtered as asked and searched no more; nothing to do, nothing runs")
unittest
{
    import std.algorithm : canFind, count;
    import std.conv : to;
    import std.file : remove;

    auto path = writeTestDlt("dlt_document_filter_anew.dlt", 1000);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    string[] log;
    doc.events.subscribe((const OperationStarted e) { log ~= e.operation.to!string ~ " started"; });
    doc.events.subscribe((const OperationFinished e) { log ~= e.operation.to!string ~ " " ~ e.result.to!string; });
    dispatchUntil(doc, () => views.mainReady);

    log = null;
    assert(!doc.filterAnew(null, null), "the main view is not built anew");
    doc.dispatchEvents();
    assert(log.length == 0 && !doc.passRunning, "neither filtered nor searched, no anchor: " ~ log.to!string);

    assert(!doc.filterAnew(null, [5]));
    dispatchUntil(doc, () => !doc.passRunning && doc.searchView.itemsCount == 1);
    assert(log.length == 0 && doc.searchView.itemsCount == 1, "a new anchor listed with no operation told: " ~ log.to!string);
    assert(!doc.filterAnew(null, [5]) && !doc.passRunning, "the anchors it has: nothing runs");

    doc.applySearchFilter(new ConstFilter(true));
    dispatchUntil(doc, () => log.canFind("BuildSearchIndex Completed"));
    log = null;
    assert(!doc.filterAnew(null, [7]));
    dispatchUntil(doc, () => log.canFind("BuildSearchIndex Completed"));
    assert(doc.searchFilter is null && !log.canFind("BuildFilterIndex started"), "the search goes alone: " ~ log.to!string);
    assert(log.count("BuildSearchIndex started") == 1, "the search of before isn't run again first: " ~ log.to!string);
    assert(doc.searchView.itemsCount == 2, "the anchors listed");

    doc.applyViewFilter(new ConstFilter(false)); // hides every record but the anchored
    doc.applySearchFilter(new ConstFilter(true));
    dispatchUntil(doc, () => !doc.passRunning && log.canFind("BuildFilterIndex Completed"));
    assert(doc.mainView.itemsCount == 2);
    log = null;
    assert(doc.filterAnew(null, null), "the filter of before goes");
    dispatchUntil(doc, () => log.canFind("BuildFilterIndex Completed") && !doc.passRunning);
    assert(doc.searchFilter is null, "the search is not repeated over the view filtered anew");
    assert(!log.canFind("BuildSearchIndex started"), "the filter lists the anchors: no search told: " ~ log.to!string);
    assert(doc.searchView.itemsCount == 2);
    assert(doc.mainView.itemsCount == 1000);
}

@("LogDocument.filterAnew: anchors that don't fit list nothing anew")
unittest
{
    import std.file : remove;

    auto path = writeTestDlt("dlt_document_filter_anew_full.dlt", 100);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    size_t[] full;
    foreach (i; 0 .. Anchors.MaxAnchors)
        full ~= i;
    doc.importAnchors(full);
    dispatchUntil(doc, () => !doc.passRunning);
    assert(!doc.filterAnew(null, [50, 60]));
    assert(!doc.passRunning && doc.exportAnchors.length == Anchors.MaxAnchors, "full: none added, nothing runs");
}

@("LogDocument.filterAnew: a search cancelled, or a filter, left its view stopped: built anew")
unittest
{
    import std.algorithm : canFind;
    import std.conv : to;
    import std.file : remove;

    auto path = writeTestDlt("dlt_document_filter_anew_stopped.dlt", 2000);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    string[] log;
    doc.events.subscribe((const OperationStarted e) { log ~= e.operation.to!string ~ " started"; });
    doc.events.subscribe((const OperationFinished e) { log ~= e.operation.to!string ~ " " ~ e.result.to!string; });
    dispatchUntil(doc, () => views.mainReady);
    doc.importAnchors([3]);
    dispatchUntil(doc, () => !doc.passRunning);

    // Each pass is held at its gate till the cancel is asked: it can't end before
    auto search = new GateFilter(1000);
    doc.applySearchFilter(search);
    dispatchUntil(doc, () => search.reached);
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex));
    search.open();
    dispatchUntil(doc, () => log.canFind("BuildSearchIndex Cancelled") && !doc.passRunning);
    assert(doc.searchFilter is null && doc.searchView.itemsCount == 0, "cancelled: nothing listed");
    assert(doc.stoppedSearch is search, "its query is told while the view says it was cancelled");
    log = null;
    assert(!doc.filterAnew(null, null));
    dispatchUntil(doc, () => !doc.passRunning && doc.searchView.itemsCount == 1);
    assert(doc.stoppedSearch is null);
    assert(doc.searchView.itemsCount == 1, "listed anew, the anchor");
    assert(!log.canFind("BuildSearchIndex started"), "it only grows: no search told: " ~ log.to!string);

    auto filter = new GateFilter(1000);
    doc.applyViewFilter(filter);
    dispatchUntil(doc, () => filter.reached);
    assert(doc.requestCancel(Document.Operation.BuildFilterIndex));
    filter.open();
    dispatchUntil(doc, () => log.canFind("BuildFilterIndex Cancelled") && !doc.passRunning);
    log = null;
    assert(doc.filterAnew(null, null), "built anew");
    dispatchUntil(doc, () => log.canFind("BuildFilterIndex Completed") && !doc.passRunning);
    assert(doc.mainView.itemsCount == 2000);
}

@("LogDocument: requestCancel stops a running search")
unittest
{
    import std.file : remove;

    auto path = writeTestDlt("dlt_document_cancel.dlt", 200_000);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc); // the pass of the load ended: its time summary built
    finished = null;

    doc.applySearchFilter(new ConstFilter(true));
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex), "a running search must be cancellable");

    dispatchUntil(doc, () => finished.length > 0);

    assert(finished.length == 1);
    assert(finished[0].operation == Document.Operation.BuildSearchIndex);
    assert(finished[0].result == OperationFinished.Result.Cancelled,
        "search must stop at the next batch, not complete");
    assert(views.search == Views.State.NotReady, "cancelled search leaves the view not ready");
    assert(views.mainReady, "main view is not affected");
    assert(!doc.requestCancel(Document.Operation.BuildSearchIndex), "nothing left to cancel");
}

@("LogDocument: requestCancel drops pending requests but not the file load")
unittest
{
    import std.file : remove;

    enum messageCount = 2000;
    auto path = writeTestDlt("dlt_document_cancel_pending.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    Document.Operation[] started;
    OperationFinished[] finished;
    doc.events.subscribe((const OperationStarted e) { started ~= e.operation; });
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });

    doc.applySearchFilter(new ConstFilter(true)); // waits for the pass that loads to stop
    assert(!doc.requestCancel(Document.Operation.BuildSearchIndex), "loading the file is not cancellable");

    dispatchUntil(doc, () => finished.length > 0);
    // A pending search would start when the pass ends (passFinished); its
    // Started is delivered by the next dispatch
    doc.dispatchEvents();

    assert(finished.length == 1 && finished[0].result == OperationFinished.Result.Completed,
        "the load must complete");
    assert(started == [Document.Operation.BuildOffsetIndex], "the pending search must be dropped");
    assert(views.mainReady && doc.mainView.itemsCount == messageCount);
}

@("LogDocument: a null filter clears the result instead of crashing")
unittest
{
    import std.file : remove;

    enum messageCount = 2000;
    auto path = writeTestDlt("dlt_document_reset.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    dispatchUntil(doc, () => finished.length == 1); // file loaded

    doc.applySearchFilter(new ConstFilter(true));
    dispatchUntil(doc, () => finished.length == 2);
    assert(doc.searchView.itemsCount == messageCount);

    // Before the fix the worker called matches() on a null filter and crashed
    doc.applySearchFilter(null);
    dispatchUntil(doc, () => finished.length == 3);
    assert(finished[2].operation == Document.Operation.BuildSearchIndex);
    assert(finished[2].result == OperationFinished.Result.Completed);
    assert(views.searchReady && doc.searchView.itemsCount == 0, "search result must be empty");

    doc.applyViewFilter(ecuFilter("ECU2")); // hides every message
    dispatchUntil(doc, () => finished.length == 4);
    assert(doc.mainView.itemsCount == 0);

    doc.applyViewFilter(null);
    dispatchUntil(doc, () => finished.length == 5);
    assert(finished[4].operation == Document.Operation.BuildFilterIndex);
    assert(finished[4].result == OperationFinished.Result.Completed);
    assert(views.mainReady);
    assert(doc.mainView.itemsCount == messageCount, "all messages are visible");
}

@("LogDocument: applyViewFilter filters the main view")
unittest
{
    import std.file : remove;

    enum messageCount = 2000;
    auto path = writeTestDlt("dlt_document_view_filter.dlt", messageCount);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    size_t finished;
    doc.events.subscribe((const OperationFinished e) { ++finished; });
    dispatchUntil(doc, () => finished == 1);

    DocumentItem item;

    doc.applyViewFilter(ecuFilter("ECU1"));
    dispatchUntil(doc, () => finished == 2);
    assert(doc.mainView.itemsCount == messageCount, "every message has ECU1");
    assert(doc.mainView.fetchItem(messageCount - 1, item) && item.realIndex == messageCount - 1);
    assert(!doc.mainView.fetchItem(messageCount, item), "position past the filtered view");

    doc.applyViewFilter(ecuFilter("ECU2"));
    dispatchUntil(doc, () => finished == 3);
    assert(views.mainReady, "a built filter is applied to the view");
    assert(doc.mainView.itemsCount == 0, "no message has ECU2");
    assert(!doc.mainView.fetchItem(0, item));

    // From a view that shows nothing: the reset shows every message again
    doc.applyViewFilter(null);
    dispatchUntil(doc, () => finished == 4);
    assert(doc.mainView.itemsCount == messageCount, "the unfiltered view");
}

@("LogDocument: an ECU ID padded with spaces is found by its trimmed value")
unittest
{
    import std.file : remove;

    enum messageCount = 100;
    // Real logs pad short IDs with a space instead of '\0', e.g. "CU7 "
    auto path = writeTestDlt("dlt_document_ecu_padding.dlt", messageCount, "CU7 ");
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    size_t finished;
    doc.events.subscribe((const OperationFinished e) { ++finished; });
    dispatchUntil(doc, () => finished == 1);

    DocumentItem item;
    assert(doc.mainView.fetchItem(0, item));
    assert(item._message.ecuId == "CU7"w, "the padding must not be part of the ID");

    doc.applyViewFilter(ecuFilter("CU7"));
    dispatchUntil(doc, () => finished == 2);
    assert(doc.mainView.itemsCount == messageCount, "typing the visible ID must find the messages");
}

version (unittest)
{
    /// Opens a test document and waits until it is loaded, and the pass of the load, its time summary built, ended: a request then
    /// starts at once
    private LogDocument openLoaded(string name, size_t messageCount, out string path)
    {
        path = writeTestDlt(name, messageCount);
        auto doc = new LogDocument(path);
        auto views = new Views(doc);
        dispatchUntil(doc, () => views.mainReady);
        waitIdle(doc);
        return doc;
    }

    /// Runs a filter/search request and waits until the document is idle:
    /// a filter may be followed by the search it repeats
    private void runAndWait(LogDocument doc, void delegate() request, string file = __FILE__, size_t line = __LINE__)
    {
        request();
        waitIdle(doc, file, line);
    }

    /// Waits until no pass runs and the end of its operations was told
    private void waitIdle(LogDocument doc, string file = __FILE__, size_t line = __LINE__)
    {
        dispatchUntil(doc, () => !doc.passRunning, file, line);
        // The end of a pass is told by the document: delivered by the next
        // dispatch, where a pass that goes on may start
        doc.dispatchEvents();
        dispatchUntil(doc, () => !doc.passRunning, file, line);
        doc.dispatchEvents();
    }

    /// Operations started since recordStarted()
    private final class StartedLog
    {
        Document.Operation[] operations;
    }

    private StartedLog recordStarted(LogDocument doc)
    {
        auto log = new StartedLog;
        doc.events.subscribe((const OperationStarted e) { log.operations ~= e.operation; });
        return log;
    }

    private size_t[] realIndexes(DocumentView view)
    {
        size_t[] result;
        DocumentItem item;
        foreach (i; 0 .. view.itemsCount)
        {
            assert(view.fetchItem(i, item));
            result ~= item.realIndex;
        }
        return result;
    }
}

@("LogDocument anchors: listed in the empty search view and marked in rows")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_anchors.dlt", 100, path);
    scope (exit)
        remove(path);

    assert(doc.searchView.itemsCount == 0);
    assert(doc.setAnchor(10, true) && doc.setAnchor(5, true));
    assert(realIndexes(doc.searchView) == [5, 10], "anchors are listed in order without a search");

    DocumentItem item;
    assert(doc.searchView.fetchItem(0, item) && item.anchored);
    assert(doc.mainView.fetchItem(5, item) && item.anchored);
    assert(doc.mainView.fetchItem(6, item) && !item.anchored);

    assert(doc.setAnchor(5, false));
    assert(realIndexes(doc.searchView) == [10]);
    assert(doc.mainView.fetchItem(5, item) && !item.anchored);
}

@("LogDocument anchors: an anchored message is shown despite the filter and the search")
unittest
{
    import std.file : remove;

    enum messageCount = 100;
    string path;
    auto doc = openLoaded("dlt_document_anchors_filter.dlt", messageCount, path);
    scope (exit)
        remove(path);

    // The view filter hides every message (they all have ECU1)
    runAndWait(doc, () => doc.applyViewFilter(ecuFilter("ECU2")));
    assert(doc.mainView.itemsCount == 0);

    assert(doc.setAnchor(7, true));
    assert(realIndexes(doc.mainView) == [7], "anchored message is in the filtered view");
    assert(realIndexes(doc.searchView) == [7]);

    // A search that matches nothing still lists the anchor
    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(false)));
    assert(realIndexes(doc.searchView) == [7]);

    // Without the anchor the message matches neither the filter nor the search
    assert(doc.setAnchor(7, false));
    assert(doc.mainView.itemsCount == 0 && doc.searchView.itemsCount == 0);

    // A message that matches by itself stays when its anchor is removed
    runAndWait(doc, () => doc.applyViewFilter(null));
    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(true)));
    assert(doc.setAnchor(3, true) && doc.setAnchor(3, false));
    assert(doc.searchView.itemsCount == messageCount);
    assert(doc.mainView.itemsCount == messageCount);
}

@("LogDocument anchors: an anchor shown by the filtered view leaves the search over it complete")
unittest
{
    import std.algorithm : uniq;
    import std.array : array;
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_anchors_search_shift.dlt", 100, path);
    scope (exit)
        remove(path);

    runAndWait(doc, () => doc.applyViewFilter(new EveryFilter(2)));
    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(true)));
    assert(doc.searchView.itemsCount == 50);

    // Hidden by the filter: its row moves the rows after it, the search has them already
    assert(doc.setAnchor(51, true));
    waitIdle(doc);
    const found = realIndexes(doc.searchView);
    assert(found == found.uniq.array, "a row found twice");
    assert(found == realIndexes(doc.mainView), "the search finds every row of the view");

    assert(doc.setAnchor(51, false));
    waitIdle(doc);
    assert(realIndexes(doc.searchView) == realIndexes(doc.mainView));
}

@("LogDocument anchors: a new filter keeps the anchors in both views")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_anchors_refilter.dlt", 100, path);
    scope (exit)
        remove(path);

    assert(doc.setAnchor(42, true) && doc.setAnchor(8, true));
    runAndWait(doc, () => doc.applyViewFilter(ecuFilter("ECU2")));

    assert(realIndexes(doc.mainView) == [8, 42]);
    assert(realIndexes(doc.searchView) == [8, 42], "the cleared search lists the anchors");
}

@("LogDocument: a new filter repeats the completed search over the filtered view")
unittest
{
    import std.file : remove;

    enum messageCount = 2000;
    string path;
    auto doc = openLoaded("dlt_document_refilter_search.dlt", messageCount, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(true)));
    assert(doc.searchView.itemsCount == messageCount);

    auto started = recordStarted(doc);
    runAndWait(doc, () => doc.applyViewFilter(ecuFilter("ECU2")));
    assert(started.operations == [Document.Operation.BuildFilterIndex, Document.Operation.BuildSearchIndex],
        "the search must be repeated after the filter");
    assert(views.searchReady && doc.searchView.itemsCount == 0, "the search runs over the filtered view");

    runAndWait(doc, () => doc.applyViewFilter(null));
    assert(views.searchReady && doc.searchView.itemsCount == messageCount,
        "the search follows the reset of the filter as well");
}

@("LogDocument: a search running when the filter changes is repeated after the filter")
unittest
{
    import std.algorithm : count;
    import std.file : remove;

    enum messageCount = 200_000;
    string path;
    auto doc = openLoaded("dlt_document_refilter_running.dlt", messageCount, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    auto started = recordStarted(doc);
    doc.applySearchFilter(new ConstFilter(true)); // starts right away
    runAndWait(doc, () => doc.applyViewFilter(null)); // cancels it

    // Usually the first search is Cancelled; on a very fast run it completes
    // first. Either way it is repeated after the filter.
    assert(started.operations.count(Document.Operation.BuildSearchIndex) == 2, "the search must be repeated");
    assert(started.operations[$ - 1] == Document.Operation.BuildSearchIndex);
    assert(views.searchReady && doc.searchView.itemsCount == messageCount);
}

@("LogDocument: a cancelled search is not repeated by a new filter")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_refilter_cancelled.dlt", 200_000, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    doc.applySearchFilter(new ConstFilter(true));
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex));
    waitIdle(doc);
    assert(views.search == Views.State.NotReady, "the search must be cancelled");

    auto started = recordStarted(doc);
    runAndWait(doc, () => doc.applyViewFilter(null));
    assert(started.operations == [Document.Operation.BuildFilterIndex], "the user cancelled the search");
    assert(doc.stoppedSearch !is null, "no results yet for the query in the bar");
}

@("LogDocument: cancelling the filter drops the search it would repeat")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_refilter_cancel_filter.dlt", 200_000, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(false)));
    assert(views.searchReady);

    auto started = recordStarted(doc);
    doc.applyViewFilter(ecuFilter("ECU1"));
    assert(doc.requestCancel(Document.Operation.BuildFilterIndex), "a running filter must be cancellable");
    waitIdle(doc);
    assert(started.operations == [Document.Operation.BuildFilterIndex, Document.Operation.BuildSearchIndex],
        "the search runs with the filter");
    assert(views.main == Views.State.NotReady && views.search == Views.State.NotReady, "both are cancelled");
    assert(doc.searchFilter is null, "the search is not repeated by the next filter");
}

@("LogDocument: the search asked last is told while it waits for the pass before it to stop; the filter of the view is the one it has")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_search_asked.dlt", 200_000, path);
    scope (exit)
        remove(path);

    assert(doc.searchAsked is null && doc.viewFilter is null);
    auto view = ecuFilter("ECU1");
    auto first = new ConstFilter(true), second = new ConstFilter(false);
    doc.applySearchFilter(first);
    doc.applyViewFilter(view); // the pass of the search is told to stop
    assert(doc.searchAsked is first && doc.viewFilter is null);
    doc.applySearchFilter(second);
    assert(doc.searchAsked is second && doc.searchFilter is first);
    waitIdle(doc);
    assert(doc.searchAsked is second && doc.searchFilter is second && doc.viewFilter is view);
    doc.applyViewFilter(null);
    doc.applySearchFilter(null);
    assert(doc.searchAsked is null, "a search cleared is none");
    waitIdle(doc);
}

@("LogDocument: a search cleared while a filter runs ends complete, whatever comes to the filter: another one, a cancel")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_search_cleared.dlt", 200_000, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    void check(string what)
    {
        assert(views.searchReady, what);
        assert(doc.searchFilter is null && doc.stoppedSearch is null, what);
    }

    doc.applyViewFilter(ecuFilter("ECU1"));
    doc.applySearchFilter(null);
    dispatchUntil(doc, () => doc._searching); // both run
    runAndWait(doc, () => doc.applyViewFilter(ecuFilter("ECU2")));
    check("another filter");

    doc.applyViewFilter(ecuFilter("ECU1"));
    doc.applySearchFilter(null);
    dispatchUntil(doc, () => doc._searching); // both run
    doc.requestCancel(Document.Operation.BuildFilterIndex);
    waitIdle(doc);
    runAndWait(doc, () => doc.applyViewFilter(null));
    check("the filter cancelled, the view filtered again");

    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(true)));
    doc.applyViewFilter(ecuFilter("ECU1")); // and the search again
    doc.applySearchFilter(null); // waits for the pass to stop
    doc.requestCancel(Document.Operation.BuildFilterIndex);
    waitIdle(doc);
    runAndWait(doc, () => doc.applyViewFilter(null));
    check("cancelled before the clearing was taken");

    auto started = recordStarted(doc);
    runAndWait(doc, () => doc.applyViewFilter(null));
    assert(started.operations == [Document.Operation.BuildFilterIndex], "complete, it is not repeated");
}

@("LogDocument: a search asked for after a cancelled filter runs over what the view has")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_search_after_cancel.dlt", 200_000, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    auto filter = new GateFilter(100_000); // held half way through the file
    scope (exit)
        filter.open();
    doc.applyViewFilter(filter);
    dispatchUntil(doc, () => filter.reached && doc.mainView.itemsCount > 0);
    assert(doc.requestCancel(Document.Operation.BuildFilterIndex));
    filter.open();
    waitIdle(doc);
    assert(views.main == Views.State.NotReady, "the filter must be cancelled");
    const found = doc.mainView.itemsCount;
    assert(found > 0 && found < 200_000, "the view keeps what was found");

    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(true)));
    assert(views.searchReady, "the search never ends");
    assert(doc.mainView.itemsCount == found && doc.searchView.itemsCount == found);
}

version (unittest) private
{
    /// A loaded document of 2000 messages whose main view shows the even ones, a search
    /// held at the message `held` (GateFilter): its pass runs until the gate opens
    LogDocument searchHeld(string name, size_t held, out string path, out GateFilter gate)
    {
        auto doc = openLoaded(name, 2000, path);
        runAndWait(doc, () => doc.applyViewFilter(new EveryFilter(2)));
        gate = new GateFilter(held);
        doc.applySearchFilter(gate);
        dispatchUntil(doc, () => gate.reached);
        assert(gate.reached && doc.passRunning, "the search runs");
        return doc;
    }

    /// The anchors the document told it applied later (AnchorApplied)
    final class AppliedLog
    {
        RecordRows[] rows;
    }

    AppliedLog recordApplied(LogDocument doc)
    {
        auto log = new AppliedLog;
        doc.events.subscribe((const AnchorApplied e) { log.rows ~= e.rows; });
        return log;
    }
}

@("LogDocument anchors: imported while the file loads, listed with no search operation")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import std.algorithm : sort;
    import std.array : appender;
    import std.format : format;

    auto text = appender!string;
    foreach (i; 0 .. 1000)
        text ~= format("line %s\n", i);
    auto doc = new LogDocument(new MemorySource(cast(const(ubyte)[]) text[]), new PlainTextFormat());
    Document.Operation[] started;
    doc.events.subscribe((const OperationStarted e) { started ~= e.operation; });

    doc.importAnchors([5, 700]); // the load has just begun
    waitIdle(doc);
    assert(doc.exportAnchors.dup.sort.release == [5, 700]);
    assert(realIndexes(doc.searchView) == [5, 700], "the search view lists them");
    assert(realIndexes(doc.mainView).length == 1000);
    foreach (operation; started)
        assert(operation != Document.Operation.BuildSearchIndex, "no search was asked for");
}

@("LogDocument anchors: imported after the load, the search view is told its growth")
unittest
{
    import formats.plain_text : PlainTextFormat;
    import std.array : appender;
    import std.format : format;

    auto text = appender!string;
    foreach (i; 0 .. 1000)
        text ~= format("line %s\n", i);
    auto doc = new LogDocument(new MemorySource(cast(const(ubyte)[]) text[]), new PlainTextFormat());
    waitIdle(doc);
    Document.Operation[] started;
    size_t grown;
    doc.events.subscribe((const OperationStarted e) { started ~= e.operation; });
    doc.events.subscribe((const ContentGrown e) { ++grown; });

    doc.importAnchors([5]);
    waitIdle(doc);
    assert(realIndexes(doc.searchView) == [5]);
    assert(started.length == 0, "no operation: the views stay ready");
    assert(grown >= 1, "the table counts the row it lists: nothing else tells it");
}

@("LogDocument anchors: set while a pass runs, listed once it stops for them")
unittest
{
    import std.algorithm : canFind, uniq;
    import std.array : array;
    import std.file : remove;

    string path;
    GateFilter gate;
    auto doc = searchHeld("dlt_document_anchors_pass.dlt", 500, path, gate);
    scope (exit)
        remove(path);
    scope (exit)
        gate.open(); // a failed check mustn't leave the pass held: the document joins it
    auto applied = recordApplied(doc);

    const change = doc.setAnchor(51, true); // hidden by the filter
    assert(change && change.pending, "taken, the views list it later");
    assert(doc.exportAnchors == [51], "the row shows its anchor at once");

    gate.open();
    waitIdle(doc);
    const main = realIndexes(doc.mainView);
    assert(main.canFind(51), "the filtered view lists it");
    const found = realIndexes(doc.searchView);
    assert(found == found.uniq.array, "a row found twice");
    assert(found == main, "the search, which finds every row, lists it too");
    assert(applied.rows.length == 1 && applied.rows[0].message == 51
        && applied.rows[0].main, "the row the main view got is told");
}

@("LogDocument anchors: set and cleared while a pass runs leaves the views as they were")
unittest
{
    import std.algorithm : canFind;
    import std.file : remove;

    string path;
    GateFilter gate;
    auto doc = searchHeld("dlt_document_anchors_toggle.dlt", 500, path, gate);
    scope (exit)
        remove(path);
    scope (exit)
        gate.open(); // a failed check mustn't leave the pass held: the document joins it
    auto applied = recordApplied(doc);

    assert(doc.setAnchor(51, true).pending && doc.setAnchor(51, false).pending);
    assert(doc.exportAnchors.length == 0);
    gate.open();
    waitIdle(doc);
    assert(!realIndexes(doc.mainView).canFind(51) && !realIndexes(doc.searchView).canFind(51));
    assert(applied.rows.length == 0, "no row came or went");
}

@("LogDocument anchors: set while a pass runs and a filter waits, the new view lists it")
unittest
{
    import std.algorithm : canFind;
    import std.file : remove;

    string path;
    GateFilter gate;
    auto doc = searchHeld("dlt_document_anchors_refilter_pending.dlt", 500, path, gate);
    scope (exit)
        remove(path);
    scope (exit)
        gate.open(); // a failed check mustn't leave the pass held: the document joins it
    auto applied = recordApplied(doc);

    assert(doc.setAnchor(53, true).pending); // matches neither filter
    doc.applyViewFilter(new EveryFilter(3));
    gate.open();
    waitIdle(doc);
    assert(realIndexes(doc.mainView).canFind(53));
    assert(applied.rows.length == 0, "the view is built anew: no row to follow");
}

@("LogDocument anchors: set while the view is idle, the rows that changed are told at once")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_anchors_rows.dlt", 100, path);
    scope (exit)
        remove(path);
    runAndWait(doc, () => doc.applyViewFilter(new EveryFilter(2)));

    auto change = doc.setAnchor(51, true);
    assert(change && !change.pending);
    assert(change.rows == RecordRows(51, true, true), "the main view and the search (its anchors) got it");
    change = doc.setAnchor(50, true);
    assert(change.rows == RecordRows(50, false, true), "shown by the filter already");
    change = doc.setAnchor(51, false);
    assert(change.rows == RecordRows(51, true, true));
}

@("LogDocument anchors: a refusal tells why: no such message, or the limit")
unittest
{
    import domain.anchors : Anchors;
    import std.file : remove;

    auto path = writeTestDlt("dlt_document_anchors_reason.dlt", 200_000);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);
    auto views = new Views(doc);
    assert(doc.setAnchor(1_000_000, true).refusal == AnchorRefusal.unavailable, "no such message");
    dispatchUntil(doc, () => doc.messageCount > Anchors.MaxAnchors);
    // Taken while the file loads, as when it is loaded
    foreach (i; 0 .. Anchors.MaxAnchors)
        assert(doc.setAnchor(i, true).refusal == AnchorRefusal.none);
    // a message the wait made sure of: one past it may not be there yet, and is refused as unavailable
    assert(doc.setAnchor(Anchors.MaxAnchors, true).refusal == AnchorRefusal.limit);
    assert(doc.setAnchor(0, false).refusal == AnchorRefusal.none, "room for another one");
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc);
    assert(realIndexes(doc.searchView).length == Anchors.MaxAnchors - 1, "the search view lists them");
}

@("LogDocument anchors: the limit is enforced silently")
unittest
{
    import domain.anchors : Anchors;
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_anchors_limit.dlt", 100, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    foreach (i; 0 .. Anchors.MaxAnchors)
    {
        assert(!doc.anchorsFull, "room for one more");
        assert(doc.setAnchor(i, true));
    }
    assert(doc.anchorsFull);
    assert(!doc.setAnchor(50, true), "over the limit");
    assert(doc.searchView.itemsCount == Anchors.MaxAnchors);

    assert(!doc.setAnchor(1000, true), "out of range");
    assert(doc.setAnchor(0, false) && !doc.anchorsFull, "room again after removing one");
    assert(doc.setAnchor(50, true) && doc.anchorsFull);
}

version (Posix)
{
    /// Simulates a removed disk: pages of a mapped file past its new end
    /// raise the same fault as a lost medium
    private void truncateFile(string path)
    {
        import core.sys.posix.unistd : truncate;
        import std.string : toStringz;

        assert(truncate(path.toStringz, 0) == 0);
    }

    @("LogDocument: a lost file is reported once and the document stops working")
    unittest
    {
        import std.file : remove;

        string path;
        auto doc = openLoaded("dlt_document_lost.dlt", 2000, path);
        scope (exit)
            remove(path);

        size_t lostEvents, started;
        doc.events.subscribe((const SourceLost e) { ++lostEvents; });
        doc.events.subscribe((const OperationStarted e) { ++started; });

        DocumentItem item;
        assert(doc.mainView.fetchItem(1000, item), "readable before the loss");

        truncateFile(path);
        assert(!doc.mainView.fetchItem(1000, item), "a message read as zeros is not returned");
        assert(doc.sourceLost);

        doc.wantStatistics(true);
        doc.dispatchEvents();
        doc.dispatchEvents();
        assert(lostEvents == 1, "reported once");
        assert(doc.statistics.state == LogStatistics.State.stopped, "no more records are counted");

        doc.applySearchFilter(new ConstFilter(true));
        doc.dispatchEvents();
        assert(started == 0, "requests are ignored");
        assert(!doc.setAnchor(5, true));
    }

    @("LogDocument: the files sent in a log lost keep the names and the types they had")
    unittest
    {
        import formats.dlt.testing_utils : VerboseArgs;
        import std.file : remove, tempDir, write;
        import std.path : buildPath;

        static immutable ubyte[] png = [0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A];
        const path = buildPath(tempDir(), "dlt_document_lost_attachments.dlt");
        write(path, VerboseArgs().str("FLST").u32(7).str("a.bin").u32(8).str("today").u32(1).u32(8).str("FLST").record()
            ~ VerboseArgs().str("FLDA").u32(7).u32(1).raw(png).str("FLDA").record());
        scope (exit)
            remove(path);
        auto doc = openWithTestClock(path);
        scope (exit)
            doc.destroy();
        waitIdle(doc);
        size_t changed;
        doc.events.subscribe((const AttachmentsChanged e) { ++changed; });
        const before = doc.attachments();
        assert(before.length == 1 && before[0].name == "a.bin" && before[0].type.id == "png");

        truncateFile(path);
        assert(doc.attachments() == before, "the read that finds the loss");
        assert(doc.sourceLost);
        doc.dispatchEvents();
        assert(changed > 0, "a list shown reads it anew");
        assert(doc.attachments() == before, "and one after it");
    }

    @("LogDocument: losing the file while loading fails the load")
    unittest
    {
        import std.file : remove;

        auto path = writeTestDlt("dlt_document_lost_loading.dlt", 500_000);
        scope (exit)
            remove(path);

        auto doc = new LogDocument(path);
        auto views = new Views(doc);
        bool truncated, lost;
        OperationFinished finished;
        bool done;
        // Truncated from the first progress report: the load is surely still running
        doc.events.subscribe((const OperationProgress e) {
            if (!truncated)
            {
                truncateFile(path);
                truncated = true;
            }
        });
        doc.events.subscribe((const SourceLost e) { lost = true; });
        doc.events.subscribe((const OperationFinished e) { finished = e; done = true; });

        dispatchUntil(doc, () => done && lost);

        assert(truncated);
        assert(finished.result == OperationFinished.Result.Failed, "the load can't complete");
        assert(finished.error == LogIndex.sourceLostText());
        assert(lost, "SourceLost is published");
        assert(views.main == Views.State.Failed);
    }
}

@("LogDocument: messages after garbage are indexed at their own offset")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto first = buildDltMessage("ECU1", 1, 0, 0, 1, [0x01]);
    auto second = buildDltMessage("ECU2", 2, 0, 0, 2, [0x02]);
    ubyte[] garbage = [0xFF, 0xFE, 0xFD, 0xFC, 0xFB, 0xFA, 0xF9];
    auto path = buildPath(tempDir(), "dlt_document_garbage.dlt");
    write(path, first ~ garbage ~ second);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    assert(doc.mainView.itemsCount == 2);

    DocumentItem item;
    assert(doc.mainView.fetchItem(1, item), "the offset points at the message, not the garbage");
    assert(item._message.ecuId == "ECU2"w);
}

@("LogDocument: opens in a format chosen before, and tells which one it opened with")
unittest
{
    import formats.logcat : logcatFormatInfo;
    import formats.plain_text : PlainTextFormat, plainTextFormatInfo;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "dlt_document_choice.log");
    write(path, "11-03 14:22:01.123  1234  1250 I Tag: text\n");
    scope (exit)
        remove(path);

    auto detected = new LogDocument(path);
    scope (exit)
        detected.destroy();
    assert(detected.formatChoice.id == logcatFormatInfo.id, "detected");

    const asText = FormatChoice(plainTextFormatInfo.id);
    auto chosen = new LogDocument(path, asText);
    scope (exit)
        chosen.destroy();
    assert(cast(const(PlainTextFormat)) chosen.format !is null, "the choice wins over detection");
    assert(chosen.formatChoice == asText);

    auto unset = new LogDocument(path, FormatChoice.init);
    scope (exit)
        unset.destroy();
    assert(unset.formatChoice.id == logcatFormatInfo.id, "no choice: detected");

    // A choice this build can't make (a newer build's format, a broken settings
    // file) must not lock the file out: it is detected instead
    foreach (bad; [FormatChoice("no-such-format"), FormatChoice(logcatFormatInfo.id, 99)])
    {
        auto fallback = new LogDocument(path, bad);
        scope (exit)
            fallback.destroy();
        assert(fallback.formatChoice.id == logcatFormatInfo.id, bad.id);
        assert(fallback.formatChoice.variant != 99, bad.id);
    }
}

@("LogDocument: a text format remembered reads the file by the variant its lines have now, a choice given by the one it has")
unittest
{
    import formats.logcat : LogcatFormat, logcatFormatInfo;
    import log_core.column_lookup : firstTimeColumn;
    import log_core.log_message : TimeKind;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    alias Variant = LogcatFormat.Variant;
    const path = buildPath(tempDir(), "log_document_remembered_variant.log");
    scope (exit)
        remove(path);
    enum noYear = "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    void expect(string log, Variant remembered, Variant read, TimeKind kind)
    {
        write(path, log);
        auto given = new LogDocument(path, FormatChoice(logcatFormatInfo.id, remembered), ChoiceOrigin.given);
        assert(given.formatChoice.variant == remembered, "a finding's, or that of a document opened anew");
        given.destroy();
        auto doc = new LogDocument(path, FormatChoice(logcatFormatInfo.id, remembered), ChoiceOrigin.remembered);
        scope (exit)
            doc.destroy();
        assert(doc.formatChoice == FormatChoice(logcatFormatInfo.id, read), log);
        assert(!doc.knownFormat.detected, "remembered still");
        const columns = doc.format.columns;
        assert(read == Variant.Brief || columns[firstTimeColumn(columns)].timeKind == kind, log);
    }

    // Remembered before the variants were told apart; written anew over the same path since
    expect("2026-" ~ noYear, Variant.Threadtime, Variant.ThreadtimeYear, TimeKind.Local);
    expect(noYear, Variant.ThreadtimeYear, Variant.Threadtime, TimeKind.LocalNoYear);
    expect("just notes\n", Variant.Brief, Variant.Brief, TimeKind.None); // no line of the format tells one
}

@("LogDocument: a document of a source knows its format by the format, without a choice")
unittest
{
    import formats.plain_text : PlainTextFormat, plainTextFormatInfo;

    auto doc = new LogDocument(new MemorySource(16), new PlainTextFormat());
    scope (exit)
        doc.destroy();
    assert(!doc.formatChoice.isSet, "not opened from a file");
    assert(doc.formatInfo == plainTextFormatInfo, "its column layouts and filter files are those of text");
}

@("LogDocument: opening a missing file throws instead of crashing")
unittest
{
    import std.exception : assertThrown;

    // The constructor fails before the background slot is constructed; the
    // field destructors run on the unconstructed slot and must cope with it
    assertThrown(new LogDocument("/nonexistent/dlt_document_missing.dlt"));
}

@("LogDocument: positionOf and nearestPositionOf find a message in the filtered main view")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    enum messageCount = 100;
    ubyte[] data; // even messages from ECU1, odd ones from ECU2
    foreach (i; 0 .. messageCount)
        data ~= buildDltMessage(i % 2 ? "ECU2" : "ECU1", cast(uint) i, 0, 0, cast(ubyte) i, [0xAA]);
    auto path = buildPath(tempDir(), "dlt_document_position_of.dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);

    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);

    size_t position;
    assert(doc.mainView.positionOf(42, position) && position == 42, "unfiltered: the message index");
    assert(!doc.mainView.positionOf(messageCount, position), "past the end of the log");

    runAndWait(doc, () => doc.applyViewFilter(ecuFilter("ECU2")));
    assert(doc.mainView.positionOf(1, position) && position == 0);
    assert(doc.mainView.positionOf(43, position) && position == 21);
    assert(!doc.mainView.positionOf(42, position), "hidden by the filter");
    assert(!doc.mainView.positionOf(messageCount + 1, position), "past the end of the log");

    // The nearest row: of the message, or of the first one shown after it, else the last
    assert(doc.mainView.nearestPositionOf(43, position) && position == 21, "shown: its own row");
    assert(doc.mainView.nearestPositionOf(42, position) && position == 21, "hidden: the next one shown");
    assert(doc.mainView.nearestPositionOf(0, position) && position == 0);
    assert(doc.mainView.nearestPositionOf(messageCount + 5, position) && position == messageCount / 2 - 1,
        "past the end: the last row");

    runAndWait(doc, () => doc.applySearchFilter(ecuFilter("ECU2")));
    assert(doc.searchView.positionOf(43, position) && position == 21);
    assert(!doc.searchView.positionOf(42, position), "not found by the search");
}

@("LogDocument: the messages the search found are marked in both views, an anchor only if it matches")
unittest
{
    import std.algorithm : any;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    enum messageCount = 20;
    ubyte[] data; // even messages from ECU1, odd ones from ECU2
    foreach (i; 0 .. messageCount)
        data ~= buildDltMessage(i % 2 ? "ECU2" : "ECU1", cast(uint) i, 0, 0, cast(ubyte) i, [0xAA]);
    auto path = buildPath(tempDir(), "dlt_document_found.dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto doc = new LogDocument(path);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);

    bool[] foundIn(DocumentView view)
    {
        bool[] result;
        DocumentItem item;
        foreach (i; 0 .. view.itemsCount)
        {
            assert(view.fetchItem(i, item));
            result ~= item.found;
        }
        return result;
    }

    bool[] expected;
    foreach (i; 0 .. messageCount)
        expected ~= i % 2 == 1;

    assert(!foundIn(doc.mainView).any, "no search: nothing is found");

    assert(doc.setAnchor(4, true) && doc.setAnchor(5, true));
    runAndWait(doc, () => doc.applySearchFilter(ecuFilter("ECU2")));
    assert(foundIn(doc.mainView) == expected, "the anchored 4 doesn't match, the anchored 5 does");
    assert(realIndexes(doc.searchView)[0 .. 3] == [1, 3, 4]);
    assert(foundIn(doc.searchView)[0 .. 4] == [true, true, false, true], "4 is listed by its anchor only");

    // Over a filtered main view
    runAndWait(doc, () => doc.applyViewFilter(ecuFilter("ECU1")));
    assert(realIndexes(doc.mainView) == [0, 2, 4, 5, 6, 8, 10, 12, 14, 16, 18]);
    assert(foundIn(doc.mainView) == [false, false, false, true, false, false, false, false, false, false, false]);

    runAndWait(doc, () => doc.applySearchFilter(null));
    assert(!foundIn(doc.mainView).any && !foundIn(doc.searchView).any, "the search is cleared");
}

@("LogDocument: a new search doesn't take the results of the previous one for its own")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_found_new_search.dlt", 1000, path);
    scope (exit)
        remove(path);

    runAndWait(doc, () => doc.applySearchFilter(new ConstFilter(true)));
    DocumentItem item;
    assert(doc.mainView.fetchItem(1, item) && item.found);

    // Right after the request, before the worker ran: the old results are gone
    doc.applySearchFilter(new ConstFilter(false));
    assert(doc.mainView.fetchItem(1, item) && !item.found, "found by the previous search only");
    waitIdle(doc);
    assert(doc.mainView.fetchItem(1, item) && !item.found);
}

@("LogDocument: after a cancelled search nothing is found, the anchors are only listed")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_found_cancelled.dlt", 200_000, path);
    auto views = new Views(doc, Views.State.Ready); // loaded
    scope (exit)
        remove(path);

    assert(doc.setAnchor(7, true));
    doc.applySearchFilter(new ConstFilter(true)); // would match every message
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex));
    waitIdle(doc);
    assert(views.search == Views.State.NotReady, "the search must be cancelled");

    DocumentItem item;
    // An anchor set and cleared after the cancel doesn't stay as a result
    assert(doc.setAnchor(9, true) && doc.setAnchor(9, false));
    assert(doc.mainView.fetchItem(9, item) && !item.found, "the cancelled search found nothing");

    // A new filter doesn't repeat the cancelled search: the results list the anchor only
    runAndWait(doc, () => doc.applyViewFilter(null));
    assert(realIndexes(doc.searchView) == [7]);
    assert(doc.searchView.fetchItem(0, item) && item.anchored && !item.found);
    assert(doc.mainView.fetchItem(7, item) && item.anchored && !item.found);
}

@("LogDocument: the files sent in the log are listed by their start and written from their packets")
unittest
{
    import formats.dlt.testing_utils : VerboseArgs;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import utils.file_type : FileKind, FileType;
    import utils.tr_text : TrTextException;

    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(7).str("a.bin").u32(7).str("today").u32(3).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    data ~= buildDltMessage();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(2).raw([4, 5, 6]).str("FLDA").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(3).raw([7, 0, 0]).str("FLDA").record();
    data ~= VerboseArgs().str("FLFI").u32(7).str("FLFI").record();
    data ~= VerboseArgs(false).str("FLDA").u32(9).u32(5).raw([1]).str("FLDA").record(); // its start is not in the log
    data ~= VerboseArgs().str("FLST").u32(8).str("empty").u32(0).str("today").u32(0).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLFI").u32(8).str("FLFI").record();
    const path = buildPath(tempDir(), "dlt_document_attachments.dlt");
    write(path, data);
    scope (exit)
        remove(path);

    auto doc = openWithTestClock(path);
    auto views = new Views(doc);
    size_t changed;
    doc.events.subscribe((const AttachmentsChanged e) { ++changed; });
    dispatchUntil(doc, () => views.mainReady);
    assert(changed > 0, "the files were told");
    // A file without its end is incomplete: nothing is waited for once the log is loaded
    waitIdle(doc);

    const list = doc.attachments();
    assert(list.length == 3);
    assert(doc.state.attachments == 3, "counted without naming them");
    assert(list[0].id == 0 && list[0].name == "a.bin" && list[0].date == "today" && list[0].size == 7);
    assert(list[0].packets == 3 && list[0].inTurn == 3 && list[0].record == 1);
    assert(list[0].state == AttachmentState.complete);
    assert(list[1].name.length == 0 && list[1].serial == 9 && list[1].state == AttachmentState.incomplete);
    assert(list[2].name == "empty" && list[2].state == AttachmentState.complete);
    // Their types by their first packets, else by their names
    assert(list[0].type == FileType("binary", FileKind.binary, "bin"), "bytes 1, 2, 3");
    assert(list[1].type == FileType("binary", FileKind.binary, ""), "no first packet, no name");
    assert(list[2].type == FileType("binary", FileKind.binary, ""), "no packet: by its name, which tells nothing");

    ubyte[] written;
    size_t begun;
    ulong writeOf(size_t id)
    {
        written = null;
        begun = 0;
        auto file = doc.openAttachment(id);
        scope (exit)
            file.close();
        ++begun;
        return file.write((const(ubyte)[] bytes) { written ~= bytes; });
    }

    assert(writeOf(0) == 7 && begun == 1);
    assert(written == [1, 2, 3, 4, 5, 6, 7], "cut at its size");
    assert(writeOf(2) == 0 && begun == 1, "a whole file of no bytes");

    bool refused(size_t id)
    {
        try
            writeOf(id);
        catch (TrTextException)
            return begun == 0;
        return false;
    }

    assert(refused(1), "nothing of it from its first packet");
    assert(refused(3), "no such attachment");
}

@("LogDocument: a log that sends no files tells no change of them")
unittest
{
    import std.file : remove;

    const path = writeTestDlt("dlt_document_no_attachments.dlt", 100);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    auto views = new Views(doc);
    size_t changed;
    doc.events.subscribe((const AttachmentsChanged e) { ++changed; });
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc);
    assert(changed == 0 && doc.attachments.length == 0);
}

@("LogDocument: the descriptions of its format choice are read in the background, the log decoded by them once read")
unittest
{
    import formats.dlt.format : DltFormat, dltFormatInfo;
    import log_core.text_encoding : TextEncoding;
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_descriptions.dlt", 3);
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("dlt_document_descriptions.xml");
    scope (exit)
        remove(fibexPath);

    const choice = FormatChoice(dltFormatInfo.id, 0, TextEncoding.utf8, fibexPath);
    auto doc = new LogDocument(path, choice);
    scope (exit)
        doc.destroy();
    FormatReplaced[] replaced;
    doc.events.subscribe((const FormatReplaced e) { replaced ~= e; });
    assert((cast(const(DltFormat)) doc.format).fibex is null, "opened at once, without it");
    assert(doc.formatChoice == choice, "the choice names it while it is read");
    assert(doc.descriptions.reading && doc.descriptions.read == fibexPath && !doc.descriptions.taken.length);

    waitDescriptions(doc);
    assert((cast(const(DltFormat)) doc.format).fibex !is null, "decoded by the FIBEX once read");
    assert(doc.descriptions == DescriptionsState(fibexPath, false), "taken, a file");
    assert(doc.formatChoice == choice);
    assert(replaced == [FormatReplaced(true)]);
    DocumentItem item;
    assert(doc.mainView.fetchItem(0, item) && item._message.payloadText == "Started"w);
}

@("LogDocument: remembered descriptions that can't be read leave the log without them, the choice keeps them")
unittest
{
    import formats.dlt.format : DltFormat, dltFormatInfo;
    import log_core.text_encoding : TextEncoding;
    import std.file : remove, tempDir;
    import std.path : buildPath;

    auto path = writeNonVerboseDlt("dlt_document_descriptions_missing.dlt", 3);
    scope (exit)
        remove(path);
    const missing = buildPath(tempDir(), "dlt_document_no_such_fibex.xml");
    const choice = FormatChoice(dltFormatInfo.id, 0, TextEncoding.utf8, missing);
    auto doc = new LogDocument(path, choice);
    scope (exit)
        doc.destroy();
    waitDescriptions(doc);
    assert((cast(const(DltFormat)) doc.format).fibex is null, "opened without it");
    assert(doc.formatChoice == choice, "kept: the next open tries again");
    const d = doc.descriptions;
    assert(!d.reading && d.read == missing && !d.problem.empty && !d.taken.length, "told why");
}

@("LogDocument: a choice this build can't make is detected again, its descriptions read")
unittest
{
    import formats.dlt.format : DltFormat;
    import log_core.text_encoding : TextEncoding;
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_descriptions_detected.dlt", 3);
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("dlt_document_descriptions_detected.xml");
    scope (exit)
        remove(fibexPath);
    auto doc = new LogDocument(path, FormatChoice("no-such-format", 0, TextEncoding.utf8, fibexPath));
    scope (exit)
        doc.destroy();
    waitDescriptions(doc);
    assert((cast(const(DltFormat)) doc.format).fibex !is null);
    assert(doc.formatChoice.descriptions == fibexPath);
}

@("LogDocument.loadDescriptions: dropped while read, the read's result is dropped too")
unittest
{
    import formats.dlt.format : DltFormat;
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_load_unload.dlt", 3);
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("dlt_document_load_unload.xml");
    scope (exit)
        remove(fibexPath);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    FormatReplaced[] replaced;
    doc.events.subscribe((const FormatReplaced e) { replaced ~= e; });

    doc.loadDescriptions(fibexPath);
    waitUntil(() => !doc._descriptionsSlot.busy, "the descriptions read"); // their result not delivered
    assert(doc.descriptions.reading);
    size_t delivered; // subscribed after the document: it has had the result by then
    doc._events.subscribe((const DescriptionsLoaded e) { ++delivered; });
    doc.loadDescriptions("");
    dispatchUntil(doc, () => delivered > 0);
    assert(delivered == 1, "the result of the read came");
    waitIdle(doc);
    assert((cast(const(DltFormat)) doc.format).fibex is null, "the last request wins");
    assert(doc.descriptions == DescriptionsState.init && doc.formatChoice.descriptions.length == 0);
    assert(replaced.length == 0, "nothing was taken: the choice the same");
}

@("LogDocument: first bytes that confirm the format keep the FIBEX loaded while it was a guess")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;

    const path = buildPath(tempDir(), "log_document_empty_fibex_" ~ thisProcessID.to!string ~ ".dlt");
    write(path, "");
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("dlt_document_guess.xml");
    scope (exit)
        remove(fibexPath);
    auto doc = openWithTestClock(path);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    assert(doc.knownFormat.guess && doc.format.info.id == "dlt", "by its name");
    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) { ++wanted; });
    doc.loadDescriptions(fibexPath);
    waitDescriptions(doc);
    waitIdle(doc);

    appendTo(path, cast(string) testDlt(20));
    pollAfter(doc, pastPoll);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    waitIdle(doc);
    assert(wanted == 0, "the same format: nothing to open anew");
    assert(!doc.knownFormat.guess && doc.formatChoice.descriptions == fibexPath, "its FIBEX kept");
}

@("LogDocument.loadDescriptions: two asked one after the other, the second taken")
unittest
{
    import formats.dlt.format : DltFormat;
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_load_twice.dlt", 3);
    scope (exit)
        remove(path);
    const first = writeTestFibex("dlt_document_load_first.xml", "First");
    scope (exit)
        remove(first);
    const second = writeTestFibex("dlt_document_load_second.xml", "Second");
    scope (exit)
        remove(second);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);

    doc.loadDescriptions(first);
    doc.loadDescriptions(second);
    assert(doc.descriptions.reading && doc.descriptions.read == second);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(doc.descriptions.taken == second && doc.formatChoice.descriptions == second);
    DocumentItem item;
    assert(doc.mainView.fetchItem(0, item) && item._message.payloadText == "Second"w);
}

@("LogDocument.loadDescriptions: one that can't be read keeps those taken, tells why; the same path again is read again")
unittest
{
    import formats.dlt.format : DltFormat;
    import std.file : remove, write;

    auto path = writeNonVerboseDlt("dlt_document_load_failed.dlt", 3);
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("dlt_document_load_taken.xml");
    scope (exit)
        remove(fibexPath);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    FormatReplaced[] replaced;
    doc.events.subscribe((const FormatReplaced e) { replaced ~= e; });
    doc.loadDescriptions(fibexPath);
    waitDescriptions(doc);
    waitIdle(doc);
    const taken = doc.format;

    const broken = fibexPath ~ ".broken.xml";
    write(broken, "<dltfilter/>");
    scope (exit)
        remove(broken);
    doc.loadDescriptions(broken);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(doc.format is taken && doc.descriptions.taken == fibexPath && doc.formatChoice.descriptions == fibexPath,
        "a failed load changes nothing");
    assert(doc.descriptions.read == broken && !doc.descriptions.problem.empty && !doc.descriptions.reading);

    doc.loadDescriptions(fibexPath);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(doc.format !is taken, "read again: the file may have been written anew");
    assert(doc.descriptions == DescriptionsState(fibexPath, false), "the problem of before is gone");
    assert(replaced == [FormatReplaced(true), FormatReplaced(true)]);
}

@("LogDocument.loadDescriptions: dropping remembered ones that weren't read builds nothing again")
unittest
{
    import formats.dlt.format : dltFormatInfo;
    import log_core.text_encoding : TextEncoding;
    import std.file : remove, tempDir;
    import std.path : buildPath;

    auto path = writeNonVerboseDlt("dlt_document_forget.dlt", 3);
    scope (exit)
        remove(path);
    const missing = buildPath(tempDir(), "dlt_document_forget_no_such.xml");
    auto doc = new LogDocument(path, FormatChoice(dltFormatInfo.id, 0, TextEncoding.utf8, missing));
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    waitDescriptions(doc);
    waitIdle(doc);

    FormatReplaced[] replaced;
    doc.events.subscribe((const FormatReplaced e) { replaced ~= e; });
    auto started = recordStarted(doc);
    doc.loadDescriptions("");
    waitIdle(doc);
    assert(doc.formatChoice.descriptions.length == 0 && doc.descriptions == DescriptionsState.init);
    assert(replaced == [FormatReplaced(false)], "the choice changed, the records not decoded anew");
    assert(started.operations.length == 0, "the filter isn't built again");
}

@("LogDocument.loadDescriptions: a folder of them is told a folder")
unittest
{
    import std.file : mkdirRecurse, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;

    auto path = writeNonVerboseDlt("dlt_document_load_folder.dlt", 3);
    scope (exit)
        remove(path);
    const folder = buildPath(tempDir(), "dlt_document_fibex_folder");
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    import formats.dlt.fibex : fibexOf, logFrame, textPdu;

    write(buildPath(folder, "ecu.xml"), fibexOf(textPdu("P_T", "Started"), logFrame("ID_3", "APP1", "CON1", "P_T")));
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    doc.loadDescriptions(folder);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(doc.descriptions == DescriptionsState(folder, true));
}

@("LogDocument.loadDescriptions: the files of a folder left out are told once the others are taken, until the next load")
unittest
{
    import formats.dlt.fibex : fibexOf, logFrame, textPdu;
    import std.file : mkdirRecurse, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;

    auto path = writeNonVerboseDlt("dlt_document_left_out.dlt", 3);
    scope (exit)
        remove(path);
    const folder = buildPath(tempDir(), "dlt_document_left_out_folder");
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const good = buildPath(folder, "ecu.xml");
    write(good, fibexOf(textPdu("P_T", "Started"), logFrame("ID_3", "APP1", "CON1", "P_T")));
    write(buildPath(folder, "broken.xml"), "<dltfilter/>");
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    doc.loadDescriptions(folder);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(doc.descriptions.taken == folder && doc.descriptions.folder && !doc.descriptions.read.length);
    assert(!doc.descriptions.leftOut.empty && doc.descriptions.problem.empty, "told beside those taken");

    const missing = buildPath(folder, "none.xml");
    doc.loadDescriptions(missing);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(doc.descriptions.taken == folder && doc.descriptions.read == missing && !doc.descriptions.problem.empty);
    assert(!doc.descriptions.leftOut.empty, "still decoded by the folder without them");

    doc.loadDescriptions("");
    waitIdle(doc);
    assert(doc.descriptions == DescriptionsState.init, "unloaded, nothing is told");
    doc.loadDescriptions(folder);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(!doc.descriptions.leftOut.empty);

    doc.loadDescriptions(good);
    waitDescriptions(doc);
    waitIdle(doc);
    assert(doc.descriptions == DescriptionsState(good, false));
}

@("LogDocument.loadDescriptions: descriptions dropped that wait for a pass leave the reason told since of others that failed")
unittest
{
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_drop_waits.dlt", 3);
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("dlt_document_drop_waits.xml");
    scope (exit)
        remove(fibexPath);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    doc.loadDescriptions(fibexPath);
    waitDescriptions(doc);
    waitIdle(doc);

    doc.applySearchFilter(new ConstFilter(true));
    assert(doc.passRunning);
    doc.loadDescriptions("");
    assert(doc.descriptions.taken == fibexPath, "waits for the pass");
    const missing = fibexPath ~ ".none.xml";
    doc.loadDescriptions(missing);
    // The read ends before the pass does
    doc.descriptionsLoaded(DescriptionsLoaded(doc._descriptionsRequest, missing, null, false, trText("no such file")));
    size_t taken;
    doc.events.subscribe((const FormatReplaced e) {
        ++taken;
        assert(!doc.descriptions.taken.length && doc.descriptions.read == missing && !doc.descriptions.problem.empty);
    });
    dispatchUntil(doc, () => taken != 0);
    waitIdle(doc);
}

@("LogDocument.loadDescriptions: DescriptionsChanged tells the read started and taken")
unittest
{
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_descriptions_changed.dlt", 3);
    scope (exit)
        remove(path);
    const fibexPath = writeTestFibex("dlt_document_descriptions_changed.xml");
    scope (exit)
        remove(fibexPath);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    DescriptionsState[] told;
    doc.events.subscribe((const DescriptionsChanged e) { told ~= doc.descriptions; });
    doc.loadDescriptions(fibexPath);
    doc.dispatchEvents();
    assert(told.length == 1 && told[0].reading, "told the read started");
    waitDescriptions(doc);
    waitIdle(doc);
    assert(told[$ - 1] == DescriptionsState(fibexPath, false), "told it is taken");
}

version (unittest)
{
    //! A DLT log of `count` non-verbose messages of ID 3 without extended header, written
    private string writeNonVerboseDlt(string name, size_t count)
    {
        import formats.dlt.testing_utils : BuildV1, bytesOf;
        import std.file : tempDir, write;
        import std.path : buildPath;

        BuildV1 r;
        r.extended = false;
        r.payload = bytesOf(3u);
        ubyte[] data;
        foreach (_; 0 .. count)
            data ~= r.bytes();
        auto path = buildPath(tempDir(), name);
        write(path, data);
        return path;
    }

    //! A FIBEX that describes message 3 as `text` of APP1, written
    private string writeTestFibex(string name, string text = "Started")
    {
        import formats.dlt.fibex : fibexOf, logFrame, textPdu;
        import std.file : tempDir, write;
        import std.path : buildPath;

        const path = buildPath(tempDir(), name);
        write(path, fibexOf(textPdu("P_T", text), logFrame("ID_3", "APP1", "CON1", "P_T")));
        return path;
    }

    //! Dispatches the events of `doc` until no descriptions are read, none waits for a pass
    //! to be taken, and the views are built again by those taken
    private void waitDescriptions(LogDocument doc)
    {
        dispatchUntil(doc, () => !doc.descriptions.reading);
        waitIdle(doc);
    }

    //! Filter of the main view by the AppId of DLT messages
    private LogFilter!wchar appFilter(string appId)
    {
        import formats.dlt.format : DltFormat;
        import log_core.rule_filter : Check, ColumnFilter, Condition, FilterRule, FilterSet;

        FilterSet set;
        set.rules = [FilterRule("", FilterRule.init.kind, true, "", [Condition("app", Check.Equals, appId)])];
        return ColumnFilter.compile(new DltFormat().columns, [set]);
    }

    //! The format of `doc` decoding by a FIBEX that describes message 3 as "Started" of APP1
    private LogFormat describedFormat(LogDocument doc)
    {
        import formats.dlt.fibex : fibexOf, logFrame, parseFibex, textPdu;
        import formats.dlt.format : withFibex;

        return withFibex(doc.format, parseFibex(fibexOf(textPdu("P_T", "Started"),
                logFrame("ID_3", "APP1", "CON1", "P_T"))));
    }
}

@("LogDocument.replaceFormat: the records decoded by the new format, the filter built again, the records kept")
unittest
{
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_replace_format.dlt", 4);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    runAndWait(doc, () => doc.applyViewFilter(appFilter("APP1")));
    assert(doc.mainView.itemsCount == 0, "no AppId before the FIBEX");

    FormatReplaced[] replaced;
    doc.events.subscribe((const FormatReplaced e) { replaced ~= e; });
    auto choice = doc.formatChoice;
    choice.descriptions = "/fibex/ecu.xml";
    auto described = describedFormat(doc);
    runAndWait(doc, () => doc.replaceFormat(described, choice.descriptions));

    assert(replaced == [FormatReplaced(true)], "told once, the records decoded anew");
    assert(doc.format is described && doc.formatChoice == choice, "the rest of the choice kept");
    assert(doc.messageCount == 4, "the records stay");
    assert(doc.mainView.itemsCount == 4, "the filter built again by the new decoding");
    DocumentItem item;
    assert(doc.mainView.fetchItem(0, item) && item._message.payloadText == "Started"w);
}

@("LogDocument.replaceFormat: asked while a filter runs and then cancelled, the format is replaced and the views built again")
unittest
{
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_replace_running.dlt", 4);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);

    auto gate = new GateFilter(0);
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);
    auto described = describedFormat(doc);
    auto choice = doc.formatChoice;
    choice.descriptions = "/fibex/ecu.xml";
    doc.replaceFormat(described, choice.descriptions); // waits for the pass
    assert(doc.formatChoice.descriptions.length == 0 && doc.format !is described,
        "the choice goes with the format: not before it is replaced");
    doc.requestCancel(Document.Operation.BuildFilterIndex);
    gate.open();
    waitIdle(doc);

    assert(doc.format is described && doc.formatChoice == choice, "the format is replaced all the same");
    DocumentItem item;
    assert(doc.mainView.fetchItem(0, item) && item._message.payloadText == "Started"w,
        "the rows are those of the new format");
}

@("LogDocument.replaceFormat: a document whose file is lost keeps its format, takes the choice")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(testDlt(3));
    source.isLost = true;
    auto lost = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(lost);
    auto views = new Views(lost);
    dispatchUntil(lost, () => views.main == Views.State.Failed);

    FormatReplaced[] replaced;
    lost.events.subscribe((const FormatReplaced e) { replaced ~= e; });
    const before = lost.format;
    lost.replaceFormat(describedFormat(lost), "/fibex/ecu.xml");
    lost.dispatchEvents();
    assert(lost.format is before, "can't be read: nothing to decode");
    assert(lost.formatChoice.descriptions == "/fibex/ecu.xml", "a Retry opens it so");
    assert(lost.descriptions.taken == "/fibex/ecu.xml", "told as the choice: File Info names what a Retry takes");
    assert(replaced == [FormatReplaced(false)], "told: the choice changed, the records not decoded anew");
}

@("LogDocument.replaceFormat: a format that waits for a pass gives way to one asked once the file is lost")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(testDlt(3));
    auto doc = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(doc);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    auto gate = new GateFilter(0);
    scope (exit)
        gate.open();
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);
    doc.replaceFormat(describedFormat(doc), "/fibex/before.xml"); // waits for the pass
    source.isLost = true;
    doc.replaceFormat(describedFormat(doc), "/fibex/after.xml"); // the loss not dispatched yet
    gate.open();
    dispatchUntil(doc, () => views.main == Views.State.Failed);
    assert(doc.formatChoice.descriptions == "/fibex/after.xml" && doc.descriptions.taken == "/fibex/after.xml");
}

@("LogDocument.loadDescriptions: the file lost while they are read, the choice is told, then once that they are read")
unittest
{
    import formats.dlt.format : DltFormat;
    import std.file : remove;

    auto source = new MemorySource(testDlt(3));
    auto doc = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(doc);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    const fibexPath = writeTestFibex("dlt_document_descriptions_lost.xml");
    scope (exit)
        remove(fibexPath);
    doc.loadDescriptions(fibexPath);
    source.isLost = true;
    doc.dispatchEvents();
    string[] told;
    doc.events.subscribe((const FormatReplaced e) { told ~= e.decodedAnew ? "decoded" : "choice"; });
    doc.events.subscribe((const DescriptionsChanged e) { told ~= doc.descriptions.reading ? "reading" : "read"; });
    dispatchUntil(doc, () => !doc.descriptions.reading);
    doc.dispatchEvents();
    assert(told == ["choice", "read"] || told == ["reading", "choice", "read"]);
    assert(doc.descriptions.taken == fibexPath && doc.formatChoice.descriptions == fibexPath);
}

@("LogDocument.replaceFormat: with no filter the main view is read anew, a search is repeated by the new format")
unittest
{
    import formats.dlt.format : DltFormat;
    import log_core.rule_filter : Check, ColumnFilter, Condition, FilterRule, FilterSet;
    import std.algorithm : canFind;
    import std.file : remove;

    auto path = writeNonVerboseDlt("dlt_document_replace_search.dlt", 4);
    scope (exit)
        remove(path);
    auto doc = new LogDocument(path);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    FilterSet set;
    set.rules = [FilterRule("", FilterRule.init.kind, true, "", [Condition("payload", Check.Contains, "Started")])];
    runAndWait(doc, () => doc.applySearchFilter(ColumnFilter.compile(new DltFormat().columns, [set])));
    assert(doc.searchView.itemsCount == 0, "nothing found before the FIBEX");

    auto started = recordStarted(doc);
    runAndWait(doc, () => doc.replaceFormat(describedFormat(doc), "/fibex/ecu.xml"));
    assert(started.operations.canFind(Document.Operation.BuildFilterIndex),
        "the main view without a filter is built again: its rows, and those of the search view, read anew");
    assert(doc.searchView.itemsCount == 4, "the search repeated by the new decoding");
}

@("LogDocument.replaceFormat: a file lost while the format waits for the pass keeps the choice for a Retry")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(testDlt(3));
    auto doc = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(doc);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    auto gate = new GateFilter(0);
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);

    FormatReplaced[] replaced;
    doc.events.subscribe((const FormatReplaced e) { replaced ~= e; });
    const before = doc.format;
    doc.replaceFormat(describedFormat(doc), "/fibex/ecu.xml"); // waits for the pass
    source.isLost = true;
    gate.open();
    dispatchUntil(doc, () => views.main == Views.State.Failed);
    doc.dispatchEvents();
    assert(views.main == Views.State.Failed, "the filter the pass stopped in is over: the file can't be read");
    assert(doc.format is before, "lost: nothing to decode");
    assert(doc.formatChoice.descriptions == "/fibex/ecu.xml", "a Retry opens it with the FIBEX");
    assert(doc.descriptions.taken == "/fibex/ecu.xml", "told as the choice");
    assert(replaced == [FormatReplaced(false)], "told: the choice changed, the records not decoded anew");
}

@("LogDocument: a file lost while the pass stops for a filter asked fails the filter it stopped")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(testDlt(3));
    auto doc = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(doc);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    auto gate = new GateFilter(0);
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);

    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    doc.applyViewFilter(new ConstFilter(true)); // waits for the pass
    source.isLost = true;
    gate.open();
    dispatchUntil(doc, () => views.main != Views.State.Building);

    assert(views.main == Views.State.Failed, "no pass runs again: the filter is over");
    assert(finished.length == 1 && finished[0].operation == Document.Operation.BuildFilterIndex
        && finished[0].error == LogIndex.sourceLostText(), "told why");
    assert(doc.state.sourceLost && doc.state.error.empty, "lost, not failed: its tab may retry it");
}

@("LogDocument: a filter cancelled and then its file lost stays cancelled")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(testDlt(3));
    auto doc = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(doc);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    auto gate = new GateFilter(0);
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);

    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    assert(doc.requestCancel(Document.Operation.BuildFilterIndex));
    source.isLost = true;
    gate.open();
    dispatchUntil(doc, () => finished.length > 0);
    doc.dispatchEvents();

    assert(finished == [OperationFinished(Document.Operation.BuildFilterIndex,
        OperationFinished.Result.Cancelled, TrText.init, finished[0].elapsed)], "as the user asked, once");
    assert(views.main == Views.State.NotReady);
}

@("LogDocument: a stream lost while the pass stops for a filter asked says the stream")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(1 << 16); // not ended
    source.write(cast(string) testDlt(3));
    auto doc = new LogDocument(source, new DltFormat());
    scope (exit)
        destroy(doc);
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    auto gate = new GateFilter(0);
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);

    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    doc.applyViewFilter(new ConstFilter(true)); // waits for the pass
    source.isLost = true;
    gate.open();
    dispatchUntil(doc, () => views.main != Views.State.Building);

    import std.algorithm : canFind;

    assert(views.main == Views.State.Failed);
    assert(finished.canFind!(e => e.operation == Document.Operation.BuildFilterIndex
        && e.error == LogIndex.sourceLostText(true)), "told as of a stream");
}

@("LogDocument: descriptions of a choice whose format takes none are dropped")
unittest
{
    import formats.plain_text : plainTextFormatInfo;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    auto path = buildPath(tempDir(), "dlt_document_foreign_descriptions.log");
    write(path, "one\ntwo\n");
    scope (exit)
        remove(path);
    auto choice = FormatChoice(plainTextFormatInfo.id);
    choice.descriptions = "/fibex/ecu.xml";
    auto doc = new LogDocument(path, choice);
    scope (exit)
        doc.destroy();
    assert(doc.formatChoice.descriptions.length == 0, "a text log takes no FIBEX: not named for it");
    assert(doc.descriptions == DescriptionsState.init, "nothing read");
}

@("LogDocument.setAnchor: a message gone with the head of the log is refused as gone")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto doc = new LogDocument(new MemorySource(cast(const(ubyte)[]) "a\nb\nc\n"), new PlainTextFormat());
    waitIdle(doc);
    doc._index.trim(2);
    assert(doc.setAnchor(0, true).refusal == AnchorRefusal.gone);
    assert(doc.setAnchor(1, true));
}

version (unittest)
{
    import domain.index.test_store : RingMemory;

    //! Lines of 9 bytes, the n-th one at 9 * n: "%08d\n" of `from` on
    private const(ubyte)[] numberedLines(size_t from, size_t count)
    {
        import std.format : format;

        string text;
        foreach (i; from .. from + count)
            text ~= format("%08d\n", i);
        return cast(const(ubyte)[]) text;
    }

    //! Accepts every message; holds the threads that ask it until it is opened (after 10 seconds
    //! by itself: a test that never opens it fails instead of hanging)
    private final class HoldFilter : LogFilter!wchar
    {
        import std.typecons : Nullable;

        private shared bool _open;

        void open()
        {
            import core.atomic : atomicStore;

            atomicStore(_open, true);
        }

        bool matches(scope ref const(LogMessage!wchar) item) const
        {
            import core.atomic : atomicLoad;
            import core.thread : Thread;
            import core.time : MonoTime, msecs, seconds;

            const deadline = MonoTime.currTime + 10.seconds;
            while (!atomicLoad(_open) && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            return true;
        }

        Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
        {
            return Nullable!uint(0);
        }

        bool needsPayload() const pure nothrow @nogc => true;

        immutable(LogFilter!wchar) idup() const pure
        {
            assert(false);
        }

        LogFilter!wchar dup() const pure
        {
            assert(false);
        }
    }

    //! A document of plain text lines over `ring`, trimmed by a portion of 1 byte
    private LogDocument ringDocument(RingMemory ring)
    {
        import formats.plain_text : PlainTextFormat;

        return new LogDocument(ring, new PlainTextFormat(), 1);
    }
}

@("LogDocument: a stream over its limit has its head trimmed between passes, its bytes and anchors with it")
unittest
{
    import core.atomic : atomicStore;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 12)); // 108 bytes
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    HeadTrimmed[] trimmed;
    doc.events.subscribe((const HeadTrimmed e) { trimmed ~= e; });
    waitIdle(doc);
    assert(doc.messageCount == 12 && trimmed.length == 0, "a limit of 0 keeps every byte");
    assert(doc.setAnchor(1, true) && doc.setAnchor(5, true));

    atomicStore(ring.ringLimit, 90); // the bytes are a portion over it: back to 90 of them
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(doc._index.firstMessage == 2, "to the first record at 108 - 90 = 18");
    assert(ring.head == 18 && doc.state.head == 18 && doc.state.firstRecord == 2, "its bytes go too");
    // The search view lists the anchors: the one of record 1 went with it
    assert(trimmed.length == 1 && doc.mainView.firstPosition == 2 && doc.searchView.firstPosition == 1);
    assert(doc.exportAnchors == [5], "the anchor of a record gone goes");

    {
        auto lease = doc.leaseRecords();
        ring.write(numberedLines(12, 2));
        waitIdle(doc);
        assert(doc._index.firstMessage == 2, "not past the first record of the lease (2)");
    }
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(doc._index.firstMessage == 4 && ring.head == 36, "the lease is gone");
}

@("LogDocument: a lease keeping the head of a stream that outgrew its limit by much is asked for its room")
unittest
{
    import core.atomic : atomicStore;
    import domain.ring_trim : stopPortions;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 12)); // 108 bytes
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    {
        auto lease = doc.leaseRecords();
        atomicStore(ring.ringLimit, 108 - stopPortions); // not over it by much, for a portion of 1
        doc.dispatchEvents();
        doc.dispatchEvents();
        assert(!lease.records.yields && doc._index.firstMessage == 0);
        atomicStore(ring.ringLimit, 90);
        doc.dispatchEvents();
        doc.dispatchEvents();
        assert(lease.records.yields && doc._index.firstMessage == 0, "asked; nothing goes while it is held");
        auto later = doc.leaseRecords();
        assert(later.records.first == 2 && !later.records.yields, "past what is to go");
        ring.write(numberedLines(12, 2));
        waitIdle(doc);
        doc.dispatchEvents();
        doc.dispatchEvents();
        assert(!later.records.yields, "the stream grew on: the first lease still keeps the head");
    }
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(doc._index.firstMessage == 4, "let go: the head goes");
}

@("LogDocument: a trim is told in the round it is made: the tables don't draw the rows gone meanwhile")
unittest
{
    import core.atomic : atomicStore;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 12));
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    size_t trimmed;
    doc.events.subscribe((const HeadTrimmed e) { ++trimmed; });
    waitIdle(doc);

    atomicStore(ring.ringLimit, 90);
    doc.dispatchEvents();
    assert(doc._index.firstMessage == 2 && trimmed == 1, "told by the dispatch that trimmed");
}

@("LogDocument: a trim that takes no row of a filtered view is told")
unittest
{
    import core.atomic : atomicStore;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 12));
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    size_t trimmed;
    doc.events.subscribe((const HeadTrimmed e) { ++trimmed; });
    doc.applyViewFilter(new ConstFilter(false)); // no row: nothing goes from the top of the view
    waitIdle(doc);
    // No anchor (the search view would list it), no search, no file sent: only the records go
    assert(views.mainReady && doc.mainView.itemsCount == 0 && doc.searchView.itemsCount == 0);

    atomicStore(ring.ringLimit, 90);
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(doc._index.firstMessage == 2, "the records went");
    assert(trimmed == 1, "told");
}

@("LogDocument: a pass is stopped once the stream outgrew its limit by much, trimmed, and goes on")
unittest
{
    // The limit is lowered under the pass: the tail of a real stream doesn't move while a pass
    // runs (it is polled between passes), so a long pass isn't stopped by what comes during it
    // (docs/backlog.md)
    import core.atomic : atomicStore;
    import std.algorithm : canFind;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 30)); // 270 bytes
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    auto views = new Views(doc);
    OperationFinished.Result[] passes;
    doc.events.subscribe((const PassFinished e) { passes ~= e.result; });
    waitIdle(doc);
    passes = null;

    auto held = new HoldFilter;
    scope (exit)
        held.open(); // a failed test must not leave the worker held
    doc.applyViewFilter(held);
    assert(doc.passRunning);
    atomicStore(ring.ringLimit, 9); // outgrown by far: the pass stops for a trim
    doc.dispatchEvents();
    held.open();
    dispatchUntil(doc, () => passes.length > 0);
    waitIdle(doc);
    assert(passes[0] == OperationFinished.Result.Cancelled, "stopped for the trim");
    assert(doc._index.firstMessage == 29, "trimmed when it ended: the last record stays");
    // The filter had given no row before the trim: its view begins with the first record left
    DocumentItem item;
    assert(views.mainReady && doc.mainView.itemsCount == 1, "the filter went on and ended");
    assert(doc.mainView.fetchItem(0, item) && item.realIndex == 29);
}

@("LogDocument: a stream that makes no record is trimmed too, told by HeadTrimmed")
unittest
{
    import core.atomic : atomicStore;
    import formats.dlt.format : DltFormat;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 30)); // 270 bytes of no storage header
    auto doc = new LogDocument(ring, new DltFormat(), 1);
    scope (exit)
        doc.destroy();
    size_t trimmed;
    doc.events.subscribe((const HeadTrimmed e) { ++trimmed; });
    waitIdle(doc);
    assert(doc.messageCount == 0);

    atomicStore(ring.ringLimit, 90);
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(ring.head == 180 && doc.state.head == 180, "its bytes go");
    assert(!doc.state.openedTrimmed, "trimmed since it was opened");
    assert(trimmed == 1);
}

@("LogDocument: a capture that can't be kept, opened anew with no record, says so")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(cast(const(ubyte)[]) "no record of these bytes\n");
    source.spoolLost = true;
    source.stream = true;
    auto doc = new LogDocument(new SharedSource(source), new DltFormat());
    scope (exit)
        doc.destroy();
    StreamWait[] told;
    doc.events.subscribe((const StreamWaitChanged e) { told ~= e.wait; });
    waitIdle(doc);
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(told == [StreamWait.unkept]);
}

@("LogDocument: the format of a stream is detected by its bytes, a stream by its source alone")
unittest
{
    import formats.dlt.format : DltFormat;

    auto source = new MemorySource(testDlt(3, "ECU1"));
    source.stream = true;
    auto doc = new LogDocument(source, new DltFormat()); // held once: not shared
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    assert(doc.detectedStreamFormat.id == "dlt");
}

@("LogDocument: the bytes past the tail of its source are not of the log yet")
unittest
{
    auto source = new MemorySource(64);
    source.write("one\ntwo\n");
    source.uncounted = 8; // in the mapping, not counted: a write under way
    auto doc = new LogDocument("tcp://127.0.0.1:1", source, FormatChoice.init, ChoiceOrigin.given);
    scope (exit)
        doc.destroy();
    assert(doc.knownFormat.guess, "no byte told the format");
    assert(doc.byteSize == 0 && doc.state.totalBytes == 0);
    assert(doc._index.liveBytes.length == 0);
}

@("LogDocument: the load of a stream that is lost fails saying the stream")
unittest
{
    import core.atomic : atomicStore;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 2));
    atomicStore(ring.isLost, true); // its limit 0: a stream that keeps every byte
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    OperationFinished finished;
    bool done;
    doc.events.subscribe((const OperationFinished e) { finished = e; done = true; });
    dispatchUntil(doc, () => done);
    assert(finished.error == LogIndex.sourceLostText(true));
}

@("LogDocument: a file being made lost while the pass that caught up waits to be told fails its load")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new MemorySource(1024);
    source.filling = true; // its load goes on after a pass caught up, till it ended
    source.write("one\ntwo\n");
    auto doc = new LogDocument(source, new PlainTextFormat());
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    assert(doc._loading && doc.messageCount == 2, "caught up, still loading");
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });

    // A pass that caught up ended on its thread, its PassFinished not dispatched yet, and the
    // stream is lost in between: the loss is seen first, with the pass still counted as running
    doc._pass = PassNow.views;
    source.isLost = true;
    doc.dispatchEvents();
    doc.passFinished(PassFinished(OperationFinished.Result.Completed));
    doc.dispatchEvents();

    assert(finished.length == 1 && finished[0].operation == Document.Operation.BuildOffsetIndex
        && finished[0].result == OperationFinished.Result.Failed
        && finished[0].error == LogIndex.sourceLostText(doc._index.isStream), "no pass comes: the load is over");
}

@("LogDocument: a filter waiting for the first bytes of a stream fails when the stream is lost")
unittest
{
    import std.algorithm : canFind, filter;
    import std.array : array;

    auto source = new MemorySource(1024);
    auto doc = new LogDocument("tcp://127.0.0.1:1", source, FormatChoice.init, ChoiceOrigin.given);
    scope (exit)
        doc.destroy();
    testNow = MonoTime.currTime;
    doc._clock = &testClock;
    waitIdle(doc);
    OperationFinished[] finished;
    doc.events.subscribe((const OperationFinished e) { finished ~= e; });
    source.write("one\ntwo\nthree\n");
    pollAfter(doc, LogDocument.pollInterval); // the first bytes: more may tell
    assert(doc.messageCount == 0, "not split yet");
    doc.applyViewFilter(new ConstFilter(true));
    doc.dispatchEvents();
    assert(!finished.canFind!(e => e.operation == Document.Operation.BuildFilterIndex), "put off");

    source.isLost = true; // seen by the store, as a disk gone
    doc.dispatchEvents();
    const ends = finished.filter!(e => e.operation == Document.Operation.BuildFilterIndex).array;
    assert(ends.length == 1 && ends[0].result == OperationFinished.Result.Failed
        && ends[0].error == LogIndex.sourceLostText(true), "no pass comes: not left building");
}

@("LogDocument: a stream whose document trims no more takes no more bytes")
unittest
{
    import core.atomic : atomicStore;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 2));
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    size_t told;
    doc.events.subscribe((const SourceLost e) { ++told; });
    doc.giveUp();
    assert(ring.stopped, "its holder follows it no more");
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(told == 1, "told lost, once: its rows are not followed");
    assert(doc.sourceLost && doc.state.sourceLost, "the mark of its tab says it can't be seen");
    assert(!doc.setAnchor(0, true), "it takes no request");

    auto lost = new RingMemory(1024);
    lost.write(numberedLines(0, 2));
    auto gone = ringDocument(lost);
    scope (exit)
        gone.destroy();
    waitIdle(gone);
    atomicStore(lost.isLost, true);
    gone.dispatchEvents();
    assert(lost.stopped, "its source is lost: nobody trims it");
}

@("LogDocument: the files a trim took from the log are told changed")
unittest
{
    import core.atomic : atomicStore;
    import formats.dlt.testing_utils : VerboseArgs;

    ubyte[] data = VerboseArgs().str("FLST").u32(7).str("a.bin").u32(3).str("today").u32(1).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    const second = data.length; // the record after the transfer
    data ~= buildDltMessage();
    data ~= buildDltMessage();
    auto ring = new RingMemory(data.length);
    ring.write(data);
    auto doc = new LogDocument(ring, detectFormat("x.dlt", data), 1);
    scope (exit)
        doc.destroy();
    size_t changed;
    doc.events.subscribe((const AttachmentsChanged e) { ++changed; });
    waitIdle(doc);
    assert(doc.attachments.length == 1);
    changed = 0;

    atomicStore(ring.ringLimit, data.length - second);
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(doc._index.firstMessage == 2 && doc.attachments.length == 0);
    assert(changed == 1, "the transfer went with its records");
}

@("LogDocument: a file still sending as its log is lost comes no further: incomplete, told changed")
unittest
{
    import formats.dlt.testing_utils : VerboseArgs;

    ubyte[] data = VerboseArgs().str("FLST").u32(7).str("a.bin").u32(6).str("today").u32(2).u32(3).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([1, 2, 3]).str("FLDA").record();
    auto ring = new RingMemory(data.length);
    ring.write(data);
    auto source = new SharedSource(ring);
    auto other = source.another(); // another document follows the stream: losing this one doesn't end it
    scope (exit)
        other.close();
    auto doc = new LogDocument(source, detectFormat("x.dlt", data), 1);
    scope (exit)
        doc.destroy();
    size_t changed;
    doc.events.subscribe((const AttachmentsChanged e) { ++changed; });
    waitIdle(doc);
    assert(doc.attachments[0].state == AttachmentState.sending, "the stream goes on");
    changed = 0;

    doc.giveUp();
    doc.dispatchEvents();
    assert(doc.attachments[0].state == AttachmentState.incomplete && doc.attachments[0].inTurn == 1);
    assert(changed == 1, "a list shown reads it anew");
}

@("LogDocument: two documents read one capture, its head goes as far as both trimmed")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import formats.plain_text : PlainTextFormat;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 12));
    auto first = new SharedSource(ring);
    auto one = new LogDocument(first, new PlainTextFormat(), 1);
    scope (exit)
        one.destroy();
    auto other = new LogDocument(first.another(), new PlainTextFormat(), 1);
    scope (exit)
        other.destroy();
    waitIdle(one);
    waitIdle(other);

    atomicStore(ring.ringLimit, 90);
    one.dispatchEvents();
    one.dispatchEvents();
    assert(one._index.firstMessage == 2, "each trims its own log");
    assert(atomicLoad(ring.head) == 0, "the other reads it from the start still");
    other.dispatchEvents();
    other.dispatchEvents();
    assert(other._index.firstMessage == 2);
    assert(atomicLoad(ring.head) == one._index.ringRoom.head, "both let it go");
    assert(atomicLoad(ring.head) > 0);
}

@("LogDocument: a document that stopped its capture follows the head of the one beside it that takes on")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import formats.plain_text : PlainTextFormat;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 12)); // 108 bytes
    auto first = new SharedSource(ring);
    auto one = new LogDocument(first, new PlainTextFormat(), 1);
    scope (exit)
        one.destroy();
    auto other = new LogDocument(first.another(), new PlainTextFormat(), 1);
    scope (exit)
        other.destroy();
    size_t trimmed;
    one.events.subscribe((const HeadTrimmed e) { ++trimmed; });
    waitIdle(one);
    waitIdle(other);
    assert(one.setAnchor(1, true));
    const error = trText("the operation was terminated unexpectedly");
    one.passFinished(PassFinished(OperationFinished.Result.Failed, error));
    assert(one._failed && !atomicLoad(ring.stopped), "the other takes on");

    void trimBoth()
    {
        foreach (i; 0 .. 2)
        {
            other.dispatchEvents();
            one.dispatchEvents();
        }
    }

    {
        auto lease = one.leaseRecords();
        ring.write(numberedLines(12, 12)); // lines it never split
        waitIdle(other);
        atomicStore(ring.ringLimit, 90);
        trimBoth();
        assert(other._index.firstMessage > 12, "past what the first one split");
        assert(one._index.firstMessage == 0 && atomicLoad(ring.head) == 0 && trimmed == 0, "its lease keeps the head");
        assert(lease.records.yields, "asked for its room: the capture outgrew the limit by much");
    }
    trimBoth();
    assert(one._index.firstMessage == 12 && one.messageCount == 12, "every record it had is gone");
    assert(trimmed == 1 && one.exportAnchors.length == 0, "told, the anchor went with its record");
    assert(atomicLoad(ring.head) == other._index.ringRoom.head && one._index.ringRoom.head == atomicLoad(ring.head),
        "the head goes as far as the one that takes on");

    other.giveUp(); // nobody follows the capture: neither trims
    const head = atomicLoad(ring.head);
    atomicStore(ring.ringLimit, 9);
    trimBoth();
    assert(atomicLoad(ring.stopped) && atomicLoad(ring.head) == head);
}

@("LogDocument: the format of a capture whose head went is told by its live bytes, its records numbered from 0")
unittest
{
    import std.conv : to;

    // What went with the head reads as zeros: a format told by them would be no text
    auto ring = new RingMemory(1024, 18);
    ring.write(cast(const(ubyte)[]) "11-03 14:22:01.123  1234  1250 I Tag: text\n");
    auto doc = new LogDocument("tcp://h:1", new SharedSource(ring), FormatChoice.init, ChoiceOrigin.given);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    assert(doc.formatChoice.id == "logcat", doc.formatChoice.id);
    assert(doc.detectedStreamFormat.id == "logcat");
    assert(doc.state.openedTrimmed, "its records count from 0, though some went");
    DocumentItem item;
    assert(doc.messageCount == 1 && doc.mainView.fetchItem(0, item) && item.message.payloadText.to!string == "text");
}

@("LogDocument: a trim at the end of a pass is told before the operations that end with it, the stream complete")
unittest
{
    import core.atomic : atomicStore;
    import std.conv : to;

    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 12));
    atomicStore(ring.stopped, true); // ended: what came is all there is
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    string[] told;
    doc.events.subscribe((const HeadTrimmed e) { told ~= "trimmed"; });
    doc.events.subscribe((const OperationFinished e) { told ~= e.operation.to!string; });

    atomicStore(ring.ringLimit, 90); // a portion over it: trimmed when the pass of the search ends
    doc.applySearchFilter(new ConstFilter(true));
    waitIdle(doc);
    assert(told == ["trimmed", "BuildSearchIndex"], told.to!string);
    // A guard: complete, loadOver and filterOver compare absolute positions, which a trim keeps
    assert(doc._index.firstMessage == 2 && doc.state.complete);
}

@("LogDocument: a stream whose load failed takes no more bytes")
unittest
{
    auto ring = new RingMemory(1024);
    ring.write(numberedLines(0, 2));
    auto doc = ringDocument(ring);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    // What a pass that can't take the source to its end tells (a store that can't append, say)
    doc.passFinished(PassFinished(OperationFinished.Result.Failed, trText("the operation was terminated unexpectedly")));
    assert(doc._failed && ring.stopped, "nobody trims it any more");
}

@("LogDocument: the time summary of a file is built by the pass of its load, told by TimeSummaryChanged, and as the log grows; none of a stream")
unittest
{
    import formats.can.candump : CandumpFormat;

    size_t timeBlocks(LogDocument doc) => doc.leaseRecords.records.timeBlocks.length;

    auto source = new MemorySource(1 << 20);
    source.stream = false; // a file being written
    source.write(canLines(1, 2 * perBlock + 5));
    auto doc = new LogDocument(source, new CandumpFormat());
    auto views = new Views(doc);
    Document.Operation[] started;
    size_t grown;
    bool loadEnded;
    doc.events.subscribe((const OperationStarted e) { started ~= e.operation; });
    doc.events.subscribe((const OperationFinished e) { loadEnded |= e.operation == Document.Operation.BuildOffsetIndex; });
    doc.events.subscribe((const TimeSummaryChanged e) { assert(loadEnded, "after the end of the load"); ++grown; });
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc);
    assert(timeBlocks(doc) == 2 && grown == 1, "by the pass of the load, told once");
    assert(started == [Document.Operation.BuildOffsetIndex], "no operation but the load");

    source.write(canLines(10_000, perBlock));
    dispatchUntil(doc, () => timeBlocks(doc) == 3);
    waitIdle(doc); // its end told
    assert(doc.messageCount == 3 * perBlock + 5 && grown == 2);

    auto stream = new MemorySource(1 << 20); // a stream by default
    stream.write(canLines(1, perBlock + 5));
    auto ofStream = new LogDocument(stream, new CandumpFormat());
    size_t streamGrown;
    ofStream.events.subscribe((const TimeSummaryChanged e) { ++streamGrown; });
    dispatchUntil(ofStream, () => ofStream.messageCount == perBlock + 5);
    waitIdle(ofStream);
    assert(!ofStream.leaseRecords.records.timeBlocks.exists && streamGrown == 0);
}

version (unittest)
{
    //! The records of a block of the time summary
    private enum size_t perBlock = imported!"domain.index.time_summary".TimeSummaryOptions.init.blockLength;
    import domain.index.test_store : GatedTimes;

    //! `count` lines of candump from the second `from` on, one a second: a Time column
    private string canLines(size_t from, size_t count)
    {
        import std.format : format;

        string text;
        foreach (i; from .. from + count)
            text ~= format!"(%s.000000) can0 123#00\n"(i);
        return text;
    }
}

version (unittest)
{
    //! Lines of candump with the seconds `seconds`: a Time column out of order. The payload is A and the second
    //! for odd seconds, B and the second for even ones
    private string canAtSeconds(const(size_t)[] seconds)
    {
        import std.format : format;

        string text;
        foreach (s; seconds)
            text ~= format!"(%s.000000) can0 123#%X%X\n"(s, s % 2 ? 0xA : 0xB, s % 16);
        return text;
    }

    //! A loaded document of candump over `seconds`, a file; its format `format` (candump if null)
    private LogDocument canDocument(const(size_t)[] seconds, LogFormat format = null, MemorySource* made = null)
    {
        import formats.can.candump : CandumpFormat;

        auto source = new MemorySource(1 << 20);
        source.stream = false;
        source.write(canAtSeconds(seconds));
        if (made !is null)
            *made = source;
        auto doc = new LogDocument(source, format is null ? new CandumpFormat() : format);
        auto views = new Views(doc);
        dispatchUntil(doc, () => views.mainReady);
        waitIdle(doc);
        return doc;
    }

    //! The records a view shows, by its rows
    private size_t[] recordsOf(DocumentView view)
    {
        size_t[] records;
        size_t record;
        foreach (p; view.firstPosition .. view.itemsCount)
            if (view.recordAt(p, record))
                records ~= record;
        return records;
    }
}

@("LogDocument.startTimeSort: the views show the records by time, no operation of the user; showFileOrder goes back")
unittest
{
    auto doc = canDocument([5, 3, 1, 4, 2, 6]); // by time: records 2 4 1 3 0 5
    assert(doc.orderState == OrderState.init);
    string[] told;
    doc.events.subscribe((const OperationStarted e) { told ~= "started"; });
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
    doc.events.subscribe((const OrderChangeEnded e) { told ~= e.end == OrderChangeEnd.shown ? "shown" : "not"; });

    doc.startTimeSort();
    assert(doc.orderState.asked == ViewOrder.byTime && doc.orderState.phase == OrderChangePhase.runs);
    waitIdle(doc);
    assert(told == ["replaced", "shown"]);
    const state = doc.orderState;
    assert(state.shown == ViewOrder.byTime && state.phase == OrderChangePhase.none);
    assert(state.lastEnd == OrderChangeEnd.shown);
    assert(recordsOf(doc.mainView) == [2, 4, 1, 3, 0, 5]);
    size_t position;
    assert(doc.mainView.positionOf(1, position) && position == 2);

    doc.showFileOrder();
    waitIdle(doc);
    assert(doc.orderState.shown == ViewOrder.file && recordsOf(doc.mainView) == [0, 1, 2, 3, 4, 5]);
    assert(told == ["replaced", "shown", "replaced", "shown"]);
}

@("LogDocument.startTimeSort: a logcat log with a year and an ISO syslog without a zone, their formats detected, are shown by time")
unittest
{
    import formats.registry : detectFormat;

    void expect(string log, string id)
    {
        auto source = new MemorySource(1 << 16);
        source.stream = false;
        source.write(log);
        auto format = detectFormat("x.log", cast(const(ubyte)[]) log);
        assert(format.info.id == id, format.info.id);
        auto doc = new LogDocument(source, format);
        auto views = new Views(doc);
        dispatchUntil(doc, () => views.mainReady);
        waitIdle(doc);
        assert(doc.orderState.unavailable == OrderUnavailable.init, id ~ ": the sort is offered");
        doc.startTimeSort();
        waitIdle(doc);
        assert(doc.orderState.shown == ViewOrder.byTime && doc.orderState.lastEnd == OrderChangeEnd.shown, id);
        assert(recordsOf(doc.mainView) == [2, 3, 0, 1], id);
    }

    // Record 1 has a time of the other kind, none to a reader by time: it stays after the record before it
    expect("2026-11-03 14:22:03.000  1  2 I T: a\n" ~ "11-03 14:22:00.000  1  2 I T: b\n"
        ~ "2026-11-03 14:22:01.000  1  2 I T: c\n" ~ "2026-11-03 14:22:02.000  1  2 I T: d\n", "logcat");
    expect("2026-11-03T14:22:03 host app[1]: a\n" ~ "2026-11-03T14:22:00Z host app[1]: b\n"
        ~ "2026-11-03T14:22:01 host app[1]: c\n" ~ "2026-11-03T14:22:02 host app[1]: d\n", "syslog");
}

@("LogDocument: sorted, records added in time order are shown at once; those that go back once a batch waited")
unittest
{
    import domain.batch_wait : BatchWait;

    MemorySource source;
    auto doc = canDocument([3, 1, 2], null, &source);
    testNow = MonoTime.currTime;
    doc._clock = &testClock;
    doc.startTimeSort();
    waitIdle(doc);
    assert(recordsOf(doc.mainView) == [1, 2, 0]);
    string[] told;
    OrderReplaced replaced;
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; replaced = e; });

    source.write(canAtSeconds([4]));
    tickUntil(doc, LogDocument.pollInterval, () => recordsOf(doc.mainView).length == 4);
    waitIdle(doc);
    assert(recordsOf(doc.mainView) == [1, 2, 0, 3] && told.length == 0, "grown at the end");

    source.write(canAtSeconds([2])); // before the last rank
    tickUntil(doc, LogDocument.pollInterval, () => doc.messageCount == 5); // loaded
    waitIdle(doc);
    // Seen waiting by a poll: the poll of the tick before took the bytes. Polled after the clock moved
    tickUntil(doc, LogDocument.pollInterval, () => true);
    doc.dispatchEvents();
    waitIdle(doc);
    assert(recordsOf(doc.mainView) == [1, 2, 0, 3], "it waits");
    tickUntil(doc, BatchWait.wait, () => recordsOf(doc.mainView).length == 5);
    waitIdle(doc);
    assert(recordsOf(doc.mainView) == [1, 2, 4, 0, 3] && told == ["replaced"], "merged: the rows replaced");
    assert(replaced.tailMerged && replaced.mainFrom == 2 && replaced.searchFrom == 0, "from the row of the first record merged");
}

@("LogDocument: sorted, no batch is due while the user's filter or search runs, or the views are held: it waits; anew after a hold")
unittest
{
    import domain.batch_wait : BatchWait;

    import std.format : format;

    enum Holds { filter, search, press }
    foreach (holds; [Holds.filter, Holds.search, Holds.press])
    {
        MemorySource source;
        auto doc = canDocument([3, 1, 2], null, &source);
        testNow = MonoTime.currTime;
        doc._clock = &testClock;
        doc.startTimeSort();
        waitIdle(doc);
        source.write(canAtSeconds([2]));
        tickUntil(doc, LogDocument.pollInterval, () => doc.messageCount == 4);
        waitIdle(doc);
        // A poll asks for the batch: the wait counts from here
        tickUntil(doc, LogDocument.pollInterval, () => true);
        doc.dispatchEvents();
        waitIdle(doc);
        // As a run of theirs leaves the document between its passes; a press as a table tells it
        final switch (holds)
        {
        case Holds.filter:
            doc._filtering = true;
            break;
        case Holds.search:
            doc._searching = true;
            break;
        case Holds.press:
            doc.holdMerges();
            break;
        }
        foreach (i; 0 .. 3)
        {
            tickUntil(doc, BatchWait.wait, () => true);
            doc.dispatchEvents();
            waitIdle(doc);
        }
        assert(recordsOf(doc.mainView) == [1, 2, 0], format("not under the %s", holds));
        if (holds == Holds.press)
            doc.releaseMerges();
        doc._searching = doc._filtering = false;
        // Three polls, less than BatchWait.wait: enough to merge a batch that waited
        foreach (i; 0 .. 3)
        {
            tickUntil(doc, LogDocument.pollInterval, () => true);
            doc.dispatchEvents();
            waitIdle(doc);
        }
        assert(recordsOf(doc.mainView).length == (holds == Holds.press ? 3 : 4),
            format("after the %s: %s", holds, holds == Holds.press ? "they wait anew, what it picked stays a while"
                : "they waited long enough"));
        tickUntil(doc, BatchWait.wait, () => recordsOf(doc.mainView).length == 4);
        waitIdle(doc);
        assert(recordsOf(doc.mainView) == [1, 2, 3, 0], "once it ended (equal times: in the order of the file)");
    }
}

@("LogDocument: sorted, a merge of a batch stopped by a filter asked is not told: the filter runs over the order, the batch waits")
unittest
{
    import domain.batch_wait : BatchWait;
    import domain.index.test_store : GatedTimes;
    import log_core.search_filter : SearchChip, SearchFilter;

    auto format = new GatedTimes();
    MemorySource source;
    auto doc = canDocument([3, 1, 2], format, &source);
    scope (exit)
        format.open();
    testNow = MonoTime.currTime;
    doc._clock = &testClock;
    doc.startTimeSort();
    waitIdle(doc);
    string[] told;
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
    source.write(canAtSeconds([2])); // odd: no; goes back
    tickUntil(doc, LogDocument.pollInterval, () => doc.messageCount == 4);
    waitIdle(doc);
    tickUntil(doc, LogDocument.pollInterval, () => true); // the wait starts
    doc.dispatchEvents();
    waitIdle(doc);

    format.arm(); // the merge holds on its first time
    tickUntil(doc, BatchWait.wait, () => format.reached);
    assert(format.reached && doc.passRunning, "the merge runs");
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("B")])); // the even seconds: records 2 and 3
    format.open();
    waitIdle(doc);
    assert(told.length == 0, "no merge done: nothing replaced");
    assert(recordsOf(doc.mainView) == [2], "the filter over the order, the record waiting not in it");
    assert(doc._index.unshown.count == 1);
}

@("LogDocument.startTimeSort: sorted, a view tells the records of rows and the rows of records as runs, in their order")
unittest
{
    auto doc = canDocument([3, 4, 1, 2, 5]); // by time: records 2 3 0 1 4
    doc.startTimeSort();
    waitIdle(doc);
    assert(!doc.mainView.recordsRise);
    size_t[2][] runs;
    bool collect(size_t from, size_t count) nothrow
    {
        runs ~= [from, count];
        return true;
    }

    doc.mainView.recordRunsOf(0, 4, &collect);
    assert(runs == [[2, 2], [0, 2], [4, 1]], "the records of the rows");
    runs = null;
    doc.mainView.positionRunsOf(1, 2, &collect);
    assert(runs == [[3, 1], [0, 1]], "the rows of a range of records: apart");
    doc.showFileOrder();
    waitIdle(doc);
    assert(doc.mainView.recordsRise);
}

@("LogDocument.startTimeSort: a filter and a search asked during the sort run after it, over the records by time")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;

    auto doc = canDocument([5, 3, 1, 4, 2, 6]);
    doc.startTimeSort();
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")])); // seconds 5, 3, 1: records 0, 1, 2
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    waitIdle(doc);
    assert(doc.orderState.shown == ViewOrder.byTime && doc.orderState.lastEnd == OrderChangeEnd.shown,
        "not stopped by them");
    assert(recordsOf(doc.mainView) == [2, 1, 0]);
    assert(recordsOf(doc.searchView) == [1]);
}

@("LogDocument.startTimeSort: asked while the filter runs, it waits for it, then shows the filter's rows by time")
unittest
{
    import std.array : array;
    import std.range : iota, retro;

    auto doc = canDocument(iota(size_t(1), size_t(2001)).retro.array); // by time: from the last record to the first
    auto gate = new GateFilter(1000);
    scope (exit)
        gate.open();
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);
    doc.startTimeSort();
    auto state = doc.orderState;
    assert(state.asked == ViewOrder.byTime && state.phase == OrderChangePhase.waitsForPass);
    assert(state.shown == ViewOrder.file && state.waitsFor == OrderWait.filter);

    gate.open();
    waitIdle(doc);
    state = doc.orderState;
    assert(state.shown == ViewOrder.byTime && state.phase == OrderChangePhase.none);
    assert(doc.mainView.itemsCount == 2000 && recordsOf(doc.mainView)[0] == 1999, "the filter's rows, by time");
}

@("LogDocument.orderState: a sort asked while the search runs waits for the search; then for nothing")
unittest
{
    import std.array : array;
    import std.range : iota, retro;

    auto doc = canDocument(iota(size_t(1), size_t(2001)).retro.array); // out of time order: to be sorted
    auto gate = new GateFilter(1000);
    scope (exit)
        gate.open();
    doc.applySearchFilter(gate);
    dispatchUntil(doc, () => gate.reached);
    doc.startTimeSort();
    assert(doc.orderState.waitsFor == OrderWait.search);
    gate.open();
    waitIdle(doc);
    assert(doc.orderState.waitsFor == OrderWait.none && doc.orderState.phase == OrderChangePhase.none);
}

@("LogDocument.cancelOrderChange: a sort that waits for the filter is dropped, the order stays")
unittest
{
    import std.file : remove;

    string path;
    auto doc = openLoaded("dlt_document_sort_cancel.dlt", 2000, path);
    scope (exit)
        remove(path);
    auto gate = new GateFilter(1000);
    scope (exit)
        gate.open();
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);
    doc.startTimeSort();
    doc.cancelOrderChange();
    assert(doc.orderState.phase == OrderChangePhase.none && doc.orderState.asked == ViewOrder.file);
    gate.open();
    waitIdle(doc);
    assert(doc.orderState.shown == ViewOrder.file);
}

@("LogDocument.orderState: a sort asked while another pass reads the file waits for it: waitsFor otherPass")
unittest
{
    auto format = new GatedTimes();
    MemorySource source;
    auto doc = canDocument([3, 1, 2], format, &source);
    scope (exit)
        format.open();
    format.armScan();
    source.write(canAtSeconds([5, 4]));
    dispatchUntil(doc, () => format.reached); // the pass of what the file got holds on its records
    doc.startTimeSort();
    const state = doc.orderState;
    assert(state.phase == OrderChangePhase.waitsForPass && state.waitsFor == OrderWait.otherPass, "no filter, no search");
    format.open();
    waitIdle(doc);
    assert(doc.orderState.shown == ViewOrder.byTime);
}

@("LogDocument.cancelOrderChange: the sort running is cancelled, the order stays, told cancelled and not replaced")
unittest
{
    auto format = new GatedTimes();
    auto doc = canDocument([3, 1, 2], format);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
    doc.events.subscribe((const OrderChangeEnded e) { told ~= e.end == OrderChangeEnd.cancelled ? "cancelled" : "other"; });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    assert(doc.orderState.phase == OrderChangePhase.runs);

    doc.cancelOrderChange();
    assert(doc.orderState.phase == OrderChangePhase.none && doc.orderState.asked == ViewOrder.file);
    format.open();
    waitIdle(doc);
    assert(told == ["cancelled"]);
    assert(doc.orderState.shown == ViewOrder.file && doc.orderState.lastEnd == OrderChangeEnd.cancelled);
    assert(recordsOf(doc.mainView) == [0, 1, 2] && !doc._index.behind);
}

@("LogDocument.startTimeSort: a filter and a search asked while the sort runs are told waiting, started after it")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    auto format = new GatedTimes();
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const OperationWaits e) { told ~= "waits " ~ e.operation.to!string; });
    doc.events.subscribe((const OperationStarted e) { told ~= "started " ~ e.operation.to!string; });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);

    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")]));
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")])); // asked again: told once
    doc.dispatchEvents();
    assert(told == ["waits BuildFilterIndex", "waits BuildSearchIndex"], told.to!string);
    format.open();
    waitIdle(doc);
    assert(told == ["waits BuildFilterIndex", "waits BuildSearchIndex", "started BuildFilterIndex",
        "started BuildSearchIndex"], told.to!string);
    assert(recordsOf(doc.mainView) == [2, 1, 0] && recordsOf(doc.searchView) == [1]);
}

@("LogDocument.requestCancel: a filter or a search that waits for the sort is dropped at once, told cancelled; the sort goes on")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    auto format = new GatedTimes();
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const OperationStarted e) { told ~= "started " ~ e.operation.to!string; });
    doc.events.subscribe((const OperationFinished e) {
        told ~= "finished " ~ e.operation.to!string ~ " " ~ e.result.to!string;
    });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);

    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex) == Document.CancelOutcome.dropped);
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")]));
    assert(doc.requestCancel(Document.Operation.BuildFilterIndex) == Document.CancelOutcome.dropped);
    assert(doc.requestCancel(Document.Operation.BuildFilterIndex) == Document.CancelOutcome.none);
    doc.dispatchEvents();
    assert(told == ["finished BuildSearchIndex Cancelled", "finished BuildFilterIndex Cancelled"], told.to!string);
    format.open();
    waitIdle(doc);
    assert(told.length == 2, "nothing runs after the sort: " ~ told.to!string);
    assert(doc.orderState.shown == ViewOrder.byTime && recordsOf(doc.mainView) == [2, 4, 1, 3, 0, 5]);
}

@("LogDocument.requestCancel: a filter that waits for the sort is dropped alone: the search asked with it runs after the sort, over the view as it was")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    auto format = new GatedTimes();
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const OperationStarted e) { told ~= "started " ~ e.operation.to!string; });
    doc.events.subscribe((const OperationFinished e) {
        told ~= "finished " ~ e.operation.to!string ~ " " ~ e.result.to!string;
    });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);

    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")]));
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    assert(doc.requestCancel(Document.Operation.BuildFilterIndex) == Document.CancelOutcome.dropped);
    doc.dispatchEvents();
    assert(told == ["finished BuildFilterIndex Cancelled"], told.to!string);
    format.open();
    waitIdle(doc);
    assert(told == ["finished BuildFilterIndex Cancelled", "started BuildSearchIndex",
        "finished BuildSearchIndex Completed"], told.to!string);
    assert(recordsOf(doc.mainView) == [2, 4, 1, 3, 0, 5], "the view as it was, sorted");
}

@("LogDocument.dropWaitingFilter: a filter that waits for the sort is dropped, told cancelled, unless the view it would rebuild was left incomplete")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    auto format = new GatedTimes();
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const OperationFinished e) {
        told ~= "finished " ~ e.operation.to!string ~ " " ~ e.result.to!string;
    });
    assert(!doc.dropWaitingFilter(), "nothing waits");
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")]));
    assert(doc.dropWaitingFilter());
    assert(!doc.dropWaitingFilter(), "dropped already");
    doc.dispatchEvents();
    assert(told == ["finished BuildFilterIndex Cancelled"], told.to!string);

    doc._viewStopped = true; // as a cancel of a filter that ran left it
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")]));
    assert(!doc.dropWaitingFilter(), "the view is to be built anew");
}

@("LogDocument.requestCancel: a search told waiting and dropped with the view it would run over waits no more")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;

    auto format = new GatedTimes();
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format);
    scope (exit)
        format.open();
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    doc.filterAnew(SearchFilter.fromChips([SearchChip("A")]), null); // the search goes with the view
    format.open();
    waitIdle(doc);
    assert(!doc.requestCancel(Document.Operation.BuildSearchIndex), "no search waits, none runs");
}

@("LogDocument.startTimeSort: the file lost while a filter and a search wait for the sort: their wait ends by SourceLost")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    auto format = new GatedTimes();
    MemorySource source;
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format, &source);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const SourceLost e) { told ~= "lost"; });
    doc.events.subscribe((const OperationStarted e) { told ~= "started " ~ e.operation.to!string; });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")]));
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    doc.dispatchEvents();
    source.isLost = true;
    format.open();
    waitIdle(doc);
    assert(told == ["lost"], told.to!string);
    assert(!doc.requestCancel(Document.Operation.BuildFilterIndex), "nothing waits any more");
}

@("LogDocument.requestCancel: a search cancelled while it waits for the sort leaves the one before it, its results kept")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    auto format = new GatedTimes();
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format);
    scope (exit)
        format.open();
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    waitIdle(doc);
    const before = recordsOf(doc.searchView);
    assert(before.length > 0);
    string[] told;
    doc.events.subscribe((const OperationStarted e) { told ~= "started " ~ e.operation.to!string; });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A5")]));
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex) == Document.CancelOutcome.dropped);
    format.open();
    waitIdle(doc);
    assert(told.length == 0, "nothing runs after the sort: " ~ told.to!string);
    assert(recordsOf(doc.searchView) == before, "the results of the search before");
}

@("LogDocument.requestCancel: a search cancelled while it waits, a filter asked with it: the search before is repeated over the filter")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.conv : to;

    auto format = new GatedTimes();
    auto doc = canDocument([5, 3, 1, 4, 2, 6], format);
    scope (exit)
        format.open();
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A3")]));
    waitIdle(doc);
    string[] told;
    doc.events.subscribe((const OperationStarted e) { told ~= "started " ~ e.operation.to!string; });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    doc.applyViewFilter(SearchFilter.fromChips([SearchChip("A")]));
    doc.applySearchFilter(SearchFilter.fromChips([SearchChip("A5")]));
    assert(doc.requestCancel(Document.Operation.BuildSearchIndex));
    format.open();
    waitIdle(doc);
    assert(told == ["started BuildFilterIndex", "started BuildSearchIndex"], told.to!string);
    assert(recordsOf(doc.searchView) == [1], "A3 over the filtered view, by time");
}

@("LogDocument.showFileOrder: asked while the sort runs, the sort is given up, the order of the file stays")
unittest
{
    auto format = new GatedTimes();
    auto doc = canDocument([3, 1, 2], format);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
    doc.events.subscribe((const OrderChangeEnded e) { told ~= e.end == OrderChangeEnd.cancelled ? "cancelled" : "other"; });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);

    doc.showFileOrder();
    assert(doc.orderState.phase == OrderChangePhase.none && doc.orderState.asked == ViewOrder.file);
    format.open();
    waitIdle(doc);
    assert(told == ["cancelled"], "the views not replaced");
    assert(doc.orderState.shown == ViewOrder.file && recordsOf(doc.mainView) == [0, 1, 2]);
}

@("LogDocument.startTimeSort: the file lost while the sort runs, it ends cancelled and is asked for no more")
unittest
{
    auto format = new GatedTimes();
    MemorySource source;
    auto doc = canDocument([3, 1, 2], format, &source);
    scope (exit)
        format.open();
    string[] told;
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
    doc.events.subscribe((const OrderChangeEnded e) { told ~= e.end == OrderChangeEnd.cancelled ? "cancelled" : "other"; });
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    source.isLost = true;
    format.open();
    waitIdle(doc);
    assert(told == ["cancelled"]);
    const state = doc.orderState;
    assert(state.shown == ViewOrder.file && state.phase == OrderChangePhase.none);
    assert(state.unavailable == OrderUnavailable.lost);
    assert(!doc._index.behind, "the index wants the order shown again: no pass of the order would come");
}

@("LogDocument.startTimeSort: the file lost while the sort waits for the filter, it waits no more and is told cancelled")
unittest
{
    MemorySource source;
    auto doc = canDocument([3, 1, 2], null, &source);
    auto gate = new GateFilter(0);
    scope (exit)
        gate.open();
    string[] told;
    doc.events.subscribe((const OrderChangeEnded e) { told ~= e.end == OrderChangeEnd.cancelled ? "cancelled" : "other"; });
    doc.applyViewFilter(gate);
    dispatchUntil(doc, () => gate.reached);
    doc.startTimeSort();
    assert(doc.orderState.phase == OrderChangePhase.waitsForPass);
    source.isLost = true;
    gate.open();
    waitIdle(doc);
    const state = doc.orderState;
    assert(state.phase == OrderChangePhase.none && state.asked == ViewOrder.file, "not waiting for good");
    assert(told == ["cancelled"], "the mark of the column goes");
    assert(state.lastEnd == OrderChangeEnd.cancelled);
    assert(state.unavailable == OrderUnavailable.lost && !doc._index.behind);
}

@("LogDocument.orderState: a log without a Time column and a stream can't be sorted, asking does nothing")
unittest
{
    import formats.can.candump : CandumpFormat;
    import formats.plain_text : PlainTextFormat;

    auto text = new MemorySource(1 << 16);
    text.stream = false;
    text.write("b\na\n");
    auto plain = new LogDocument(text, new PlainTextFormat());
    waitIdle(plain);
    assert(plain.orderState.unavailable == OrderUnavailable.noTimeColumn);
    plain.startTimeSort();
    assert(plain.orderState.phase == OrderChangePhase.none);

    auto bytes = new MemorySource(1 << 16);
    bytes.stream = true;
    bytes.write(canAtSeconds([2, 1]));
    auto stream = new LogDocument(bytes, new CandumpFormat());
    waitIdle(stream);
    assert(stream.orderState.unavailable == OrderUnavailable.stream);
    stream.startTimeSort();
    assert(stream.orderState.phase == OrderChangePhase.none);
}

@("LogDocument.startTimeSort: a log in order already, told by its time summary of the load: not offered; asked still, it ends inOrder at once, the rows as they are")
unittest
{
    auto doc = canDocument([1, 2, 3]);
    string[] told;
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
    doc.events.subscribe((const OrderChangeEnded e) {
        told ~= e.end == OrderChangeEnd.inOrder ? "inOrder" : e.end == OrderChangeEnd.shown ? "shown" : "other";
    });
    assert(doc.orderState.unavailable == OrderUnavailable.alreadyByTime, "the summary of the load tells it");
    doc.startTimeSort(); // from a menu opened before it was known
    assert(!doc.passRunning, "no pass: the summary told it");
    doc.dispatchEvents(); // the end told is delivered
    assert(told == ["inOrder"]);
    assert(doc.orderState.shown == ViewOrder.file && doc.orderState.lastEnd == OrderChangeEnd.inOrder);
    doc.showFileOrder();
    waitIdle(doc);
    assert(told == ["inOrder"] && doc.orderState.shown == ViewOrder.file, "shown already: nothing to tell");
}

@("LogDocument: the time summary of a file is built with its load, its order told; out of order, the sort is offered")
unittest
{
    auto inOrder = canDocument([1, 2, 3, 3, 5]);
    waitIdle(inOrder);
    assert(inOrder.orderState.unavailable == OrderUnavailable.alreadyByTime);

    auto shuffled = canDocument([2, 1, 3]);
    waitIdle(shuffled);
    assert(shuffled.orderState.unavailable == OrderUnavailable.none);
}

@("LogDocument.orderState: a log in order that grows is offered the sort while it grows in order no more")
unittest
{
    MemorySource source;
    auto doc = canDocument([1, 2, 3], null, &source);
    assert(doc.orderState.unavailable == OrderUnavailable.alreadyByTime);
    source.write(canAtSeconds([4, 5]));
    dispatchUntil(doc, () => doc.messageCount == 5 && !doc.passRunning);
    assert(doc.orderState.unavailable == OrderUnavailable.alreadyByTime, "on in order");
    source.write(canAtSeconds([2]));
    dispatchUntil(doc, () => doc.messageCount == 6 && !doc.passRunning);
    assert(doc.orderState.unavailable == OrderUnavailable.none, "2 after 5");
}

@("LogDocument.orderState: a record back in time is told, and the sort taken, while the pass that read it goes on")
unittest
{
    MemorySource source;
    auto doc = canDocument([1, 2, 3], null, &source);
    auto gate = new GateFilter(4);
    scope (exit)
        gate.open();
    doc.applyViewFilter(gate);
    waitIdle(doc);
    assert(doc.orderState.unavailable == OrderUnavailable.alreadyByTime);
    auto news = new OrderNews(doc);
    source.write(canAtSeconds([4, 2]));
    dispatchUntil(doc, () => gate.reached); // its records are read, their filter goes on
    doc.dispatchEvents();
    doc.dispatchEvents();
    assert(doc.passRunning && doc.messageCount == 5);
    assert(doc.orderState.unavailable == OrderUnavailable.none && news.take == ["file, asked file, none"], "2 after 4");
    doc.startTimeSort();
    assert(doc.orderState.asked == ViewOrder.byTime && doc.orderState.phase == OrderChangePhase.waitsForPass);
    gate.open();
    waitIdle(doc);
    assert(doc.orderState.shown == ViewOrder.byTime);
}

@("LogDocument.startTimeSort: a log with a Time column but no time at all is not offered the sort; asked, it ends noTimes")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto source = new MemorySource(1 << 16);
    source.stream = false;
    source.write("no time\nnone here\n"); // candump of lines it can't read: no time
    auto doc = new LogDocument(source, new CandumpFormat());
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc);
    string[] told;
    doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
    doc.events.subscribe((const OrderChangeEnded e) { told ~= e.end == OrderChangeEnd.noTimes ? "noTimes" : "other"; });
    assert(doc.orderState.unavailable == OrderUnavailable.noTimeRead, "known before a sort: the time summary tells it");
    doc.startTimeSort();
    waitIdle(doc);
    assert(told == ["noTimes"]);
    const state = doc.orderState;
    assert(state.shown == ViewOrder.file && state.phase == OrderChangePhase.none);
    assert(state.unavailable == OrderUnavailable.noTimeRead && state.lastEnd == OrderChangeEnd.noTimes);
    doc.startTimeSort();
    waitIdle(doc);
    assert(doc.orderState.phase == OrderChangePhase.none && told == ["noTimes", "noTimes"],
        "asked again: no pass, the end told at once");
}

@("LogDocument.orderState: a log of no time that grows records with times can be sorted again")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto source = new MemorySource(1 << 16);
    source.stream = false;
    source.write("no time\n");
    auto doc = new LogDocument(source, new CandumpFormat());
    auto views = new Views(doc);
    dispatchUntil(doc, () => views.mainReady);
    waitIdle(doc);
    doc.startTimeSort();
    waitIdle(doc);
    assert(doc.orderState.unavailable == OrderUnavailable.noTimeRead);

    source.write(canAtSeconds([2, 1]));
    dispatchUntil(doc, () => doc.messageCount == 3 && !doc.passRunning);
    assert(doc.orderState.unavailable == OrderUnavailable.none, "more records: they may have times");
}

version (unittest)
{
    //! What a document tells of its order (OrderStateChanged, OrderReplaced), the state read as it is told
    private final class OrderNews
    {
        string[] told;

        this(LogDocument doc)
        {
            import std.format : format;

            doc.events.subscribe((const OrderReplaced e) { told ~= "replaced"; });
            doc.events.subscribe((const OrderStateChanged e) {
                const state = doc.orderState;
                told ~= format("%s, asked %s, %s", state.shown, state.asked, state.unavailable);
            });
        }

        //! What was told since the last call
        string[] take()
        {
            auto taken = told;
            told = null;
            return taken;
        }
    }
}

@("LogDocument: OrderStateChanged tells a sort asked and its end after the rows replaced, the way back; nothing while nothing changes")
unittest
{
    auto doc = canDocument([3, 1, 2]);
    auto news = new OrderNews(doc);
    foreach (_; 0 .. 5)
        doc.dispatchEvents();
    assert(news.take == [], "told before, once");

    doc.startTimeSort();
    waitIdle(doc);
    doc.dispatchEvents();
    assert(news.take == ["file, asked byTime, none", "replaced", "byTime, asked byTime, none"]);
    doc.showFileOrder();
    waitIdle(doc);
    doc.dispatchEvents();
    assert(news.take == ["byTime, asked file, none", "replaced", "file, asked file, none"]);
}

@("LogDocument: a sort cancelled is told at once, waiting for a pass or running; not again at its end")
unittest
{
    auto format = new GatedTimes();
    auto doc = canDocument([3, 1, 2], format);
    scope (exit)
        format.open();
    auto news = new OrderNews(doc);
    format.arm();
    doc.startTimeSort();
    dispatchUntil(doc, () => format.reached);
    assert(news.take == ["file, asked byTime, none"]);
    doc.cancelOrderChange();
    doc.dispatchEvents();
    assert(news.take == ["file, asked file, none"], "its pass runs still");
    format.open();
    waitIdle(doc);
    doc.dispatchEvents();
    assert(news.take == []);
}

@("LogDocument.orderState: an order the index switched to is not told shown till the rows replaced are")
unittest
{
    auto doc = canDocument([3, 1, 2]);
    auto news = new OrderNews(doc);
    doc.startTimeSort();
    waitUntil(() => doc._index.shownOrder == ViewOrder.byTime, "the order by time");
    assert(doc.passRunning, "its end is not dispatched yet");
    const state = doc.orderState;
    assert(state.shown == ViewOrder.file && state.asked == ViewOrder.byTime && state.phase == OrderChangePhase.runs);
    waitIdle(doc);
    doc.dispatchEvents();
    assert(news.take == ["file, asked byTime, none", "replaced", "byTime, asked byTime, none"]);
}

@("LogDocument: OrderStateChanged tells the load done, a log in order that grows a record back, a log of no time that grows one with a time")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto source = new MemorySource(1 << 16);
    source.stream = false;
    source.write(canAtSeconds([1, 2, 3]));
    auto doc = new LogDocument(source, new CandumpFormat());
    auto news = new OrderNews(doc);
    waitIdle(doc);
    doc.dispatchEvents();
    auto told = news.take;
    assert(told.length && told[$ - 1] == "file, asked file, alreadyByTime");
    source.write(canAtSeconds([4]));
    dispatchUntil(doc, () => doc.messageCount == 4 && !doc.passRunning);
    doc.dispatchEvents();
    assert(news.take == [], "on in order");
    source.write(canAtSeconds([2]));
    dispatchUntil(doc, () => doc.messageCount == 5 && !doc.passRunning);
    doc.dispatchEvents();
    assert(news.take == ["file, asked file, none"], "2 after 4");

    auto timeless = new MemorySource(1 << 16);
    timeless.stream = false;
    timeless.write("no time\n");
    auto other = new LogDocument(timeless, new CandumpFormat());
    waitIdle(other);
    other.dispatchEvents();
    auto otherNews = new OrderNews(other);
    timeless.write(canAtSeconds([2, 3]));
    dispatchUntil(other, () => other.messageCount == 3 && !other.passRunning);
    other.dispatchEvents();
    assert(otherNews.take == ["file, asked file, alreadyByTime"]);
}

@("LogDocument: OrderStateChanged tells the file lost, idle or while the sort runs")
unittest
{
    MemorySource source;
    auto idle = canDocument([3, 1, 2], null, &source);
    auto news = new OrderNews(idle);
    source.isLost = true;
    foreach (_; 0 .. 3)
        idle.dispatchEvents();
    assert(news.take == ["file, asked file, lost"]);

    auto format = new GatedTimes();
    auto sorted = canDocument([3, 1, 2], format, &source);
    scope (exit)
        format.open();
    news = new OrderNews(sorted);
    format.arm();
    sorted.startTimeSort();
    dispatchUntil(sorted, () => format.reached);
    source.isLost = true;
    foreach (_; 0 .. 3)
        sorted.dispatchEvents();
    assert(news.take == ["file, asked byTime, none", "file, asked byTime, lost"], "not only at the end of its pass");
    format.open();
    waitIdle(sorted);
    sorted.dispatchEvents();
    assert(news.take == ["file, asked file, lost"]);
}

@("LogDocument: OrderStateChanged tells what a sort found, though the summary and the records are the same")
unittest
{
    auto doc = canDocument([3, 1, 2]);
    auto news = new OrderNews(doc);
    doc._order.passEnded(true, OrderChangeEnd.inOrder, doc.messageCount); // as of a log whose summary can't tell
    foreach (_; 0 .. 3)
        doc.dispatchEvents();
    assert(news.take == ["file, asked file, alreadyByTime"]);
}

@("LogDocument: the times after the summary are read once for the records there are, not in every round")
unittest
{
    MemorySource source;
    auto doc = canDocument([1, 2, 3], new GatedTimes(), &source);
    doc.dispatchEvents();
    doc.orderState;
    const before = GatedTimes.timesReadHere;
    foreach (_; 0 .. 10)
    {
        doc.dispatchEvents();
        doc.orderState;
    }
    assert(GatedTimes.timesReadHere == before, "nothing new");

    source.write(canAtSeconds([4, 5]));
    dispatchUntil(doc, () => doc.messageCount == 5 && !doc.passRunning);
    foreach (_; 0 .. 10)
        doc.dispatchEvents();
    assert(GatedTimes.timesReadHere - before == 2, "the two added, once");
    runAndWait(doc, () => doc.applyViewFilter(new GateFilter(size_t.max)));
    assert(GatedTimes.timesReadHere - before == 2, "a filter adds no record");
}

@("LogDocument.orderState: while the file loads the records can't be sorted, asking does nothing")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto source = new MemorySource(1 << 20);
    source.stream = false;
    source.write(canAtSeconds([2, 1]));
    auto doc = new LogDocument(source, new CandumpFormat());
    assert(doc.passRunning, "the load runs: its end is told by a dispatch");
    assert(doc.orderState.unavailable == OrderUnavailable.loading);
    doc.startTimeSort();
    waitIdle(doc);
    assert(doc.orderState.unavailable == OrderUnavailable.none);
    assert(doc.orderState.shown == ViewOrder.file && doc.orderState.lastEnd == OrderChangeEnd.none);
}

@("LogDocument.startTimeSort: asked while the pass of the load still builds the time summary, it waits for it; of records in order it ends inOrder, the views in the order of the file")
unittest
{
    auto format = new GatedTimes();
    auto doc = summaryHeld(format, 20);
    scope (exit)
        format.open();
    doc.startTimeSort();
    const state = doc.orderState;
    assert(state.asked == ViewOrder.byTime && state.phase == OrderChangePhase.waitsForPass);
    assert(state.waitsFor == OrderWait.otherPass && state.unavailable == OrderUnavailable.none);
    format.open();
    waitIdle(doc);
    assert(doc.orderState.shown == ViewOrder.file && doc.orderState.lastEnd == OrderChangeEnd.inOrder);
    assert(doc.leaseRecords.records.timeBlocks.length == 20, "the summary was not cut short");
    assert(doc.orderState.unavailable == OrderUnavailable.alreadyByTime);
}

@("LogDocument.cancelOrderChange: a sort that waits for the time summary of the load is dropped, the summary goes on, no order is built")
unittest
{
    auto format = new GatedTimes();
    auto doc = summaryHeld(format, 20);
    scope (exit)
        format.open();
    size_t ends;
    doc.events.subscribe((const OrderChangeEnded e) { ++ends; });
    doc.startTimeSort();
    doc.cancelOrderChange();
    assert(doc.orderState.phase == OrderChangePhase.none);
    format.open();
    waitIdle(doc);
    assert(ends == 0 && doc.orderState.lastEnd == OrderChangeEnd.none, "no pass of the order");
    assert(doc.leaseRecords.records.timeBlocks.length == 20);
}

version (unittest)
{
    //! A file of `blocks` blocks of the time summary, in time order, of `format`, loaded: the pass of the load, its end
    //! told, is held at the summary by the times of `format`, armed (GatedTimes). More than summaryTail records (16
    //! blocks), or their order is read past the summary at once (TimeOrderReader); less than a part of the load
    //! (LogIndex.followRecords), so that the load ends before the summary
    private LogDocument summaryHeld(GatedTimes format, size_t blocks)
    {
        assert(blocks * 4096 > 65_536, "the summary far enough behind");
        auto source = new MemorySource(1 << 23);
        source.stream = false;
        source.write(canLines(1, blocks * 4096));
        format.arm(); // the load reads no time: its summary is held
        auto doc = new LogDocument(source, format);
        auto views = new Views(doc);
        dispatchUntil(doc, () => views.mainReady && format.reached && doc.state.loaded);
        assert(doc.passRunning && doc._pass == PassNow.views);
        return doc;
    }
}

@("LogDocument: a CAN trace empty when opened is opened anew by its header, which tells the base of its numbers")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_document_empty.asc");
    write(path, "");
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("vector-asc"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    size_t wanted;
    doc.events.subscribe((const ReopenWanted e) {
        ++wanted;
        assert(e.why == ReopenWanted.Why.formatTold && e.told.id == "vector-asc");
    });
    appendTo(path, "date Tue Nov 3 02:22:01.123 pm 2026\nbase dec  timestamps absolute\n"
        ~ "   0.500000 1  291             Rx   d 2 16 32\n");
    pollAfter(doc, LogDocument.detectWait);
    pollAfter(doc, LogDocument.detectWait);
    doc.dispatchEvents();
    assert(wanted == 1);
}

@("LogDocument.statistics: counted while wanted, told by LogStatisticsChanged, the log polled meanwhile; no operation")
unittest
{
    import formats.logcat : LogcatFormat;
    import log_core.log_level : LogLevel;

    auto source = new MemorySource(1 << 20);
    source.stream = false; // a file being written
    source.write("E/Tag( 1): one\nI/Tag( 1): two\n");
    auto doc = new LogDocument(source, new LogcatFormat(LogcatFormat.Variant.Brief));
    scope (exit)
        doc.destroy();
    size_t told, started;
    doc.events.subscribe((const LogStatisticsChanged e) { ++told; });
    doc.events.subscribe((const OperationStarted e) { ++started; });
    waitIdle(doc);
    assert(doc.statistics == LogStatistics.init && told == 0, "not wanted");

    doc.wantStatistics(true);
    assert(doc.statistics.state == LogStatistics.State.counting);
    dispatchUntil(doc, () => doc.statistics.state == LogStatistics.State.complete && told == 1);
    assert(doc.statistics.records.levels.byLevel[LogLevel.Error] == 1 && doc.statistics.records.levels.byLevel[LogLevel.Info] == 1);

    source.write("E/Tag( 1): three\n");
    dispatchUntil(doc, () => doc.statistics.records.levels.byLevel[LogLevel.Error] == 2 && told == 2);
    assert(told == 2 && doc.statistics.state == LogStatistics.State.complete);
    assert(started == 1, "the load only");
}

@("LogDocument.state: the share of the load while the log is loaded")
unittest
{
    import formats.logcat : LogcatFormat;

    auto source = new MemorySource(1 << 20);
    source.write("E/Tag( 1): one\n");
    source.end();
    auto doc = new LogDocument(source, new LogcatFormat(LogcatFormat.Variant.Brief));
    scope (exit)
        doc.destroy();
    assert(doc.state.loading && doc.state.loadShare == 0, "nothing of the load is told yet");
    dispatchUntil(doc, () => doc.state.loaded);
    assert(!doc.state.loading && doc.state.loadShare == 1);
}

@("LogDocument.statistics: counted whole once, a log that grows catches up; its format replaced, it is counted as at first")
unittest
{
    import domain.index.statistics_counts : LevelTally;
    import formats.logcat : LogcatFormat;

    auto source = new MemorySource(1 << 20);
    source.stream = false; // a file being written
    source.write("E/Tag( 1): one\n");
    auto doc = new LogDocument(source, new LogcatFormat(LogcatFormat.Variant.Brief));
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    doc.wantStatistics(true);
    assert(doc.statistics.state == LogStatistics.State.counting);
    dispatchUntil(doc, () => doc.statistics.state == LogStatistics.State.complete);

    doc.wantStatistics(false); // the next record is found and not counted
    source.write("E/Tag( 1): two\n");
    dispatchUntil(doc, () => doc.messageCount == 2);
    doc.wantStatistics(true);
    assert(doc.statistics.state == LogStatistics.State.catchingUp);
    dispatchUntil(doc, () => doc.statistics.state == LogStatistics.State.complete);
    waitIdle(doc); // the pass that counted told its end: the format is replaced at once

    doc.replaceFormat(new LogcatFormat(LogcatFormat.Variant.Brief), "");
    assert(doc.statistics.state == LogStatistics.State.counting && doc.statistics.records.levels == LevelTally.init, "not as if they were all");
    dispatchUntil(doc, () => doc.statistics.state == LogStatistics.State.complete);
}

@("LogDocument.statistics: a poll due as a portion is counted goes before the next one: the new bytes don't wait for the whole count")
unittest
{
    import log_core.log_level : LogLevel;
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    enum line = "E/T( 1): a\n";
    enum portion = LogIndex.statisticsPortion;
    const path = buildPath(tempDir(), "log_document_levels_poll.log"); // a file: its new bytes are told by a poll alone
    write(path, line.replicate(portion + 1));
    scope (exit)
        remove(path);
    auto doc = openWithTestClock(path, FormatChoice("logcat"), ChoiceOrigin.picked);
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    ulong[] counted; // as each pass that counted told
    doc.events.subscribe((const LogStatisticsChanged e) { counted ~= doc.statistics.records.levels.byLevel[LogLevel.Error]; });

    doc.wantStatistics(true);
    doc.dispatchEvents(); // the first portion is being counted
    assert(doc.passRunning);
    appendTo(path, line);
    testNow += pastPoll;
    dispatchUntil(doc, () => doc.statistics.state == LogStatistics.State.complete && counted.length > 1);
    assert(counted == [portion, portion + 2], "read before the rest was counted");
}

@("LogDocument.statistics: a search with nothing to look in ends at once, not with the count for the statistics")
unittest
{
    import formats.logcat : LogcatFormat;

    auto source = new MemorySource(1 << 20);
    source.write("E/Tag( 1): one\n");
    source.end();
    auto doc = new LogDocument(source, new LogcatFormat(LogcatFormat.Variant.Brief));
    scope (exit)
        doc.destroy();
    waitIdle(doc);
    doc.applyViewFilter(new ConstFilter(false));
    waitIdle(doc);
    doc.wantStatistics(true); // behind from now on
    doc.applySearchFilter(new ConstFilter(true));
    assert(!doc._searching && doc.passRunning, "the count runs, the search is over");
    dispatchUntil(doc, () => doc.statistics.state == LogStatistics.State.complete);
}

version (unittest)
{
    import domain.index.test_store : ContinuedLines, PayloadFilter;

    /// A file of "one" and "two", the last unfinished, that grows by MemorySource.write
    private LogDocument unfinishedDocument(out MemorySource source, bool stream = false)
    {
        source = new MemorySource(size_t(4096));
        source.stream = stream;
        source.write("10:00 one\n10:01 two\n");
        auto doc = new LogDocument(source, new ContinuedLines());
        waitIdle(doc);
        return doc;
    }
}

@("LogDocument: the last record of a file and of a stream is shown while it may still grow, each growth is told")
unittest
{
    import std.conv : to;

    foreach (stream; [false, true])
    {
        MemorySource source;
        auto doc = unfinishedDocument(source, stream);
        assert(realIndexes(doc.mainView) == [0, 1] && doc.state.loaded);
        TextGrown[] told;
        doc.events.subscribe((const TextGrown e) { told ~= e; });

        source.write(" more\n");
        waitIdle(doc);
        source.write(" and more\n");
        waitIdle(doc);
        assert(told == [TextGrown(1, GrownRow(GrownRow.Fate.stayed, 1)), TextGrown(1, GrownRow(GrownRow.Fate.stayed, 1))], "though no row moved");
        DocumentItem item;
        assert(doc.mainView.fetchItem(1, item) && item.message.payloadText.to!string == "two\n more\n and more");
    }
}

@("LogDocument: the last record of /dev/kmsg is shown, in UTF-16 with a byte order mark too, and its dictionary once it comes")
unittest
{
    import formats.dmesg : DmesgFormat;
    import log_core.text.text_format : inEncoding;
    import log_core.text_encoding : TextEncoding, utf16Bytes;
    import std.conv : to;

    foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16le, TextEncoding.utf16be])
        foreach (records; [1, 2])
        {
            string of(string s) => encoding == TextEncoding.utf8 ? s : cast(string) utf16Bytes(s, encoding);
            auto source = new MemorySource(size_t(4096));
            source.write(of("\uFEFF" ~ (records == 2 ? "6,1,100,-;first\n" : "") ~ "3,2,200,-;panic\n"));
            auto doc = new LogDocument(source, inEncoding(new DmesgFormat(DmesgFormat.Variant.Kmsg), encoding));
            waitIdle(doc);
            string last()
            {
                DocumentItem item;
                assert(doc.mainView.itemsCount == records && doc.mainView.fetchItem(records - 1, item), encoding.to!string);
                return item.message.payloadText.to!string;
            }

            assert(last == "panic");
            source.write(of(" SUBSYSTEM=usb\n DEV"));
            waitIdle(doc);
            assert(last == "panic\n SUBSYSTEM=usb");
        }
}

@("LogDocument: a row a growth took out of the views is told in the round it goes, with the rows that came")
unittest
{
    MemorySource source;
    auto doc = unfinishedDocument(source);
    runAndWait(doc, () => doc.applyViewFilter(new PayloadFilter("more", lacks: true)));
    runAndWait(doc, () => doc.applySearchFilter(new PayloadFilter("o")));
    assert(realIndexes(doc.searchView) == [0, 1]);
    TextGrown[] told;
    doc.events.subscribe((const TextGrown e) { if (e.moved) told ~= e; });

    source.write(" more\n10:02 oh\n");
    // Each round leaves the views with the row untouched or told: never gone untold
    size_t record;
    dispatchUntil(doc, () {
        const gone = !(doc.mainView.recordAt(1, record) && record == 1);
        assert(gone == (told.length == 1));
        return gone;
    });
    assert(told == [TextGrown(1, GrownRow(GrownRow.Fate.left, 1), GrownRow(GrownRow.Fate.left, 1))]);
    waitIdle(doc);
    assert(realIndexes(doc.mainView) == [0, 2] && realIndexes(doc.searchView) == [0, 2] && told.length == 1);
}

@("LogDocument: a growth is checked though its pass was stopped")
unittest
{
    MemorySource source;
    auto doc = unfinishedDocument(source);
    auto search = new PayloadFilter("more", held: true);
    scope (exit)
        search.open(); // a failed check mustn't leave the pass held: the document joins it
    runAndWait(doc, () => doc.applySearchFilter(search));
    TextGrown[] told;
    doc.events.subscribe((const TextGrown e) { if (e.moved) told ~= e; });

    source.write(" more\n10:02 hold\n");
    dispatchUntil(doc, () => search.reached);
    assert(doc.setAnchor(0, true).pending, "the pass is asked to stop");
    search.open();
    waitIdle(doc);
    assert(told.length == 1 && told[0] == TextGrown(1, GrownRow(GrownRow.Fate.stayed, 1), GrownRow(GrownRow.Fate.came, 0)));
    assert(realIndexes(doc.searchView) == [0, 1]);
}

@("LogDocument: no row is told moved by a growth in views a filter asked meanwhile builds anew")
unittest
{
    MemorySource source;
    auto doc = unfinishedDocument(source);
    auto search = new PayloadFilter("more", held: true);
    scope (exit)
        search.open();
    runAndWait(doc, () => doc.applySearchFilter(search));
    size_t told;
    doc.events.subscribe((const TextGrown e) { told += e.moved; });

    source.write(" more\n10:02 hold\n");
    dispatchUntil(doc, () => search.reached);
    doc.applyViewFilter(new PayloadFilter("more"));
    search.open();
    waitIdle(doc);
    assert(told == 0 && realIndexes(doc.mainView) == [1]);
}

@("LogDocument: a growth is told as it is read, not after the search that goes on over the lines after it")
unittest
{
    MemorySource source;
    auto doc = unfinishedDocument(source);
    auto search = new PayloadFilter("more", held: true);
    scope (exit)
        search.open(); // a failed check mustn't leave the pass held: the document joins it
    runAndWait(doc, () => doc.applySearchFilter(search));
    TextGrown[] told;
    doc.events.subscribe((const TextGrown e) { told ~= e; });

    source.write(" more\n10:02 hold\n");
    dispatchUntil(doc, () => search.reached);
    doc.dispatchEvents(); // what was told before the search began
    assert(doc.passRunning && told == [TextGrown(1, GrownRow(GrownRow.Fate.stayed, 1))], "its row is read again at once");
    search.open();
    waitIdle(doc);
    assert(told[1 .. $] == [TextGrown(1, GrownRow(GrownRow.Fate.stayed, 1), GrownRow(GrownRow.Fate.came, 0))], "found by its new text");
}

@("LogDocument: an anchor set while the pass that read a growth runs keeps its row: it doesn't go and come back")
unittest
{
    MemorySource source;
    auto doc = unfinishedDocument(source);
    auto filter = new PayloadFilter("more", lacks: true, held: true);
    scope (exit)
        filter.open(); // a failed check mustn't leave the pass held: the document joins it
    runAndWait(doc, () => doc.applyViewFilter(filter));
    size_t moved;
    doc.events.subscribe((const TextGrown e) { moved += e.main.moved; });
    doc.events.subscribe((const AnchorApplied e) { moved += e.rows.main; });

    source.write(" more\n10:02 hold\n");
    dispatchUntil(doc, () => filter.reached);
    assert(doc.setAnchor(1, true).pending);
    filter.open();
    waitIdle(doc);
    assert(moved == 0 && realIndexes(doc.mainView) == [0, 1, 2] && realIndexes(doc.searchView) == [1]);
}
