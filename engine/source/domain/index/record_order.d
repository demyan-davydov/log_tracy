//! RecordOrder: the order a log's records are shown in, as spans of records in a row, and the
//! translation between a record's number and its rank (its place in that order) both ways.
module domain.index.record_order;

import utils.big_memory : bigAlloc, bigCalloc, bigFree;

import utils.radix_sort : radixSort;
import utils.sorted_numbers : SortedNumbers;

//! Records in a row: [from, to)
struct RecordSpan
{
    uint from; //!< the first record
    uint to; //!< the record after the last one
}

//! Ranks in a row: [from, to), places in a RecordOrder
struct RankSpan
{
    uint from; //!< the first rank
    uint to; //!< the rank after the last one
}

//! @brief The order of the records of a log: the spans of records in a row in the order they are shown
//! (a sort by time), or the order of the file (identity, no memory). The rank of a record is its place in
//! that order: rank → record by the ranks the spans start at, record → rank by the spans sorted by their
//! first record, both a binary search. Not thread-safe: a writer (build; applyTail of domain/index/order_tail,
//! which changes its tail in place as records are added) runs while no reader reads it, under its holder's lock
//! (LogIndex) or before it is published; readers alone may run at the same time.
struct RecordOrder
{
    package size_t _length; // records in the order
    // The spans in the order they are shown, K of them, in one block of room for _capacity of each: null,
    // identity
    package uint* _from; // the first record of each: the block
    package uint* _rankEnd; // the rank after each: the ranks before it and its own
    package uint* _byFirst; // the spans by their first record, ascending: their places in the order
    package size_t _spans; // K
    package size_t _capacity; // spans the block has room for

    @disable this(this); // owns its memory

    ~this() nothrow @nogc
    {
        release();
    }

    //! @brief The order of the file of `records` records
    this(size_t records) pure nothrow @nogc @safe
    {
        assert(records <= uint.max, "record numbers are uint");
        _length = records;
    }

    //! The bytes an order of `spans` spans takes (0 is identity)
    static size_t bytesFor(size_t spans) pure nothrow @nogc @safe
    {
        return spans * bytesPerSpan;
    }

    private enum size_t bytesPerSpan = 3 * uint.sizeof; // _from, _rankEnd, _byFirst

    //! @brief Makes this the order of `spans`, in the order they are shown, which together hold every
    //! record [0, n) once. Spans that continue each other become one; spans in the order of the file, the
    //! identity.
    //! @param stops - asked between its long steps: true gives up; null: never. Once true it stays so: the caller tells by it
    //!   why false
    //! @return false if memory can't be taken, or given up; unchanged then
    bool build(const(RecordSpan)[] spans, scope bool delegate() nothrow @nogc stops = null) nothrow @nogc
    {
        size_t records, kept;
        foreach (i, span; spans)
        {
            assert(span.from < span.to, "a span holds a record");
            records += span.to - span.from;
            if (i == 0 || span.from != spans[i - 1].to)
                ++kept;
        }
        assert(records <= uint.max, "record numbers are uint");
        if (kept <= 1)
        {
            assert(kept == 0 || spans[0].from == 0, "the spans hold every record");
            release();
            _length = records;
            return true;
        }
        const bytes = kept * uint.sizeof;
        auto from = cast(uint*) bigAlloc(3 * bytes);
        auto scratch = cast(uint*) bigAlloc(bytes);
        scope (exit)
            bigFree(scratch, bytes);
        if (from is null || scratch is null)
        {
            bigFree(from, 3 * bytes);
            return false;
        }
        auto rankEnd = from + kept, byFirst = from + 2 * kept;
        size_t k = size_t.max, rank;
        foreach (i, span; spans)
        {
            if (i == 0 || span.from != spans[i - 1].to)
                from[++k] = span.from;
            rank += span.to - span.from;
            rankEnd[k] = cast(uint) rank;
        }
        foreach (uint i; 0 .. cast(uint) kept)
            byFirst[i] = i;
        if (!radixSort!((uint i) => from[i])(byFirst[0 .. kept], scratch[0 .. kept], stops))
        {
            bigFree(from, 3 * bytes);
            return false;
        }
        release();
        _length = records;
        _from = from;
        _rankEnd = rankEnd;
        _byFirst = byFirst;
        _spans = _capacity = kept;
        debug if (_spans <= checkedSpans)
            checkSpans();
        return true;
    }

    // Whether `spans` hold the records in a row from `record` on
    package static bool continues(uint record, const(RecordSpan)[] spans) pure nothrow @nogc
    {
        foreach (span; spans)
        {
            if (span.from != record)
                return false;
            record = span.to;
        }
        return true;
    }

    // Orders of at most so many spans are checked in a debug build (checkSpans costs them all): those of tests, not
    // those of big logs, whose writer holds the lock of their views
    package enum size_t checkedSpans = 1 << 16;

    // The spans hold every record once, the places by first record ascend
    package void checkSpans() const nothrow @nogc
    {
        uint next;
        foreach (i; _byFirst[0 .. _spans])
        {
            assert(_from[i] == next, "the spans hold every record once");
            next = cast(uint)(_from[i] + (_rankEnd[i] - rankStart(i)));
        }
        assert(isIdentity || _rankEnd[_spans - 1] == _length, "the ranks of the spans are its records");
    }

    //! Records in the order
    size_t length() const pure nothrow @nogc @safe
    {
        return _length;
    }

    //! @returns true if it is the order of the file: a rank is the record's number
    bool isIdentity() const pure nothrow @nogc @safe
    {
        return _from is null;
    }

    //! The spans it keeps, 0 for the identity
    size_t spans() const pure nothrow @nogc @safe
    {
        return _spans;
    }

    //! The memory it takes, in bytes: the room of its block
    size_t reservedBytes() const pure nothrow @nogc @safe
    {
        return bytesFor(_capacity);
    }

    //! The record at `rank`, rank < length
    uint recordAt(size_t rank) const pure nothrow @nogc
    {
        assert(rank < _length);
        if (isIdentity)
            return cast(uint) rank;
        return recordIn(spanAt(rank), rank);
    }

    //! @brief Where a reader read last (recordAt): the next rank costs a step, not a search. Kept by its
    //! reader; one of another order, or of this one before it was built again, is safe: it costs a search
    struct Cursor
    {
        private size_t span = size_t.max; // the place in the order of the span read last; max: none
    }

    //! @brief The record at `rank` (rank < length), from where `cursor` read last when it can
    uint recordAt(size_t rank, ref Cursor cursor) const pure nothrow @nogc
    {
        assert(rank < _length);
        if (isIdentity)
            return cast(uint) rank;
        const s = cursor.span; // max for a new one
        if (s < _spans)
        {
            if (rank >= rankStart(s) && rank < _rankEnd[s])
                return recordIn(s, rank);
            if (rank >= _rankEnd[s])
            {
                cursor.span = spanAfter(s, rank); // forward, as the rows of a view are read: near it
                return recordIn(cursor.span, rank);
            }
        }
        cursor.span = spanAt(rank);
        return recordIn(cursor.span, rank);
    }

    // The span that holds `rank`, one after `s` (rank >= its end): by steps that double from it, then a binary
    // search, so a span a few after it costs a few looks, not a search of the order
    private size_t spanAfter(size_t s, size_t rank) const pure nothrow @nogc
    {
        size_t before = s, step = 1; // _rankEnd[before] <= rank
        while (before + step < _spans && _rankEnd[before + step] <= rank)
        {
            before += step;
            step *= 2;
        }
        size_t holds = before + step < _spans ? before + step : _spans - 1; // _rankEnd[holds] > rank
        while (holds - before > 1)
        {
            const middle = before + (holds - before) / 2;
            if (_rankEnd[middle] <= rank)
                before = middle;
            else
                holds = middle;
        }
        return holds;
    }

    //! The rank of `record`, record < length
    uint rankOf(uint record) const pure nothrow @nogc
    {
        assert(record < _length);
        if (isIdentity)
            return record;
        return rankIn(_byFirst[firstByRecord(record)], record);
    }

    // The place in _byFirst of the span that holds `record`: the last one that starts at or before it
    private size_t firstByRecord(uint record) const pure nothrow @nogc
    {
        size_t low = 0, high = _spans;
        while (high - low > 1)
        {
            const middle = (low + high) / 2;
            if (_from[_byFirst[middle]] <= record)
                low = middle;
            else
                high = middle;
        }
        return low;
    }

    //! @brief Tells `span` the records of the ranks [rankFrom, rankTo) (rankTo <= length), as spans of records
    //! in a row, in the order of the ranks: not ascending by record. A false from `span` stops it
    void recordSpansOf(size_t rankFrom, size_t rankTo, scope bool delegate(RecordSpan span) nothrow span) const
        nothrow
    {
        assert(rankFrom <= rankTo && rankTo <= _length);
        if (rankFrom == rankTo)
            return;
        if (isIdentity)
            return cast(void) span(RecordSpan(cast(uint) rankFrom, cast(uint) rankTo));
        for (size_t s = spanAt(rankFrom), rank = rankFrom; rank < rankTo; ++s)
        {
            const end = _rankEnd[s] < rankTo ? _rankEnd[s] : rankTo;
            if (!span(RecordSpan(recordIn(s, rank), recordIn(s, end - 1) + 1)))
                return;
            rank = end;
        }
    }

    //! @brief Tells `span` the ranks of the records [recordFrom, recordTo) (recordTo <= length), as spans of ranks
    //! in a row, in the order of the records: not ascending by rank. A false from `span` stops it
    void rankSpansOf(size_t recordFrom, size_t recordTo, scope bool delegate(RankSpan span) nothrow span) const
        nothrow
    {
        assert(recordFrom <= recordTo && recordTo <= _length);
        if (recordFrom == recordTo)
            return;
        if (isIdentity)
            return cast(void) span(RankSpan(cast(uint) recordFrom, cast(uint) recordTo));
        for (size_t j = firstByRecord(cast(uint) recordFrom), record = recordFrom; record < recordTo; ++j)
        {
            const s = _byFirst[j];
            const spanEnd = _from[s] + (_rankEnd[s] - rankStart(s));
            const end = spanEnd < recordTo ? spanEnd : recordTo;
            if (!span(RankSpan(rankIn(s, cast(uint) record), rankIn(s, cast(uint)(end - 1)) + 1)))
                return;
            record = end;
        }
    }

    //! @brief Appends to `ranks` the ranks of the records `records` holds, ascending: the index of a filter
    //! of the order of the file made one of this order. `ranks` is left as it was if memory can't be taken.
    //! @param records - record numbers, each < length
    //! @param ranks - empty, or every rank it holds below those of `records`
    //! @param stops - asked every stopCheckNumbers of them, as of build
    //! @return false if memory can't be taken, or given up
    bool ranksOf(ref const SortedNumbers records, ref SortedNumbers ranks,
        scope bool delegate() nothrow @nogc stops = null) const nothrow @nogc
    {
        // The spans by first record, stepped through as the records ascend
        size_t j;
        return translate(records, ranks, (uint record) {
            while (j + 1 < _spans && _from[_byFirst[j + 1]] <= record)
                ++j;
            return rankIn(_byFirst[j], record);
        }, stops);
    }

    //! @brief Appends to `records` the records at the ranks `ranks` holds, ascending: the index of a filter
    //! of this order made one of the order of the file. As ranksOf, the other way
    bool recordsOf(ref const SortedNumbers ranks, ref SortedNumbers records,
        scope bool delegate() nothrow @nogc stops = null) const nothrow @nogc
    {
        // The spans in the order, stepped through as the ranks ascend
        size_t s;
        return translate(ranks, records, (uint rank) {
            while (_rankEnd[s] <= rank)
                ++s;
            return recordIn(s, rank);
        }, stops);
    }

    // Appends to `into` the numbers `map` makes of those of `numbers`, given ascending, sorted: in
    // one append, so that `into` stays as it was if memory can't be taken. Sorts them by a bitmap of
    // the length bits when it is smaller than a second array of them, else by radixSort. False if memory can't be taken, or
    // `stops` came true
    private bool translate(ref const SortedNumbers numbers, ref SortedNumbers into,
        scope uint delegate(uint) pure nothrow @nogc map, scope bool delegate() nothrow @nogc stops) const nothrow @nogc
    {
        bool stopsAt(size_t i) { return i % stopCheckNumbers == 0 && stops !is null && stops(); }

        const count = numbers.length - numbers.first;
        if (count == 0)
            return true;
        auto mapped = cast(uint*) bigAlloc(count * uint.sizeof);
        if (mapped is null)
            return false;
        scope (exit)
            bigFree(mapped, count * uint.sizeof);
        SortedNumbers.Cursor cursor;
        if (isIdentity)
        {
            foreach (i; 0 .. count)
            {
                if (stopsAt(i))
                    return false;
                mapped[i] = numbers.at(numbers.first + i, cursor);
            }
            return into.append(mapped[0 .. count]);
        }
        const words = (_length + 63) / 64;
        if (words * ulong.sizeof < count * uint.sizeof)
        {
            auto bits = cast(ulong*) bigCalloc(words, ulong.sizeof);
            if (bits is null)
                return false;
            scope (exit)
                bigFree(bits, words * ulong.sizeof);
            foreach (i; 0 .. count)
            {
                if (stopsAt(i))
                    return false;
                const n = map(numbers.at(numbers.first + i, cursor));
                bits[n / 64] |= 1UL << (n % 64);
            }
            size_t at;
            foreach (w; 0 .. words)
                for (ulong word = bits[w]; word != 0; word &= word - 1)
                {
                    import core.bitop : bsf;

                    mapped[at++] = cast(uint)(w * 64 + bsf(word));
                }
            assert(at == count, "distinct numbers map to distinct ones");
        }
        else
        {
            auto scratch = cast(uint*) bigAlloc(count * uint.sizeof);
            if (scratch is null)
                return false;
            scope (exit)
                bigFree(scratch, count * uint.sizeof);
            foreach (i; 0 .. count)
            {
                if (stopsAt(i))
                    return false;
                mapped[i] = map(numbers.at(numbers.first + i, cursor));
            }
            if (!radixSort(mapped[0 .. count], scratch[0 .. count], stops))
                return false;
        }
        return into.append(mapped[0 .. count]);
    }

    // The numbers translated between two asks of `stops` (translate): the stride of the scans' checks
    // (block_loop.stopCheckRecords)
    private enum size_t stopCheckNumbers = 1 << 16;

    // The first rank of the span at place s of the order
    private size_t rankStart(size_t s) const pure nothrow @nogc
    {
        return s == 0 ? 0 : _rankEnd[s - 1];
    }

    // The record at `rank` of the span at place s, which holds it
    private uint recordIn(size_t s, size_t rank) const pure nothrow @nogc
    {
        return cast(uint)(_from[s] + (rank - rankStart(s)));
    }

    // The rank of `record` of the span at place s, which holds it
    private uint rankIn(size_t s, uint record) const pure nothrow @nogc
    {
        return cast(uint)(rankStart(s) + (record - _from[s]));
    }

    // The place in the order of the span that holds `rank`: the first that ends after it
    package size_t spanAt(size_t rank) const pure nothrow @nogc
    {
        size_t low = 0, high = _spans - 1;
        while (low < high)
        {
            const middle = (low + high) / 2;
            if (_rankEnd[middle] > rank)
                high = middle;
            else
                low = middle + 1;
        }
        return low;
    }

    package void release() nothrow @nogc
    {
        bigFree(_from, 3 * _capacity * uint.sizeof); // the block
        _from = _rankEnd = _byFirst = null;
        _spans = _capacity = 0;
    }
}

version (unittest)
{
    // The records of `order` by rank
    private uint[] recordsByRank(ref const RecordOrder order)
    {
        uint[] r;
        foreach (rank; 0 .. order.length)
            r ~= order.recordAt(rank);
        return r;
    }

    private void fill(ref SortedNumbers numbers, const(uint)[] values)
    {
        foreach (v; values)
            assert(numbers.append(v));
    }

    private uint[] contents(ref const SortedNumbers numbers)
    {
        uint[] r;
        foreach (i; numbers.first .. numbers.length)
            r ~= numbers[i];
        return r;
    }
}

@("RecordOrder: a build and a translation asked to stop give up at each ask, what they build left as it was")
unittest
{
    RecordOrder order;
    const spans = [RecordSpan(4, 6), RecordSpan(0, 2), RecordSpan(2, 4)];
    size_t asked;
    assert(!order.build(spans, () => ++asked > 0) && order.length == 0 && order.isIdentity);
    assert(order.build(spans, () => false));
    SortedNumbers records, ranks;
    fill(records, [0, 3, 4]);
    size_t asks;
    assert(order.ranksOf(records, ranks, () { ++asks; return false; }) && contents(ranks) == [0, 2, 5]);
    foreach (stopAt; 1 .. asks + 1)
    {
        asked = 0;
        SortedNumbers into;
        assert(!order.ranksOf(records, into, () => ++asked >= stopAt) && into.length == 0);
        asked = 0;
        assert(!order.recordsOf(ranks, into, () => ++asked >= stopAt) && into.length == 0);
    }
}

@("RecordOrder: the order of the file takes no memory, a rank is the record's number")
unittest
{
    const order = RecordOrder(5);
    assert(order.isIdentity && order.length == 5 && order.spans == 0 && order.reservedBytes == 0);
    assert(recordsByRank(order) == [0, 1, 2, 3, 4]);
    foreach (uint record; 0 .. 5)
        assert(order.rankOf(record) == record);
    assert(RecordOrder(0).length == 0);
}

@("RecordOrder: spans in another order give each rank its record and each record its rank")
unittest
{
    RecordOrder order;
    assert(order.build([RecordSpan(5, 8), RecordSpan(0, 3), RecordSpan(8, 10), RecordSpan(3, 5)]));
    assert(!order.isIdentity && order.length == 10 && order.spans == 4);
    const expected = [5, 6, 7, 0, 1, 2, 8, 9, 3, 4];
    assert(recordsByRank(order) == expected, "rank → record");
    foreach (rank, record; expected)
        assert(order.rankOf(record) == rank, "record → rank");
    assert(order.reservedBytes == RecordOrder.bytesFor(4));
}

@("RecordOrder: spans that continue each other become one, spans in the order of the file the identity")
unittest
{
    RecordOrder order;
    assert(order.build([RecordSpan(4, 6), RecordSpan(0, 2), RecordSpan(2, 4)]));
    assert(order.spans == 2, "[0, 2) and [2, 4) are one span");
    assert(recordsByRank(order) == [4, 5, 0, 1, 2, 3]);

    RecordOrder inOrder;
    assert(inOrder.build([RecordSpan(0, 3), RecordSpan(3, 7)]));
    assert(inOrder.isIdentity && inOrder.length == 7 && inOrder.reservedBytes == 0);

    RecordOrder rebuilt;
    assert(rebuilt.build([RecordSpan(1, 2), RecordSpan(0, 1)]));
    assert(rebuilt.build([RecordSpan(0, 2)]), "built again");
    assert(rebuilt.isIdentity && rebuilt.length == 2 && rebuilt.reservedBytes == 0, "the old spans let go");
}

@("RecordOrder: recordAt with a cursor reads as without, in a row and jumping")
unittest
{
    RecordOrder order;
    assert(order.build([RecordSpan(6, 9), RecordSpan(0, 1), RecordSpan(9, 10), RecordSpan(1, 6)]));
    RecordOrder.Cursor cursor;
    foreach (rank; 0 .. order.length)
        assert(order.recordAt(rank, cursor) == order.recordAt(rank), "in a row");
    foreach (rank; [9, 0, 4, 4, 3, 5, 6, 1, 2, 8])
        assert(order.recordAt(rank, cursor) == order.recordAt(rank), "jumping");

    const identity = RecordOrder(3);
    RecordOrder.Cursor other;
    assert(identity.recordAt(2, other) == 2);
}

@("RecordOrder: recordAt with a cursor jumps forward over many spans as a search reads them")
unittest
{
    // 1000 spans of one record, in pairs swapped: 1 0 3 2 5 4 ...
    RecordSpan[] spans;
    foreach (i; 0 .. 500)
        spans ~= [RecordSpan(2 * i + 1, 2 * i + 2), RecordSpan(2 * i, 2 * i + 1)];
    RecordOrder order;
    assert(order.build(spans));
    foreach (step; [1, 2, 3, 7, 64, 333, 999])
    {
        RecordOrder.Cursor cursor;
        for (size_t rank = 0; rank < order.length; rank += step)
            assert(order.recordAt(rank, cursor) == (rank ^ 1), "forward by steps");
    }
}

@("RecordOrder: recordAt with a new cursor reads within its spans, at any rank")
unittest
{
    // A new cursor read past the spans' memory before the first span (2026-12-15, the review): a guard, it
    // could not fail on small orders, whose memory before them is the allocator's
    RecordOrder order;
    assert(order.build([RecordSpan(2, 4), RecordSpan(0, 2)]));
    foreach (rank; 0 .. order.length)
    {
        RecordOrder.Cursor fresh;
        assert(order.recordAt(rank, fresh) == order.recordAt(rank));
    }
}

@("RecordOrder: ranksOf and recordsOf translate a filter's index both ways")
unittest
{
    RecordOrder order;
    assert(order.build([RecordSpan(5, 8), RecordSpan(0, 3), RecordSpan(8, 10), RecordSpan(3, 5)]));
    // Ranks: 5 6 7 | 0 1 2 | 8 9 | 3 4 → records 0, 2, 6, 9 are at ranks 3, 5, 1, 7
    SortedNumbers records, ranks, back;
    fill(records, [0, 2, 6, 9]);
    assert(order.ranksOf(records, ranks));
    assert(contents(ranks) == [1, 3, 5, 7]);
    assert(order.recordsOf(ranks, back));
    assert(contents(back) == [0, 2, 6, 9]);

    SortedNumbers none, noRanks;
    assert(order.ranksOf(none, noRanks) && noRanks.length == 0, "an empty index");

    const identity = RecordOrder(10);
    SortedNumbers same;
    assert(identity.ranksOf(records, same) && contents(same) == [0, 2, 6, 9], "the identity copies");
}

@("RecordOrder: ranksOf and recordsOf across buckets of SortedNumbers come back to the records")
unittest
{
    enum uint n = 200_000;
    RecordOrder order;
    assert(order.build([RecordSpan(n / 2, n), RecordSpan(0, n / 4), RecordSpan(n / 4, n / 2)]));
    SortedNumbers records, ranks, back;
    uint[] expected;
    for (uint r = 0; r < n; r += 7)
        expected ~= r;
    fill(records, expected);
    assert(order.ranksOf(records, ranks));
    assert(ranks.length == expected.length);
    assert(ranks[0] == 2 && ranks[ranks.length - 1] == n - 5, "the second half first: 100 002 at rank 2, 99 995 at the last");
    assert(order.recordsOf(ranks, back));
    assert(contents(back) == expected);
}

@("RecordOrder.recordSpansOf: the records of a range of ranks, span by span in the order of the ranks")
unittest
{
    RecordSpan[] spansOf(ref const RecordOrder order, size_t from, size_t to)
    {
        RecordSpan[] r;
        order.recordSpansOf(from, to, (RecordSpan span) nothrow { r ~= span; return true; });
        return r;
    }

    RecordOrder order;
    // Ranks: 5 6 7 | 0 1 2 | 8 9 | 3 4
    assert(order.build([RecordSpan(5, 8), RecordSpan(0, 3), RecordSpan(8, 10), RecordSpan(3, 5)]));
    assert(spansOf(order, 0, 10) == [RecordSpan(5, 8), RecordSpan(0, 3), RecordSpan(8, 10), RecordSpan(3, 5)]);
    assert(spansOf(order, 1, 5) == [RecordSpan(6, 8), RecordSpan(0, 2)], "cut at both ends");
    assert(spansOf(order, 4, 5) == [RecordSpan(1, 2)], "one rank");
    assert(spansOf(order, 6, 6).length == 0, "none");
    const identity = RecordOrder(10);
    assert(spansOf(identity, 2, 7) == [RecordSpan(2, 7)], "the order of the file: one span");
    size_t told;
    order.recordSpansOf(0, 10, (RecordSpan span) nothrow => ++told < 2);
    assert(told == 2, "a false stops it");
}

@("RecordOrder.rankSpansOf: the ranks of a range of records, span by span in the order of the records")
unittest
{
    RankSpan[] spansOf(ref const RecordOrder order, size_t from, size_t to)
    {
        RankSpan[] r;
        order.rankSpansOf(from, to, (RankSpan span) nothrow { r ~= span; return true; });
        return r;
    }

    RecordOrder order;
    // Ranks: 5 6 7 | 0 1 2 | 8 9 | 3 4 → records 0..2 at ranks 3..5, 3..4 at 8..9, 5..7 at 0..2, 8..9 at 6..7
    assert(order.build([RecordSpan(5, 8), RecordSpan(0, 3), RecordSpan(8, 10), RecordSpan(3, 5)]));
    assert(spansOf(order, 0, 10) == [RankSpan(3, 6), RankSpan(8, 10), RankSpan(0, 3), RankSpan(6, 8)]);
    assert(spansOf(order, 1, 7) == [RankSpan(4, 6), RankSpan(8, 10), RankSpan(0, 2)], "cut at both ends");
    assert(spansOf(order, 9, 10) == [RankSpan(7, 8)], "the last record");
    assert(spansOf(order, 4, 4).length == 0, "none");
    const identity = RecordOrder(10);
    assert(spansOf(identity, 2, 7) == [RankSpan(2, 7)], "the order of the file: one span");
    size_t told;
    order.rankSpansOf(0, 10, (RankSpan span) nothrow => ++told < 2);
    assert(told == 2, "a false stops it");
}

@("RecordOrder.bytesFor: 12 bytes a span, none for the identity")
unittest
{
    assert(RecordOrder.bytesFor(0) == 0);
    assert(RecordOrder.bytesFor(1000) == 12_000);
}

@("RecordOrder: ranksOf and recordsOf of a few records among many (sorted without a bitmap)")
unittest
{
    enum uint n = 200_000;
    RecordOrder order;
    assert(order.build([RecordSpan(n / 2, n), RecordSpan(0, n / 2)]));
    SortedNumbers records, ranks, back;
    fill(records, [3, n / 2 + 1, n - 1]);
    assert(order.ranksOf(records, ranks));
    assert(contents(ranks) == [1, n / 2 - 1, n / 2 + 3]);
    assert(order.recordsOf(ranks, back));
    assert(contents(back) == [3, n / 2 + 1, n - 1]);
}
