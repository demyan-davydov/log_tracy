//! The tail of a RecordOrder replaced as records are added to a log sorted by time: worked out off the lock of its
//! holder (planTail, which may make a new block and copy the head into it) and put in under it (applyTail, which takes
//! no memory), so that the views are held for a copy at most.
module domain.index.order_tail;

import domain.index.record_order : RecordOrder, RecordSpan;
import utils.big_memory : bigAlloc, bigFree;
import utils.radix_sort : radixSort;

//! @brief Works out into `plan` the ranks of `order` from `rank` on (rank <= length) replaced by `spans`, in the
//! order they are shown, which with the records before `rank` hold every record [0, n) once: the tail of the
//! order after records were added to it. Changes nothing: what it costs is done
//! here, off the holder's lock, while nobody writes the order (readers may read it). The ranks before `rank`
//! keep their records, the spans kept and their places by first record stay; a span that continues the one
//! before joins it, an order left of one span is the identity (no memory taken: its block goes with the plan). Costs the spans of the tail, those added and
//! the spans by first record from the least record of the tail on (those of the ranks before it too, when
//! the tail holds an early record). A block too small for the spans is made anew, a quarter larger at least (a
//! trial value), the head copied into it here.
//! @param stops - asked between its long steps, and every stopCheckPlaces places by first record it merges: true gives up;
//!   null: never. Once true it stays so: the caller tells by it why false
//! @return false if memory can't be taken, or given up; the order unchanged then
bool planTail(ref const RecordOrder order, size_t rank, const(RecordSpan)[] spans, ref OrderTailPlan plan,
    scope bool delegate() nothrow @nogc stops = null) nothrow @nogc
{
    import core.stdc.string : memcpy;

    assert(rank <= order._length, "a rank of the order");
    plan = OrderTailPlan.init;
    size_t records = rank;
    uint least = uint.max; // of the records of the spans that go or come
    foreach (span; spans)
    {
        assert(span.from < span.to, "a span holds a record");
        records += span.to - span.from;
        least = span.from < least ? span.from : least;
    }
    assert(records <= uint.max, "record numbers are uint");
    plan._records = records;
    plan._spansBefore = order._spans;
    plan._lengthBefore = order._length;
    if (order.isIdentity && order.continues(cast(uint) rank, spans))
    {
        plan._lengthOnly = true;
        return true;
    }

    // The spans so far: an identity of records is one span
    uint oneFrom = 0, oneEnd = cast(uint) order._length, oneBy = 0;
    const identity = order.isIdentity;
    const(uint)* headFrom = identity ? &oneFrom : order._from, headEnd = identity ? &oneEnd : order._rankEnd,
        headBy = identity ? &oneBy : order._byFirst;
    const headSpans = identity ? (order._length ? 1 : 0) : order._spans;

    // The spans of the ranks from `rank` on go, the one it is amid cut at it
    size_t kept = headSpans;
    bool cut;
    if (rank < order._length)
    {
        const s = identity ? 0 : order.spanAt(rank);
        const start = s ? headEnd[s - 1] : 0;
        kept = rank > start ? s + 1 : s;
        cut = kept == s + 1;
    }
    foreach (s; kept .. headSpans)
        least = headFrom[s] < least ? headFrom[s] : least;
    // From the span before those added on (it may be cut or joined), and the places by first record from the
    // least record of those that go or come: the others stay
    const w0 = kept ? kept - 1 : 0;
    size_t suffix = 0;
    for (size_t high = headSpans; suffix < high;)
    {
        const middle = (suffix + high) / 2;
        if (headFrom[headBy[middle]] < least)
            suffix = middle + 1;
        else
            high = middle;
    }
    // The spans of the order once put in: a span added that continues the one before joins it
    size_t most = kept;
    uint next = kept ? headFrom[kept - 1] + ((cut ? cast(uint) rank : headEnd[kept - 1]) - (kept > 1 ? headEnd[kept - 2]
        : 0)) : 0; // the record after the span before
    foreach (span; spans)
    {
        if (!most || span.from != next)
            ++most;
        next = span.to;
    }
    plan._from0 = w0;
    plan._suffix = suffix;
    if (most <= 1)
    {
        // Of one span, or none: the identity. Nothing to write; its block goes with the plan (applyTail)
        assert(most == 0 || (kept ? headFrom[0] : spans[0].from) == 0, "the spans hold every record");
        plan._collapses = true;
        plan._spans = most;
        return true;
    }

    // Where the tail is written: a new block if this one has no room, else buffers put in by applyTail
    uint* tailFrom, tailEnd, tailBy; // at w0, w0 and suffix
    if (most > order._capacity)
    {
        // A quarter more (a trial value, 2026-12-16): big orders take spans by the million
        const grown = order._capacity + order._capacity / 4;
        const capacity = most > grown ? most : grown;
        auto block = cast(uint*) bigAlloc(3 * capacity * uint.sizeof);
        if (block is null)
            return false;
        plan._block = block;
        plan._capacity = capacity;
        memcpy(block, headFrom, w0 * uint.sizeof);
        memcpy(block + capacity, headEnd, w0 * uint.sizeof);
        memcpy(block + 2 * capacity, headBy, suffix * uint.sizeof);
        tailFrom = block + w0;
        tailEnd = block + capacity + w0;
        tailBy = block + 2 * capacity + suffix;
    }
    else
    {
        const n = most - w0, nBy = most - suffix;
        plan._tailRoom = n;
        plan._bufferLength = 2 * n + nBy;
        plan._buffer = cast(uint*) bigAlloc(plan._bufferLength * uint.sizeof);
        if (plan._buffer is null)
            return false;
        tailFrom = plan._buffer;
        tailEnd = plan._buffer + n;
        tailBy = plan._buffer + 2 * n;
    }
    const freshBytes = 2 * spans.length * uint.sizeof;
    auto fresh = spans.length ? cast(uint*) bigAlloc(freshBytes) : null;
    scope (exit)
        bigFree(fresh, freshBytes);
    if (spans.length && fresh is null)
    {
        plan = OrderTailPlan.init; // gives back what it took
        return false;
    }

    // The span before those added, cut at the rank
    if (kept)
    {
        tailFrom[0] = headFrom[kept - 1];
        tailEnd[0] = cut ? cast(uint) rank : headEnd[kept - 1];
    }
    // The spans added, joined to the one before when they continue it
    size_t k = kept, added;
    foreach (span; spans)
    {
        const before = k - w0 - 1; // of the span before, in the tail
        if (k && span.from == tailFrom[before] + (tailEnd[before] - (k > 1 ? endOfSpan(k - 2, w0, headEnd,
                tailEnd) : 0)))
            tailEnd[before] += span.to - span.from;
        else
        {
            tailFrom[k - w0] = span.from;
            tailEnd[k - w0] = cast(uint)((k ? tailEnd[before] : 0) + (span.to - span.from));
            fresh[added++] = cast(uint) k;
            ++k;
        }
    }
    bool givenUp()
    {
        if (stops is null || !stops())
            return false;
        plan = OrderTailPlan.init; // gives back what it took
        return true;
    }

    if (givenUp())
        return false;
    // The places by first record from `suffix` on: those of the spans kept, in their order, and those of the
    // spans added sorted by their first record, merged
    size_t keptBy;
    foreach (j; suffix .. headSpans)
        if (headBy[j] < kept)
            tailBy[keptBy++] = headBy[j];
    if (added)
    {
        auto addedFrom = tailFrom - w0; // the first record of a span added, by its place
        if (!radixSort!((uint s) => addedFrom[s])(fresh[0 .. added], fresh[spans.length .. spans.length + added], stops))
        {
            plan = OrderTailPlan.init;
            return false;
        }
        for (size_t to = keptBy + added, i = keptBy, f = added; f;)
        {
            if (to % stopCheckPlaces == 0 && givenUp())
                return false;
            tailBy[--to] = i && headFrom[tailBy[i - 1]] > addedFrom[fresh[f - 1]] ? tailBy[--i] : fresh[--f];
        }
    }
    plan._spans = k;
    return true;
}

// The places by first record merged between two asks of `stops` (planTail): the stride of the scans' checks
// (block_loop.stopCheckRecords)
private enum size_t stopCheckPlaces = 1 << 16;

// The rank after the span at place s (s < w0: of the head, else of the tail written)
private uint endOfSpan(size_t s, size_t w0, const(uint)* headEnd, const(uint)* tailEnd) pure nothrow @nogc
{
    return s < w0 ? headEnd[s] : tailEnd[s - w0];
}

//! @brief Puts into `order` the tail `plan` was worked out for (planTail), the order not changed since: copies it in
//! place, takes the block it made, or, left of one span, becomes the identity. Takes no memory, frees none; the block
//! it leaves is given back with the plan, off the holder's lock. A writer (see above)
void applyTail(ref RecordOrder order, ref OrderTailPlan plan) nothrow @nogc
{
    import core.stdc.string : memcpy;

    assert(plan._spansBefore == order._spans && plan._lengthBefore == order._length, "planned for the order as it is");
    if (plan._collapses)
    {
        // The identity: the block of the order goes with the plan, which took none
        assert(plan._block is null && plan._buffer is null, "a plan of the identity holds nothing");
        plan._block = order._from;
        plan._capacity = order._capacity;
        order._from = order._rankEnd = order._byFirst = null;
        order._spans = order._capacity = 0;
    }
    else if (!plan._lengthOnly)
    {
        const k = plan._spans, w0 = plan._from0, suffix = plan._suffix;
        if (plan._block !is null)
        {
            // The block made: the old one goes with the plan
            import std.algorithm.mutation : swap;

            auto block = plan._block;
            plan._block = order._from;
            swap(plan._capacity, order._capacity);
            order._from = block;
            order._rankEnd = block + order._capacity;
            order._byFirst = block + 2 * order._capacity;
        }
        else
        {
            // The buffers: the spans from w0 on, their ends, the places by first record from suffix on
            const room = plan._tailRoom;
            memcpy(order._from + w0, plan._buffer, (k - w0) * uint.sizeof);
            memcpy(order._rankEnd + w0, plan._buffer + room, (k - w0) * uint.sizeof);
            memcpy(order._byFirst + suffix, plan._buffer + 2 * room, (k - suffix) * uint.sizeof);
        }
        order._spans = k;
    }
    order._length = plan._records;
    assert(order.isIdentity || order._spans > 1, "an order of one span is the identity (planTail: _collapses)");
    debug if (order._spans <= order.checkedSpans)
        order.checkSpans();
}

//! @brief A tail of a RecordOrder worked out off the holder's lock (planTail), put in under it
//! (applyTail): the spans and places it writes, in buffers or in a block made for the order. Gives back what it
//! holds when it goes: after applyTail, the block the order left
struct OrderTailPlan
{
    private size_t _records; // of the order once put in
    private size_t _spansBefore, _lengthBefore; // of the order it was worked out for
    private bool _lengthOnly; // an identity that goes on: the length alone
    private bool _collapses; // the order is left of one span, or none: the identity, its block given to the plan
    private size_t _spans; // of the order once put in
    private size_t _from0; // the first span written
    private size_t _suffix; // the first place by first record written
    private uint* _block; // a block made for the order (room for _capacity spans), or the one it left
    private size_t _capacity;
    private uint* _buffer; // else the tail: _tailRoom first records, _tailRoom rank ends, the places
    private size_t _tailRoom, _bufferLength;

    @disable this(this); // owns its memory

    ~this() nothrow @nogc
    {
        bigFree(_block, 3 * _capacity * uint.sizeof);
        bigFree(_buffer, _bufferLength * uint.sizeof);
    }
}

version (unittest)
{
    // planTail, then applyTail: false if memory can't be taken, the order unchanged then
    private bool replaceTail(ref RecordOrder order, size_t rank, const(RecordSpan)[] spans)
    {
        OrderTailPlan plan;
        if (!order.planTail(rank, spans, plan))
            return false;
        order.applyTail(plan);
        return true;
    }

    // The records of `order` by rank
    private uint[] recordsByRank(ref const RecordOrder order)
    {
        uint[] r;
        foreach (rank; 0 .. order.length)
            r ~= order.recordAt(rank);
        return r;
    }

    // The spans of `records` (distinct, in any order): runs of records in a row, in the order given
    private RecordSpan[] spansOfRecords(const(uint)[] records)
    {
        RecordSpan[] spans;
        foreach (r; records)
            if (spans.length && spans[$ - 1].to == r)
                ++spans[$ - 1].to;
            else
                spans ~= RecordSpan(r, r + 1);
        return spans;
    }

    // Checks `order` against `expected` (records by rank): both ways, spans joined, identity when in order
    private void checkOrder(ref const RecordOrder order, const(uint)[] expected, string what)
    {
        import std.format : format;

        assert(order.length == expected.length, format("%s: %s records, not %s", what, order.length, expected.length));
        assert(recordsByRank(order) == expected, format("%s: %s, not %s", what, recordsByRank(order), expected));
        foreach (rank, record; expected)
            assert(order.rankOf(record) == rank, format("%s: rank of %s", what, record));
        const spans = spansOfRecords(expected);
        const identity = spans.length <= 1;
        assert(order.isIdentity == identity, format("%s: identity %s", what, order.isIdentity));
        assert(order.spans == (identity ? 0 : spans.length), format("%s: %s spans, not %s", what, order.spans,
            spans.length));
    }
}

@("planTail, applyTail: spans after the last rank, joined to it when they continue it; of the identity too")
unittest
{
    auto order = RecordOrder(3);
    assert(order.replaceTail(order.length, [RecordSpan(3, 5)]));
    checkOrder(order, [0, 1, 2, 3, 4], "the identity continued");
    assert(order.replaceTail(order.length, [RecordSpan(7, 9), RecordSpan(5, 7)]));
    checkOrder(order, [0, 1, 2, 3, 4, 7, 8, 5, 6], "the identity left");
    assert(order.replaceTail(order.length, [RecordSpan(9, 10), RecordSpan(10, 12)]));
    checkOrder(order, [0, 1, 2, 3, 4, 7, 8, 5, 6, 9, 10, 11], "spans that continue each other: a new one");
    assert(order.replaceTail(order.length, [RecordSpan(12, 13)]));
    checkOrder(order, [0, 1, 2, 3, 4, 7, 8, 5, 6, 9, 10, 11, 12], "joined to the last");
    assert(order.replaceTail(order.length, []));
    checkOrder(order, [0, 1, 2, 3, 4, 7, 8, 5, 6, 9, 10, 11, 12], "nothing");
    RecordOrder empty;
    assert(empty.replaceTail(0, [RecordSpan(1, 2), RecordSpan(0, 1)]));
    checkOrder(empty, [1, 0], "of none");
}

@("planTail, applyTail: the ranks from one on replaced, amid a span, at its start, from 0; back to the identity")
unittest
{
    RecordOrder order;
    assert(order.build([RecordSpan(5, 8), RecordSpan(0, 3), RecordSpan(8, 10), RecordSpan(3, 5)]));
    // [5 6 7 0 1 2 8 9 3 4]: from rank 4 (record 1, amid a span), with records 10, 11 added
    assert(order.replaceTail(4, [RecordSpan(10, 11), RecordSpan(1, 3), RecordSpan(3, 5), RecordSpan(8, 10),
        RecordSpan(11, 12)]));
    checkOrder(order, [5, 6, 7, 0, 10, 1, 2, 3, 4, 8, 9, 11], "amid a span");
    assert(order.replaceTail(3, [RecordSpan(0, 5), RecordSpan(10, 11), RecordSpan(8, 10), RecordSpan(11, 13)]));
    checkOrder(order, [5, 6, 7, 0, 1, 2, 3, 4, 10, 8, 9, 11, 12], "at the start of a span");
    assert(order.replaceTail(3, [RecordSpan(8, 9), RecordSpan(0, 5), RecordSpan(10, 13), RecordSpan(9, 10)]));
    checkOrder(order, [5, 6, 7, 8, 0, 1, 2, 3, 4, 10, 11, 12, 9], "joined to the span before");
    assert(order.replaceTail(0, [RecordSpan(0, 14)]));
    checkOrder(order, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13], "from 0, in order: the identity");
    assert(order.replaceTail(13, [RecordSpan(14, 15), RecordSpan(13, 14)]));
    checkOrder(order, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 14, 13], "of the identity amid it");
    assert(order.replaceTail(13, [RecordSpan(13, 15)]));
    checkOrder(order, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14], "back to the identity");
}

@("planTail, applyTail: random orders and tails, records added, as a list of the records by rank")
unittest
{
    import std.algorithm : sort;
    import std.format : format;
    import std.random : Random, randomShuffle, uniform;
    import std.range : iota;
    import std.array : array;
    import utils.big_memory : withAllocationsFailing;

    auto rnd = Random(11);
    // The records `records` (distinct), sorted, cut in runs of a few, the runs shuffled
    uint[] shuffledRuns(uint[] records)
    {
        records.sort();
        uint[][] runs;
        for (size_t i = 0; i < records.length;)
        {
            const n = uniform(1, 6, rnd);
            const end = i + n < records.length ? i + n : records.length;
            runs ~= records[i .. end];
            i = end;
        }
        if (uniform(0, 4, rnd)) // mostly shuffled, sometimes in order
            runs.randomShuffle(rnd);
        uint[] r;
        foreach (run; runs)
            r ~= run;
        return r;
    }

    foreach (round; 0 .. 200)
    {
        const n = uniform(0u, 60u, rnd);
        uint[] expected = shuffledRuns(iota(n).array);
        RecordOrder order;
        assert(order.build(spansOfRecords(expected)));
        foreach (step; 0 .. 5)
        {
            const rank = uniform(0, expected.length + 1, rnd);
            const added = uniform(0u, 8u, rnd);
            const length = cast(uint) expected.length;
            const tail = shuffledRuns(expected[rank .. $].dup ~ iota(length, length + added).array);
            if (step % 2)
                assert(order.replaceTail(rank, spansOfRecords(tail)));
            else
            {
                // Planned, the order unchanged till the tail is put in, which takes no memory
                OrderTailPlan plan;
                assert(order.planTail(rank, spansOfRecords(tail), plan));
                checkOrder(order, expected, format("round %s, step %s: planned, unchanged", round, step));
                withAllocationsFailing({ order.applyTail(plan); });
            }
            expected = expected[0 .. rank] ~ tail;
            checkOrder(order, expected, format("round %s, step %s, from %s", round, step, rank));
        }
    }
}

@("planTail: memory not taken leaves the order as it was")
unittest
{
    import utils.big_memory : withAllocationsFailing;

    RecordOrder order;
    assert(order.build([RecordSpan(2, 4), RecordSpan(0, 2)]));
    withAllocationsFailing({
        assert(!order.replaceTail(1, [RecordSpan(6, 7), RecordSpan(1, 2), RecordSpan(4, 6), RecordSpan(0, 1)]));
    });
    checkOrder(order, [2, 3, 0, 1], "unchanged");
    auto identity = RecordOrder(3);
    withAllocationsFailing({ assert(!identity.replaceTail(3, [RecordSpan(4, 5), RecordSpan(3, 4)])); });
    checkOrder(identity, [0, 1, 2], "the identity unchanged");
}

@("planTail: asked to stop as it goes, it gives up at each ask, the order as it was")
unittest
{
    RecordOrder order;
    assert(order.build([RecordSpan(2, 4), RecordSpan(0, 2)]));
    const tail = [RecordSpan(6, 7), RecordSpan(1, 2), RecordSpan(4, 6), RecordSpan(0, 1)];
    size_t asks;
    OrderTailPlan plan;
    assert(order.planTail(1, tail, plan, () { ++asks; return false; }) && asks > 1);
    foreach (stopAt; 1 .. asks + 1)
    {
        size_t asked;
        OrderTailPlan stopped;
        assert(!order.planTail(1, tail, stopped, () => ++asked >= stopAt));
        assert(stopped._block is null && stopped._buffer is null, "it holds nothing");
        checkOrder(order, [2, 3, 0, 1], "unchanged");
    }
}

@("planTail: a span that continues the last one takes no new block, even of an order built full")
unittest
{
    RecordOrder order;
    assert(order.build([RecordSpan(2, 4), RecordSpan(0, 2), RecordSpan(4, 5)]));
    const bytes = order.reservedBytes; // room for its 3 spans, no more
    OrderTailPlan plan;
    assert(order.planTail(order.length, [RecordSpan(5, 7)], plan));
    assert(plan._block is null, "joined to the last span: room enough");
    order.applyTail(plan);
    assert(order.reservedBytes == bytes && recordsByRank(order) == [2, 3, 0, 1, 4, 5, 6]);
}

@("planTail, applyTail: a tail that leaves the order of one span takes no memory, its block goes with the plan, off the lock")
unittest
{
    import utils.big_memory : withAllocationsFailing;

    RecordOrder order;
    assert(order.build([RecordSpan(2, 4), RecordSpan(0, 2), RecordSpan(4, 5)]));
    const block = order._from;
    const bytes = order.reservedBytes;
    OrderTailPlan plan;
    withAllocationsFailing({ assert(order.planTail(0, [RecordSpan(0, 7)], plan), "planned with no memory"); });
    checkOrder(order, [2, 3, 0, 1, 4], "unchanged till put in");
    withAllocationsFailing({ order.applyTail(plan); });
    checkOrder(order, [0, 1, 2, 3, 4, 5, 6], "the identity");
    assert(order.reservedBytes == 0, "the order holds no block");
    assert(plan._block is block && 3 * plan._capacity * uint.sizeof == bytes, "its block let go with the plan");
}
