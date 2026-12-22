//! MessageParts: the messages of a PartedFormat cut into parts, as their records are found in the
//! order of the file. Each record is placed (PartJoiner): a record of its own, the head of a
//! message, kept in a table of joins with the list of its later parts (its fragments), or a
//! fragment. A reader follows the list to decode the message as one record
//! (domain/index/record_store).
//!
//! Not thread-safe, but for the promises of the store: the joins a reader was given (seen()) are
//! those of the messages closed, which never change, and may be read by any number of threads
//! while one writer adds after them, and while a trim lets go those of the records before the
//! bytes the reader holds (RecordStore: a hold). The rest is the store's holder's to synchronize.
module domain.index.message_parts;

import domain.index.part_joiner : PartJoiner, StepKind;
import log_core.log_format : PartedFormat, RecordMark, RecordPart;
import utils.chunked_array : ChunkedArray, lowerBoundBy;

//! Where MessageParts.add put a record
enum Placement : ubyte
{
    record, // a record of its own
    head, // a record, the first part of a message: joined
    fragment, // a later part of a message: not a record
    failed, // the joins or the fragments can't grow: they may be written half
}

//! The joins a reader sees (MessageParts.seen): those of the messages closed, from the first
//! one left (trim) to `end`
struct JoinsSeen
{
    size_t first;
    size_t end;
}

//! A record that is the head of a message cut into parts: its other parts are a list of
//! fragments, MessageParts._fragments[first], then each one's next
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

//! The heads of the messages cut into parts, by their record, and their other parts. Taken as
//! the parts are found: none for a log without them. Those of an open message change until it
//! closes: no reader sees them meanwhile (seen())
struct MessageParts
{
    private PartJoiner _joiner;
    private ChunkedArray!Join _joins;
    private ChunkedArray!Fragment _fragments;

    //! No such record (firstOpenRecord)
    enum size_t none = PartJoiner.none;

    //! The most parts a message is joined of
    enum uint maxParts = PartJoiner.maxParts;

    //! How often the time of a record is asked while a message of ranges is open
    private enum size_t rangeTickEvery = 32;

    //! @returns true if a record of these RecordMark bits is a record of its own, add() not asked:
    //! it is marked no part, and no message is open. Asked of every record of a PartedFormat, so
    //! inlined into the store, whose loop this is
    pragma(inline, true) bool plain(ubyte marks) const pure nothrow @nogc
    {
        return (marks & RecordMark.part) == 0 && !_joiner.followsPieces && !_joiner.holding;
    }

    //! @returns true if a message is open: the records from its head on wait for its parts
    bool holding() const pure nothrow @nogc
    {
        return _joiner.holding;
    }

    //! The record of the head of the oldest message open, none: none is
    size_t firstOpenRecord() const pure nothrow @nogc
    {
        return _joiner.firstOpenRecord;
    }

    //! The joins a reader may read: see the module
    JoinsSeen seen() const pure nothrow @nogc
    {
        const open = _joiner.firstOpenJoin;
        return JoinsSeen(_joins.first, open == PartJoiner.none ? _joins.length : open);
    }

    //! There is room for `count` records more, were they all heads or fragments
    bool fits(size_t count) const pure nothrow @nogc
    {
        return count <= _joins.maxLength - _joins.length && count <= _fragments.maxLength - _fragments.length;
    }

    //! @brief Places the next record of the file, at `offset` of `data`, as `format` tells
    //! @param marks - its RecordMark bits (MarkedFormat.marksOf)
    //! @param record - the number it gets if it is a record
    Placement add(const PartedFormat format, const(ubyte)[] data, size_t offset, ubyte marks, size_t record) nothrow @nogc
    {
        if (plain(marks))
            return Placement.record; // the usual record
        // A record that goes on with a piece cut at a limit has no mark: while one is open,
        // whose every record is is told (seldom, and for a record or two)
        // While a message of ranges is open, the time of a record now and then closes one that
        // waits too long (RangeJoiner.maxGap)
        const ask = (marks & RecordMark.part) != 0 || _joiner.followsPieces
            || _joiner.followsRanges && (record & (rangeTickEvery - 1)) == 0;
        const step = _joiner.add(ask ? format.partOf(data, offset) : RecordPart.init, record,
            _joins.length, _fragments.length);
        final switch (step.kind)
        {
        case StepKind.record:
            return Placement.record;
        case StepKind.head:
            return _joins.append(Join(record)) ? Placement.head : Placement.failed;
        case StepKind.fragment:
            // The message is open: no reader sees its join and fragments yet
            const fragment = _fragments.length;
            if (!_fragments.append(Fragment(offset)))
                return Placement.failed;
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
            return Placement.fragment;
        }
    }

    //! @returns true if a message of ranges is open
    bool holdsRanges() const pure nothrow @nogc
    {
        return _joiner.followsRanges;
    }

    //! The messages of ranges close with what they got, PartJoiner.closeRanges
    void closeRanges() pure nothrow @nogc
    {
        _joiner.closeRanges();
    }

    //! The data is over, or no more is taken: every message closes with the parts it got
    void flush() pure nothrow @nogc
    {
        _joiner.flush();
    }

    //! The parts after its head the record `record` is joined of, a head of `seen`
    size_t fragmentCount(in JoinsSeen seen, size_t record) const pure nothrow @nogc
    {
        return joinOf(seen, record).fragments;
    }

    //! @brief The offsets of the parts after its head the record `record` is joined of, a head
    //! of `seen`, in order into `offsets` (maxParts - 1 of them hold any)
    //! @return how many
    size_t fragmentsOf(in JoinsSeen seen, size_t record, size_t[] offsets) const pure nothrow @nogc
    {
        const join = joinOf(seen, record);
        assert(join.fragments <= offsets.length, "more parts than room for them");
        size_t next = join.first;
        foreach (i; 0 .. join.fragments)
        {
            const fragment = _fragments[next];
            offsets[i] = fragment.offset;
            next = fragment.next;
        }
        return join.fragments;
    }

    //! The joins a reader of the records from `record` on may read: ditto. A trim up to that
    //! record lets none of them go
    JoinsSeen seenFrom(size_t record) const pure nothrow @nogc
    {
        const now = seen;
        return JoinsSeen(lowerBoundBy!((const Join j) => j.record)(_joins, now.first, now.end, record), now.end);
    }

    //! @brief The joins of the records before `record` go, and the fragments before the offset
    //! `head`: the bytes before it are read by nobody. By the holder; the readers of the records
    //! at `record` and after it (a hold of their bytes) read on meanwhile
    void trim(size_t record, size_t head) nothrow @nogc
    {
        // The joins are in the order of their records, the fragments of the file: a fragment of
        // a join left is after its head, at the head of the bytes or after it
        _joins.releaseBefore(lowerBoundBy!((const Join j) => j.record)(_joins, _joins.first, _joins.length, record));
        _fragments.releaseBefore(lowerBoundBy!((const Fragment f) => f.offset)(_fragments, _fragments.first,
            _fragments.length, head));
    }

    //! Lets every join and fragment go, their memory too
    void clear() nothrow @nogc
    {
        _joins.clear();
        _fragments.clear();
        _joiner = PartJoiner.init;
    }

    //! The join of the head `record`: the joins are in the order of their records
    private Join joinOf(in JoinsSeen seen, size_t record) const pure nothrow @nogc
    {
        const lo = lowerBoundBy!((const Join j) => j.record)(_joins, seen.first, seen.end, record);
        assert(lo < seen.end && _joins[lo].record == record, "not the head of a message seen");
        return _joins[lo];
    }
}

version (unittest)
{
    import log_core.log_message : LogMessage;

    //! Parts by the offset of their record: a record at an offset past them is no part
    private final class PartsByOffset : PartedFormat
    {
        private RecordPart[] _parts;

        this(RecordPart[] parts)
        {
            _parts = parts;
        }

        override ubyte marksOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
            => offset < _parts.length && _parts[offset].isPart ? RecordMark.part : RecordMark.none;

        override RecordPart partOf(const(ubyte)[] data, size_t offset) const nothrow @nogc
            => offset < _parts.length ? _parts[offset] : RecordPart.init;

        override bool decodeParts(ref LogMessage!wchar msg, const(ubyte[])[] parts) const nothrow @nogc
            => false;
    }

    //! The numbered part `number` of `count` of the sender's message `counter`
    private RecordPart part(char sender, uint number, uint count, uint counter)
    {
        RecordPart p;
        p.sender[0] = sender;
        p.number = number;
        p.count = count;
        p.counter = counter;
        p.nextCounter = counter + 1;
        return p;
    }

    //! Adds `count` records, at the offsets 0 .. count, one by one: those that are no fragments
    //! numbered as records in turn
    private Placement[] addAll(ref MessageParts parts, const PartsByOffset format, size_t count)
    {
        Placement[] placed;
        size_t records = 0;
        foreach (offset; 0 .. count)
        {
            const p = parts.add(format, null, offset, format.marksOf(null, offset), records);
            placed ~= p;
            if (p != Placement.fragment)
                ++records;
        }
        return placed;
    }
}

@("MessageParts: the first part is a head, the later ones its fragments, read in order")
unittest
{
    // 0 x, 1 A 1/3, 2 y, 3 A 2/3, 4 A 3/3, 5 z
    auto format = new PartsByOffset([RecordPart.init, part('A', 1, 3, 1), RecordPart.init,
        part('A', 2, 3, 2), part('A', 3, 3, 3)]);
    MessageParts parts;
    with (Placement)
        assert(addAll(parts, format, 6) == [record, head, record, fragment, fragment, record]);
    assert(!parts.holding);

    const seen = parts.seen;
    assert(seen == JoinsSeen(0, 1));
    assert(parts.fragmentCount(seen, 1) == 2);
    size_t[MessageParts.maxParts - 1] offsets;
    assert(parts.fragmentsOf(seen, 1, offsets[]) == 2 && offsets[0 .. 2] == [3, 4]);
}

@("MessageParts: the join of an open message is not seen, its records wait")
unittest
{
    // 0 x, 1 A 1/2, 2 y
    auto format = new PartsByOffset([RecordPart.init, part('A', 1, 2, 1)]);
    MessageParts parts;
    addAll(parts, format, 3);
    assert(parts.holding && parts.firstOpenRecord == 1);
    assert(parts.seen == JoinsSeen(0, 0), "its join may still change");

    parts.flush();
    assert(!parts.holding && parts.firstOpenRecord == PartJoiner.none);
    assert(parts.seen == JoinsSeen(0, 1) && parts.fragmentCount(parts.seen, 1) == 0,
        "closed with the parts it got");
}

@("MessageParts: the parts of two messages interleaved are linked each to its own")
unittest
{
    // 0 A 1/2, 1 B 1/2, 2 A 2/2, 3 B 2/2
    auto format = new PartsByOffset([part('A', 1, 2, 1), part('B', 1, 2, 5), part('A', 2, 2, 2), part('B', 2, 2, 6)]);
    MessageParts parts;
    with (Placement)
        assert(addAll(parts, format, 4) == [head, head, fragment, fragment]);
    size_t[MessageParts.maxParts - 1] offsets;
    assert(parts.fragmentsOf(parts.seen, 0, offsets[]) == 1 && offsets[0] == 2);
    assert(parts.fragmentsOf(parts.seen, 1, offsets[]) == 1 && offsets[0] == 3);
}

@("MessageParts.seenFrom: the joins of the records from one on: a trim up to it takes none of them")
unittest
{
    auto format = new PartsByOffset([part('A', 1, 2, 1), RecordPart.init, part('A', 2, 2, 2),
        part('B', 1, 2, 5), part('B', 2, 2, 6)]);
    MessageParts parts;
    addAll(parts, format, 5); // records: 0 A, 1 x, 2 B
    assert(parts.seenFrom(0) == parts.seen);
    const later = parts.seenFrom(1);
    assert(later == JoinsSeen(1, 2));
    parts.trim(1, 1);
    size_t[MessageParts.maxParts - 1] offsets;
    assert(parts.fragmentsOf(later, 2, offsets[]) == 1 && offsets[0] == 4);
    assert(parts.seenFrom(3) == JoinsSeen(2, 2), "none");
}

@("MessageParts.trim: the joins before the record and the fragments before the head go")
unittest
{
    // 0 A 1/2, 1 x, 2 A 2/2, 3 B 1/2, 4 B 2/2
    auto format = new PartsByOffset([part('A', 1, 2, 1), RecordPart.init, part('A', 2, 2, 2),
        part('B', 1, 2, 5), part('B', 2, 2, 6)]);
    MessageParts parts;
    addAll(parts, format, 5); // records: 0 A, 1 x, 2 B
    parts.trim(2, 3);
    assert(parts.seen == JoinsSeen(1, 2));
    assert(parts._fragments.first == 1, "the fragment of A goes");
    size_t[MessageParts.maxParts - 1] offsets;
    assert(parts.fragmentsOf(parts.seen, 2, offsets[]) == 1 && offsets[0] == 4, "B reads as before");
}

@("MessageParts: there is no room past the most joins and fragments")
unittest
{
    MessageParts parts;
    assert(parts.fits(1));
    assert(!parts.fits(ChunkedArray!Join.maxLength + 1));

    // A message of two fragments: one join, two fragments taken
    static assert(ChunkedArray!Fragment.maxLength == ChunkedArray!Join.maxLength);
    auto format = new PartsByOffset([part('A', 1, 3, 1), part('A', 2, 3, 2), part('A', 3, 3, 3)]);
    addAll(parts, format, 3);
    assert(!parts.fits(ChunkedArray!Join.maxLength - 1), "no room for the fragments");
    assert(parts.fits(ChunkedArray!Join.maxLength - 2));
}

@("MessageParts.clear: no joins nor messages open are left")
unittest
{
    auto format = new PartsByOffset([part('A', 1, 2, 1), part('B', 1, 2, 5), part('B', 2, 2, 6)]);
    MessageParts parts;
    addAll(parts, format, 3);
    assert(parts.holding);
    parts.clear();
    assert(!parts.holding && parts.seen == JoinsSeen(0, 0));
}
