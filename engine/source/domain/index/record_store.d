//! RecordStore: the records of a log. The bytes of its source, the format that splits and
//! decodes them, and the offset index of the records found so far, which grows at its end and
//! loses its head only when told (trim: a stream keeps its last bytes, RingSource, whether
//! they make records or not). The
//! numbered parts of a message (PartedFormat) are one record of it (domain/index/message_parts);
//! the files sent in the log (TransferringFormat) are cataloged (domain/index/transfers), and
//! what a record is to its transfer is asked with its row (Records.transferOf); the
//! times of the records in the first Time column (TimedFormat) are summarized by blocks
//! (domain/index/time_summary), the blocks given by the holder (the last stage of its
//! passes, LogIndex.runPass, over domain/index/time_scan), read below the length of a Records as its records are.
//! A stream has no summary: its head goes (trim), and the blocks count from the first record.
//! Times with no date or no year are read with their day or year (domain/index/counted_periods), counted as the records are
//! appended.
//!
//! The last record may be unfinished: what comes next may go on with it, be it more of its line or lines more. A format that can tell
//! (UnfinishedRecordFormat) has it read already (findUnfinished): its start, number, time, level and fields are final, only
//! the end of its payload moves on (or back, off an end mark of the log written over). It is in the offset index as any record, once, while the bytes split into records
//! (scannedBytes) stop at its start: the next search finds it first, and it either stays unfinished with a further end or is
//! closed by what follows it (findRecords leaves it out of what it found, append ends it). Records given before read it up
//! to the end they were given with.
//!
//! Not thread-safe, but for two promises. The records from first to a length a reader was given
//! (Records, records()) may be read by any number of threads at once while one writer appends
//! after them: their entries never move (utils/chunked_array). And a trim cuts the head while
//! readers read: never past the bytes held (RecordHold: a lease, a file being saved), so a reader
//! reads only what is at its hold or after it, and a trim lets go only whole chunks before the cut
//! (the chunk of the cut stays). So a reader of Records reads them only under a hold at the offset
//! of their first record or before it: Records of one lease read under a later hold are not safe.
//! The rest is the holder's to synchronize (LogIndex): reading length() while a record is
//! appended, appending, trim() (while no reader of its own runs: its passes, its scans), taking a
//! hold (hold(), lease()), and release(). The holder gives a reader its Records so that the reader
//! sees the records below its length (a lock both take, or starting the thread or the task that
//! reads), and closes the store only once no reader reads it any more: the bytes of a closed store
//! are gone, and a reader of them crashes.
//!
//! The format that decodes the records may be replaced by one that splits them the same way
//! (replaceFormat(): a format decoding them another way), by the holder while no record is
//! found nor appended. A reader decodes by the format of its Records, taken with them: one
//! given before the replacement goes on with the format of before, with no race on it.
//!
//! A reader the holder doesn't wait for (another reader of the log, on its own thread) holds the
//! log instead (hold(), RecordHold; lease(), RecordsLease: a hold from the first record of the
//! records leased): the store is counted, its holder and each hold, and the last of them to let it
//! go closes it (release(), on any thread: a source that waits for its writer then waits there).
//! A holder that is done with the store marks it closing first (markClosing()): a reader of a
//! lease stops at its next check (Records.closing) instead of being waited for. So does the reader
//! of a lease whose records the ring of a stream needs the room of (askRoom(), Records.yields); a
//! lease taken meanwhile may begin past the first live record (Records.first). A hold() of another
//! reader is never asked.
module domain.index.record_store;

import domain.index.counted_periods : CountedPeriods;
import domain.index.message_parts : JoinsSeen, MessageParts, Placement;
import domain.index.offset_index : OffsetIndex, OffsetIndexItem;
import domain.index.record_holds : RecordHolds;
import domain.index.time_summary : TimeBlock, TimeBlocks, TimeSummary, TimeSummaryOptions;
import domain.index.times_to_count : CountedTimes, TimesToCount;
import domain.index.transfers : Transfers;
import log_core.byte_source : ByteSource, liveBytesOf = liveBytes, PolledSource, ReadableSource, RingSource;

import log_core.column_lookup : firstTimeColumn;
import log_core.log_format : ColumnInfo, LogFormat, MarkedFormat, PartedFormat, RecordMark, ScanResult, TimedFormat,
    TransferMessage, TransferringFormat, UnfinishedRecordFormat;
import log_core.log_message : LogMessage, maxRecordLength, TimeKind, timeSet;
import utils.chunked_array : lowerBoundBy;
import utils.rewrite_watch : endMarkRoom;

import std.typecons : Rebindable;

//! What RecordStore.findRecords found: the offsets of the records, at most
//! RecordStore.bunchSize, and where the next search goes on from
struct Bunch
{
    size_t[RecordStore.bunchSize] offsets;
    ScanResult found;
    bool end; // the data is over: no more bytes will come, and these were the last ones

    ubyte[RecordStore.bunchSize] marks; // of a MarkedFormat: what each record may be (RecordMark)
    ubyte anyMarks; // the marks of all the records together
    TimesToCount!(RecordStore.bunchSize) times; // of a format of counted times (CountedTimes): the day or year goes by them

    //! The part of the unfinished record to read (RecordStore.findUnfinished). It is not of `found`, which is empty then: it
    //! starts at found.next, and its time to count by is the first of `times`
    UnfinishedPart unfinished;
    //! The record shown while unfinished reads otherwise once these are appended: more text came to it, whether it stays
    //! unfinished or is closed, or an end mark of the log it was shown with was written over
    bool lastChanged;

    //! The offsets found
    const(size_t)[] records() const pure nothrow @nogc return
    {
        return offsets[0 .. found.count];
    }

    // The first record found goes from the found, its time with it: before the marks are asked
    private void dropFirst() nothrow @nogc
    {
        --found.count;
        foreach (i; 0 .. found.count)
        {
            offsets[i] = offsets[i + 1];
            times.ns[i] = times.ns[i + 1];
        }
    }
}

//! The part of an unfinished record (see the module) that is read: two that are equal read the same
struct UnfinishedPart
{
    size_t end; //!< where it ends in the source; 0: there is no unfinished record
    //! Of the bytes it ends with: the last ones of a file may be others though it only grows (an end mark written over, endMarkRoom)
    private ulong _tail;

    //! @param text - the part, which ends at `end` in the source
    this(const(ubyte)[] text, size_t end) pure nothrow @nogc
    {
        this.end = end;
        _tail = hashOf(text[$ > endMarkRoom ? $ - endMarkRoom : 0 .. $]);
    }

    //! Whether there is an unfinished record
    bool exists() const pure nothrow @nogc
    {
        return end != 0;
    }
}

//! What RecordStore.trim let go
struct StoreTrim
{
    size_t records; // gone from the head: 0, nothing went
    bool transfers; // transfers went from the catalog (Transfers.trim)
    bool moved; // the live bytes begin later now, whether records went or not
}

//! The format the records are split and decoded by, and what else it is: asked once, not of
//! every record
private struct FormatFacets
{
    Rebindable!(const LogFormat) format;
    Rebindable!(const PartedFormat) parted; // its records may be parts: null if not
    Rebindable!(const TransferringFormat) transferring; // its records may send files
    Rebindable!(const MarkedFormat) marked; // it is either: what each record may be
    Rebindable!(const UnfinishedRecordFormat) unfinished; // its last record is read while it may still grow
    Rebindable!(const TimedFormat) timed; // it has a Time column: the times of the summary
    TimeKind timeKind; // of the first Time column, of a timed one: found once, Records.timeOf is asked of every record
    CountedTimes counted; // the times of the column have no date or no year, counted: of no kind if not

    this(const LogFormat format) nothrow
    {
        this.format = format;
        parted = cast(const PartedFormat) format;
        transferring = cast(const TransferringFormat) format;
        marked = cast(const MarkedFormat) format;
        if (marked.get is null) // what a record is to others is told of a whole one
            unfinished = cast(const UnfinishedRecordFormat) format;
        const column = format is null ? -1 : firstTimeColumn(format.columns);
        if (column >= 0)
        {
            timed = cast(const TimedFormat) format;
            timeKind = format.columns[column].timeKind;
        }
        // The records of a PartedFormat are not one for one what is found (Bunch): none has such times
        if (timed.get !is null && parted.get is null)
            counted = CountedTimes(format);
    }
}

//! The records of a log: its source, the format that splits and decodes it, and the offset
//! index of the records found so far. One writer (LogIndex's worker) finds records and
//! appends them in the order of the file; readers read them from any thread through
//! Records. The numbered parts of a message (PartedFormat) are joined into one record as
//! they are appended. See the module for what is safe across threads.
final class RecordStore
{
    //! Records found and appended at a time
    enum bunchSize = 32;
    //! The bytes after the start of a record that may still be its own, with some to spare
    //! (a record, with its headers, is about maxRecordLength at most): see trim()
    enum size_t lastRecordRoom = 2 * maxRecordLength;
    //! The records a store numbers in its life at most
    enum size_t maxRecords = OffsetIndex.maxLength;
    static assert(bunchSize <= OffsetIndex.maxAppend, "a bunch is appended to the offset index at once");

    private ByteSource _source;
    private RingSource _ring; // the source, if it keeps only some of its bytes: null for a file
    private FormatFacets _format;
    private uint _decoding; // how many times replaceFormat took another format
    private OffsetIndex _offsets;
    private size_t _scannedBytes; // the bytes of the source split into records
    private UnfinishedPart _unfinished; // of the last record, which starts at _scannedBytes; none: every record is whole
    private size_t _liveFrom; // the bytes before it were let go: the head at first, then by trim()
    // The offsets held (RecordHold), from which the bytes never go: by the leases, asked to give
    // their room (askRoom), and by the others
    private RecordHolds _leases, _holds;
    private shared size_t _roomWanted; // askRoom; 0: none. Goes down only with no lease before it (lease())
    private size_t _lastFound; // the offset of the last record found, a fragment of a message too
    private MessageParts _parts; // the messages cut into parts (PartedFormat)
    private bool _broken; // an append failed half done: the joins may not match the records
    // The marks of every record appended together (Bunch.anyMarks), kept after a trim: a record marked once may be gone
    private ubyte _anyMarks;
    private size_t _maxRecords; // numbered in its life at most
    private bool _full; // see full()
    private Transfers _transfers; // the files sent in the log
    private TimeSummary _times; // the times of the records in the first Time column, by blocks

    private CountedPeriods _periods; // of a format of counted times

    private shared size_t _users = 1; // its holder and the leases: the last one closes it
    private shared bool _closing; // its holder is done with it: the readers of leases stop

    //! @param source - owned by the store from now on: released when the store is closed (release())
    //! @param maxRecords - the records it numbers in its life at most (maxRecords); less for a test
    //! @param times - how the time summary of the records is built
    this(ByteSource source, LogFormat format, size_t maxRecords = RecordStore.maxRecords,
        TimeSummaryOptions times = TimeSummaryOptions.init)
    {
        _source = source;
        _ring = cast(RingSource) source;
        _format = FormatFacets(format);
        if (_format.counted.kind != TimeKind.None)
            _periods = CountedPeriods(_format.counted.kind);
        _maxRecords = maxRecords;
        _liveFrom = source.state.head; // a capture opened anew over a ring: from its head
        _scannedBytes = _liveFrom;
        _holds = new RecordHolds;
        _leases = new RecordHolds;
        // A summary of a file of a timed format only (timesUsable): a stream's head goes
        if (_format.timed.get !is null && !source.isStream)
            _times = TimeSummary(firstTimeColumn(format.columns), times);
    }

    //! ditto
    this(ByteSource source, LogFormat format, TimeSummaryOptions times)
    {
        this(source, format, RecordStore.maxRecords, times);
    }

    //! The format the records are split and decoded by
    const(LogFormat) format() const pure nothrow @nogc
    {
        return _format.format;
    }

    //! @brief Decodes the records by `format` from now on: one that splits the bytes into the
    //! same records (the same format, decoding them another way). Records given before decode
    //! by the format of before. By the holder, while no record is found nor appended.
    //! The records keep their times (and their summary): a format decoding them another way
    //! (descriptions) doesn't change them, see formatChangeOf
    void replaceFormat(LogFormat format)
    {
        assert(format !is null && format.info.id == _format.format.info.id, "a format of other records");
        const facets = FormatFacets(format);
        assert((facets.timed.get is null) == (_format.timed.get is null), "a format of other times");
        assert(facets.counted.kind == _format.counted.kind, "a format of times counted another way");
        assert(!_times.usable
            || format.columns[_times.column].timeKind == _format.format.columns[_times.column].timeKind,
            "a format of times of another kind");
        _format = facets;
        ++_decoding;
    }

    //! The bytes of the source so far (ByteSource.data): they may grow, see ByteSource
    const(ubyte)[] data() const pure nothrow @nogc
    {
        return _source.data;
    }

    //! The source, if its bytes may be read into a buffer (ReadableSource: a file), null if not
    ReadableSource readableSource() const nothrow @nogc
    {
        // Not const: a read of a file whose medium is gone loses it, as a read of data() does
        return cast(ReadableSource) cast(ByteSource) _source;
    }

    //! Asks a source that learns of its bytes when asked (PolledSource) for those written
    //! since: while nothing scans its data
    void poll()
    {
        if (_full && _ring !is null)
            _ring.stopTaking(); // idempotent
        if (auto polled = cast(PolledSource) _source)
            polled.poll();
    }

    //! The source is not the one its data was read from any more (PolledSource.truncated)
    bool truncated() const nothrow @nogc
    {
        auto polled = cast(const PolledSource) _source;
        return polled !is null && polled.truncated;
    }

    //! What the source tells of itself (ByteSource.state): take the bytes by its tail
    ByteSource.State state() const nothrow @nogc
    {
        return _source.state;
    }

    //! The bytes can't be read any more (ByteSource.State.unreadable): what was read may be zeros
    bool lost() const nothrow @nogc
    {
        return _source.state.unreadable;
    }

    //! The first record left (trim): those before it are gone, the numbers of the others stay
    size_t first() const pure nothrow @nogc
    {
        return _offsets.first;
    }

    //! A limit of the log's life is reached (an index numbers no more) by a stream
    //! (ByteSource.isStream): the store takes no more records, the bytes after the last one are
    //! not taken (not waited for), and a source that can be stopped (RingSource) is told to take
    //! no more (poll()). A bunch that doesn't fit is refused whole: a stream ends up to
    //! bunchSize - 1 records short of the limit
    bool full() const pure nothrow @nogc
    {
        return _full;
    }

    //! The live bytes of the source taken so far (byte_source.liveBytes)
    const(ubyte)[] liveBytes() const nothrow @nogc
    {
        return liveBytesOf(_source);
    }

    //! ByteSource.isStream
    bool isStream() const pure nothrow @nogc
    {
        return _source.isStream;
    }

    //! Its records have a time to read (Records.timeOf): its format has a Time column and reads it (TimedFormat)
    bool readsTimes() const pure nothrow @nogc
    {
        return _format.timed.get !is null;
    }

    //! The bytes a source that keeps only some of them keeps (RingSource.limit): 0, every one
    size_t ringLimit() const nothrow @nogc
    {
        return _ring is null ? 0 : _ring.limit;
    }

    //! @brief Where trim() could cut now: the end of the bytes split into records; while a
    //! message is open (holding()), the offset of the last record that can be read; not past the
    //! lowest offset held (RecordHold, a lease too). 0 when nothing may go (no record before the
    //! open message): by the holder, under its lock
    //! @param pastScanned - as for trim(): only what is held bounds the cut then (size_t.max: nothing)
    size_t trimBound(bool pastScanned = false) const nothrow @nogc
    {
        import std.algorithm.comparison : min;

        const held = min(_holds.lowest, _leases.lowest);
        return pastScanned ? held : boundBelow(held);
    }

    //! trimBound() if no lease held the log: ditto
    size_t trimBoundUnleased(bool pastScanned = false) const nothrow @nogc
    {
        return pastScanned ? _holds.lowest : boundBelow(_holds.lowest);
    }

    //! @brief The leases of records before `offset` are asked to give their room: their readers
    //! stop at their next check (Records.yields) and let them go. A lease taken later begins
    //! past it, if the log has a record there. While a lease asked is still held, an offset
    //! further on changes nothing: the head waits for that one, and a lease taken since would be
    //! called back for nothing. Nor does a lower one. By the holder, under its lock
    void askRoom(size_t offset) nothrow @nogc
    {
        import core.atomic : atomicLoad, atomicStore;

        const asked = atomicLoad(_roomWanted); // written by the holder only
        if (offset > asked && _leases.lowest >= asked)
            atomicStore(_roomWanted, offset);
    }

    //! @returns the offset a new lease begins past (askRoom), 0: none. With no lease asked left, room
    //! that can't go now (another hold keeps it, a message is open) is asked for no more, or its
    //! records, there for long, would be read by nobody
    private size_t roomToLeave() nothrow @nogc
    {
        import core.atomic : atomicLoad, atomicStore;

        const asked = atomicLoad(_roomWanted);
        if (asked == 0 || trimBoundUnleased >= asked || _leases.lowest < asked)
            return asked;
        atomicStore(_roomWanted, 0); // no lease held is before it: none sees it taken back
        return 0;
    }

    private size_t boundBelow(size_t held) const nothrow @nogc
    {
        import std.algorithm.comparison : min;

        if (!holding)
            return min(_scannedBytes, held);
        const readable = length;
        return readable > _offsets.first + 1 ? min(_offsets[readable - 1].offset, held) : 0;
    }

    //! Where the live bytes begin: where the last trim() cut (the head of the source before any),
    //! at or before the first record left. It moves with every trim, though the source may keep
    //! its bytes (another holder of a SharedSource)
    size_t firstOffset() const pure nothrow @nogc
    {
        return _liveFrom;
    }

    //! The source takes no more bytes (RingSource.stopTaking): its holder trims it no more. Nothing
    //! for a source that keeps every byte
    void stopTaking() nothrow
    {
        if (_ring !is null)
            _ring.stopTaking();
    }

    //! @brief The head of the log before `upToOffset` goes: the records before the first one at it
    //! or after (a cut before the first record left takes bytes of no record only), their joins,
    //! the transfers they opened, their bytes (RingSource.release: told to the source here, whose
    //! owner the store is). The last record found that can be read
    //! (length()) stays, unless more bytes that made no record follow it up to the cut than a
    //! record can be (lastRecordRoom): then it goes too, and the bytes up to the cut. So do the
    //! bytes of a log that made no record at all. Not past trimBound(): not past the bytes held
    //! (RecordHold, a lease), whose readers read on meanwhile. By the holder, under its lock, while
    //! no reader of its own (a pass, a scan) runs
    //! @param pastScanned - of a store that takes no more records, whose source another holder lets
    //! go (SharedSource.followPoint): the cut may be past the bytes split into records and past an
    //! open message, every record before it goes, the last one too; only what is held bounds it.
    //! The bytes up to it count as split then, an open message whose head goes closes
    //! @return what went; nothing (StoreTrim.init) if the live bytes begin where they did
    StoreTrim trim(size_t upToOffset, bool pastScanned = false) nothrow @nogc
    {
        const bound = trimBound(pastScanned);
        if (bound == 0)
            return StoreTrim.init; // held at the first record left, or no record before the open message
        if (upToOffset > bound)
            upToOffset = bound;
        const from = _offsets.first;
        // Past what was split, the records that can't be read go too
        const readable = pastScanned ? _offsets.length : length;
        // The offsets of the records ascend
        size_t record = lowerBoundBy!((OffsetIndexItem item) => item.offset)(_offsets, from, readable, upToOffset);
        // Every record starts before the cut: the last one stays while it may reach the cut
        if (!pastScanned && record == readable && readable > from
            && (holding || upToOffset - _offsets[readable - 1].offset <= lastRecordRoom))
            record = readable - 1;
        // The live bytes begin at the first record left; with none left, or none going and the cut
        // before the first, at the cut itself
        size_t head = upToOffset;
        if (record < _offsets.length)
        {
            const offset = _offsets[record].offset;
            if (record > from || offset < upToOffset)
                head = offset;
        }
        if (head <= _liveFrom)
            return StoreTrim.init;

        StoreTrim trimmed;
        trimmed.moved = true;
        trimmed.records = record - from;
        _liveFrom = head;
        if (pastScanned)
        {
            if (_parts.holding && _parts.firstOpenRecord < record)
                _parts.flush();
            if (_scannedBytes < head)
            {
                _scannedBytes = head;
                _unfinished = UnfinishedPart.init; // it started before the cut
            }
            if (_lastFound < head)
                _lastFound = head;
        }
        _offsets.releaseBefore(record);
        _parts.trim(record, head);
        trimmed.transfers = _transfers.trim(record, head);
        if (_ring !is null)
            _ring.release(head);
        return trimmed;
    }

    //! The records found so far that can be read: those before the head of a message
    //! still open (PartedFormat), whose text may grow. Not while one is being appended
    //! (see the module)
    size_t length() const pure nothrow @nogc
    {
        const open = _parts.firstOpenRecord;
        return open == MessageParts.none ? _offsets.length : open;
    }

    //! @returns true if records found wait for the byte ranges of a message
    bool holdsRanges() const pure nothrow @nogc
    {
        return _parts.holdsRanges;
    }

    //! The messages of ranges close with what they got: they held the rows too long (domain/held_wait).
    //! By the holder, as append()
    void closeRanges() pure nothrow @nogc
    {
        _parts.closeRanges();
    }

    //! @returns true if records found can't be read yet: they wait for the parts of a
    //! message, see append()
    bool holding() const pure nothrow @nogc
    {
        return _parts.holding;
    }

    //! The bytes of the data split into records so far: up to the start of an unfinished record (see the module)
    size_t scannedBytes() const pure nothrow @nogc
    {
        return _scannedBytes;
    }

    //! Memory the offset index has taken, in bytes
    size_t reservedBytes() const pure nothrow @nogc
    {
        return _offsets.reservedBytes;
    }

    //! The format as a TransferringFormat, null if its records send no files
    const(TransferringFormat) transferring() const pure nothrow @nogc
    {
        return _format.transferring.get;
    }

    //! The files sent in the log found so far (TransferringFormat). Not while a record is
    //! being appended (see the module)
    ref const(Transfers) transfers() const pure nothrow @nogc return
    {
        return _transfers;
    }

    //! The records found so far, to read from any thread: see the module. Not while one is
    //! being appended
    Records records() const pure nothrow @nogc
    {
        const end = _unfinished.exists ? _unfinished.end : _scannedBytes;
        return Records(this, _format, _offsets.first, length, _parts.seen, end, _unfinished.exists);
    }

    //! @brief A lease of the records found so far (records()): they stay open while it is
    //! held, after the holder released the store too. Taken the way records() is: by the
    //! holder, not while a record is being appended
    RecordsLease lease() nothrow
    {
        auto given = records;
        // On the holder's thread, which polls the source
        const state = _source.state;
        given._growing = state.expectsMore || _scannedBytes < state.tail;
        // A lease of no records holds no bytes, only the store
        if (given.first >= given.length)
            return RecordsLease(RecordHold(this, 0, null), given);
        // From its first record on: not from those whose room is asked for (askRoom), or it would be
        // asked at once; but for the last one, if none is past them
        if (const wanted = roomToLeave())
        {
            const past = lowerBoundBy!((OffsetIndexItem item) => item.offset)(_offsets, given.first, given.length, wanted);
            given._first = past < given.length ? past : given.length - 1;
            given._joins = _parts.seenFrom(given._first);
        }
        given._heldFrom = _offsets[given.first].offset;
        _leases.add(given._heldFrom);
        return RecordsLease(RecordHold(this, given._heldFrom, _leases), given);
    }

    //! @brief A hold of the bytes from `offset` (the start of a record) on (RecordHold): the head
    //! of the log from there stays while it lives. By the holder, under its lock (trim moves the
    //! head under it): it is let go on any thread
    //! @returns an empty hold if those bytes went already
    RecordHold hold(size_t offset) nothrow
    {
        if (offset < _liveFrom)
            return RecordHold.init;
        _holds.add(offset);
        return RecordHold(this, offset, _holds);
    }

    //! The holder is done with the store: the readers of its leases stop at their next
    //! check (Records.closing). Any thread
    void markClosing() nothrow @nogc
    {
        import core.atomic : atomicStore;

        atomicStore(_closing, true);
    }

    //! @brief The holder or a lease lets the store go: the last one closes it (close()).
    //! Any thread
    void release() nothrow
    {
        import core.atomic : atomicOp;

        const left = atomicOp!"-="(_users, 1);
        assert(left != size_t.max, "released more often than held");
        if (left == 0)
            close(); // no one reads it any more
    }

    private void retain() nothrow @nogc
    {
        import core.atomic : atomicOp;

        const users = atomicOp!"+="(_users, 1);
        assert(users > 1, "leased once closed");
    }

    //! @brief Finds the records of `data` after scannedBytes(), bunchSize of them at most,
    //! without changing the store (LogFormat.scanRecords); what is left may be a record still to come (restWaits). An unfinished record closed by what follows it is not among the found: it has its number.
    //! @param data - the bytes of the source, as data() gave them
    //! @param final_ - the source ended (state().ended)
    Bunch findRecords(const(ubyte)[] data, bool final_) const nothrow @nogc
    {
        return findRecords(data, 0, final_);
    }

    //! @brief The same over a window: `window` is the bytes of the source from `base` on, a part of
    //! them (domain/index/scan_window). The offsets and `found.next` are those of the source, not of
    //! the window. scannedBytes() is not before `base`
    //! @param final_ - no more bytes will come after the window: it reaches the end of the source,
    //! which has ended (for a window short of the end it is false whatever the source is). The window
    //! starts ScanWindow.lead bytes before scannedBytes() at least, or at the start of the source
    Bunch findRecords(const(ubyte)[] window, size_t base, bool final_) const nothrow @nogc
    {
        assert(_scannedBytes >= base, "the window starts after what is scanned");
        Bunch bunch;
        const from = _scannedBytes - base;
        bunch.found = scan(window, from, final_, bunch);
        if (_unfinished.exists && bunch.found.count != 0)
        {
            assert(bunch.offsets[0] == from, "the unfinished record is found where it starts");
            const end = bunch.found.count > 1 ? bunch.offsets[1] : bunch.found.next;
            bunch.lastChanged = UnfinishedPart(window[from .. end], base + end) != _unfinished;
            bunch.dropFirst();
        }
        bunch.end = final_ && bunch.found.next == window.length;
        // Here, not in append(): the holder calls this without its lock
        if (_format.marked.get !is null)
            foreach (i, offset; bunch.records)
            {
                bunch.marks[i] = _format.marked.marksOf(window, offset);
                bunch.anyMarks |= bunch.marks[i];
            }
        if (base != 0)
        {
            foreach (ref offset; bunch.offsets[0 .. bunch.found.count])
                offset += base;
            bunch.found.next += base;
        }
        return bunch;
    }

    //! @brief Finds the unfinished record (see the module) the bytes left are, for append() to take: after findRecords() of
    //! the same window, not `final_` (the caller's to keep to: it can't be told here), that found nothing and passed nothing
    //! over; of a bunch that found or passed over something it does nothing
    //! @param window - as of findRecords, but it reaches the end of what the source has: in a window short of it the lines
    //!   that would close the record may not be seen
    void findUnfinished(const(ubyte)[] window, size_t base, ref Bunch bunch) const nothrow @nogc
    {
        if (_format.unfinished.get is null || !restWaits(bunch))
            return;
        if (!_unfinished.exists && !fits(1))
            return; // it has no number: it waits, the limit is met once it is whole
        const from = _scannedBytes - base;
        const end = _format.unfinished.shownEnd(window, from);
        if (end == 0)
            return;
        // By the same scan as the whole one will be: its place and its time to count by are the same
        const found = scan(window[0 .. end], from, true, bunch);
        assert(found.count == 1 && bunch.offsets[0] == from, "the part to read is the one record");
        bunch.unfinished = UnfinishedPart(window[from .. end], base + end);
        bunch.lastChanged = _unfinished.exists && bunch.unfinished != _unfinished;
    }

    //! @returns whether the bytes not split yet are the start of a record still to come: `bunch`, which findRecords() gave of
    //!   them, found nothing and passed nothing over, and more bytes may come. The scan stops till they do. Asked before append() of
    //!   `bunch`: it goes by the bytes split so far, which append() moves
    bool restWaits(ref const Bunch bunch) const pure nothrow @nogc
    {
        return bunch.found.count == 0 && bunch.found.next == _scannedBytes && !bunch.end;
    }

    //! @returns whether append() has something of `bunch` to take: all but a rest that waits with nothing of it to show yet
    bool takes(ref const Bunch bunch) const pure nothrow @nogc
    {
        return !restWaits(bunch) || bunch.unfinished.exists;
    }

    // Finds records by the format into the offsets of `bunch`, with their times to count by
    private ScanResult scan(const(ubyte)[] data, size_t from, bool final_, ref Bunch bunch) const nothrow @nogc
    {
        return _format.counted.kind == TimeKind.None
            ? _format.format.scanRecords(data, from, bunch.offsets[], final_)
            : _format.counted.scan(data, from, bunch.offsets, final_, _periods.date, bunch.times);
    }

    //! @brief Appends the records findRecords() found: the bytes they were found in are
    //! split into records from now on. A later part of a message of a PartedFormat is not
    //! a record but a fragment of its head; the records from the head of a message still
    //! open on can't be read (length()) until it closes: when its last part came, when it
    //! can't grow (domain/index/part_joiner), at the end of the data (Bunch.end). The unfinished record
    //! (Bunch.unfinished) is appended once, then only its end moves on; it is whole once the bytes after it are split.
    //! @return false if the records can't be taken; Bunch.lastChanged is to be told all the same:
    //! - the index can't grow (too many records in a file, not enough memory): nothing changes, but for a PartedFormat
    //!   the store takes nothing more from then on;
    //! - a stream numbers no more: it is `full` from now on, what it held is let out, and its unfinished record, closed by the
    //!   records refused, is whole
    bool append(ref const Bunch bunch) nothrow @nogc
    {
        if (_broken || _full)
            return false;
        if (!fits(bunch.found.count))
        {
            // A limit of the log's life: a stream ends with what it has, the records held go out
            if (isStream)
            {
                _full = true;
                _parts.flush();
                if (_unfinished.exists)
                {
                    // The record closed by those refused is whole: it ends where they begin
                    _scannedBytes = bunch.records[0];
                    _unfinished = UnfinishedPart.init;
                }
            }
            return false;
        }
        if (bunch.unfinished.exists)
            return appendUnfinished(bunch);
        OffsetIndexItem[bunchSize] items;
        size_t count = 0;
        if (_format.parted.get is null)
        {
            foreach (i, offset; bunch.records)
                items[i].offset = offset;
            count = bunch.found.count;
        }
        else if (!appendParts(bunch, items, count))
        {
            // The joins and fragments may be written: a later append would give the
            // next records the numbers the joins have
            _broken = true;
            return false;
        }
        const first = _offsets.length;
        if (!_offsets.append(items[0 .. count]))
        {
            _broken |= _format.parted.get !is null;
            return false;
        }
        if (_scannedBytes != bunch.found.next)
            _unfinished = UnfinishedPart.init;
        _scannedBytes = bunch.found.next;
        _anyMarks |= bunch.anyMarks;
        if (bunch.found.count != 0)
            _lastFound = bunch.records[$ - 1];
        // More bytes of no record than a record can be since the last one: no part is coming to a
        // message left open, which would keep its bytes and all after them from being trimmed
        if (_parts.holding && _scannedBytes - _lastFound > lastRecordRoom)
            _parts.flush();
        if (_format.counted.kind != TimeKind.None)
            _periods.add(first, bunch.times, bunch.found.count);
        if (_format.transferring.get !is null && (bunch.anyMarks & RecordMark.transfer))
            addTransfers(bunch, items[0 .. count], first);
        return true;
    }

    // append() of a bunch of the unfinished record alone
    private bool appendUnfinished(ref const Bunch bunch) nothrow @nogc
    {
        if (!_unfinished.exists)
        {
            const record = _offsets.length;
            const OffsetIndexItem[1] item = [OffsetIndexItem(_scannedBytes)];
            if (!_offsets.append(item[]))
                return false;
            if (_format.counted.kind != TimeKind.None)
                _periods.add(record, bunch.times, 1);
        }
        _unfinished = bunch.unfinished;
        return true;
    }

    //! @returns true if it keeps a time summary of its records that still grows: of a timed format, not of a
    //!   stream, never failed (Records.timeBlocks.exists then)
    bool timesUsable() const pure nothrow @nogc
    {
        return _times.usable;
    }

    // The records before it have their times for good: a block of the summary once built isn't built again
    private size_t timesDecided() const pure nothrow @nogc
    {
        const decided = _periods.decided;
        return decided < length ? decided : length;
    }

    //! @returns true if the time summary of the records is usable and doesn't cover their
    //!   full blocks (but those whose times may still change, CountedPeriods.decided): the holder appends them (appendTimeBlock). Not while a record is being appended
    bool timesBehind() const pure nothrow @nogc
    {
        return _times.behind(timesDecided);
    }

    //! @returns the records the time summary covers: the next block it takes starts there
    size_t timesCovered() const pure nothrow @nogc
    {
        return _times.records;
    }

    //! @brief The records of the full blocks the time summary doesn't cover: the next ones to
    //! build (by domain/index/time_scan, in blocks of timeBlockLength). Not while a record is
    //! being appended
    //! @returns [from, to): empty if none
    size_t[2] timesToBuild() const pure nothrow @nogc
    {
        const from = _times.records;
        const to = timesDecided / _times.blockLength * _times.blockLength;
        return [from, to > from ? to : from];
    }

    //! @brief Appends to the time summary the block of the next records it takes (by
    //! domain/index/time_scan, of the records [timesCovered, + blockLength)). By the holder,
    //! under the lock its readers take their Records under
    //! @returns false if the summary can't grow: of no use from then on, no reader sees it
    bool appendTimeBlock(TimeBlock block) nothrow @nogc
    {
        return _times.append(block);
    }

    //! Records in a block of the time summary
    size_t timeBlockLength() const pure nothrow @nogc
    {
        return _times.blockLength;
    }

    //! Every index it numbers in has room for `count` records more: as records, joins, fragments,
    //! messages of transfers (OffsetIndex keeps its far offsets and blocks within its room). The
    //! catalog of a file that has none keeps none more (Transfers): it doesn't stop the records
    private bool fits(size_t count) const nothrow @nogc
    {
        if (count > _maxRecords - _offsets.length || !_offsets.fits(count))
            return false;
        if (_format.parted.get !is null && !_parts.fits(count))
            return false;
        return _format.transferring.get is null || !isStream || _transfers.fits(count);
    }

    //! Catalogs the messages of transfers among the records of a bunch appended as `items`,
    //! numbered from `first`: the records of the bunch but the fragments of a message
    private void addTransfers(ref const Bunch bunch, const(OffsetIndexItem)[] items, size_t first) nothrow @nogc
    {
        const data = _source.data;
        size_t item = 0;
        foreach (i, offset; bunch.records)
        {
            if (item == items.length || items[item].offset != offset)
                continue; // a fragment: a part of a message is not a message of a transfer
            const record = first + item++;
            if (bunch.marks[i] & RecordMark.transfer)
            {
                const message = _format.transferring.transferOf(data, offset);
                _transfers.add(message, record, offset);
            }
        }
    }

    //! Sorts the records of a bunch of a PartedFormat into records (`items`) and fragments
    //! @return false if the joins or the fragments can't grow
    private bool appendParts(ref const Bunch bunch, ref OffsetIndexItem[bunchSize] items, ref size_t count) nothrow @nogc
    {
        const data = _source.data;
        foreach (i, offset; bunch.records)
        {
            if (_parts.plain(bunch.marks[i]))
            {
                items[count++] = OffsetIndexItem(offset); // the usual record
                continue;
            }
            final switch (_parts.add(_format.parted, data, offset, bunch.marks[i], _offsets.length + count))
            {
            case Placement.record:
                items[count++] = OffsetIndexItem(offset);
                break;
            case Placement.head:
                OffsetIndexItem item;
                item.offset = offset;
                item.joined = true;
                items[count++] = item;
                break;
            case Placement.fragment:
                break;
            case Placement.failed:
                return false;
            }
        }
        if (bunch.end)
            _parts.flush();
        return true;
    }

    //! Releases the bytes of the source and the offset index at once: the index lives in
    //! memory of its own, which the GC neither sees nor would free soon. Called by the last
    //! release() only: no reader reads them any more (see the module). No records and
    //! data() empty afterwards.
    private void close() nothrow
    {
        _source.close();
        _offsets.clear();
        _parts.clear();
        _transfers.clear();
        _times.clear();
        _periods.clear();
        _broken = false;
        _anyMarks = 0;
        _scannedBytes = 0;
        _unfinished = UnfinishedPart.init;
        _liveFrom = 0;
        _lastFound = 0;
    }
}

//! The records of a RecordStore below a length: read from any thread, while the store
//! grows after them (see domain.index.record_store). A copy reads the same records.
struct Records
{
    private Rebindable!(const RecordStore) _store; // a copy may be assigned another one
    // The format of the store when they were given: the store may decode by another one later
    private FormatFacets _format;
    private uint _decoding; // of the store then: decoding()
    private size_t _first; // the records before it are gone (RecordStore.trim), or going (of a lease: askRoom)
    private size_t _length;
    private JoinsSeen _joins; // of the joined records below _length (MessageParts.seen)
    private size_t _end; // where the last one ended when they were given: the bytes split into records, or read of an unfinished one
    private bool _lastUnfinished; // the last one was unfinished then: lastUnfinished()
    private TimeBlocks _timeBlocks; // of the summary, below _length: taken with them
    // The marks of the records below _length together (RecordStore._anyMarks), taken with them: a mark there may be of a record
    // gone with the head of a ring; a shortcut to no mark, never an answer
    private ubyte _anyMarks;
    private CountedPeriods.Seen _periods; // of _store._periods, taken with them; none if the times are not counted
    private bool _growing; // of a lease: more records could come, when it was taken
    private size_t _heldFrom = size_t.max; // of a lease: the offset it holds the log from

    //! By the store (records()), under the lock of its holder: the blocks of its time summary
    //! built so far are read then
    private this(const RecordStore store, FormatFacets format, size_t first, size_t length, JoinsSeen joins,
        size_t end, bool lastUnfinished) pure nothrow @nogc
    {
        _store = store;
        _format = format;
        _decoding = store._decoding;
        _first = first;
        _length = length;
        _joins = joins;
        _end = end;
        _lastUnfinished = lastUnfinished;
        _timeBlocks = store._times.blocks(length);
        _anyMarks = store._anyMarks;
        _periods = store._periods.seen;
    }

    //! The records it reads
    size_t length() const pure nothrow @nogc
    {
        return _length;
    }

    //! The first record it reads: those before it are gone (RecordStore.trim); of a lease, or about
    //! to go (RecordStore.askRoom): its reader takes them for gone, though the store may have them yet
    size_t first() const pure nothrow @nogc
    {
        return _first;
    }

    //! The columns of the format it decodes by: the store's when they were given, whatever
    //! format it has later; none for no records
    const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        const format = _format.format.get;
        return format is null ? null : format.columns;
    }

    //! How many times the format of the store had been replaced (RecordStore.replaceFormat) when they were given: what
    //! was made of the texts of the same records holds by the same number alone
    uint decoding() const pure nothrow @nogc
    {
        return _decoding;
    }

    //! The last of them was shown before its end was known (RecordStore.findUnfinished) when they were given: more text may
    //! come to it
    bool lastUnfinished() const pure nothrow @nogc
    {
        return _lastUnfinished;
    }

    //! Their format may show a record before its end is known (UnfinishedRecordFormat): the text of a record given earlier
    //! may be longer now. False: a record given is whole
    bool mayBeUnfinished() const pure nothrow @nogc
    {
        return _format.unfinished.get !is null;
    }

    //! The bytes can't be read any more: a record read may be zeros, see decode()
    bool lost() const nothrow @nogc
    {
        return _store !is null && _store.lost;
    }

    //! @brief Of a lease (RecordStore.lease): whether more records could come after these when
    //! it was taken, the source having bytes past the ones split into them, or not complete
    //! (more may be written). The one definition of a growing log, for what judges by it (the
    //! record sets); false for records not of a lease
    bool growing() const pure nothrow @nogc
    {
        return _growing;
    }

    //! The holder of the records is done with them (RecordStore.markClosing): a reader of
    //! a lease stops reading, as it would for a cancel
    bool closing() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return _store !is null && atomicLoad(_store._closing);
    }

    //! @brief Of a lease: the ring of the stream needs the room of its records
    //! (RecordStore.askRoom). Its reader stops, gives what it has read (the records stay
    //! while it holds the lease) and lets the lease go. Once true it stays true
    bool yields() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return _store !is null && _heldFrom < atomicLoad(_store._roomWanted);
    }

    //! @brief Whether a reader of the records gives up: `cancelled()`, or the records are
    //! lost, closing or asked for (yields). A scan checks it every few records and again before what it read is
    //! delivered: once true it stays true (`cancelled` too), so nothing read by a block cut
    //! short is delivered, nor a record of a lost file read as zeros
    bool givesUp(scope bool delegate() cancelled) const
    {
        return cancelled() || givenUp;
    }

    //! The records are lost, closing or asked for: what givesUp adds to a cancel. Once true it stays true
    bool givenUp() const nothrow @nogc
    {
        return lost || closing || yields;
    }

    //! The offset of the record `record` < length in the data of the source
    size_t offsetOf(size_t record) const pure nothrow @nogc
    {
        assert(record >= _first && record < _length);
        return _store._offsets[record].offset;
    }

    //! Where the bytes of the records before `record` <= length end: at the offset of `record`; for `record` == length, where the
    //! bytes split into records so far do, or those read of the last one, unfinished (RecordStore.findUnfinished)
    size_t endBefore(size_t record) const pure nothrow @nogc
    {
        assert(record >= _first && record <= _length);
        return record < _length ? _store._offsets[record].offset : _end;
    }

    //! RecordStore.readableSource; null for no records
    ReadableSource readableSource() const nothrow @nogc
    {
        return _store is null ? null : _store.readableSource;
    }

    //! @brief The time summary of the records: its blocks below length. None (exists() false)
    //! if the format has no Time column, or the summary is of no use (it failed to grow)
    TimeBlocks timeBlocks() const pure nothrow @nogc
    {
        return _timeBlocks;
    }

    //! @brief The time of the record `record` < length in the column of the time summary
    //! (the first Time column), by TimedFormat: what decode gives it, if of the column's kind. A time with no
    //! date or no year goes on past midnight or the New Year, 00:01 of the second day is 24:01 (domain/index/counted_periods), as
    //! decode gives it. The day of the last records may be another in Records taken later, once more of them tell
    //! @returns false if it has none there (an unset time, timeSet, is none), or the format has no Time column
    bool timeOf(size_t record, out long ns) const nothrow @nogc
    {
        assert(record >= _first && record < _length);
        if (_format.timed is null)
            return false;
        const item = _store._offsets[record];
        TimeKind kind;
        if (!_format.timed.timeOf(dataOf(record, item.joined), item.offset, ns, kind)
            || kind != _format.timeKind || !timeSet(ns, kind))
            return false;
        if (!_periods.none)
            ns += addedTo(record);
        return true;
    }

    //! @returns the first record whose time (timeOf) may be another in Records taken later: its day isn't told yet; length
    //!   if none
    size_t timesDecided() const pure nothrow @nogc
    {
        const undecided = _periods.undecided;
        return undecided < _length ? undecided : _length;
    }

    // The day or year of the record `record`, ns: to add to its time as written
    private long addedTo(size_t record) const pure nothrow @nogc
    {
        return _store._periods.addedTo(record, _periods);
    }

    //! @brief What the record `record` < length is to a file sent in the log (TransferringFormat), asked with the row it is read
    //!   for (LogIndex), outside the lock as decode is: the full question only of a record the format marks RecordMark.transfer.
    //!   The texts and bytes of the message are slices of the data
    //! @returns kind none: no record of the log marked RecordMark.transfer when they were given (not the catalog: a lone end
    //!   is marked though the catalog never takes it), a format that sends no files, a joined record (never a message of a
    //!   transfer), or none of one
    TransferMessage transferOf(size_t record) const nothrow @nogc
    {
        assert(record >= _first && record < _length);
        if (!(_anyMarks & RecordMark.transfer))
            return TransferMessage.init; // the cost of a row of a log that sends no file: this test
        const item = _store._offsets[record];
        if (_format.transferring is null || item.joined)
            return TransferMessage.init;
        const data = dataOf(record, false);
        if (!(_format.marked.marksOf(data, item.offset) & RecordMark.transfer))
            return TransferMessage.init;
        return _format.transferring.transferOf(data, item.offset);
    }

    //! @brief Decodes the record `record` < length into `msg`; a time with no date or no year is
    //! given its day or year, as timeOf
    //! @return false if there is no valid record there: e.g. the file was lost and read
    //! as zeros (lost())
    bool decode(size_t record, ref LogMessage!wchar msg) const nothrow @nogc
    {
        assert(record >= _first && record < _length);
        const format = _format.format.get;
        const item = _store._offsets[record];
        if (!item.joined)
        {
            const decoded = format.decode(msg, format.recordAt(dataOf(record, false), item.offset));
            if (!_periods.none && msg.timeKind == _format.counted.kind && timeSet(msg.timeNs, msg.timeKind))
                msg.timeNs += addedTo(record);
            return decoded;
        }

        // A PartedFormat has no counted times (FormatFacets): nothing to add
        const split = dataOf(record, true);
        size_t[MessageParts.maxParts - 1] fragments = void;
        const count = _store._parts.fragmentsOf(_joins, record, fragments[]);
        if (count == 0) // a message whose other parts never came
            return format.decode(msg, format.recordAt(split, item.offset));
        const(ubyte)[][MessageParts.maxParts] parts = void;
        parts[0] = format.recordAt(split, item.offset);
        foreach (i; 0 .. count)
            parts[1 + i] = format.recordAt(split, fragments[i]);
        return _format.parted.decodeParts(msg, parts[0 .. 1 + count]);
    }

    //! @returns the data the record `record` < length is read in. Of a record not joined, up
    //!   to where the next record starts: a record a format ends by what follows it (a line,
    //!   its continuation lines) doesn't take the bytes written after it was found, when it
    //!   was taken whole at the end of a source that grew later. Parts end by what follows
    //!   them too: none past the bytes split when the records were given
    //! @param joined - of its entry of the offset index, read by the caller already
    private const(ubyte)[] dataOf(size_t record, bool joined) const pure nothrow @nogc
    {
        const data = _store._source.data;
        const next = !joined && record + 1 < _length ? _store._offsets[record + 1].offset : _end;
        return data[0 .. next < data.length ? next : data.length]; // data is empty once closed
    }

    //! @brief The parts the record `record` < length is joined of (PartedFormat): 1 for a
    //! record that is not joined, nor a message whose other parts never came (its text
    //! tells which part of how many it is)
    size_t partsOf(size_t record) const pure nothrow @nogc
    {
        assert(record >= _first && record < _length);
        return _store._offsets[record].joined ? 1 + _store._parts.fragmentCount(_joins, record) : 1;
    }
}

//! @brief A hold of the bytes of a RecordStore from an offset on (RecordStore.hold): the head of
//! the log from there never goes (trim cuts before it at most, the record there stays), and the
//! store stays open while a copy of it lives, after its holder released the store too. The bytes
//! are read on any thread, from the offset on; below the head of the source they can't be read at
//! all (a ring's spool lets them go: zeros, or a fault on Windows). A copy is a hold of its own,
//! of the same offset. Empty when refused (held() false): those bytes went already.
//! Let it go deterministically (a scope, destroy()): one the GC collects in an object it finalizes
//! never lets go, so the ring of a stream cuts no further for good and the store stays open.
struct RecordHold
{
    private RecordStore _store; // null: empty
    private size_t _offset;
    private RecordHolds _among; // where _offset is kept; null: it holds only the store (a lease of no records)

    private this(RecordStore store, size_t offset, RecordHolds among) nothrow @nogc
    {
        _store = store;
        _offset = offset;
        _among = among;
        store.retain();
    }

    this(this) nothrow @nogc
    {
        if (_store is null)
            return;
        if (_among !is null)
            _among.addAgain(_offset);
        _store.retain();
    }

    ~this() nothrow
    {
        import core.memory : GC;

        // In a finalizer the store, its lock, its source and its offsets may be finalized already
        // (their vtables gone): letting go of them would crash
        if (_store is null || GC.inFinalizer)
            return;
        if (_among !is null)
            _among.remove(_offset);
        _store.release();
    }

    //! It holds the store: false if refused or empty
    bool held() const pure nothrow @nogc
    {
        return _store !is null;
    }

    //! The bytes of the source (RecordStore.data): read from offset() on
    const(ubyte)[] data() const nothrow @nogc
    {
        return _store is null ? null : _store.data;
    }

    //! The bytes can't be read any more: what was read may be zeros
    bool lost() const nothrow @nogc
    {
        return _store !is null && _store.lost;
    }
}

//! @brief A lease of the records of a RecordStore (RecordStore.lease): they stay open while
//! a copy of it lives, wherever the store's holder is. Read records() on any thread, from
//! Records.first on (a lease taken after a trim has its head gone: a record below it is freed
//! memory, and the assert that guards it is not in a release build), and stop once they are
//! closing() (the holder is done with them) or Records.yields (the ring needs their room). Empty
//! when not given by a store (RecordsLease.init): no records.
//! Let it go deterministically (a scope, destroy()): one the GC collects in an object it
//! finalizes never lets the store go, so the store and its file stay open for good (on
//! Windows the file can't be deleted or renamed then until the program exits).
struct RecordsLease
{
    private RecordHold _hold; // from its first record on: empty for RecordsLease.init
    private Records _records;

    private this(RecordHold hold, Records records) nothrow
    {
        _hold = hold;
        _records = records;
    }

    //! The records leased, read while the lease is held
    Records records() const pure nothrow @nogc
    {
        return _records;
    }

    //! The holder of the records is done with them: stop reading (Records.closing)
    bool closing() const nothrow @nogc
    {
        return _records.closing;
    }
}

version (unittest)
{
    //! Bytes in memory that may come in parts: the bytes of before don't move
    private class TextSource : ByteSource
    {
        bool stream; // what isStream() tells
        override bool isStream() const pure nothrow @nogc => stream;

        private ubyte[] _room;
        private size_t _length;
        bool closed;

        this(string text, size_t room = 4096)
        {
            _room = new ubyte[room];
            add(text);
        }

        void add(string text)
        {
            _room[_length .. _length + text.length] = cast(const(ubyte)[]) text;
            _length += text.length;
        }

        override const(ubyte)[] data() const pure nothrow @nogc => _room[0 .. _length];
        override State state() const nothrow @nogc => State(_length, Flow.expectsMore, Link.online);
        override void close() nothrow @nogc { closed = true; }
    }

    //! TextSource that keeps only some of its bytes: counts what it is told, tells its head
    private final class RingText : TextSource, RingSource
    {
        override bool isStream() const pure nothrow @nogc => true;

        size_t released; // the head
        bool stopped; // takes no more

        //! @param head - released before (a capture opened anew)
        this(string text, size_t head = 0, size_t room = 4096)
        {
            super(text, room);
            released = head;
        }

        override State state() const nothrow @nogc
        {
            auto state = super.state;
            state.head = released;
            return state;
        }

        override size_t limit() const nothrow @nogc => 1;
        override void release(size_t head) nothrow @nogc { released = head; }
        override void stopTaking() nothrow { stopped = true; }
    }

    //! Finds and appends the records of the bytes not split yet
    private void scanAll(RecordStore store, bool final_)
    {
        for (;;)
        {
            const bunch = store.findRecords(store.data, final_);
            if (store.restWaits(bunch))
                return;
            assert(store.append(bunch));
            if (store.scannedBytes == store.data.length && !(final_ && store.holding))
                return;
        }
    }

    private string payloadOf(Records records, size_t record)
    {
        import std.conv : to;

        LogMessage!wchar msg;
        assert(records.decode(record, msg));
        return msg.payloadText.to!string;
    }
}

@("RecordStore: the fragments and TP segments of a capture are one record, with their message whole")
unittest
{
    import formats.generator.generator : GenFormat, GenOptions, generateLog;
    import formats.registry : detectFormat;
    import std.algorithm : canFind;
    import std.conv : to;

    foreach (format; [GenFormat.pcap, GenFormat.pcapng])
    {
        GenOptions o;
        o.format = format;
        o.count = 300;
        o.payloadMin = 10;
        o.payloadMax = 4000;
        o.someipTp = 0.5;
        o.reorder = 0.2;
        ubyte[] data;
        const stats = generateLog(o, (const(ubyte)[] bytes) { data ~= bytes; });
        assert(stats.fragments > 0 && stats.tpSegments > 0 && stats.reordered > 0);
        auto store = new RecordStore(new TextSource(cast(string) data, data.length), detectFormat("x.pcap", data));
        scanAll(store, true);
        assert(store.length == 300, store.length.to!string ~ " rows of " ~ stats.frames.to!string ~ " frames");
        foreach (record; 0 .. store.length)
        {
            const row = payloadOf(store.records, record);
            assert(!row.canFind(" bytes] ") && !row.canFind("end missing"), row);
        }
    }
}

@("RecordStore: a message of ranges is given up by the time of records that are no ranges")
unittest
{
    import formats.net.testing_utils : ethernet, etherIpv4, ipv4, protoUdp, udp;
    import formats.pcap.testing_utils : pcapHeader, pcapRecord;
    import formats.registry : detectFormat;

    // a lone first fragment, then whole datagrams a second apart
    const datagram = udp(5000, 5001, new ubyte[64]);
    ubyte[] data = pcapHeader();
    foreach (n; 0 .. 40)
        data ~= pcapRecord(ethernet(etherIpv4, ipv4(protoUdp, [10, 0, 0, 1], [10, 0, 0, 2],
            n == 0 ? datagram[0 .. 32] : datagram, n == 0 ? 0x2000 : 0, cast(ushort) n)), 1000 + n, 0);
    auto store = new RecordStore(new TextSource(cast(string) data, data.length), detectFormat("x.pcap", data));
    scanAll(store, false); // no end of the data: only the records after it can close it
    assert(store.length == 40);
}

@("RecordStore: records are found in bunches and read by their number")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\nthree\n"), new PlainTextFormat());
    assert(store.length == 0 && store.records.length == 0);

    scanAll(store, true);
    assert(store.length == 3 && store.scannedBytes == store.data.length);
    const records = store.records;
    assert(records.offsetOf(0) == 0 && records.offsetOf(1) == 4 && records.offsetOf(2) == 8);
    assert(payloadOf(records, 0) == "one" && payloadOf(records, 2) == "three");
}

@("RecordStore: Records reads the records below its length while the store grows after them")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("one\ntwo\nthr");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, false);
    assert(store.length == 2, "the record cut by the end of the data waits");
    const before = store.records;

    source.add("ee\nfour\n");
    scanAll(store, false);
    assert(store.length == 4 && payloadOf(store.records, 2) == "three");
    assert(before.length == 2 && payloadOf(before, 1) == "two", "a copy given before reads what it read");
}

@("Records: a record cut by the end and taken whole reads the same after more bytes come")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("one\ntw");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true); // a pause: the cut line is taken as it is
    assert(store.length == 2 && payloadOf(store.records, 1) == "tw");
    const before = store.records;

    source.add("o\nthree\n"); // the writer goes on with the line
    scanAll(store, false);
    assert(store.length == 4);
    assert(payloadOf(store.records, 1) == "tw", "a row shown doesn't change");
    assert(payloadOf(store.records, 2) == "o" && payloadOf(store.records, 3) == "three");
    assert(payloadOf(before, 1) == "tw", "nor in a copy given before");
}

@("RecordStore: findRecords changes nothing, append takes what it found")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("a\nb\n"), new PlainTextFormat());
    const bunch = store.findRecords(store.data, true);
    assert(bunch.records == [0, 2]);
    assert(store.length == 0 && store.scannedBytes == 0, "nothing appended until asked");
    assert(store.append(bunch));
    assert(store.length == 2 && store.scannedBytes == 4);
}

version (unittest)
{
    import log_core.log_format : ColumnInfo, FormatInfo, PartedFormat, PieceKind, RecordPart;

    //! Lines of plain text, "<sender><counter> <k>/<n>: <text>" a part of a message,
    //! "<sender><counter> ~<text>" a piece cut at a limit, "<sender><counter> <text>" a
    //! piece that may go on with one: the parts of a message are decoded as their texts
    //! joined by "|"
    private class PartedText : LogFormat, PartedFormat
    {
        import formats.plain_text : PlainTextFormat;

        private PlainTextFormat _text;

        this()
        {
            _text = new PlainTextFormat();
        }

        override FormatInfo info() const pure nothrow @nogc => _text.info;
        override const(ColumnInfo)[] columns() const pure nothrow @nogc => _text.columns;
        override ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc
            => _text.scanRecords(data, from, offsets, final_);
        override const(ubyte)[] recordAt(const(ubyte)[] data, size_t offset) const nothrow @nogc
            => _text.recordAt(data, offset);
        override bool decode(ref LogMessage!wchar msg, const(ubyte)[] record) const nothrow @nogc
            => _text.decode(msg, record);

        override ubyte marksOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
        {
            const part = partOf(data, offset);
            return part.isPart || part.piece == PieceKind.cut ? RecordMark.part : RecordMark.none;
        }

        override RecordPart partOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
        {
            RecordPart part;
            const s = cast(const(char)[]) recordAt(data, offset);
            if (s.length < 4 || s[1] < '0' || s[1] > '9' || s[2] != ' ')
                return part;
            part.sender[0] = s[0];
            part.counter = s[1] - '0';
            part.nextCounter = part.counter + 1;
            if (s.length >= 7 && s[4] == '/' && s[6] == ':')
            {
                part.number = s[3] - '0';
                part.count = s[5] - '0';
            }
            else
            {
                part.piece = s[3] == '~' ? PieceKind.cut : PieceKind.text;
                part.firstCharLength = 1;
            }
            return part;
        }

        //! The text of a line after its sender and counter, without its number or "~"
        private static const(char)[] textOf(const(char)[] s) pure nothrow @nogc
        {
            if (s[3] == '~')
                return s[4 .. $]; // a cut piece
            if (s.length >= 7 && s[4] == '/')
                return s[8 .. $]; // a numbered part
            return s[3 .. $]; // a piece going on with one
        }

        override bool decodeParts(ref LogMessage!wchar msg, const(ubyte[])[] parts) const nothrow @nogc
        {
            msg.beginRecord();
            auto builder = msg.payloadBuilder();
            foreach (part; parts)
            {
                auto s = cast(const(char)[]) part;
                while (s.length && (s[$ - 1] == '\n'))
                    s = s[0 .. $ - 1];
                builder.appendAscii(textOf(s), false);
                if (part !is parts[$ - 1])
                    builder.appendAscii("|", false);
            }
            return true;
        }
    }
}

version (unittest)
{
    //! PartedText whose lines "#..." are no record
    private final class GappyText : PartedText
    {
        override ScanResult scanRecords(const(ubyte)[] data, size_t from, size_t[] offsets, bool final_) const nothrow @nogc
        {
            auto found = super.scanRecords(data, from, offsets, final_);
            size_t kept = 0;
            foreach (offset; offsets[0 .. found.count])
                if (data[offset] != '#')
                    offsets[kept++] = offset;
            found.count = kept;
            return found;
        }
    }
}

version (unittest)
{
    import log_core.log_format : TransferKind, TransferMessage, TransferringFormat;

    //! PartedText whose lines "FL<kind> <serial> [<packet>]" are messages of a transfer:
    //! FLST of 2 packets, FLDA, FLFI. A first part of a numbered message "A1 1/2: FLFI…" is marked too, and tells the end
    //! of a transfer alone
    private final class TransferText : PartedText, TransferringFormat
    {
        static size_t marksAsked; // the times marksOf was asked, of this thread
        private enum partPrefix = "A1 1/2: ".length; // of a numbered message, before what its part holds

        override ubyte marksOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
        {
            ++marksAsked;
            // Also the head of a numbered message whose first part is "FL..."
            const marked = data.length >= offset + 2 && data[offset .. offset + 2] == "FL"
                || data.length >= offset + partPrefix + 2 && data[offset + partPrefix .. offset + partPrefix + 2] == "FL";
            return super.marksOf(data, offset) | (marked ? RecordMark.transfer : RecordMark.none);
        }

        override TransferMessage transferOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
        {
            TransferMessage m;
            const s = cast(const(char)[]) recordAt(data, offset);
            // Of its first part alone, which is not the message
            if (s.length >= partPrefix + 4 && s[partPrefix .. partPrefix + 4] == "FLFI")
            {
                m.kind = TransferKind.end;
                return m;
            }
            if (s.length < 6 || s[0 .. 2] != "FL")
                return m;
            m.hasSerial = true;
            m.serial = s[5] - '0';
            switch (s[0 .. 4])
            {
            case "FLST":
                m.kind = TransferKind.start;
                m.packets = 2;
                break;
            case "FLDA":
                m.kind = TransferKind.data;
                m.packet = s[7] - '0';
                break;
            case "FLFI":
                m.kind = TransferKind.end;
                break;
            default:
                break;
            }
            return m;
        }
    }
}

@("RecordStore: the messages of a file sent in the log are cataloged by the numbers of their records")
unittest
{
    const text = "x\nA1 1/2: he\nFLST 7\nFLDA 7 1\nA2 2/2: llo\nFLDA 7 2\nFLFI 7\n";
    auto store = new RecordStore(new TextSource(text), new TransferText());
    scanAll(store, true);
    assert(store.length == 6, "the parts are one record");
    const transfers = &store.transfers();
    assert(transfers.length == 1);
    const t = (*transfers)[0];
    assert(t.record == 2 && t.offset == 13 && t.started && t.ended && t.inTurn == 2);
    assert(transfers.inTurnOffsets(0) == [20, 41]);

    store.release();
    assert(store.transfers.length == 0, "closed with the store");
}

@("Records.transferOf: what a record is to its transfer, by the format; none for a joined record or a format that sends no files")
unittest
{
    // The first part of the joined record reads as a message of a transfer: the record is none
    const text = "x\nA1 1/2: FLFI\nFLST 7\nFLDA 7 1\nA2 2/2: llo\nFLDA 7 2\nFLFI 7\n";
    auto store = new RecordStore(new TextSource(text), new TransferText());
    scanAll(store, true);
    const records = store.records;
    assert(records.transferOf(0).kind == TransferKind.none && records.transferOf(1).kind == TransferKind.none, "no message of one, joined");
    const start = records.transferOf(2);
    assert(start.kind == TransferKind.start && start.serial == 7 && start.packets == 2);
    const packet = records.transferOf(4);
    assert(packet.kind == TransferKind.data && packet.packet == 2);
    assert(records.transferOf(5).kind == TransferKind.end);
    store.release();

    auto plain = new RecordStore(new TextSource("FLST 7\n"), new PartedText());
    scanAll(plain, true);
    assert(plain.records.transferOf(0).kind == TransferKind.none, "a format that sends no files");
    plain.release();
}

@("Records.transferOf: a log with no record marked a transfer asks the format nothing; one marked record, and it asks again")
unittest
{
    auto store = new RecordStore(new TextSource("x\ny\n"), new TransferText());
    scanAll(store, true);
    const asked = TransferText.marksAsked;
    assert(store.records.transferOf(0).kind == TransferKind.none && TransferText.marksAsked == asked, "no record marked: not asked");
    store.release();

    auto marked = new RecordStore(new TextSource("x\nFLFI 7\n"), new TransferText());
    scanAll(marked, true);
    const before = TransferText.marksAsked;
    assert(marked.records.transferOf(1).kind == TransferKind.end, "a lone end: marked though the catalog never takes it");
    assert(marked.records.transferOf(0).kind == TransferKind.none && TransferText.marksAsked > before, "asked again");
    marked.release();
}

@("Records.decode: the row of a DLT record with a broken length is read, at the end of a log and inside it")
unittest
{
    import domain.index.test_store : TestSource, scanRest;
    import formats.dlt.format : DltFormat;
    import formats.dlt.protocol : StorageHeader;
    import formats.dlt.testing_utils : VerboseArgs;

    auto broken = VerboseArgs().str("length too long").record();
    const sound = VerboseArgs().str("sound").record();
    foreach (length; [0xFFFF, 200]) // past the end of the log; inside it
    {
        broken[StorageHeader.sizeof + 2 .. StorageHeader.sizeof + 4] = [cast(ubyte)(length >> 8), cast(ubyte) length];
        const(ubyte)[] data = broken;
        foreach (_; 0 .. 8)
            data ~= sound;
        auto source = new TestSource(cast(string) data.idup);
        source.complete(false);
        auto store = new RecordStore(source, new DltFormat());
        scanRest(store, false);
        assert(store.length == 9);
        assert(payloadOf(store.records, 0) == "length too long");
        assert(payloadOf(store.records, 1) == "sound");
    }
}

@("RecordStore: a format that sends no files has no transfers")
unittest
{
    auto store = new RecordStore(new TextSource("FLST 7\nFLDA 7 1\n"), new PartedText());
    scanAll(store, true);
    assert(store.length == 2 && store.transfers.length == 0);
}

@("Records.decode: a joined message takes no bytes past those split when the records were given")
unittest
{
    auto source = new TextSource("A1 1/2: he\nA2 2/2: llo");
    auto store = new RecordStore(source, new PartedText());
    scanAll(store, true);
    const records = store.records;
    source.add("XYZ\n"); // came later, of no record yet
    assert(payloadOf(records, 0) == "he|llo", payloadOf(records, 0));
}

@("RecordStore: the numbered parts of a message are one record, where its first part is")
unittest
{
    auto store = new RecordStore(new TextSource("x\nA1 1/2: he\nB\nA2 2/2: llo\ny\n"), new PartedText());
    scanAll(store, true);
    const records = store.records;
    assert(records.length == 4);
    assert(payloadOf(records, 0) == "x" && payloadOf(records, 1) == "he|llo");
    assert(payloadOf(records, 2) == "B" && payloadOf(records, 3) == "y");
}

@("Records.partsOf: how many parts a record is joined of, 1 for one that isn't")
unittest
{
    auto store = new RecordStore(new TextSource("x\nA1 1/3: a\nB\nA2 2/3: b\nA3 3/3: c\nC1 1/2: d\ny\n"),
        new PartedText());
    scanAll(store, true);
    const records = store.records;
    assert(records.length == 5);
    assert(payloadOf(records, 1) == "a|b|c" && payloadOf(records, 3) == "C1 1/2: d");
    assert(records.partsOf(0) == 1 && records.partsOf(2) == 1, "records that are no parts");
    assert(records.partsOf(1) == 3, "joined of three parts");
    assert(records.partsOf(3) == 1, "a first part whose other parts never came");
}

@("RecordStore: the records after a first part wait for its message, the end of the data lets them out")
unittest
{
    auto source = new TextSource("x\nA1 1/2: he\nB\n");
    auto store = new RecordStore(source, new PartedText());
    scanAll(store, false);
    assert(store.length == 1 && store.scannedBytes == source.data.length, "scanned, but held");

    source.add("A2 2/2: llo\n");
    scanAll(store, false);
    assert(store.length == 3 && payloadOf(store.records, 1) == "he|llo");

    source.add("C1 1/2: cut\nz\n");
    scanAll(store, false);
    assert(store.length == 3);
    scanAll(store, true);
    assert(store.length == 5, "the data is over: the message won't be whole");
    assert(payloadOf(store.records, 3) == "C1 1/2: cut" && payloadOf(store.records, 4) == "z");
}

@("RecordStore: a message that can't be whole keeps the parts it got, its records stay in place")
unittest
{
    auto store = new RecordStore(new TextSource("A1 1/3: a\nx\nA2 2/3: b\nA4 3/3: c\ny\n"), new PartedText());
    scanAll(store, true);
    const records = store.records;
    assert(records.length == 4, "the part out of counter is a record of its own");
    assert(payloadOf(records, 0) == "a|b" && payloadOf(records, 1) == "x");
    assert(payloadOf(records, 2) == "A4 3/3: c" && payloadOf(records, 3) == "y");
}

@("RecordStore: the parts of two messages interleaved are linked each to its own")
unittest
{
    auto store = new RecordStore(new TextSource("A1 1/3: a\nB1 1/2: x\nA2 2/3: b\nB2 2/2: y\nA3 3/3: c\n"), new PartedText());
    scanAll(store, true);
    const records = store.records;
    assert(records.length == 2);
    assert(payloadOf(records, 0) == "a|b|c" && payloadOf(records, 1) == "x|y");
}

@("RecordStore: a piece cut at a limit is joined with the next record of its writer, not marked")
unittest
{
    auto store = new RecordStore(new TextSource("A1 ~he\nB\nA2 ~ll\nA3 o\ny\nA5 ~x\nA9 z\n"), new PartedText());
    scanAll(store, true);
    const records = store.records;
    assert(records.length == 5);
    assert(payloadOf(records, 0) == "he|ll|o" && payloadOf(records, 1) == "B" && payloadOf(records, 2) == "y");
    assert(payloadOf(records, 3) == "A5 ~x" && payloadOf(records, 4) == "A9 z", "not the next counter");
}

@("RecordStore.append: a broken store takes nothing")
unittest
{
    auto store = new RecordStore(new TextSource("x\nA1 1/2: he\nB\n"), new PartedText());
    store._broken = true; // what a failed append leaves: memory can't be made to run out here
    const bunch = store.findRecords(store.data, true);
    assert(!store.append(bunch));
    assert(store.length == 0 && store.scannedBytes == 0);
}

@("RecordStore: the last release closes the source and the offset index at once, not by the GC later")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("a\n");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true);
    assert(store.reservedBytes > 0);
    store.release(); // its holder, the only user
    assert(source.closed);
    assert(store.reservedBytes == 0, "the offsets wait for the GC");
    assert(store.length == 0 && store.records.length == 0);
}

@("RecordStore: a lease keeps the records open after their holder, the last one closes them")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("one\ntwo\n");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true);
    auto lease = store.lease();
    auto copy = lease;
    assert(!lease.closing);

    store.markClosing();
    store.release(); // the holder is done with it
    assert(!source.closed, "leased");
    assert(lease.closing && copy.records.closing, "a reader of a lease stops");
    assert(lease.records.length == 2 && payloadOf(lease.records, 1) == "two", "still readable");

    destroy(lease);
    assert(!source.closed, "a copy still leases it");
    destroy(copy);
    assert(source.closed, "the last lease closes it");
}

@("RecordStore: a store whose leases are gone is closed by its holder")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("one\n");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true);
    {
        auto lease = store.lease();
    }
    assert(!source.closed, "its holder holds it");
    store.release();
    assert(source.closed);
}

@("RecordsLease: an empty lease has no records")
unittest
{
    RecordsLease lease;
    assert(lease.records.length == 0 && !lease.closing && !lease.records.lost);
    auto copy = lease; // nothing to count
}

@("RecordStore: a format replaced decodes the records from then on, Records given before by the old one")
unittest
{
    import formats.dlt.fibex : fibexOf, logFrame, parseFibex, textPdu;
    import formats.dlt.format : DltFormat, withFibex;
    import formats.dlt.testing_utils : BuildV1, bytesOf;

    BuildV1 r;
    r.extended = false;
    r.payload = bytesOf(3u);
    const record = r.bytes();
    auto store = new RecordStore(new TextSource(cast(string)(record ~ record)), new DltFormat());
    scanAll(store, true);
    assert(store.length == 2);
    const before = store.records;
    auto lease = store.lease();

    const fibex = parseFibex(fibexOf(textPdu("P_T", "Started"), logFrame("ID_3", "APP1", "CON1", "P_T")));
    auto described = withFibex(store.format, fibex);
    store.replaceFormat(described);
    assert(store.format is described);
    assert(payloadOf(store.records, 1) == "Started", "decoded by the new format");
    assert(payloadOf(before, 1) == "[3]" && payloadOf(lease.records, 1) == "[3]",
        "Records given before decode as they did");
    assert(store.length == 2, "the records stay");
}

@("RecordStore.trim: the records before the cut go, those after read as before, joined ones too")
unittest
{
    // x@0, A1@2 joined with A2@15, B@13, C1@27 joined with C2@39, D@37, y@49
    const text = "x\nA1 1/2: he\nB\nA2 2/2: llo\nC1 1/2: c\nD\nC2 2/2: d\ny\n";
    auto source = new RingText(text);
    auto store = new RecordStore(source, new PartedText());
    scanAll(store, true);
    assert(store.length == 6 && payloadOf(store.records, 3) == "c|d");

    assert(store.trim(26) == StoreTrim(3, false, true), "to the first record at the offset or after it");
    assert(source.released == 27, "the bytes before the first record left go");
    assert(store.first == 3 && store.length == 6);
    assert(store._parts.seen.first == 1, "the join before it goes");
    const records = store.records;
    assert(records.first == 3 && records.length == 6);
    assert(payloadOf(records, 3) == "c|d" && records.partsOf(3) == 2);
    assert(payloadOf(records, 4) == "D" && payloadOf(records, 5) == "y");
    assert(records.offsetOf(5) == 49);

    assert(store.trim(1000) == StoreTrim(2, false, true), "the last record stays");
    assert(store.first == 5 && payloadOf(store.records, 5) == "y" && source.released == 49);
    assert(store.trim(1000) == StoreTrim.init, "nothing more goes");
}

@("RecordStore.trim: a message still open stays whole, its parts join it after the cut")
unittest
{
    auto source = new TextSource("x\ny\nA1 1/2: he\nz\n");
    auto store = new RecordStore(source, new PartedText());
    scanAll(store, false);
    assert(store.length == 2, "the records from the open message on wait");
    assert(store.trimBound == 2, "the last record that can be read: the one before the open message");
    assert(store.trim(1000) == StoreTrim(1, false, true), "not past what can be read");
    assert(store.trimBound == 0, "nothing more may go");

    source.add("A2 2/2: llo\n");
    scanAll(store, false);
    assert(store.length == 4 && payloadOf(store.records, 2) == "he|llo" && payloadOf(store.records, 3) == "z");
}

@("RecordStore.trim: a lease lets go what is before its first record, not after")
unittest
{
    import formats.plain_text : PlainTextFormat;

    // one@0, two@4, three@8, four@14
    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    store.trim(4);
    {
        auto lease = store.lease();
        assert(lease.records.first == 1);
        assert(store.trimBound == 4, "not past its first record");
        assert(store.trim(100) == StoreTrim.init && store.first == 1);
        assert(payloadOf(lease.records, 1) == "two" && payloadOf(lease.records, 3) == "four");
    }
    assert(store.trim(100) == StoreTrim(2, false, true), "the lease is gone: as far as a cut goes");
    assert(store.firstOffset == 14);
}

@("RecordStore.hold: the bytes from the offset on never go, the record there stays; let go, they go")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    {
        auto hold = store.hold(8);
        assert(hold.held);
        assert(store.trimBound == 8, "not past the bytes held");
        assert(store.trim(100) == StoreTrim(2, false, true), "the records before it go");
        assert(store.first == 2 && store.firstOffset == 8, "the record at it stays");
        assert(store.trim(100) == StoreTrim.init, "nothing more goes");
    }
    assert(store.trim(100) == StoreTrim(1, false, true), "let go: the last record stays, as before");
    assert(store.firstOffset == 14);
}

@("RecordStore.hold: the lowest of the holds bounds the cut; a copy holds as well")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    auto high = store.hold(8);
    auto low = store.hold(4);
    assert(store.trimBound == 4);
    auto copy = low;
    destroy(low);
    assert(store.trimBound == 4, "its copy still holds it");
    destroy(copy);
    assert(store.trimBound == 8, "the next one");
    destroy(high);
    assert(store.trimBound == 19, "none: all that is split");
}

@("RecordStore.hold: holds of one offset, taken apart (a lease, a file opened), each hold it till the last goes")
unittest
{
    import formats.plain_text : PlainTextFormat;

    // one@0, two@4, three@8, four@14
    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    store.trim(4);
    auto first = store.hold(4);
    auto second = store.hold(4);
    auto lease = store.lease(); // from its first record: two@4 as well
    auto later = store.hold(8);
    assert(store.trimBound == 4);
    destroy(first);
    assert(store.trimBound == 4, "the others hold it");
    destroy(lease);
    assert(store.trimBound == 4, "the last one holds it");
    destroy(second);
    assert(store.trimBound == 8, "none of it left: the next one");
    assert(store.trim(100) == StoreTrim(1, false, true) && store.firstOffset == 8);
    destroy(later);
    assert(store.trimBound == 19);
}

@("RecordStore.trim: a store that scans no more goes past what it split, every record before the cut")
unittest
{
    import formats.plain_text : PlainTextFormat;

    // one@0, two@4, three@8, 14 split; the bytes after came when it split no more
    auto source = new RingText("one\ntwo\nthree\n");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true);
    source.add("four\nfive\n");

    assert(store.trim(6, true) == StoreTrim(2, false, true), "among the records: as any cut");
    assert(store.first == 2 && store.firstOffset == 8 && store.scannedBytes == 14);
    assert(store.trim(6, true) == StoreTrim.init, "below the head: nothing");

    assert(store.trim(19, true) == StoreTrim(1, false, true), "the last record goes too");
    assert(store.first == 3 && store.length == 3 && store.records.length == 3 && store.records.first == 3);
    assert(store.firstOffset == 19 && store.scannedBytes == 19 && source.released == 19);
    assert(store.trim(19, true) == StoreTrim.init);
    assert(store.trim(22, true) == StoreTrim(0, false, true) && source.released == 22, "bytes of no record");
    assert(store.trimBound == 22 && store.trim(22) == StoreTrim.init, "a plain trim goes on as it did");
    auto lease = store.lease();
    assert(lease.records.length == lease.records.first);
}

@("RecordStore.trim: past what was split, the holds and leases still keep their bytes")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new RingText("one\ntwo\nthree\n");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true);
    source.add("four\n");
    {
        auto lease = store.lease(); // from the first record
        assert(store.trim(19, true) == StoreTrim.init && store.first == 0);
        {
            auto hold = store.hold(8);
            assert(payloadOf(lease.records, 0) == "one");
        }
    }
    {
        auto hold = store.hold(8);
        assert(store.trim(19, true) == StoreTrim(2, false, true), "up to the bytes held");
        assert(store.first == 2 && source.released == 8 && payloadOf(store.records, 2) == "three");
    }
    assert(store.trim(19, true) == StoreTrim(1, false, true) && source.released == 19);
}

@("RecordStore.trim: past what was split, an open message before the cut closes and goes, one after stays")
unittest
{
    // x@0, A1@2 open, z@15
    auto source = new RingText("x\nA1 1/2: he\nz\n");
    auto store = new RecordStore(source, new PartedText());
    scanAll(store, false);
    assert(store.length == 1 && store.holding);

    assert(store.trim(2, true) == StoreTrim(1, false, true));
    assert(store.holding && store.length == 1, "the cut doesn't reach the message: it waits as before");

    source.add("more\n");
    assert(store.trim(source.data.length, true) == StoreTrim(2, false, true));
    assert(!store.holding && store.first == 3 && store.length == 3);
    assert(source.released == source.data.length && store.scannedBytes == source.data.length);
    assert(store.records.length == 3 && store.trimBound == source.data.length);
}

@("RecordStore.askRoom: a lease of records before the offset is asked, a later one begins past it; a file's hold isn't")
unittest
{
    import formats.plain_text : PlainTextFormat;

    // one@0, two@4, three@8, four@14
    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    auto early = store.lease();
    auto records = early.records;
    assert(!records.yields && !records.givesUp(() => false));
    assert(store.trimBound == 0 && store.trimBoundUnleased == 19);
    store.askRoom(5);
    assert(records.yields && records.givesUp(() => false) && !records.closing);
    assert(!store.records.yields, "records of no lease hold nothing");
    LogMessage!wchar msg;
    assert(records.decode(0, msg), "still held: what it found can be shown");

    auto late = store.lease();
    assert(late.records.first == 2 && late.records.length == 4 && !late.records.yields, "from the record at 8");
    assert(store.trimBound == 0);
    destroy(early);
    assert(store.trimBound == 8, "from its own first record");
    auto file = store.hold(4); // a file being saved: not asked, so none waited for
    assert(file.held);
    store.askRoom(3);
    assert(!late.records.yields, "a lower offset changes nothing");
    store.askRoom(9);
    assert(late.records.yields);
    destroy(late);
    destroy(file);

    store.askRoom(16);
    auto last = store.lease();
    assert(last.records.first == 3, "no record past it: the last one");
}

@("RecordStore.askRoom: while a lease asked is still held, more room asked for calls back no lease taken since")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    auto early = store.lease();
    store.askRoom(5);
    auto late = store.lease(); // from 8
    store.askRoom(9); // the stream grew
    assert(early.records.yields && !late.records.yields, "only the early one keeps the head");
    destroy(early);
    store.askRoom(9);
    assert(late.records.yields, "now it does");
}

@("RecordStore.lease: room asked for that a file being saved keeps: from the first record, once no lease asked is left")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    auto early = store.lease();
    store.askRoom(5);
    auto file = store.hold(4);
    assert(store.trimBoundUnleased == 4);
    assert(store.lease().records.first == 2, "the early one is asked still");
    assert(early.records.yields);
    destroy(early);
    auto late = store.lease();
    assert(late.records.first == 0 && !late.records.yields, "nothing goes: each record is there");
}

@("RecordStore.hold: bytes already gone can't be held")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\nthree\nfour\n"), new PlainTextFormat());
    scanAll(store, true);
    store.trim(8);
    auto gone = store.hold(4);
    assert(!gone.held, "before the first record left");
    assert(store.trimBound == 19, "nothing held");
    assert(store.hold(8).held, "the first record left");
}

@("RecordStore.hold: a hold keeps the store open after its holder, the last one closes it")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("one\ntwo\n");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true);
    auto hold = store.hold(4);
    store.markClosing();
    store.release();
    assert(!source.closed, "held");
    assert(hold.data.length == 8, "readable");
    destroy(hold);
    assert(source.closed);
}

@("RecordsLease: a lease of no records holds no bytes, only the store")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("");
    auto store = new RecordStore(source, new PlainTextFormat());
    scanAll(store, true);
    auto lease = store.lease();
    assert(lease.records.length == 0);
    assert(store.trimBound == store.scannedBytes, "no bytes held");
    store.release();
    assert(!source.closed, "the store is");
    destroy(lease);
    assert(source.closed);
}

@("RecordsLease: a joined record read from a lease after a cut up to its start")
unittest
{
    // x@0, A1@2 joined with A2@15, B@13, C1@27 joined with C2@39, D@37, y@49
    const text = "x\nA1 1/2: he\nB\nA2 2/2: llo\nC1 1/2: c\nD\nC2 2/2: d\ny\n";
    auto store = new RecordStore(new RingText(text), new PartedText());
    scanAll(store, true);
    store.trim(26); // the first record left: C1
    auto lease = store.lease();
    assert(lease.records.first == 3);
    store.trim(1000);
    assert(store.first == 3, "not past the lease");
    assert(payloadOf(lease.records, 3) == "c|d" && lease.records.partsOf(3) == 2);
}

@("RecordStore.trim: the transfers the records gone opened go with them")
unittest
{
    const text = "FLST 7\nFLDA 7 1\nFLDA 7 2\nx\nFLST 8\n";
    auto store = new RecordStore(new TextSource(text), new TransferText());
    scanAll(store, true);
    assert(store.transfers.length == 2);
    const trimmed = store.trim(store.records.offsetOf(4));
    assert(trimmed.records == 4 && trimmed.transfers);
    assert(store.transfers.first == 1);
}

@("RecordStore: a store of a ring source that numbers no more takes nothing, lets the records held out")
unittest
{
    auto source = new RingText("x\nA1 1/2: he\ny\nz\n");
    auto store = new RecordStore(source, new PartedText(), 3);
    const bunch = store.findRecords(store.data, false);
    assert(!store.append(bunch), "4 records, 3 numbered");
    assert(store.full && store.length == 0 && store.scannedBytes == 0);

    source.add("w\n");
    store.poll();
    assert(source.stopped, "the source is told to take no more");
    const more = store.findRecords(store.data, false);
    assert(!store.append(more), "nothing more is taken");
}

@("RecordStore: a store that numbers no more lets the records of an open message out")
unittest
{
    auto source = new RingText("x\nA1 1/2: he\ny\n");
    auto store = new RecordStore(source, new PartedText(), 4);
    scanAll(store, false);
    assert(store.length == 1 && store.holding);
    source.add("z\nw\n");
    const more = store.findRecords(store.data, false);
    assert(!store.append(more));
    assert(store.full && !store.holding && store.length == 3, "the open message is let out as it is");
    assert(payloadOf(store.records, 1) == "A1 1/2: he");
}

@("RecordStore: a stream that keeps every byte ends full too, as one with a ring")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto source = new TextSource("a\nb\nc\n");
    source.stream = true;
    auto store = new RecordStore(source, new PlainTextFormat(), 2);
    const bunch = store.findRecords(store.data, true);
    assert(!store.append(bunch));
    assert(store.full, "it ends with what it has");
}

@("RecordStore: a store of a file that numbers no more fails, it is not full")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("a\nb\nc\n"), new PlainTextFormat(), 2);
    const bunch = store.findRecords(store.data, true);
    assert(!store.append(bunch));
    assert(!store.full && store.length == 0);
}

@("RecordStore: a capture opened anew over a ring is split from its head, its records numbered from 0")
unittest
{
    import formats.plain_text : PlainTextFormat;

    // "one\n" went with the head of the ring
    auto store = new RecordStore(new RingText("one\ntwo\nthree\n", 4), new PlainTextFormat());
    scanAll(store, true);
    assert(store.first == 0 && store.length == 2);
    assert(store.records.offsetOf(0) == 4 && payloadOf(store.records, 0) == "two");
}

@("RecordStore.trim: a stream that makes no record lets its split bytes go")
unittest
{
    import formats.dlt.format : DltFormat;

    // A format with storage headers over text: no record ever
    auto source = new RingText("no header here, nor in the rest of these bytes\n");
    auto store = new RecordStore(source, new DltFormat());
    scanAll(store, false);
    assert(store.length == 0 && store.scannedBytes > 20);
    assert(store.trimBound == store.scannedBytes, "what is split may go");

    assert(store.trim(20) == StoreTrim(0, false, true), "the head moved, no record went");
    assert(source.released == 20 && store.firstOffset == 20);
    assert(store.trim(20) == StoreTrim.init, "nothing more goes");
    assert(store.trim(1000) != StoreTrim.init && source.released == store.scannedBytes, "not past what is split");
}

@("RecordStore.trim: the last record goes once more bytes without a record follow it than a record can be")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : BuildV1;
    import std.array : replicate;

    BuildV1 r;
    const record = cast(string) r.bytes().idup;
    static assert(RecordStore.lastRecordRoom >= maxRecordLength, "a record of the longest is not let go for its size");
    const garbage = "x".replicate(RecordStore.lastRecordRoom + 100);
    auto source = new RingText(record ~ record, 0, 1 << 20);
    auto store = new RecordStore(source, new DltFormat());
    source.add(garbage);
    scanAll(store, false);
    assert(store.length == 2);

    const last = record.length;
    assert(store.trim(last + 100) == StoreTrim(1, false, true), "the last record stays");
    assert(store.firstOffset == last);

    const cut = last + RecordStore.lastRecordRoom + 1;
    assert(store.trim(cut) == StoreTrim(1, false, true), "it goes too");
    assert(store.first == 2 && store.length == 2 && source.released == cut && store.firstOffset == cut);

    // The records found after it are numbered on
    source.add(record);
    scanAll(store, true);
    assert(store.first == 2 && store.length == 3);
    LogMessage!wchar msg;
    assert(store.records.decode(2, msg));
}

@("RecordStore.trim: bytes without a record go once, though another holder keeps the source as it is")
unittest
{
    import formats.dlt.format : DltFormat;
    import log_core.shared_source : SharedSource;

    auto ring = new RingText("no header here, nor in the rest of these bytes\n");
    auto first = new SharedSource(ring);
    auto second = first.another();
    auto store = new RecordStore(first, new DltFormat());
    scanAll(store, false);
    assert(store.trim(20) == StoreTrim(0, false, true));
    assert(ring.released == 0 && store.firstOffset == 20, "the store counts what it let go itself");
    assert(store.trim(20) == StoreTrim.init);
    second.close();
}

@("RecordStore: a head inside a record splits what is left of it")
unittest
{
    import formats.plain_text : PlainTextFormat;

    // A guard: a cut among bytes of no record may end anywhere
    auto store = new RecordStore(new RingText("one\ntwo\n", 2), new PlainTextFormat());
    scanAll(store, true);
    assert(store.length == 2 && payloadOf(store.records, 0) == "e");
}

@("RecordStore: a message left open by bytes of no record closes, so that they may go")
unittest
{
    import std.array : replicate;

    const head = "x\nA1 1/2: he\n";
    auto source = new RingText(head, 0, 1 << 20);
    auto store = new RecordStore(source, new GappyText());
    // Lines of no record: half of what a record can be, then as much again as it can be
    const noRecord = "#123456789\n";
    const room = RecordStore.lastRecordRoom / noRecord.length;
    source.add(noRecord.replicate(room / 2));
    scanAll(store, false);
    assert(store.holding, "its next part may still come");

    source.add(noRecord.replicate(room));
    scanAll(store, false);
    assert(!store.holding && store.length == 2, "no part comes after that much of no record");
    assert(store.trimBound == store.scannedBytes);
}

@("RecordStore.trim: the bytes before the first record go, though no record goes with them")
unittest
{
    auto source = new RingText("#no record\n#nor this one\n");
    auto store = new RecordStore(source, new GappyText());
    scanAll(store, false);
    assert(store.trim(5) == StoreTrim(0, false, true));

    const first = source.data.length;
    source.add("y\nz\n");
    scanAll(store, false);
    assert(store.length == 2 && store.firstOffset == 5, "the live bytes begin where the last cut was");
    assert(store.trim(15) == StoreTrim(0, false, true), "a cut before the first record");
    assert(source.released == 15 && store.firstOffset == 15 && store.first == 0);
    assert(store.trim(15) == StoreTrim.init);

    assert(store.trim(first + 1) == StoreTrim(1, false, true), "the next record at the cut or after it");
    assert(source.released == first + 2);
}

@("RecordStore: a store of a ring tells its limit, stops it taking; a file has neither")
unittest
{
    auto source = new RingText("x\n");
    auto store = new RecordStore(source, new PartedText());
    assert(store.ringLimit == 1);
    store.stopTaking();
    assert(source.stopped);

    auto file = new RecordStore(new TextSource("x\n"), new PartedText());
    assert(file.ringLimit == 0);
    file.stopTaking(); // nothing to stop
}

@("Records.growing: of a lease, more records may come after its records, as when it was taken")
unittest
{
    import domain.index.test_store : scanRest, storeOf, TestSource;

    auto source = new TestSource("one\ntwo\n");
    auto store = storeOf(source);
    assert(!store.lease.records.growing, "all the bytes of a complete source");
    source.write("three\n");
    const taken = store.lease;
    assert(taken.records.growing, "bytes past its records");
    scanRest(store);
    assert(taken.records.growing, "as when it was taken");
    assert(!store.lease.records.growing);
    const loaded = store.lease;
    source.complete(false);
    assert(store.lease.records.growing, "a source still written");
    assert(!loaded.records.growing, "as when it was taken, whatever the source says later");
    assert(!store.records.growing, "records not of a lease: not known");
    assert(!Records.init.growing);
}

@("Records.columns: the columns of the format it decodes by; none for no records")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\n"), new PlainTextFormat());
    scanAll(store, true);
    assert(store.records.columns == store.format.columns && store.records.columns.length > 0);
    assert(store.lease.records.columns == store.format.columns);
    assert(Records.init.columns is null);
}

// ─── The time summary ───────────────────────────────────────────────────────

version (unittest)
{
    import domain.index.test_store : scanRest, summarizeTimes, TestSource;

    private enum long second = 1_000_000_000;
    private enum long noTime = long.min; // a line of no time, in canLines

    //! Lines of candump at the times, in seconds: a Time column
    private string canLines(const(long)[] seconds)
    {
        import std.format : format;

        string text;
        foreach (t; seconds)
            text ~= t == noTime ? "no time\n" : format!"(%s.000000) can0 123#00\n"(t);
        return text;
    }

    //! A store of candump lines at the times, scanned to its end and summarized, blocks of 2 records
    private RecordStore canStore(TestSource source, size_t maxBlocks = size_t.max)
    {
        import formats.can.candump : CandumpFormat;

        auto store = new RecordStore(source, new CandumpFormat(), TimeSummaryOptions(2, maxBlocks));
        scanRest(store);
        summarizeTimes(store);
        return store;
    }

    //! PartedText with a Time column: "@<digit>" in a record is its time, in ns
    private final class TimedParts : PartedText, TimedFormat
    {
        import log_core.log_format : ColumnKind;
        import log_core.log_message : TimeKind;

        private static immutable ColumnInfo[] _columns = [ColumnInfo("time", "Time", ColumnKind.Time, -1,
                TimeKind.Absolute), ColumnInfo("payload", "Message", ColumnKind.Payload)];

        override const(ColumnInfo)[] columns() const pure nothrow @nogc => _columns;

        override bool timeOf(const(ubyte)[] data, size_t offset, out long ns, out TimeKind kind) const nothrow @nogc
        {
            const s = cast(const(char)[]) recordAt(data, offset);
            foreach (i; 1 .. s.length)
                if (s[i - 1] == '@' && s[i] >= '0' && s[i] <= '9')
                {
                    ns = (s[i] - '0') * second; // a second each: under a microsecond is unset (timeSet)
                    kind = TimeKind.Absolute;
                    return true;
                }
            return false;
        }
    }
}

@("Records.timeOf, decode: times with no date go on past midnight, as the store grows, by the records they were taken with")
unittest
{
    import domain.index.test_store : scanRest, TestSource;
    import formats.registry : createFormat;
    import log_core.log_format : FormatChoice;

    auto choice = FormatChoice("custom-text");
    choice.lineTemplate = "{time:clock} {rest}";
    auto source = new TestSource("22:00:00 a\n  more of it\n23:59:59 b\n00:00:01 c\n");
    auto store = new RecordStore(source, createFormat(choice, null));
    scope (exit)
        store.release();

    static long minutes(in Records records, size_t record)
    {
        long ns, start;
        LogMessage!wchar msg;
        assert(records.timeOf(record, ns) && records.timeOf(0, start));
        assert(records.decode(record, msg) && msg.timeNs == ns && msg.timeKind == TimeKind.LocalNoDate);
        return (ns - start) / 60_000_000_000;
    }

    scanRest(store);
    const night = store.records;
    assert(night.length == 3 && minutes(night, 1) == 119 && minutes(night, 2) == 120);
    source.write("10:00:00 d\n09:00:00 e\n08:00:00 f\n");
    scanRest(store);
    const later = store.records;
    assert(minutes(later, 2) == 120 && minutes(later, 3) == 12 * 60, "the same day");
    assert(minutes(later, 5) == 10 * 60, "an hour back, twice: the same day too");
}

@("Records.timeOf, decode: dates with no year go on past the New Year, however the bytes came; a line with its year is as it is")
unittest
{
    import domain.index.test_store : scanRest, TestSource;
    import formats.registry : detectFormat;
    import log_core.log_format : FormatChoice;
    import log_core.log_message : asWritten, noYearLength;
    import log_core.text_encoding : TextEncoding, utf16Bytes;

    static string logcat(string date) => date ~ " 10:00:00.000  1  2 I Tag: text\n";
    static string syslog(string date) => "<13>" ~ date ~ " 10:00:00 host app[1]: text\n";
    // Many of a date over the bunches, lines of no time, of a year, one late over the New Year
    string[] ofLogcat, ofSyslog;
    int[] years;
    void put(int times, string a, string b, int year)
    {
        foreach (i; 0 .. times)
        {
            ofLogcat ~= logcat(a);
            ofSyslog ~= syslog(b);
            years ~= year;
        }
    }

    put(40, "12-31", "Dec 31", 0);
    put(1, "01-01", "Jan  1", 1);
    put(1, "12-31", "Dec 31", 0);
    put(70, "01-01", "Jan  1", 1);
    put(3, "02-29", "Feb 29", 1);
    put(3, "03-01", "Mar  1", 1);
    // Among lines of a year past the first, the line with its year
    enum yearAt = 60;
    enum yearRecord = yearAt + 1; // after the first line, of no time
    assert(years[yearAt - 1] == 1 && years[yearAt] == 1);
    ofLogcat = "--------- beginning of main\n" ~ ofLogcat[0 .. yearAt]
        ~ "2025-12-31 10:00:00.000  1  2 I Tag: a year\n" ~ ofLogcat[yearAt .. $];
    ofSyslog = "no time\n" ~ ofSyslog[0 .. yearAt] ~ "Dec 31 garbage\n" ~ ofSyslog[yearAt .. $];
    years = 0 ~ years[0 .. yearAt] ~ 0 ~ years[yearAt .. $];
    static void assertAsWritten(const Records records) // the line of logcat with its year
    {
        LogMessage!wchar msg;
        assert(records.decode(yearRecord, msg) && msg.timeKind == TimeKind.Local);
        assert(msg.timeNs == 1_767_175_200_000_000_000, "2025-12-31, no year added");
    }

    foreach (lines; [ofLogcat, ofSyslog])
        foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16be])
            foreach (step; [1, 7, 1000])
            {
                import std.algorithm : min;
                import std.array : join;

                const all = lines.join;
                FormatChoice choice;
                auto format = detectFormat("a.log", encoding == TextEncoding.utf8 ? cast(const(ubyte)[]) all
                    : utf16Bytes(all, encoding), choice);
                auto source = new TestSource("");
                auto store = new RecordStore(source, format);
                scope (exit)
                    store.release();
                foreach (from; 0 .. (lines.length + step - 1) / step)
                {
                    const part = lines[from * step .. min(lines.length, (from + 1) * step)].join;
                    source.write(encoding == TextEncoding.utf8 ? part : cast(string) utf16Bytes(part, encoding));
                    scanRest(store, false);
                }
                scanRest(store);
                const records = store.records;
                assert(records.length == lines.length);
                foreach (i; 0 .. records.length)
                {
                    long ns, written;
                    TimeKind kind;
                    LogMessage!wchar msg;
                    const has = records.timeOf(i, ns);
                    assert(has == (i != 0 && i != yearRecord), "no time, or of a line with its year");
                    assert(records.decode(i, msg) && (!has || msg.timeNs == ns));
                    assert(i != yearRecord || msg.timeKind != TimeKind.LocalNoYear);
                    if (!has)
                        continue;
                    assert(store._format.timed.timeOf(store.data, records.offsetOf(i), written, kind));
                    assert(ns == written + years[i] * noYearLength && asWritten(ns, kind) == written);
                }
                // The head gone, as of a stream: the years of the records left stay
                store.trim(records.offsetOf(45));
                const left = store.records;
                foreach (i; store.first .. left.length)
                {
                    long before, after;
                    assert(records.timeOf(i, before) == left.timeOf(i, after) && before == after);
                }
                LogMessage!wchar msg;
                assert(store.first == 45 && records.decode(45, msg));
                if (lines is ofLogcat)
                    assertAsWritten(left);
            }
}

@("Records.timeOf: the last step back is a new day until a return, however the bytes of a file came")
unittest
{
    import domain.index.test_store : scanRest, TestSource;
    import formats.registry : createFormat;
    import log_core.log_format : FormatChoice;
    import std.array : replicate;

    auto choice = FormatChoice("custom-text");
    choice.lineTemplate = "{time:clock} {rest}";
    static long hours(RecordStore store)
    {
        long ns, start;
        const records = store.records;
        assert(records.timeOf(0, start) && records.timeOf(records.length - 1, ns));
        return (ns - start) / 3_600_000_000_000;
    }

    // Lines of the next morning; the last one is unfinished, in a bunch of its own. With those of the evening before them
    // the last bunch of whole records is short, full, of one record
    enum morning = 5;
    enum full = RecordStore.bunchSize - (morning - 1);
    foreach (evening; [full - 1, full, full + 1])
    {
        auto store = new RecordStore(new TestSource("18:00:00 a\n".replicate(evening) ~ "09:00:00 b\n".replicate(morning)),
            createFormat(choice, null), TimeSummaryOptions(4));
        scope (exit)
            store.release();
        scanRest(store, false);
        assert(store.length == evening + morning && hours(store) == 15);
        assert(store.timesToBuild[1] <= evening, "no block of a time that may change");
    }

    auto source = new TestSource("10:00:00 a\n");
    auto store = new RecordStore(source, createFormat(choice, null));
    scope (exit)
        store.release();
    foreach (i; 0 .. 99) // two clocks, a line a poll
    {
        source.write(i % 2 ? "10:00:00 a\n" : "07:00:00 b\n");
        scanRest(store, false);
    }
    assert(hours(store) == -3 + 24, "the last one alone may be of the next day");
    source.write("10:00:00 a\n");
    scanRest(store, false);
    assert(hours(store) == 0);
}

@("RecordStore: the time summary of the records, its full blocks read through Records")
unittest
{
    import formats.can.candump : CandumpFormat;

    auto unbuilt = new RecordStore(new TestSource(canLines([5, 3])), new CandumpFormat(), TimeSummaryOptions(2));
    scanRest(unbuilt);
    assert(unbuilt.records.timeBlocks.exists && unbuilt.records.timeBlocks.length == 0 && unbuilt.timesBehind
        && unbuilt.timesUsable, "the load builds no block: a stage of the holder does");

    auto store = canStore(new TestSource(canLines([5, 3, noTime, 7, 8])));
    const records = store.records;
    const blocks = records.timeBlocks;
    assert(blocks.exists && blocks.length == 2, "the full blocks of 2 records");
    assert(blocks[0].min == 3 * second && blocks[0].max == 5 * second && blocks[0].timed == 2 && !blocks[0].ordered);
    assert(blocks[1].timed == 1 && blocks[1].first == 7 * second, "a record of no time is left out");
    long ns;
    assert(records.timeOf(0, ns) && ns == 5 * second);
    assert(records.timeOf(4, ns) && ns == 8 * second, "after the blocks too");
    assert(!records.timeOf(2, ns), "a line of no time");
}

@("Records.timeOf: a time of 0 is none (timeSet): the time summary leaves it out")
unittest
{
    auto store = canStore(new TestSource(canLines([0, 4, 6, 0, 0])));
    const records = store.records;
    long ns;
    assert(!records.timeOf(0, ns) && !records.timeOf(4, ns), "in a block and after the blocks");
    assert(records.timeBlocks[0].timed == 1 && records.timeBlocks[0].min == 4 * second);
    assert(records.timeBlocks[1].timed == 1 && records.timeBlocks[1].max == 6 * second);
}

@("Records.timeBlocks: none for a format of no Time column, no block yet for a short log")
unittest
{
    import domain.index.test_store : storeOf;

    const plain = storeOf(new TestSource("a\nb\nc\n")).records;
    assert(!plain.timeBlocks.exists);
    long ns;
    assert(!plain.timeOf(0, ns));
    const short_ = canStore(new TestSource(canLines([1]))).records.timeBlocks;
    assert(short_.exists && short_.length == 0);
    assert(!Records.init.timeBlocks.exists);
    import domain.index.test_store : trimmedCanStore;

    auto stream = trimmedCanStore([1, 2, 3], 1);
    assert(!stream.timesUsable && !stream.records.timeBlocks.exists, "none of a stream, though asked");
}

@("Records.timeBlocks: a reader reads the blocks below its length while the log grows")
unittest
{
    auto source = new TestSource(canLines([1, 2, 3]));
    auto store = canStore(source);
    const before = store.records;
    auto lease = store.lease();
    source.write(canLines([4, 5]));
    scanRest(store);
    assert(store.records.timeBlocks.length == 1 && store.timesBehind, "the records grew, the summary not yet");
    summarizeTimes(store);
    assert(before.timeBlocks.length == 1 && lease.records.timeBlocks.length == 1);
    assert(store.records.timeBlocks.length == 2 && store.records.timeBlocks[1].last == 4 * second);
}

@("RecordStore: the time summary of joined messages: a head by its own time, a fragment left out")
unittest
{
    auto source = new TestSource("x @1\na1 1/2: @2 first\ny @3\nz @4\n");
    auto store = new RecordStore(source, new TimedParts(), TimeSummaryOptions(2));
    for (;;)
    {
        const bunch = store.findRecords(store.data, false);
        if (bunch.found.count == 0)
            break;
        assert(store.append(bunch));
    }
    assert(store.holding && store.records.length == 1, "the records from the open head wait");
    assert(!store.timesBehind, "and their blocks");

    source.write("a2 2/2: @9 second\n");
    scanRest(store);
    summarizeTimes(store);
    const records = store.records;
    assert(records.length == 4);
    const blocks = records.timeBlocks;
    assert(blocks.length == 2);
    assert(blocks[0].first == 1 * second && blocks[0].last == 2 * second, "the head by its own time");
    assert(blocks[1].first == 3 * second && blocks[1].max == 4 * second, "the fragment left out");
    long ns;
    assert(records.timeOf(1, ns) && ns == 2 * second);
}

@("RecordStore: a time summary that can't grow is none, the records go on")
unittest
{
    auto store = canStore(new TestSource(canLines([1, 2, 3, 4, 5])), 1);
    const records = store.records;
    assert(records.length == 5, "the records are indexed all the same");
    assert(!records.timeBlocks.exists);
    long ns;
    assert(records.timeOf(3, ns) && ns == 4 * second, "the time of a record is still told");
}

@("Records.timeOf: the time decode gives each record, of the column's kind, joined messages of DLT too")
unittest
{
    import domain.index.test_store : storeOf;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : argument, BuildV1, BuildV2, bytesOf, sampleV2Message, storageV2;
    import formats.logcat : LogcatFormat;
    import std.typecons : tuple;

    ubyte[] part(string text, ubyte counter, uint seconds)
    {
        BuildV1 r;
        r.counter = counter;
        r.storageSeconds = seconds;
        r.numberOfArguments = 1;
        r.payload = argument(0x200, bytesOf(cast(ushort)(text.length + 1)) ~ cast(const(ubyte)[]) text ~ cast(ubyte) 0);
        return r.bytes();
    }

    BuildV2 utc;
    utc.seconds = 1_800_000_000;
    BuildV1 unstored; // a storage time of 0: unset
    unstored.storageSeconds = 0;
    const dlt = cast(string)(part("1/2: he", 1, 1000) ~ part("plain", 2, 1500) ~ part("2/2: llo", 3, 2000)
        ~ storageV2("STOR", 1_700_000_000, 5_000) ~ utc.bytes() ~ storageV2("STOR", 1_700_000_001, 0)
        ~ sampleV2Message ~ unstored.bytes());
    const logcat = "11-03 14:22:01.123  1234  1250 I Tag: no year\n2026-11-03 14:22:02.000  1234  1250 I Tag: a year\n"
        ~ "11-03 14:22:01.123  1234  1250 X Tag: no level\nplain\n11-03 14:22:03.5  1  2 D T: again\n";
    foreach (kase; [tuple(dlt, cast(LogFormat) new DltFormat()),
            tuple(logcat, cast(LogFormat) new LogcatFormat(LogcatFormat.Variant.Threadtime))])
    {
        auto store = storeOf(new TestSource(kase[0]), kase[1]);
        const records = store.records;
        assert(records.length >= 4);
        const columnKind = kase[1].columns[firstTimeColumn(kase[1].columns)].timeKind;
        size_t timed;
        foreach (r; 0 .. records.length)
        {
            LogMessage!wchar msg;
            assert(records.decode(r, msg));
            long ns;
            const has = records.timeOf(r, ns);
            const decoded = msg.timeKind == columnKind && timeSet(msg.timeNs, msg.timeKind);
            assert(has == decoded && (!has || ns == msg.timeNs));
            timed += has;
        }
        assert(timed >= 2 && timed < records.length, "times of the column and records of none");
    }
}

@("RecordStore: a time of another kind than the column's is none in the summary")
unittest
{
    import formats.logcat : LogcatFormat;

    auto source = new TestSource("11-03 14:22:01.123  1234  1250 I Tag: no year\n"
            ~ "2026-11-03 14:22:02.000  1234  1250 I Tag: a year\n");
    auto store = new RecordStore(source, new LogcatFormat(LogcatFormat.Variant.Threadtime), TimeSummaryOptions(2));
    scanRest(store);
    summarizeTimes(store);
    const records = store.records;
    assert(records.timeBlocks.length == 1 && records.timeBlocks[0].timed == 1, "the column is of no year");
    long ns;
    assert(records.timeOf(0, ns) && !records.timeOf(1, ns));
}

version (unittest)
{
    import domain.index.test_store : ContinuedLines, RingMemory, storeOf;

    //! The record `record` as "<hours since the first day>:<minutes> <payload>"
    private string rowOf(Records records, size_t record)
    {
        import log_core.log_message : noYearStart;
        import std.format : format;

        LogMessage!wchar msg;
        assert(records.decode(record, msg));
        const minutes = (msg.timeNs - noYearStart) / (60 * second);
        return format!"%s:%02s %s"(minutes / 60, minutes % 60, msg.payloadText);
    }

    private string[] rowsOf(Records records)
    {
        string[] rows;
        foreach (record; records.first .. records.length)
            rows ~= rowOf(records, record);
        return rows;
    }
}

@("RecordStore.findUnfinished: the last record is read while it may still grow, then goes on under its number")
unittest
{
    auto source = new TestSource("10:00 one\n10:01 two\n");
    auto store = new RecordStore(source, new ContinuedLines());
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:00 one", "10:01 two"]);
    assert(store.scannedBytes == 10, "it is looked for again from its start");
    const before = store.records;

    source.write(" more\n  hal");
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:00 one", "10:01 two\n more"], "a line cut by the end waits");
    assert(store.records.endBefore(2) == source.data.length - 5);

    source.write("f\n10:02 three\n10:03 four\n");
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:00 one", "10:01 two\n more\n  half", "10:02 three", "10:03 four"]);
    assert(rowsOf(before) == ["10:00 one", "10:01 two"], "Records given before read what they read");
}

@("RecordStore.findUnfinished: a line without its line break is read once its columns are told, and ends the record before it")
unittest
{
    auto source = new TestSource("10:00");
    auto store = new RecordStore(source, new ContinuedLines());
    scanRest(store, false);
    assert(store.length == 0, "its time may go on");
    source.write(" on");
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:00 on"] && store.records.endBefore(1) == source.data.length);
    source.write("e\n mo");
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:00 one"], "a line that may go on with it waits for its end");
    source.write("re\n10:0");
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:00 one\n more"]);
    source.write("1 t");
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:00 one\n more", "10:01 t"]);
    source.write("wo\n mo");
    scanRest(store, true);
    assert(rowsOf(store.records) == ["10:00 one\n more", "10:01 two\n mo"] && store.scannedBytes == source.data.length,
        "the end of the source lets out what waits");
}

@("RecordStore.findUnfinished: the records, their places and days are those of the whole log, however its bytes came")
unittest
{
    import std.conv : to;

    // Midnights, a record late over one (its day is told by those after it), a bunch of records at once
    string text = "22:00 a\n b\n23:59 c\n00:01 d\n e\n f\n09:00 g\n23:50 h\n 00:00 no time\n00:10 i\n23:58 late\n00:11 j\n";
    foreach (i; 0 .. 40)
        text ~= "01:" ~ (i + 10).to!string ~ " x\n" ~ (i % 3 ? "" : " y\n");
    text ~= "00:30 last\n";
    auto whole = storeOf(new TestSource(text), new ContinuedLines());
    const expected = rowsOf(whole.records);
    assert(expected[2] == "24:01 d\n e\n f" && expected.length == 49);

    foreach (step; [1, 2, 7, 10, 100, 400])
    {
        auto source = new TestSource();
        auto store = new RecordStore(source, new ContinuedLines());
        for (size_t at = 0; at < text.length; at += step)
        {
            source.write(text[at .. at + step < text.length ? at + step : $]);
            scanRest(store, false);
        }
        const label = "by " ~ step.to!string;
        assert(rowsOf(store.records) == expected, label);
        foreach (record; 0 .. expected.length)
            assert(store.records.offsetOf(record) == whole.records.offsetOf(record), label);
        scanRest(store, true);
        assert(rowsOf(store.records) == expected, label ~ ", ended");
    }
}

@("RecordStore.findUnfinished: at the limit of records the last one grows and closes; none is shown past it")
unittest
{
    auto source = new TestSource("10:00 one\n");
    auto store = new RecordStore(source, new ContinuedLines(), 1);
    scanRest(store, false);
    assert(store.length == 1);
    source.write(" more\n");
    scanRest(store, false);
    scanRest(store, true);
    assert(rowsOf(store.records) == ["10:00 one\n more"], "its closing takes no number more");

    auto full = new RecordStore(new TestSource("10:00 one\n10:01 two\n"), new ContinuedLines(), 1);
    scanRest(full, false);
    assert(rowsOf(full.records) == ["10:00 one"], "a record that has no number waits, no failure");
}

@("RecordStore.findUnfinished: a stream that numbers no more closes its last record with all its text")
unittest
{
    auto source = new TextSource("10:00 one\n");
    source.stream = true;
    auto store = new RecordStore(source, new ContinuedLines(), 1);
    scanRest(store, false);
    source.add(" more\n10:01 two\n10:02 three\n");
    const bunch = store.findRecords(store.data, false);
    assert(!store.append(bunch) && store.full);
    assert(rowsOf(store.records) == ["10:00 one\n more"]);
}

@("RecordStore.findUnfinished: an end mark written over by what comes goes from the record it was shown with, whatever its length")
unittest
{
    // Appends what is found of `text` after "10:01 two\n", in place of what was there; whether the last record reads otherwise
    static bool changes(TestSource source, RecordStore store, string text)
    {
        source.writeOver("10:01 two\n".length, text);
        auto bunch = store.findRecords(store.data, false);
        store.findUnfinished(store.data, 0, bunch);
        const changed = bunch.lastChanged;
        assert(store.append(bunch));
        scanRest(store, false);
        return changed;
    }

    auto source = new TestSource("10:01 two\n");
    auto store = new RecordStore(source, new ContinuedLines());
    scanRest(store, false);
    assert(changes(source, store, " ]\n") && rowsOf(store.records) == ["10:01 two\n ]"]);
    assert(!changes(source, store, " ]\n") && !changes(source, store, " ]\n mo"), "it reads the same");
    assert(changes(source, store, "10:0") && rowsOf(store.records) == ["10:01 two"], "its end goes back");
    assert(!changes(source, store, "10:02 long\n") && rowsOf(store.records) == ["10:01 two", "10:02 long"], "closed as it was");

    auto other = new TestSource("10:01 two\n ]\n");
    auto same = new RecordStore(other, new ContinuedLines());
    scanRest(same, false);
    assert(changes(other, same, " x\n") && rowsOf(same.records) == ["10:01 two\n x"], "as long as the mark");
    assert(changes(other, same, " y\n10:02 b\n") && rowsOf(same.records) == ["10:01 two\n y", "10:02 b"], "and closed at once");
}

@("RecordStore.trim: the head goes up to the unfinished record, which grows on; a cut past what was split takes it too")
unittest
{
    enum text = "10:00 one\n10:01 two\n";
    auto ring = new RingMemory(100);
    ring.write(cast(const(ubyte)[]) text);
    auto store = new RecordStore(ring, new ContinuedLines());
    scanRest(store, false);
    store.trim(text.length);
    assert(store.first == 1 && rowsOf(store.records) == ["10:01 two"]);
    ring.write(cast(const(ubyte)[]) " more\n");
    scanRest(store, false);
    assert(rowsOf(store.records) == ["10:01 two\n more"]);

    store.trim(ring.data.length, true);
    assert(store.first == 2 && store.length == 2);
    assert(store.records.endBefore(2) == ring.data.length, "nothing left of the unfinished one");
}

@("Records.growing: a log whose last record is unfinished may grow")
unittest
{
    auto store = new RecordStore(new TestSource("10:00 one\n"), new ContinuedLines());
    scanRest(store, false);
    auto lease = store.lease;
    assert(lease.records.length == 1 && lease.records.growing);
}
