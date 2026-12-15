//! RecordOrder: the order a log's records are shown in, as spans of records in a row, and the
//! translation between a record's number and its rank (its place in that order) both ways.
module domain.index.record_order;

import core.stdc.stdlib : calloc, free, malloc;

import utils.radix_sort : radixSort;
import utils.sorted_numbers : SortedNumbers;

//! Records in a row: [from, to)
struct RecordSpan
{
    uint from; //!< the first record
    uint to; //!< the record after the last one
}

//! @brief The order of the records of a log: the spans of records in a row in the order they are shown
//! (a sort by time), or the order of the file (identity, no memory). The rank of a record is its place in
//! that order: rank → record by the ranks the spans start at, record → rank by the spans sorted by their
//! first record, both a binary search. Read from any thread once built; built again (build) only while no
//! reader reads it: an order readers read is replaced by another, not rebuilt.
struct RecordOrder
{
    private size_t _length; // records in the order
    // The spans in the order they are shown, K of them; null: identity
    private uint* _from; // the first record of each
    private uint* _rankEnd; // the rank after each: the ranks before it and its own
    private uint* _byFirst; // the spans by their first record, ascending: their places in the order
    private size_t _spans; // K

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

    //! @brief The bytes an order of `spans` spans takes (0 is identity): to tell before it is built
    //! whether it fits a limit
    static size_t bytesFor(size_t spans) pure nothrow @nogc @safe
    {
        return spans * bytesPerSpan;
    }

    //! @brief The most spans an order of at most `bytes` bytes keeps: bytesFor the other way
    static size_t spansFor(size_t bytes) pure nothrow @nogc @safe
    {
        return bytes / bytesPerSpan;
    }

    private enum size_t bytesPerSpan = 3 * uint.sizeof; // _from, _rankEnd, _byFirst

    //! @brief Makes this the order of `spans`, in the order they are shown, which together hold every
    //! record [0, n) once. Spans that continue each other become one; spans in the order of the file, the
    //! identity. @return false if memory can't be taken; unchanged then
    bool build(const(RecordSpan)[] spans) nothrow @nogc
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
        auto from = cast(uint*) malloc(kept * uint.sizeof);
        auto rankEnd = cast(uint*) malloc(kept * uint.sizeof);
        auto byFirst = cast(uint*) malloc(kept * uint.sizeof);
        auto scratch = cast(uint*) malloc(kept * uint.sizeof);
        scope (exit)
            free(scratch);
        if (from is null || rankEnd is null || byFirst is null || scratch is null)
        {
            free(from);
            free(rankEnd);
            free(byFirst);
            return false;
        }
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
        radixSort!((uint i) => from[i])(byFirst[0 .. kept], scratch[0 .. kept]);
        debug
        {
            uint next;
            foreach (i; byFirst[0 .. kept])
            {
                assert(from[i] == next, "the spans hold every record once");
                next = from[i] + (rankEnd[i] - (i == 0 ? 0 : rankEnd[i - 1]));
            }
        }
        release();
        _length = records;
        _from = from;
        _rankEnd = rankEnd;
        _byFirst = byFirst;
        _spans = kept;
        return true;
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

    //! The memory it takes, in bytes
    size_t reservedBytes() const pure nothrow @nogc @safe
    {
        return bytesFor(_spans);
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
            if (s + 1 < _spans && rank >= _rankEnd[s] && rank < _rankEnd[s + 1])
            {
                cursor.span = s + 1; // the next span: a read in a row
                return recordIn(s + 1, rank);
            }
        }
        cursor.span = spanAt(rank);
        return recordIn(cursor.span, rank);
    }

    //! The rank of `record`, record < length
    uint rankOf(uint record) const pure nothrow @nogc
    {
        assert(record < _length);
        if (isIdentity)
            return record;
        // The last span by first record that starts at or before it
        size_t low = 0, high = _spans;
        while (high - low > 1)
        {
            const middle = (low + high) / 2;
            if (_from[_byFirst[middle]] <= record)
                low = middle;
            else
                high = middle;
        }
        return rankIn(_byFirst[low], record);
    }

    //! @brief Appends to `ranks` the ranks of the records `records` holds, ascending: the index of a filter
    //! of the order of the file made one of this order. `ranks` is left as it was if memory can't be taken.
    //! @param records - record numbers, each < length
    //! @param ranks - empty, or every rank it holds below those of `records`
    //! @return false if memory can't be taken
    bool ranksOf(ref const SortedNumbers records, ref SortedNumbers ranks) const nothrow @nogc
    {
        // The spans by first record, stepped through as the records ascend
        size_t j;
        return translate(records, ranks, (uint record) {
            while (j + 1 < _spans && _from[_byFirst[j + 1]] <= record)
                ++j;
            return rankIn(_byFirst[j], record);
        });
    }

    //! @brief Appends to `records` the records at the ranks `ranks` holds, ascending: the index of a filter
    //! of this order made one of the order of the file. As ranksOf, the other way
    bool recordsOf(ref const SortedNumbers ranks, ref SortedNumbers records) const nothrow @nogc
    {
        // The spans in the order, stepped through as the ranks ascend
        size_t s;
        return translate(ranks, records, (uint rank) {
            while (_rankEnd[s] <= rank)
                ++s;
            return recordIn(s, rank);
        });
    }

    // Appends to `into` the numbers `map` makes of those of `numbers`, given ascending, sorted: in
    // one append, so that `into` stays as it was if memory can't be taken. Sorts them by a bitmap of
    // the length bits when it is smaller than a second array of them, else by radixSort
    private bool translate(ref const SortedNumbers numbers, ref SortedNumbers into,
        scope uint delegate(uint) pure nothrow @nogc map) const nothrow @nogc
    {
        const count = numbers.length - numbers.first;
        if (count == 0)
            return true;
        auto mapped = cast(uint*) malloc(count * uint.sizeof);
        if (mapped is null)
            return false;
        scope (exit)
            free(mapped);
        SortedNumbers.Cursor cursor;
        if (isIdentity)
        {
            foreach (i; 0 .. count)
                mapped[i] = numbers.at(numbers.first + i, cursor);
            return into.append(mapped[0 .. count]);
        }
        const words = (_length + 63) / 64;
        if (words * ulong.sizeof < count * uint.sizeof)
        {
            auto bits = cast(ulong*) calloc(words, ulong.sizeof);
            if (bits is null)
                return false;
            scope (exit)
                free(bits);
            foreach (i; 0 .. count)
            {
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
            auto scratch = cast(uint*) malloc(count * uint.sizeof);
            if (scratch is null)
                return false;
            scope (exit)
                free(scratch);
            foreach (i; 0 .. count)
                mapped[i] = map(numbers.at(numbers.first + i, cursor));
            radixSort(mapped[0 .. count], scratch[0 .. count]);
        }
        return into.append(mapped[0 .. count]);
    }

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
    private size_t spanAt(size_t rank) const pure nothrow @nogc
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

    private void release() nothrow @nogc
    {
        free(_from);
        free(_rankEnd);
        free(_byFirst);
        _from = _rankEnd = _byFirst = null;
        _spans = 0;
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

@("RecordOrder.bytesFor: 12 bytes a span, none for the identity; spansFor the other way")
unittest
{
    assert(RecordOrder.bytesFor(0) == 0);
    assert(RecordOrder.bytesFor(1000) == 12_000);
    assert(RecordOrder.spansFor(12_000) == 1000 && RecordOrder.spansFor(12_011) == 1000);
    assert(RecordOrder.spansFor(11) == 0);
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
