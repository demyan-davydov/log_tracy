//! What the UI knows of an open log: the Document (its views, filter, search, anchors, its
//! format and the choice to open it so again, the descriptions its records are decoded by,
//! read in the background, the files sent in it), the DocumentView (the rows of one view), the
//! order the views show the records in (OrderState: the order of the file, or by time; the views held so that no
//! records are merged into them meanwhile, holdMerges) and the events a document publishes.
module domain.document;

import log_core.log_message;
import log_core.log_filter : LogFilter;
import utils.tr_text : TrText;
import core.time : Duration;

import domain.attachments : Attachment, AttachmentBytes;
public import domain.index.statistics_counts : ColumnCounts, CountedRecords, ValueCount;
import domain.index.record_store : RecordsLease;
public import domain.index.time_sort_run : OrderChangeEnd, ViewOrder;
public import domain.order_request : OrderChangePhase;
import domain.document_id;
public import domain.known_format : FormatTold, KnownFormat;
import log_core.log_format : ChoiceOrigin, ColumnInfo, FormatChoice, FormatInfo, LogFormat;
import domain.document_item;
import formats.registry : DetectedFormat;
import domain.anchors;

import utils.event_bus.event_bus_interface : SignalConsumer;
import log_core.byte_source : ByteSource;

//! Why Document.setAnchor changed nothing
enum AnchorRefusal
{
    none, /// not refused: the anchor is as asked
    unavailable, /// the document can't change: its source is lost, or there is no such message
    gone, /// the message went with the head of the log (the ring of a stream)
    limit, /// no room for another anchor (Anchors.MaxAnchors)
}

//! What the descriptions of a document's format are (Document.descriptions)
struct DescriptionsState
{
    //! The descriptions the records are decoded by, empty for none; of a document that can't
    //! be read, those it would be opened with again (formatChoice)
    string taken;
    bool folder; /// `taken` is a folder of them, not a file
    TrText leftOut; /// what files of the folder `taken` were left out and why; empty for none
    //! The descriptions being read (loadDescriptions, the opening of a choice with them),
    //! or that couldn't be; empty for none
    string read;
    bool reading; /// `read` is being read: until the format read is taken
    TrText problem; /// why `read` couldn't be read
}

//! The views the row of a message came into or left in place, the other rows as they were: an anchor was set or cleared
//! (AnchorChange). False of a view that shows the message as before, though its row may read
//! otherwise, or still doesn't show it
struct RecordRows
{
    size_t message; /// (DocumentItem.realIndex)
    bool main; /// its row came into the main view, or left it
    bool search; /// its row came into the search view, or left it

    //! A row came or went in a view: the tables follow it, else they only read or paint their rows again
    bool moved() const pure nothrow @nogc @safe
    {
        return main || search;
    }
}

//! What Document.setAnchor did: true if the anchor is as asked now
struct AnchorChange
{
    AnchorRefusal refusal;
    //! Taken while a pass of the index runs: the views list it, or not, once the pass stops
    //! for it, AnchorApplied tells the rows that changed then
    bool pending;
    RecordRows rows; /// the rows that came or went, of a change applied at once (not pending)

    bool opCast(T : bool)() const pure nothrow @nogc @safe
    {
        return refusal == AnchorRefusal.none;
    }
}

//! The rows of one view of a document. What the view shows (loading, ready,
//! failed...) is told by the operation events of the document, see
//! ui.main_view_fsm and ui.search_view_fsm. Under one version of a view its positions keep their records, but a view
//! sorted by time whose records were merged as the log grew (OrderReplaced.tailMerged): the positions from the
//! first one replaced on show other records, and there are more of them (fewer maybe in a view whose filter or search was
//! stopped, which has no content to show); and one a message came into or left in place (RecordRows): the positions after it
//! moved by one.
interface DocumentView
{
    size_t itemsCount() nothrow @nogc;

    bool fetchItem(size_t index, scope ref DocumentItem item);

    //! @brief The record (its realIndex) at the position `index`, as fetchItem finds it but not read: cheap, for
    //!   many rows (the records of a selection). Each record once; while they rise with the positions (recordsRise),
    //!   a run of positions whose records follow one another is found by its ends (ui/table_script, pickedRecordsOf)
    //! @return false past the rows, or for a row gone with the head of the log
    bool recordAt(size_t index, out size_t record) nothrow;

    //! @returns true if the records rise with the positions (the order of the file); false while the view is sorted by
    //!   time, even by an order equal to the file's (the identity): recordRunsOf tells them then. Its callers take a
    //!   path of their own while true (the records of rows found by a few recordAt, table_script.pickedRecordsOf),
    //!   which calls nothing of theirs under the lock of the index, as recordRunsOf calls `run`
    bool recordsRise() nothrow;

    //! @brief Tells `run(record, count)` the records of the positions [positionFirst, positionLast] as runs of
    //! records that follow one another, in the order of the positions; the positions gone or past the rows are
    //! skipped. A false from `run` stops it. `run` is called under the lock of the index: it only takes what it is told.
    //! Of any view; while the records rise (recordsRise) a caller finds the
    //! runs by recordAt at their ends as cheaply
    void recordRunsOf(size_t positionFirst, size_t positionLast,
        scope bool delegate(size_t record, size_t count) nothrow run);

    //! @brief Tells `run(position, count)` the positions that show the records [recordFirst, recordLast] as runs of
    //! positions, in the order of the records: one run while the records rise with the positions, many when they
    //! are sorted by time. Positions gone with the head of the log are told too (firstPosition). A false from `run` stops it;
    //! it is called under the lock of the index, as of recordRunsOf
    void positionRunsOf(size_t recordFirst, size_t recordLast,
        scope bool delegate(size_t position, size_t count) nothrow run);

    //! @brief The position in the view of the message with index `realIndex`
    //! @return false if the view doesn't show that message
    bool positionOf(size_t realIndex, out size_t position);

    //! The first position of the view: the rows before it went with the head of the log (the
    //! ring of a stream), the positions of the others stay. A view built anew (a filter, a search)
    //! begins at its own first, lower too
    size_t firstPosition() nothrow @nogc;

    //! @brief The position in the view of the message `realIndex`, or of the first
    //! message after it the view shows, else of its last row (Go to Message)
    //! @return false if the view is empty
    bool nearestPositionOf(size_t realIndex, out size_t position);
}

//! Why a stream shows no record yet: what the window says over its empty table
enum StreamWait
{
    none, //! not a stream, or its records are there (or it ended, with nothing to say of that)
    connecting, //! the server or the port is not there yet, or gone (a local port that can't be bound): tried again
    waiting, //! connected, no record came yet (bytes may have: a line whose columns are not told)
    unkept, //! its bytes can't be kept (DocumentState.spoolFailed) and no record came of them
}

//! @brief StreamWait of a stream's document with no record: one that expects bytes, or one
//! that ended because they can't be kept (unkept)
StreamWait streamWaitOf(in DocumentState state) pure nothrow @nogc @safe
{
    // Not while bytes taken are being split (a capture opened anew): there is nothing to wait for
    if (state.records > 0 || !state.indexed)
        return StreamWait.none;
    if (state.spoolFailed)
        return StreamWait.unkept; // ended by it: nothing will come
    if (!state.expectsMore)
        return StreamWait.none;
    return state.link == ByteSource.Link.online ? StreamWait.waiting : StreamWait.connecting;
}

//! Whether why a stream waits (streamWaitOf) can be told while its bytes are `splitting`
bool streamWaitSettled(in DocumentState state, bool splitting) pure nothrow @nogc @safe
{
    // Records leave nothing to wait for; without them the pass may yet bring the first one
    return state.records > 0 || !splitting;
}

//! @brief What the tab of a stream shows of it, kind-free (StreamStatusChanged): the connection,
//! whether the stream ended or failed, whether bytes are coming now
struct StreamStatus
{
    ByteSource.Link link = ByteSource.Link.online;
    bool ended; //! no byte will come
    //! What comes can't be kept or seen: its spool can't be written, the source can't be read
    //! (DocumentState.sourceLost: a mapping that can't follow the spool too), or a pass over what
    //! came failed (DocumentState.error)
    bool failed;
    bool receiving; //! bytes came lately (StreamReport.receivingHold)
}

//! @brief StreamStatus of a document in `state` (failed too once the document is done for,
//! DocumentState.error); `receiving` is decided by the document's clock (StreamReport)
StreamStatus streamStatusOf(in DocumentState state, bool receiving) pure nothrow @nogc @safe
{
    const failed = state.doneFor || state.sourceLost;
    return StreamStatus(state.link, !state.expectsMore, failed, receiving);
}

//! How many records the views of a document list, at one moment (Document.viewCounts): read together, so a view never seems to
//! list more than there is
struct ViewCounts
{
    size_t total; /// the records kept: those that went with the head of a stream's log are not
    size_t shown; /// the rows of the main view
    size_t found; /// the rows of the search view: what the search found and the anchored messages
    bool filtered; /// the main view shows what a filter lets through, not every record
    size_t unshown; /// the last of the records, loaded but not shown yet by views sorted by time (LogIndex.Unshown)
}

//! How far a document has got with its log, at one moment, and what it told of its stream last
//! (Document.state)
struct DocumentState
{
    ulong loadedBytes; /// the bytes split into records so far
    ulong totalBytes; /// the bytes of the log (Document.byteSize)
    ulong receivedBytes; /// those that came, taken into the log or not yet (ByteSource.State.received)
    //! The records that can be read (the length of Records): those before a message
    //! still open stay out until it closes (PartedFormat)
    size_t records;
    //! Where the live part begins: the ring of a stream let the bytes before `head` go, and the
    //! records before `firstRecord`, whose numbers the records left keep. 0 for a log that keeps all
    size_t head;
    size_t firstRecord; /// ditto
    //! Opened anew over a capture whose head had gone already: its records count from 0, how many
    //! went before them is not known
    bool openedTrimmed;
    bool loaded; /// the load reached the end of the log once (a source may grow after)
    float loadShare = 0; /// of `loading`: the share loaded, 0..1
    size_t attachments; /// the files sent in the log found so far (Document.attachments lists them)
    bool sourceLost; /// its source is lost to it (Document.sourceLost)
    bool expectsMore; /// bytes of the log are on their way (ByteSource.Flow.expectsMore)
    ByteSource.Link link = ByteSource.Link.online; /// the connection to the source
    bool spoolFailed; /// the bytes of a stream can't be kept (ByteSource.State.spoolFailed)
    //! The bytes of the log aren't those written once (ByteSource.State.damaged): it is read whole, some of its
    //! records may be wrong. Told once it ended
    bool damaged;
    //! Every record of the bytes taken is found: a record cut by their end waits for its rest,
    //! and so do the records held for the parts of a message that is still open (a source that
    //! ended lets them out). Nothing is left to split, not "all of it can be read"
    bool indexed;
    //! The log is complete now: nothing is on its way and every record of what came is found.
    //! Not `loaded`, which is once for good: a log that grows is not complete until it is
    //! caught up with again
    bool complete() const pure nothrow @nogc @safe
    {
        return !expectsMore && indexed;
    }
    //! Why the document is done for: its load, or a pass over what came later, failed (the
    //! file was lost meanwhile, say); empty if it isn't
    TrText error;
    //! The log is being loaded for the first time, whatever its filters do: not loaded yet, neither failed nor lost
    bool loading() const scope pure nothrow @nogc @safe
    {
        return !loaded && error.empty && !sourceLost;
    }
    //! The document is done for: it failed (error), or the bytes of its stream can't be kept
    //! (spoolFailed). Nothing brings it back, its tab could only be closed; one whose source is
    //! lost is not: Retry opens it anew
    bool doneFor() const scope pure nothrow @nogc @safe
    {
        return !error.empty || spoolFailed;
    }
    //! The document may be given to one who opens its log (a tab, an AI session): it isn't done
    //! for (doneFor) and its source isn't lost. A lost one is not given out: the file may be
    //! readable again, and a document opened now reads it; its own tab retries it (Retry)
    bool mayBeTaken() const scope pure nothrow @nogc @safe
    {
        return !doneFor && !sourceLost;
    }
    //! The load goes on: it hasn't reached the end of the log (loaded), and it will go on, its
    //! source not lost and the document not done for (doneFor). A stream: true until its first pass
    //! is over, false after it while more comes (streamGoesOn tells that)
    bool loadGoesOn() const scope pure nothrow @nogc @safe
    {
        return !loaded && !sourceLost && !doneFor;
    }
    //! A stream goes on past its load: what it had at first is loaded, and more records of it will come, its
    //! source not lost and the document not done for (expectsMore alone may stay true of such a one: another
    //! document follows the same source, or bytes came that this one takes no more)
    bool streamGoesOn() const scope pure nothrow @nogc @safe
    {
        return loaded && expectsMore && !sourceLost && !doneFor;
    }
    //! What the document told of its stream last (StreamWaitChanged, StreamStatusChanged): a view
    //! that begins with a document open for long starts from it, the events that told it are gone.
    //! `streamStatusTold` false: no status told yet (the first one comes)
    StreamWait streamWait;
    StreamStatus streamStatus; /// ditto
    bool streamStatusTold; /// ditto
}

interface Document
{
    enum Operation
    {
        None,
        BuildOffsetIndex, // the load of the file: can not be cancelled by user
        BuildFilterIndex,
        BuildSearchIndex,
    }

    /// Subscription point for OperationWaits / OperationStarted / OperationProgress / OperationFinished.
    SignalConsumer events();

    /// Delivers queued events to subscribers. Must be called from the UI thread.
    void dispatchEvents();

    DocumentView mainView();

    DocumentView searchView();

    //! The format of the document, null if there is none
    const(LogFormat) format();

    //! The format the document reads its log by (KnownFormat.choice), whatever told it; unset for a document without one
    final FormatChoice formatChoice() const
    {
        return knownFormat.choice;
    }

    //! The format as the document knows it now: the choice, whether it was detected or chosen, by enough of the log or not
    KnownFormat knownFormat() const;

    //! @brief What the bytes taken of a stream tell of its format, whatever format it is open
    //! in; DetectedFormat.init before the first of them and for a
    //! file (detected by its path: ui/detected_formats)
    DetectedFormat detectedStreamFormat();

    //! @brief The same log opened anew in the format `choice` (`origin`: where it comes from)
    //! over the same bytes, when they can't be had again (a stream: a new connection would
    //! be a new capture); null where the log is opened anew by its path. The new document may take
    //! the place of this one, or be read beside it: both follow the source they share, whose head
    //! goes as far as both let it go (SharedSource)
    //! @throws Exception if the format can't read it
    Document reopenedOver(FormatChoice choice, ChoiceOrigin origin);

    //! @brief Whether a log opened anew is still this one: a rotation may have put another file at the path
    //! @param other - of the same path: opened while the source of this one is not lost, over it (reopenedOver) if that
    //!   gives a document (one source: the same log, nothing is compared)
    //! @returns true if it has no fewer bytes and the same first ones: those a format is detected by
    //!   (formats/registry.detectionHeadSize), a difference after them is not seen
    bool isSameLog(Document other);

    //! @brief Its holder follows it no more (it asked to be opened anew, ReopenWanted, and that
    //! failed): its source is lost to it from then on (sourceLost, SourceLost with the next
    //! dispatchEvents), so a Retry opens it anew by its path; a stream takes no more bytes, which
    //! nobody would trim (RingSource.stopTaking)
    void giveUp();

    //! What the descriptions of its format are: those the records are decoded by, those being
    //! read or that couldn't be (DescriptionsChanged tells a change)
    DescriptionsState descriptions() const;

    //! @brief Decodes the records by the descriptions at `path` (a file or a folder of them),
    //! read on a thread of their own: the log is shown meanwhile, decoded as before. Once
    //! read, the format is replaced by the same records decoded another way: their numbers
    //! and anchors stay, the filter and the search are built again, formatChoice takes
    //! `path` (FormatReplaced). A read that fails changes nothing but `descriptions`. The
    //! last request wins: a read asked before it is given up, its result dropped. The same
    //! path again is read again. Nothing for a format that takes no descriptions
    //! (formats/registry: takesDescriptions)
    //! @param path - empty: decode without descriptions (at once, nothing to read)
    void loadDescriptions(string path);

    //! The number of records of the log found so far: grows while the file
    //! loads, all of them once it is loaded
    size_t messageCount() nothrow @nogc;

    //! The size of the log in bytes; kept once its file is lost
    ulong byteSize() nothrow @nogc;

    //! @brief The records of the log found so far, for a reader of its own on any thread
    //! (another holder of the document): they stay readable while the lease is held, the
    //! document closed too; the ring of a stream cuts no further than its first record meanwhile.
    //! Closing the document doesn't wait for the leases: their
    //! reader stops once they are closing (RecordsLease.closing), as for a cancel. It stops too
    //! once the ring of a stream needs the room of the records (Records.yields): a scan over a lease
    //! may end halfway, so what must be read to its end holds the log another way (openAttachment).
    //! The lease may begin past the first live record (Records.first). Taken
    //! on the thread of the document's store; empty for a document without records
    RecordsLease leaseRecords();

    //! @brief The views are to show the records by time: a pass of its own sorts them and translates the
    //! views, once the filter and the search running have ended (asked meanwhile, it waits for them). A filter
    //! or a search asked while it sorts waits for it, and runs over the records by time. Tells OrderReplaced
    //! (if the rows moved) and OrderChangeEnded; no Operation events. If the records can't be sorted
    //! (orderState.unavailable): OrderChangeEnded at once if they go by time already (inOrder) or have no time
    //! (noTimes, noTimeRead), else nothing. The change asked, its end or its cancel are told by OrderStateChanged too
    void startTimeSort();

    //! The views are to show the records in the order of the file again, as startTimeSort asks. Asked while the
    //! sort runs, it cancels it
    void showFileOrder();

    //! @brief The change of the order asked for (startTimeSort, showFileOrder) is given up: the views stay as
    //! they are. One waiting is dropped at once, with no OrderChangeEnded; the pass of one running is cancelled and ends
    //! with OrderChangeEnded(cancelled), unless it was about to be shown (its translation done: then shown)
    void cancelOrderChange();

    //! @brief A holder of the views holds them (the user picks positions of theirs): till it releases them no
    //! records that wait (LogIndex.Unshown) are merged into the sorted views, so that their positions don't move; they
    //! wait for the release, and wait anew after it, so that what was picked stays a while. Counted: a release for
    //! each hold
    void holdMerges();
    //! ditto
    void releaseMerges();

    //! The order the views show the records in, and the change of it asked for: OrderStateChanged tells another one.
    //! Taken on the thread of the document's store
    OrderState orderState();

    //! OrderState.shown alone, read of nothing else: cheap
    ViewOrder shownOrder();

    //! How far the document has got with its log now: what was loaded, whether the load
    //! is over or failed. Cheap: taken on the thread of the document's store
    DocumentState state();

    //! @brief Whether the records are to be counted for `statistics`: only while it is shown, the count costs a read of the log.
    //! It goes on in the background after the load, the filter, the search and a sort; told by LogStatisticsChanged. Not wanted
    //! any more, what was counted is kept for the next time it is
    void wantStatistics(bool wanted);

    //! The records of the log by level and by the values of the columns of ColumnInfo.inStatistics, as far as counted: all of
    //! it of the same records. State.none, of no records, while not wanted (wantStatistics)
    LogStatistics statistics();

    //! The files sent in the log found so far (domain/attachments): the list grows and
    //! changes while the file loads, AttachmentsChanged tells it. None is still sending once the document is done
    //! for or its source is lost: what came of it is all there will be (incomplete). Of a source lost the names and the
    //! types are those of the list asked last before that; of a file not asked for before they may be empty
    Attachment[] attachments();

    //! @brief Opens the attachment `id` to be read on any thread (AttachmentBytes): its packets
    //! from the first one in turn as they are now. The log is held from the start of the file till
    //! it is closed, after the document is closed or replaced too. Throws TrTextException: no such
    //! attachment, the log doesn't have its start
    AttachmentBytes openAttachment(size_t id);

    //! Columns of the log table, as declared by the format of the document
    final const(ColumnInfo)[] columns()
    {
        const f = format();
        return f is null ? null : f.columns;
    }

    //! The id of the column a sort by time goes by (domain.time_column.timeSortColumnId); empty if it has none
    final string timeSortColumnId()
    {
        import domain.time_column : timeSortColumnId;

        return timeSortColumnId(columns);
    }

    //! What the user and the settings know the format of the document by (its id keys the
    //! filter files and, by column_layout.layoutKey, the column layouts and the pinned searches); empty without a format
    final FormatInfo formatInfo()
    {
        const f = format();
        return f is null ? FormatInfo.init : f.info;
    }

    void applyViewFilter(LogFilter!wchar filter);

    void applySearchFilter(LogFilter!wchar filter);

    //! Both views anew, in one request: the main one filtered by `viewFilter` (null: none),
    //! nothing searched, `anchors` added to those it has. A tab that begins with a document open
    //! for long takes it so: what a tab before filtered and searched goes, its search not seen run
    //! again nor cancelled. A tab that lets go of a document another holds asks it for none,
    //! `(null, null)`: unlike requestCancel, this stops a filter that runs with the load too, and
    //! the indexes of the filter and the search go. What has no filter nor search already, and no
    //! view a cancel or a failure left stopped, is not built again (new anchors are listed, no
    //! operation told). Ignored by a document whose source is lost or whose load failed
    //! @return whether the main view is built anew (a filter pass is asked for)
    bool filterAnew(LogFilter!wchar viewFilter, const(size_t)[] anchors);

    //! The search the results of the search view were found by (the running
    //! search too, while it finds them); null without one, or after a search
    //! that was cancelled or failed and left no results
    const(LogFilter!wchar) searchFilter();

    //! The search asked last, one that waits for its turn or for the sort too; searchFilter if none waits
    const(LogFilter!wchar) searchAsked();

    //! The filter the main view is of, running or completed: one asked since that waits is not it. Null without one
    const(LogFilter!wchar) viewFilter();

    //! The search that was cancelled or failed last, while the search view says so (its query is still in the bar); null once
    //! another one starts, or the views are asked anew without a search (filterAnew). A filter alone leaves it stopped
    const(LogFilter!wchar) stoppedSearch();

    //! How many records the views list now
    ViewCounts viewCounts();

    AnchorChange setAnchor(size_t index, bool value);

    //! No room for another anchor: setting one is refused (Anchors.MaxAnchors)
    bool anchorsFull() const;

    size_t[] exportAnchors() const pure;

    void importAnchors(const(size_t[]) anchors);

    //! @brief Cancels `operation` and drops the requests waiting for it:
    //! BuildFilterIndex — the running filter with the search over its view (a
    //! filter that runs with the load of the file is not cancelled);
    //! BuildSearchIndex — the running search alone, a filter running with it
    //! goes on. Loading the file is not cancelled.
    //! A cancelled operation reports OperationFinished(Cancelled); one that waits for the sort
    //! by time (OperationWaits) is dropped alone and reports it at once: the views as they were,
    //! the search before kept (a search asked with a dropped filter still runs after the sort).
    //! @return what was cancelled: the caller asks the view anew only for one stopped
    CancelOutcome requestCancel(Operation operation);

    //! What requestCancel did; none is false, the others true
    enum CancelOutcome
    {
        none, /// nothing runs nor waits to be cancelled
        stopped, /// a running operation was asked to stop: its view is left incomplete
        dropped, /// one that waited for the sort by time was dropped: the view is as it was
    }

    //! Drops the filter that waits for the sort by time (OperationWaits), told
    //! OperationFinished(Cancelled) at once, when the main view it would rebuild is complete: the
    //! filter sets went back to the filter the view shows. A search that waits stays.
    //! @return false if none waits or the view must be built anew anyway (a cancel or a failure
    //! left it incomplete): the caller asks the filter then
    bool dropWaitingFilter();

    //! @return true once the source is lost to the document: it can't be read any more (the disk
    //! was removed, a read failed; the views are empty then), or the holder gave the document up
    //! (giveUp; what it had is still there, nothing shows it). The document is unusable then:
    //! requests are ignored. Reported once by the SourceLost event.
    bool sourceLost();
}

/// The view whose content an operation builds: search operations build the
/// search view, all others the main view.
bool isSearchOperation(Document.Operation operation) pure nothrow @nogc @safe
{
    return operation == Document.Operation.BuildSearchIndex;
}

// ─── Document events ───────────────────────────────────────────────────────
// Delivered on the UI thread by Document.dispatchEvents(). Order per
// operation: [Waits], Started, Progress*, Finished; one that waits may end with
// no Started (OperationWaits). Operations overlap: a filter and a
// search asked for while the file loads run with the load, each over what the
// one before it has found so far; a search runs with a filter likewise. They end no sooner than
// the load: over a file being made (unpacked from an archive) also between the passes that catch
// up with it, so their Finished comes once every row is there.

struct OperationStarted
{
    Document.Operation operation;
}

//! A filter or a search asked while the sort by time runs waits for its end (the sort isn't stopped by it): told once
//! (a quiet search, the anchors only, not). Its wait ends by its Started once the sort ended, Finished(Cancelled) if it
//! is cancelled meanwhile, Finished(Failed) if no pass comes (the sort failed), SourceLost; a search dropped with the
//! view it would run over (a filter asked anew, filterAnew) by the Started of that filter
struct OperationWaits
{
    Document.Operation operation;
}

//! How far the operations running are, all of them in one event: only the
//! latest matters, and events of one type override each other in the queue
struct OperationProgress
{
    enum isOverridable = true; // only the latest progress matters

    /// By operation, 0..1; NaN for one that isn't running
    float[Document.Operation.max + 1] values;

    this(float[Document.Operation.max + 1] values) pure nothrow @nogc @safe
    {
        this.values = values;
    }

    /// The progress of one operation
    this(Document.Operation operation, float progress) pure nothrow @nogc @safe
    {
        values[operation] = progress;
    }

    /// True if the event tells the progress of `operation`
    bool has(Document.Operation operation) const pure nothrow @nogc @safe
    {
        return values[operation] == values[operation];
    }

    /// The progress of `operation`, 0..1; NaN if it isn't running
    float of(Document.Operation operation) const pure nothrow @nogc @safe
    {
        return values[operation];
    }
}

//! A view got rows of the same content that no operation running tells of: a
//! document that was loaded got more records (its source grows: a file being
//! written, a stream), or the search view listed anchors with no search, the
//! load or a filter going on. A view an operation fills counts its rows by the
//! progress of that operation.
struct ContentGrown
{
    enum isOverridable = true;
}

//! The files sent in the log (Document.attachments) are other than told before: more
//! of them, more of their packets, their end, or the log loaded to its end, lost or failed
//! (a file without its end is incomplete then). Not published for a log without any.
struct AttachmentsChanged
{
    enum isOverridable = true;
}

//! The format choice of the document is to be remembered anew: it took other descriptions
//! (Document.loadDescriptions), or its bytes confirmed a guessed format (the same choice,
//! no guess any more)
struct FormatReplaced
{
    //! The records are decoded by another format from now on: the same records, other
    //! values; the filter and the search are being built again. False when they are not
    //! decoded anew: a document that can't be read, or descriptions dropped that the records
    //! weren't decoded by (remembered, not read)
    bool decodedAnew;
}

//! Enough lines came to a log whose format was detected by few of them (KnownFormat.guess), and they tell another:
//! `choice`, to open it anew by. Or lines came that tell the columns, or better ones, of a format chosen (custom text).
//! Published once, for a log whose records are shown: the holder may leave it, the document
//! goes on as it is (unlike ReopenWanted)
struct BetterFormatFound
{
    FormatChoice choice;
}

//! What Document.descriptions tells is other than told before: a read started, failed or
//! was taken
struct DescriptionsChanged
{
    enum isOverridable = true;
}

//! Once a pass, at its end however it ended, if the time summary of the records changed: its blocks grew
//! (Records.timeBlocks), or it stopped being of use. A file's passes build it as they load its records
struct TimeSummaryChanged
{
    enum isOverridable = true;
}

//! More records are counted (Document.statistics): not told when only LogStatistics.state changes, when a trim lets some of them go (HeadTrimmed), nor when
//! they are counted anew (FormatReplaced)
struct LogStatisticsChanged
{
    enum isOverridable = true;
}

//! The records of a log summed up (Document.statistics)
struct LogStatistics
{
    enum State : ubyte
    {
        none, //!< not counted: its format has no level, or the count is not wanted
        counting, //!< more records are to be counted, and every one never was: the numbers are of a part of the log
        catchingUp, //!< more records came since every one was counted: they are counted soon
        complete, //!< every record found is, the log loaded
        stopped, //!< no more will be: the log is lost or failed
    }

    State state;
    CountedRecords records; //!< those counted; of a stream whose head was let go, a few of those gone too (StatisticsCounts.countedRecords)
}

//! The views show the records in another order (by time, or the order of the file again: Document.startTimeSort):
//! the same records at other rows, a new version of the data. Told before OrderChangeEnded; not when the rows stay
//! (records in order already, sorted or shown in the order of the file again). Also while sorted, with no change of
//! the order asked for: records that waited (LogIndex.Unshown) were merged into the order, the rows from one on show
//! other records and there are more of them, or fewer in a view whose filter or search was stopped (after their ContentGrown, no OrderChangeEnded): `tailMerged`
struct OrderReplaced
{
    // Not overridable: of a tail merged it tells the first position replaced, which another would lose: the
    // window joins several (UntoldView of ui/view_listeners)
    bool tailMerged; //!< records merged as the log grew: the rows there were and more, a table's scroll stays where it was
    size_t mainFrom; //!< of `tailMerged`: the first position of the main view replaced, those before stay
    size_t searchFrom; //!< of `tailMerged`: likewise of the search view
}

//! A change of the order the views show the records in (Document.startTimeSort, showFileOrder) ended, however it
//! ended: `shown` once the order asked for is shown (OrderReplaced before, if the rows moved). The order shown asked back
//! at the last moment of a sort: the sort may still end `shown`, and the change back ends by itself after it
struct OrderChangeEnded
{
    enum isOverridable = true;
    OrderChangeEnd end;
}

//! The order the views show, the order asked for or why no change of it is offered (Document.orderState: shown, asked,
//! unavailable) is another one. Told after the OrderReplaced of the rows it is of. How a change under way goes (phase
//! while one is asked, waitsFor, done) is not told: polled
struct OrderStateChanged
{
    enum isOverridable = true;
}

//! Why no change of the order of a document's records is offered (OrderState): they can't be sorted by time, or
//! need not be
enum OrderUnavailable
{
    none, //!< they can
    loading, //!< the load hasn't reached the end of the file yet
    noTimeColumn, //!< its format reads no time of a record (it has no Time column)
    noTimeRead, //!< no record has a time: the time summary tells it (TimeOrderReader), or a sort found none
                //!< (OrderChangeEnd.noTimes) and the log has no more records since
    stream, //!< a stream: its records come and go
    lost, //!< its source is lost, or it failed
    alreadyByTime, //!< they go by time already, by the time summary (TimeOrderReader), or a sort found them in order
                   //!< (OrderChangeEnd.inOrder) and the log has no more records since: neither Sort by Time nor Show in
                   //!< File Order is offered (the order of the file is shown). The one fact of it: the menu, the sort
                   //!< marks of the tables and the File Info read it
}

//! What a change of the order waits for (OrderChangePhase.waitsForPass)
enum OrderWait : ubyte
{
    none, //!< it waits for nothing
    filter, //!< the filter running
    search, //!< the search running (no filter)
    otherPass, //!< another pass: of the file read further, of an anchor, of the count for File Info, of the time summary (LogIndex.wantOrder:
               //!< a sort waits for it too, it may tell the records go by time already)
}

//! @brief The order the views of a document show its records in, and the change of it asked for
//! (Document.orderState)
struct OrderState
{
    ViewOrder shown; //!< the order the views show
    ViewOrder asked; //!< the order asked for last: `shown` unless a change is under way (phase)
    OrderChangePhase phase; //!< none exactly when `asked` is `shown` (OrderRequest.phase)
    OrderWait waitsFor; //!< what it waits for while phase is waitsForPass, else none
    double done = 0; //!< of the sort running (phase runs), 0 to 1; 0 while the change is back to the order of the
                     //!< file (no sort)
    OrderUnavailable unavailable; //!< why the records can't be sorted; none if they can
    OrderChangeEnd lastEnd; //!< how the last change ended
}

//! An anchor taken while a pass ran (AnchorChange.pending) is in the views now: the rows
//! it changed. Not published when no row came or went, nor when the views were built anew
//! (a filter or a format asked for meanwhile): they are shown from the top then
struct AnchorApplied
{
    RecordRows rows;
}

//! The row of the message of a TextGrown in one view
struct GrownRow
{
    enum Fate : ubyte
    {
        none, //!< the view shows no row of it
        stayed, //!< it is where it was, and reads otherwise
        came, //!< into the view: the new text is what its filter, or the search, looks for
        left, //!< the new text is what they leave out
    }

    Fate fate;
    size_t position; //!< of the row in the view; of one that left, where it was

    //! The rows after it are numbered otherwise now
    bool moved() const pure nothrow @nogc @safe
    {
        return fate == Fate.came || fate == Fate.left;
    }
}

//! The last message, shown while it could still grow (RecordStore.findUnfinished), got more text (or an end mark of the log it
//! was shown with was written over). Its number, time, level and fields are the same, its payload is not: its row is to be read
//! and measured again. Published up to twice for one growth, each in its round as HeadTrimmed:
//! - as the text is read, the pass still going on (a search over the lines after it, for long maybe): its rows `stayed`;
//! - after the pass, before the ends of its operations, only if a row `came` or `left`. Not of views to be built anew
struct TextGrown
{
    size_t message; //!< (DocumentItem.realIndex)
    GrownRow main; //!< its row in the main view
    GrownRow search; //!< and in the search view

    //! A row came or went in a view
    bool moved() const pure nothrow @nogc @safe
    {
        return main.moved || search.moved;
    }
}

//! The ring of a stream let the head of the log go (the records before the first left, their rows
//! from the top of the views): the positions of the rows left stay, each view begins at its first
//! now (DocumentView.firstPosition: read there, not kept here, since a view built anew meanwhile
//! begins at its own). Published before any event that follows the trim (the ends of the operations
//! its pass ends with, the events of later passes) and delivered in the round of the trim
struct HeadTrimmed
{
}

//! The file of the document is to be opened anew by its holder: it got shorter than what was
//! read of it or was written anew in place (truncated: a rotation by copying it and emptying it, a
//! log saved again over the old one: another log, to be opened by KnownFormat.sure, which leaves what was a guess to
//! be detected), or it was empty when opened and its first bytes tell another format than guessed (formatTold: by
//! KnownFormat.choiceAnew of `told`; the document stays in the guess). Published once; the document builds nothing
//! more meanwhile
struct ReopenWanted
{
    enum Why
    {
        truncated,
        formatTold,
    }

    Why why;
    FormatChoice told; //! formatTold: the format the first bytes tell, to open anew by
}

//! The file of the document can't be read any more (its disk was removed, a
//! read failed). Published once; the document stays unusable afterwards.
struct SourceLost
{
}

//! The status of a stream (streamStatusOf) is other than told before; the first one is told too
struct StreamStatusChanged
{
    StreamStatus status;
}

//! Why a stream shows no record is other than told before (streamWaitOf)
struct StreamWaitChanged
{
    StreamWait wait;
}

struct OperationFinished
{
    enum Result
    {
        Completed,
        Cancelled,
        Failed,
    }

    Document.Operation operation;
    Result result;
    TrText error; // set when result == Failed: for the user, translated where it is shown
    Duration elapsed; /// from its start to its end, as the document saw them (for profiling)
}

@("streamStatusOf: a document done for is a failed stream, ended or not")
unittest
{
    DocumentState state;
    state.expectsMore = false;
    assert(!streamStatusOf(state, false).failed);
    state.error = TrText("the operation was terminated unexpectedly");
    assert(streamStatusOf(state, false).failed, "a pass over what came failed");
}

@("DocumentState.doneFor: failed, or a stream's bytes can't be kept; a lost source may be retried")
unittest
{
    DocumentState state;
    state.sourceLost = true;
    assert(!state.doneFor);
    state.spoolFailed = true;
    assert(state.doneFor);
    state.spoolFailed = false;
    state.error = TrText("broken");
    assert(state.doneFor);
}

@("DocumentState.loadGoesOn: not once loaded, nor lost, nor done for")
unittest
{
    DocumentState state;
    assert(state.loadGoesOn);
    state.loaded = true;
    assert(!state.loadGoesOn);
    state = DocumentState(sourceLost: true);
    assert(!state.loadGoesOn);
    state = DocumentState(error: TrText("broken"));
    assert(!state.loadGoesOn);
    state = DocumentState(spoolFailed: true);
    assert(!state.loadGoesOn, "a stream whose bytes can't be kept takes no more");
}

@("DocumentState.streamGoesOn: once loaded, while more is expected; not once lost or done for")
unittest
{
    const going = DocumentState(loaded: true, expectsMore: true);
    assert(going.streamGoesOn);
    assert(!DocumentState(loaded: true).streamGoesOn, "a file, or a stream that ended");
    assert(!DocumentState(expectsMore: true).streamGoesOn, "in its first pass: its load goes on");
    DocumentState state = going;
    state.sourceLost = true;
    assert(!state.streamGoesOn, "what still comes is taken no more");
    state = going;
    state.error = TrText("broken");
    assert(!state.streamGoesOn);
}

@("DocumentState.mayBeTaken: not one done for, nor one whose source is lost")
unittest
{
    DocumentState state;
    assert(state.mayBeTaken);
    state.sourceLost = true;
    assert(!state.mayBeTaken, "the file may be readable again: opened anew");
    state = DocumentState.init;
    state.spoolFailed = true;
    assert(!state.mayBeTaken);
    state = DocumentState.init;
    state.error = TrText("broken");
    assert(!state.mayBeTaken);
}

@("streamWaitOf: a stream whose bytes can't be kept, with no record, says so; with records it shows them")
unittest
{
    DocumentState state;
    state.indexed = true;
    state.spoolFailed = true;
    state.link = ByteSource.Link.disconnected;
    assert(streamWaitOf(state) == StreamWait.unkept);
    state.indexed = false;
    assert(streamWaitOf(state) == StreamWait.none, "bytes taken, not split yet");
    state.indexed = true;
    state.records = 1;
    assert(streamWaitOf(state) == StreamWait.none);
}

@("streamWaitSettled: not while bytes are split, unless there are records already")
unittest
{
    DocumentState state;
    assert(streamWaitSettled(state, false));
    assert(!streamWaitSettled(state, true), "the pass may yet bring the first record");
    state.records = 1;
    assert(streamWaitSettled(state, true), "nothing to wait for, whatever the pass brings");
}

@("streamStatusOf: the link, ended, failed by each of its causes, receiving as told")
unittest
{
    DocumentState state;
    state.expectsMore = true;
    state.link = ByteSource.Link.retrying;
    assert(streamStatusOf(state, false) == StreamStatus(ByteSource.Link.retrying, false, false, false));
    state.link = ByteSource.Link.online;
    assert(streamStatusOf(state, true) == StreamStatus(ByteSource.Link.online, false, false, true));
    state.expectsMore = false;
    state.link = ByteSource.Link.disconnected;
    assert(streamStatusOf(state, false).ended, "nothing more will come");

    DocumentState spool = state;
    spool.spoolFailed = true;
    assert(streamStatusOf(spool, false).failed);
    DocumentState lost; // the source unreadable: a mapping that can't follow the spool too
    lost.expectsMore = true;
    lost.sourceLost = true;
    assert(streamStatusOf(lost, false).failed, "what still comes shows nothing more");
    assert(!streamStatusOf(state, false).failed);
}

@("streamWaitOf: a stream with no record waits to connect, then for bytes; a file, or records, none")
unittest
{
    DocumentState state;
    assert(streamWaitOf(state) == StreamWait.none, "a file: nothing is on its way");
    state.expectsMore = true;
    state.indexed = true;
    state.link = ByteSource.Link.retrying;
    assert(streamWaitOf(state) == StreamWait.connecting);
    state.link = ByteSource.Link.disconnected;
    assert(streamWaitOf(state) == StreamWait.connecting);
    state.link = ByteSource.Link.online;
    assert(streamWaitOf(state) == StreamWait.waiting);
    state.records = 1;
    assert(streamWaitOf(state) == StreamWait.none, "there is something to show");
    state.records = 0;
    state.expectsMore = false;
    assert(streamWaitOf(state) == StreamWait.none, "no more will come: an empty log");
    state.expectsMore = true;
    state.indexed = false;
    assert(streamWaitOf(state) == StreamWait.none, "bytes taken, not split yet: nothing to wait for");
}

@("DocumentState.loading: till the load reaches the end; not of a log failed or lost")
unittest
{
    import utils.tr_text : trText;

    DocumentState state;
    assert(state.loading);
    DocumentState loaded = {loaded: true}, lost = {sourceLost: true}, failed = {error: trText("damaged")};
    assert(!loaded.loading && !lost.loading && !failed.loading);
}
