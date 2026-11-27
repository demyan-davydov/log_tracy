//! RecordStore: the records of a log. The bytes of its source, the format that splits and
//! decodes them, and the offset index of the records found so far, which grows at its end and
//! loses its head only when told (trim: a stream keeps its last bytes, RingSource). The
//! numbered parts of a message (PartedFormat) are one record of it (domain/index/part_joiner);
//! the files sent in the log (TransferringFormat) are cataloged (domain/index/transfers).
//!
//! Not thread-safe, but for one promise: the records from first to a length a reader was given
//! (Records, records()) may be read by any number of threads at once while one writer
//! appends after them. Their entries never move (utils/chunked_array) and none is removed
//! while they are read. The rest is the holder's to synchronize (LogIndex): reading length()
//! while a record is appended, appending, trim() (while no reader but itself reads), and
//! release(). The holder gives a reader its Records so that the reader sees the records below
//! its length (a lock both take, or starting the thread or the task that reads), and closes the
//! store only once no reader reads it any more: the bytes of a closed store are gone, and a
//! reader of them crashes.
//!
//! The format that decodes the records may be replaced by one that splits them the same way
//! (replaceFormat(): a format decoding them another way), by the holder while no record is
//! found nor appended. A reader decodes by the format of its Records, taken with them: one
//! given before the replacement goes on with the format of before, with no race on it.
//!
//! A reader the holder doesn't wait for (another reader of the log, on its own thread)
//! leases the records instead (lease(), RecordsLease): the store is counted, its holder and
//! each lease, and the last of them to let it go closes it (release()). A holder that is done
//! with the store marks it closing first (markClosing()): a reader of a lease stops at its
//! next check (Records.closing) instead of being waited for.
module domain.index.record_store;

import domain.index.offset_index : OffsetIndex, OffsetIndexItem;
import domain.index.part_joiner : PartJoiner, StepKind;
import domain.index.transfers : Transfers;
import log_core.byte_source : ByteSource, PolledSource, RingSource;

import core.time : MonoTime;
import log_core.log_format : LogFormat, MarkedFormat, PartedFormat, RecordMark, RecordPart, ScanResult,
    TransferringFormat;
import log_core.log_message : LogMessage;
import utils.chunked_array : ChunkedArray, lowerBoundBy;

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

    //! The offsets found
    const(size_t)[] records() const pure nothrow @nogc return
    {
        return offsets[0 .. found.count];
    }
}

//! What RecordStore.trim let go
struct StoreTrim
{
    size_t records; // gone from the head: 0, nothing went
    size_t head; // the offset of the first record left: the bytes before it are read by nobody
    bool transfers; // transfers went from the catalog (Transfers.trim)
}

//! A record that is the head of a message cut into parts: its other parts are a list of
//! fragments, RecordStore._fragments[first], then each one's next
private struct Join
{
    size_t record;
    size_t first = PartJoiner.none; // its first fragment, none: none (yet)
    size_t fragments; // in its list
}

//! A part of a message after its head: where it is, and the next part of the message
private struct Fragment
{
    size_t offset;
    size_t next = PartJoiner.none;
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
    //! The records a store numbers in its life at most
    enum size_t maxRecords = OffsetIndex.maxLength;
    static assert(bunchSize <= OffsetIndex.maxAppend, "a bunch is appended to the offset index at once");

    private ByteSource _source;
    private RingSource _ring; // the source, if it keeps only some of its bytes: null for a file
    private LogFormat _format;
    private Rebindable!(const PartedFormat) _parted; // the format, if its records may be parts
    private OffsetIndex _offsets;
    private size_t _scannedBytes; // the bytes of the source split into records

    // The heads of messages cut into parts, by their record, and the other parts. Taken
    // as the parts are found: none for a log without them. Those of an open message
    // change until it closes: no reader sees them meanwhile (see records())
    private PartJoiner _joiner;
    private ChunkedArray!Join _joins;
    private ChunkedArray!Fragment _fragments;
    private bool _broken; // an append failed half done: the joins may not match the records
    private size_t _maxRecords; // numbered in its life at most
    private bool _full; // see full()

    private Rebindable!(const TransferringFormat) _transferring; // the format, if its records may send files
    private Rebindable!(const MarkedFormat) _marked; // the format, if it is either: what each record may be
    private Transfers _transfers; // the files sent in the log

    private shared size_t _users = 1; // its holder and the leases: the last one closes it
    private shared bool _closing; // its holder is done with it: the readers of leases stop

    //! @param source - owned by the store from now on: released when the store is closed (release())
    //! @param maxRecords - the records it numbers in its life at most (maxRecords); less for a test
    this(ByteSource source, LogFormat format, size_t maxRecords = RecordStore.maxRecords)
    {
        _source = source;
        _ring = cast(RingSource) source;
        _format = format;
        _maxRecords = maxRecords;
        _parted = cast(const(PartedFormat)) format;
        _transferring = cast(const(TransferringFormat)) format;
        _marked = cast(const(MarkedFormat)) format;
    }

    //! The format the records are split and decoded by
    const(LogFormat) format() const pure nothrow @nogc
    {
        return _format;
    }

    //! @brief Decodes the records by `format` from now on: one that splits the bytes into the
    //! same records (the same format, decoding them another way). Records given before decode
    //! by the format of before. By the holder, while no record is found nor appended
    void replaceFormat(LogFormat format)
    {
        assert(format !is null && format.info.id == _format.info.id, "a format of other records");
        _format = format;
        _parted = cast(const(PartedFormat)) format;
        _transferring = cast(const(TransferringFormat)) format;
        _marked = cast(const(MarkedFormat)) format;
    }

    //! The bytes of the source so far (ByteSource.data): they may grow, see ByteSource
    const(ubyte)[] data() const pure nothrow @nogc
    {
        return _source.data;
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

    //! The source got shorter than its data (PolledSource.truncated)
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

    //! A limit of the log's life is reached (an index numbers no more) on a source that keeps only
    //! some of its bytes (RingSource): the store takes no more records, the bytes after the last
    //! one are not taken (not waited for), and the source is told to take no more (poll()). A bunch
    //! that doesn't fit is refused whole: a stream ends up to bunchSize - 1 records short of the limit
    bool full() const pure nothrow @nogc
    {
        return _full;
    }

    //! @brief The head of the log before `upToOffset` goes: the records before the first one at it
    //! or after, but the last record found that can be read (length()) stays; their joins, the
    //! transfers they opened. Nothing goes while the records are leased (RecordsLease): a reader of
    //! a lease is not waited for. By the holder, while no reader but itself reads the store
    //! @return what went; nothing (StoreTrim.init) if no record did
    StoreTrim trim(size_t upToOffset) nothrow @nogc
    {
        import core.atomic : atomicLoad;

        const from = _offsets.first;
        const readable = length;
        if (atomicLoad(_users) != 1 || readable <= from + 1)
            return StoreTrim.init; // leased, or no record before the last one readable
        // The offsets of the records ascend
        size_t record = lowerBoundBy!((OffsetIndexItem item) => item.offset)(_offsets, from, readable, upToOffset);
        if (record > readable - 1)
            record = readable - 1;
        if (record == from)
            return StoreTrim.init;

        StoreTrim trimmed;
        trimmed.records = record - from;
        trimmed.head = _offsets[record].offset;
        _offsets.releaseBefore(record);
        // The joins are in the order of their records, the fragments of the file: a fragment of
        // a join left is after its head, at the head of the bytes or after it
        _joins.releaseBefore(lowerBoundBy!((const Join j) => j.record)(_joins, _joins.first, _joins.length, record));
        _fragments.releaseBefore(lowerBoundBy!((const Fragment f) => f.offset)(_fragments, _fragments.first,
            _fragments.length, trimmed.head));
        trimmed.transfers = _transfers.trim(record, trimmed.head);
        return trimmed;
    }

    //! The records found so far that can be read: those before the head of a message
    //! still open (PartedFormat), whose text may grow. Not while one is being appended
    //! (see the module)
    size_t length() const pure nothrow @nogc
    {
        const open = _joiner.firstOpenRecord;
        return open == PartJoiner.none ? _offsets.length : open;
    }

    //! @returns true if records found can't be read yet: they wait for the parts of a
    //! message, see append()
    bool holding() const pure nothrow @nogc
    {
        return _joiner.holding;
    }

    //! The bytes of the data split into records so far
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
        return _transferring.get;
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
        const open = _joiner.firstOpenJoin;
        return Records(this, _format, _parted, _offsets.first, length, _joins.first,
            open == PartJoiner.none ? _joins.length : open, _scannedBytes);
    }

    //! @brief A lease of the records found so far (records()): they stay open while it is
    //! held, after the holder released the store too. Taken the way records() is: by the
    //! holder, not while a record is being appended
    RecordsLease lease() nothrow
    {
        return RecordsLease(this, records);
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
    //! without changing the store (LogFormat.scanRecords). Nothing found, and `next` where
    //! it started: the bytes left are the start of a record still to come (not `final_`).
    //! @param data - the bytes of the source, as data() gave them
    //! @param final_ - the source ended (state().ended)
    Bunch findRecords(const(ubyte)[] data, bool final_) const nothrow @nogc
    {
        Bunch bunch;
        bunch.found = _format.scanRecords(data, _scannedBytes, bunch.offsets[], final_);
        bunch.end = final_ && bunch.found.next == data.length;
        // Here, not in append(): the holder calls this without its lock
        if (_marked.get !is null)
            foreach (i, offset; bunch.records)
            {
                bunch.marks[i] = _marked.marksOf(data, offset);
                bunch.anyMarks |= bunch.marks[i];
            }
        return bunch;
    }

    //! @brief Appends the records findRecords() found: the bytes they were found in are
    //! split into records from now on. A later part of a message of a PartedFormat is not
    //! a record but a fragment of its head; the records from the head of a message still
    //! open on can't be read (length()) until it closes: when its last part came, when it
    //! can't grow (PartJoiner), at the end of the data (Bunch.end).
    //! @return false if the index can't grow (too many records, not enough memory):
    //! nothing changes then; for a PartedFormat the store takes nothing more from then on
    bool append(ref const Bunch bunch) nothrow @nogc
    {
        if (_broken || _full)
            return false;
        if (!fits(bunch.found.count))
        {
            // A limit of the log's life: a stream ends with what it has, the records held go out
            if (_ring !is null)
            {
                _full = true;
                _joiner.flush();
            }
            return false;
        }
        OffsetIndexItem[bunchSize] items;
        size_t count = 0;
        if (_parted.get is null)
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
            _broken |= _parted.get !is null;
            return false;
        }
        _scannedBytes = bunch.found.next;
        if (_transferring.get !is null && (bunch.anyMarks & RecordMark.transfer))
            addTransfers(bunch, items[0 .. count], first);
        return true;
    }

    //! Every index it numbers in has room for `count` records more: as records, joins, fragments,
    //! messages of transfers (OffsetIndex keeps its far offsets and blocks within its room). The
    //! catalog of a file that has none keeps none more (Transfers): it doesn't stop the records
    private bool fits(size_t count) const nothrow @nogc
    {
        if (count > _maxRecords - _offsets.length || !_offsets.fits(count))
            return false;
        if (_parted.get !is null
            && (count > _joins.maxLength - _joins.length || count > _fragments.maxLength - _fragments.length))
            return false;
        return _transferring.get is null || _ring is null || _transfers.fits(count);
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
                const message = _transferring.transferOf(data, offset);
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
            // A record that goes on with a piece cut at a limit has no mark: while one is
            // open, whose every record is is told (seldom, and for a record or two)
            const ask = (bunch.marks[i] & RecordMark.part) != 0 || _joiner.followsPieces;
            if (!ask && !_joiner.holding)
            {
                items[count++] = OffsetIndexItem(offset); // the usual record
                continue;
            }
            const record = _offsets.length + count;
            const step = _joiner.add(ask ? _parted.partOf(data, offset) : RecordPart.init,
                record, _joins.length, _fragments.length);
            final switch (step.kind)
            {
            case StepKind.record:
                items[count++] = OffsetIndexItem(offset);
                break;
            case StepKind.head:
                if (!_joins.append(Join(record)))
                    return false;
                OffsetIndexItem item;
                item.offset = offset;
                item.joined = true;
                items[count++] = item;
                break;
            case StepKind.fragment:
                // The message is open: no reader sees its join and fragments yet
                const fragment = _fragments.length;
                if (!_fragments.append(Fragment(offset)))
                    return false;
                Join join = _joins[step.join];
                if (step.previous == PartJoiner.none)
                    join.first = fragment;
                else
                {
                    Fragment previous = _fragments[step.previous];
                    previous.next = fragment;
                    _fragments[step.previous] = previous;
                }
                ++join.fragments;
                _joins[step.join] = join;
                break;
            }
        }
        if (bunch.end)
            _joiner.flush();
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
        _joins.clear();
        _fragments.clear();
        _transfers.clear();
        _joiner = PartJoiner.init;
        _broken = false;
        _scannedBytes = 0;
    }
}

//! The records of a RecordStore below a length: read from any thread, while the store
//! grows after them (see domain.index.record_store). A copy reads the same records.
struct Records
{
    private Rebindable!(const RecordStore) _store; // a copy may be assigned another one
    // The format of the store when they were given: the store may decode by another one later
    private Rebindable!(const LogFormat) _format;
    private Rebindable!(const PartedFormat) _parted; // the format, if its records may be parts
    private size_t _first; // the records before it are gone (RecordStore.trim)
    private size_t _length;
    private size_t _firstJoin; // of RecordStore._joins: those before it are gone
    private size_t _joins; // the joined records below _length: RecordStore._joins
    private size_t _scanned; // the bytes split into records when they were given: the end of the last one

    private this(const RecordStore store, const LogFormat format, const PartedFormat parted,
        size_t first, size_t length, size_t firstJoin, size_t joins, size_t scanned) pure nothrow @nogc
    {
        _store = store;
        _format = format;
        _parted = parted;
        _first = first;
        _length = length;
        _firstJoin = firstJoin;
        _joins = joins;
        _scanned = scanned;
    }

    //! The records it reads
    size_t length() const pure nothrow @nogc
    {
        return _length;
    }

    //! The first record it reads: those before it are gone (RecordStore.trim)
    size_t first() const pure nothrow @nogc
    {
        return _first;
    }

    //! The bytes can't be read any more: a record read may be zeros, see decode()
    bool lost() const nothrow @nogc
    {
        return _store !is null && _store.lost;
    }

    //! The holder of the records is done with them (RecordStore.markClosing): a reader of
    //! a lease stops reading, as it would for a cancel
    bool closing() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return _store !is null && atomicLoad(_store._closing);
    }

    //! @brief Whether a reader of the records gives up: `cancelled()`, or the records are
    //! lost or closing. A scan checks it every few records and again before what it read is
    //! delivered: once true it stays true (`cancelled` too), so nothing read by a block cut
    //! short is delivered, nor a record of a lost file read as zeros
    bool givesUp(scope bool delegate() cancelled) const
    {
        return cancelled() || lost || closing;
    }

    //! The offset of the record `record` < length in the data of the source
    size_t offsetOf(size_t record) const pure nothrow @nogc
    {
        assert(record >= _first && record < _length);
        return _store._offsets[record].offset;
    }

    //! @brief Decodes the record `record` < length into `msg`
    //! @return false if there is no valid record there: e.g. the file was lost and read
    //! as zeros (lost())
    bool decode(size_t record, ref LogMessage!wchar msg) const nothrow @nogc
    {
        assert(record >= _first && record < _length);
        const format = _format.get;
        const data = _store._source.data;
        const item = _store._offsets[record];
        if (!item.joined)
        {
            // Up to where the next record starts: a record a format ends by what follows
            // it (a line, its continuation lines) doesn't take the bytes written after it
            // was found, when it was taken whole at the end of a source that grew later
            const next = record + 1 < _length ? _store._offsets[record + 1].offset : _scanned;
            const end = next < data.length ? next : data.length; // data is empty once closed
            return format.decode(msg, format.recordAt(data[0 .. end], item.offset));
        }

        const join = joinOf(record);
        if (join.fragments == 0) // a message whose other parts never came
            return format.decode(msg, format.recordAt(data, item.offset));
        const(ubyte)[][PartJoiner.maxParts] parts;
        parts[0] = format.recordAt(data, item.offset);
        size_t next = join.first;
        foreach (i; 0 .. join.fragments)
        {
            const fragment = _store._fragments[next];
            parts[1 + i] = format.recordAt(data, fragment.offset);
            next = fragment.next;
        }
        return _parted.decodeParts(msg, parts[0 .. 1 + join.fragments]);
    }

    //! @brief The parts the record `record` < length is joined of (PartedFormat): 1 for a
    //! record that is not joined, nor a message whose other parts never came (its text
    //! tells which part of how many it is)
    size_t partsOf(size_t record) const pure nothrow @nogc
    {
        assert(record >= _first && record < _length);
        return _store._offsets[record].joined ? 1 + joinOf(record).fragments : 1;
    }

    //! The parts of the head `record`: the joins are in the order of their records
    private Join joinOf(size_t record) const pure nothrow @nogc
    {
        const lo = lowerBoundBy!((const Join j) => j.record)(_store._joins, _firstJoin, _joins, record);
        assert(lo < _joins && _store._joins[lo].record == record);
        return _store._joins[lo];
    }
}

//! @brief A lease of the records of a RecordStore (RecordStore.lease): they stay open while
//! a copy of it lives, wherever the store's holder is. Read records() on any thread, from
//! Records.first on (a lease taken after a trim has its head gone: a record below it is freed
//! memory, and the assert that guards it is not in a release build), and stop once they are
//! closing() (the holder is done with them). Empty when not given by a store
//! (RecordsLease.init): no records.
//! Let it go deterministically (a scope, destroy()): one the GC collects in an object it
//! finalizes never lets the store go, so the store and its file stay open for good (on
//! Windows the file can't be deleted or renamed then until the program exits).
struct RecordsLease
{
    private RecordStore _store; // null: empty
    private Records _records;

    private this(RecordStore store, Records records) nothrow @nogc
    {
        _store = store;
        _records = records;
        store.retain();
    }

    this(this) nothrow @nogc
    {
        if (_store !is null)
            _store.retain();
    }

    ~this() nothrow
    {
        import core.memory : GC;

        // In a finalizer the store, its source and its offsets may be finalized already
        // (their vtables gone): closing them would crash
        if (_store !is null && !GC.inFinalizer)
            _store.release();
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

    //! TextSource that keeps only some of its bytes: counts what it is told
    private final class RingText : TextSource, RingSource
    {
        size_t released; // the head
        bool stopped; // takes no more

        this(string text)
        {
            super(text);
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
            assert(store.append(bunch));
            if (store.scannedBytes == store.data.length && !(final_ && store.holding))
                return;
            if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes && !bunch.end)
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
    import log_core.log_format : TransferKind, TransferMessage, TransferringFormat;

    //! PartedText whose lines "FL<kind> <serial> [<packet>]" are messages of a transfer:
    //! FLST of 2 packets, FLDA, FLFI
    private final class TransferText : PartedText, TransferringFormat
    {
        override ubyte marksOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
            => super.marksOf(data, offset)
                | (data.length >= offset + 2 && data[offset .. offset + 2] == "FL" ? RecordMark.transfer : RecordMark.none);

        override TransferMessage transferOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
        {
            TransferMessage m;
            const s = cast(const(char)[]) recordAt(data, offset);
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

@("RecordStore: a format that sends no files has no transfers")
unittest
{
    auto store = new RecordStore(new TextSource("FLST 7\nFLDA 7 1\n"), new PartedText());
    scanAll(store, true);
    assert(store.length == 2 && store.transfers.length == 0);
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

@("RecordStore: once an append of parts failed half done, the store takes nothing more")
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
    auto store = new RecordStore(new TextSource(text), new PartedText());
    scanAll(store, true);
    assert(store.length == 6 && payloadOf(store.records, 3) == "c|d");

    assert(store.trim(26) == StoreTrim(3, 27), "to the first record at the offset or after it");
    assert(store.first == 3 && store.length == 6);
    assert(store._joins.first == 1 && store._fragments.first == 1, "the join before it and its part go");
    const records = store.records;
    assert(records.first == 3 && records.length == 6);
    assert(payloadOf(records, 3) == "c|d" && records.partsOf(3) == 2);
    assert(payloadOf(records, 4) == "D" && payloadOf(records, 5) == "y");
    assert(records.offsetOf(5) == 49);

    assert(store.trim(1000) == StoreTrim(2, 49), "the last record stays");
    assert(store.first == 5 && payloadOf(store.records, 5) == "y");
    assert(store.trim(1000) == StoreTrim.init, "nothing more goes");
}

@("RecordStore.trim: a message still open stays whole, its parts join it after the cut")
unittest
{
    auto source = new TextSource("x\ny\nA1 1/2: he\nz\n");
    auto store = new RecordStore(source, new PartedText());
    scanAll(store, false);
    assert(store.length == 2, "the records from the open message on wait");
    assert(store.trim(1000) == StoreTrim(1, 2), "not past what can be read");

    source.add("A2 2/2: llo\n");
    scanAll(store, false);
    assert(store.length == 4 && payloadOf(store.records, 2) == "he|llo" && payloadOf(store.records, 3) == "z");
}

@("RecordStore.trim: nothing goes while the records are leased")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("one\ntwo\nthree\n"), new PlainTextFormat());
    scanAll(store, true);
    {
        auto lease = store.lease();
        assert(store.trim(100) == StoreTrim.init && store.first == 0);
    }
    assert(store.trim(100) == StoreTrim(2, 8), "the lease is gone");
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

@("RecordStore: a store of a file that numbers no more fails, it is not full")
unittest
{
    import formats.plain_text : PlainTextFormat;

    auto store = new RecordStore(new TextSource("a\nb\nc\n"), new PlainTextFormat(), 2);
    const bunch = store.findRecords(store.data, true);
    assert(!store.append(bunch));
    assert(!store.full && store.length == 0);
}
