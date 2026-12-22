//! sortByTime: the order of a log's records by their time (RecordOrder), stable: the runs of records
//! whose times never go back found first, by the blocks of the time summary where they are in order,
//! then merged by a heap. mergeAdded: the records added after an order, and those of it whose times
//! changed since (SortedTimes), merged with its tail from the first rank they go before (firstMovedRank), as sortByTime
//! would order them all. Memory not taken is an
//! `OutOfMemoryError`: the app ends (utils/fatal).
module domain.index.time_sort;

import core.exception : onOutOfMemoryError;
import std.algorithm.comparison : min;

import utils.big_memory : BigBuffer;

import domain.index.block_loop : ScanProgress, stopCheckRecords;
import domain.index.record_order : RecordOrder, RecordSpan;
import domain.index.time_summary : TimeBlock, TimeBlocks;

//! The records to sort, and how their times are read
struct TimesOfRecords
{
    size_t length; //!< the records [0, length)
    TimeBlocks blocks; //!< the time summary of their first ones, of the column timeOf reads; none: every time is read
    //! The time of a record in the column sorted by, false if none: read from one thread, the sort's
    bool delegate(size_t record, out long ns) nothrow @nogc timeOf;
    //! The first record whose time may be another in records taken later (Records.timesDecided: its day isn't told yet), those
    //! after it too; `length` or past it: none
    size_t decided = size_t.max;
}

//! @brief What the records of an order were sorted by that may change since: the time of the first one that may
//! (TimesOfRecords.decided). Those from it on are of one day, told together. It goes with its order (OrderedIndexes,
//! ViewIndexes). SortedTimes.init: none
struct SortedTimes
{
    private size_t _undecided = size_t.max; // the first record whose day wasn't told; size_t.max: none
    private long _time; // of it, as sorted by

    //! @param times - of the records sorted, all of them. The first one that may change has a time: it is by its step
    //!   back that its day is in doubt (domain/index/clock_days)
    this(TimesOfRecords times) nothrow @nogc
    {
        if (times.decided >= times.length)
            return;
        const timed = times.timeOf(times.decided, _time);
        assert(timed, "a day in doubt is of a time");
        _undecided = times.decided;
    }

    //! @param times - of the records of now
    //! @param length - the records of the order
    //! @returns the records of the order whose times are as they were sorted by: those from it on are to be merged
    //!   anew (order_growth.mergeIntoTail); `length` if all are
    size_t keptOf(TimesOfRecords times, size_t length) const nothrow @nogc
    {
        long time;
        if (_undecided >= length || times.timeOf(_undecided, time) && time == _time)
            return length;
        return _undecided;
    }
}

//! How sortByTime ended
enum TimeSortEnd
{
    sorted, //!< the order is built
    cancelled, //!< cancelled() came true
    noTimes, //!< no record has a time (or there are none): nothing to sort by
}

//! @brief Builds into `order` the order of the records of `times` by their time, the number of a record
//! deciding between equal times. A record without a time takes the time of the record before it and comes
//! right after it; those before the first record with one come first. Records already in order: `sorted`,
//! the order of the file (no memory); no record with a time: `noTimes`. `order` is left as it was unless the end is `sorted`. Its buffers are
//! not of the GC and are let go however it ends. Records lost on the way read as no time: the order is of
//! no use then, and the caller, who knows the records were lost, drops it. Memory not taken: an
//! `OutOfMemoryError`, `order` left as it was. The sort takes about 2.5 times the memory of the order while it builds it.
//! @param cancelled - asked every stopCheckRecords records, and as the order is built: true stops the sort, `cancelled`,
//!   and stays true
//! @param progress - counts the records gone through, 2 * times.length in all (each read by the runs, then
//!   by the merge); null: none
//! @param order - RecordOrder.init: one no reader reads yet, to be published by its owner
TimeSortEnd sortByTime(TimesOfRecords times, scope bool delegate() nothrow @nogc cancelled, ScanProgress progress,
    ref RecordOrder order)
{
    assert(times.length <= uint.max, "record numbers are uint");
    assert(order.isIdentity && order.length == 0, "a fresh order: one read by others is never changed");
    auto work = Work(cancelled, progress);
    auto spans = BigBuffer!RecordSpan.init;
    {
        BigBuffer!uint runStarts; // let go before the order is built
        bool timed;
        if (!findRuns(times, work, runStarts, timed))
            return work.end(TimeSortEnd.cancelled);
        if (!timed)
            return work.end(TimeSortEnd.noTimes);
        if (runStarts.length <= 1)
        {
            order = RecordOrder(times.length); // in order
            work.finish(2 * times.length); // no merge to go: the progress ends whole, as it does when merged
            work.end(TimeSortEnd.sorted);
            return TimeSortEnd.sorted;
        }
        const merged = work.end(merge(times, runStarts[], work, spans));
        if (merged != TimeSortEnd.sorted)
            return merged;
    }
    if (!order.build(spans[], cancelled))
    {
        if (cancelled())
            return TimeSortEnd.cancelled;
        onOutOfMemoryError();
    }
    return TimeSortEnd.sorted;
}

//! @brief The effective time of `record` (< times.length): its time, else that of the last record before it
//! with one; long.min if none has. Reads back from it over the records without a time
long effectiveTime(TimesOfRecords times, size_t record)
{
    assert(record < times.length);
    for (size_t r = record + 1; r-- > 0;)
    {
        long time;
        if (times.timeOf(r, time))
            return time;
    }
    return long.min;
}

//! @brief The first rank of the first `ranks` ones of `order`, by time (sortByTime), whose effective
//! time is past `least`; `ranks` if none is: where other records whose least effective time is
//! `least` start to come in (mergeAdded). A binary search, an effective time read at each step
size_t firstMovedRank(ref const RecordOrder order, size_t ranks, TimesOfRecords times, long least)
{
    assert(ranks <= order.length);
    size_t low = 0, high = ranks;
    while (low < high)
    {
        const middle = low + (high - low) / 2;
        if (effectiveTime(times, order.recordAt(middle)) > least)
            high = middle;
        else
            low = middle + 1;
    }
    return low;
}

//! The spans of a tail of an order that mergeAdded built, in the order they are shown; not of the GC
struct TailSpans
{
    private BigBuffer!RecordSpan _spans;

    const(RecordSpan)[] opIndex() const pure nothrow @nogc => _spans[];

    // Appends the records [from, to), joined to the last span if it continues it
    private void add(uint from, uint to) nothrow @nogc
    {
        if (_spans.length && _spans[_spans.length - 1].to == from)
            _spans[_spans.length - 1].to = to;
        else
            _spans.append(RecordSpan(from, to));
    }
}

//! @brief The records [kept, times.length) merged into the tail of `order` by (effective time, record) as sortByTime
//! orders them: those after it, and those of it from `kept` on, taken out of it first (their times changed since they
//! were sorted). Its records before `kept` are by time. Into `tail` the
//! spans from `rank` on, the first rank they go before (firstMovedRank of the least effective time among them) or are
//! taken out of, with the ranks before it the order of every record. The ranks of the order come as one run, a span whole while
//! it ends before the next record added; the records added by a heap of their runs, one at a time. Spans that
//! continue each other come as one.
//! @param kept - order.length: none of its records is taken out. The record at `kept` has a time, if it is of the order
//! @param cancelled - asked every stopCheckRecords records: true stops it
//! @param tail - empty; the spans. Memory not taken: an OutOfMemoryError
//! @return false if cancelled
bool mergeAdded(ref const RecordOrder order, size_t kept, TimesOfRecords times, scope bool delegate() nothrow @nogc cancelled,
    out size_t rank, ref TailSpans tail)
{
    assert(kept <= order.length && kept < times.length && times.length <= uint.max, "records after the order");
    assert(tail[].length == 0, "an empty tail");
    auto work = Work(cancelled, null);
    const length = cast(uint) kept, end = cast(uint) times.length;

    // The runs of the records added: in a row, their effective times never going back. A run's first time is its
    // least
    RunHeap heap;
    long least = long.max;
    {
        long effective = length ? effectiveTime(times, length - 1) : long.min, runTime;
        uint start = length;
        foreach (record; length .. end)
        {
            long time;
            const timed = times.timeOf(record, time);
            if (timed && time < effective && record > start)
            {
                heap.add(Run(runTime, start, record));
                start = record;
            }
            if (timed)
                effective = time;
            if (record == start)
            {
                runTime = effective;
                least = runTime < least ? runTime : least;
            }
            if (!work.add(1))
                return false;
        }
        heap.add(Run(runTime, start, end));
    }
    heap.build();
    // The ranks before the first record taken out are by time
    size_t byTime = order.length;
    foreach (record; length .. cast(uint) order.length)
        byTime = min(byTime, order.rankOf(record));
    rank = firstMovedRank(order, byTime, times, least);

    // The ranks of the order from `rank` on: one run over their spans, its next record and the effective time of it
    BigBuffer!RecordSpan old;
    order.recordSpansOf(rank, order.length, (RecordSpan span) {
        if (span.from < length)
            old.append(RecordSpan(span.from, min(span.to, length)));
        return true;
    });
    size_t span; // of `old`
    uint at; // its next record
    long time; // of it, read while records added are left to merge: after them the spans go as they are
    void startSpan()
    {
        if (span < old.length)
        {
            at = old[span].from;
            if (heap.length)
                time = effectiveTime(times, at);
        }
    }

    startSpan();
    while (span < old.length || heap.length)
    {
        // The ranks of the order go first on an equal time: their records are before those added
        if (span < old.length && (heap.length == 0 || time <= heap.top.time))
        {
            const to = old[span].to;
            long lastTime;
            if (heap.length == 0 || (to - 1 > at && times.timeOf(to - 1, lastTime) && lastTime <= heap.top.time))
            {
                // The rest of the span before the next record added: its times never go back
                tail.add(at, to);
                if (!work.add(to - at))
                    return false;
                ++span;
                startSpan();
                continue;
            }
            tail.add(at, at + 1);
            if (!work.add(1))
                return false;
            if (++at == to)
            {
                ++span;
                startSpan();
            }
            else if (times.timeOf(at, lastTime))
                time = lastTime;
            continue;
        }
        auto run = &heap.top();
        if (heap.length == 1 && span == old.length)
        {
            tail.add(run.at, run.end); // the last run left, whole
            if (!work.add(run.end - run.at))
                return false;
            break;
        }
        tail.add(run.at, run.at + 1);
        if (!work.add(1))
            return false;
        ++run.at;
        heap.advanced(times);
    }
    return true;
}

// The records gone through: counted to the progress and the cancel asked every stopCheckRecords of them
private struct Work
{
    private bool delegate() nothrow @nogc _cancelled; // of the caller of sortByTime, whose stack holds this
    private ScanProgress _progress;
    private size_t _done;
    private size_t _counted; // of _done, added to _progress
    private bool _stopped; // cancelled() came true

    this(scope bool delegate() nothrow @nogc cancelled, ScanProgress progress) @trusted
    {
        _cancelled = cancelled;
        _progress = progress;
    }

    // `records` more gone through. @return false if the sort is cancelled
    bool add(size_t records)
    {
        _done += records;
        if (_done - _counted < stopCheckRecords)
            return !_stopped;
        count();
        _stopped = _stopped || _cancelled();
        return !_stopped;
    }

    // What is left of `total` records to go through is not to be gone through: counted done
    void finish(size_t total)
    {
        if (_done < total)
            _done = total;
    }

    // Counts what is left to the progress; `how` the end of the sort, `cancelled` if it was. @return the end
    TimeSortEnd end(TimeSortEnd how)
    {
        count();
        return _stopped ? TimeSortEnd.cancelled : how;
    }

    private void count()
    {
        if (_progress !is null)
            _progress.add(_done - _counted);
        _counted = _done;
    }
}

// The blocks of a summary as the sort reads them: the whole ones by the record they start at
private struct SummaryBlocks
{
    private TimeBlocks _blocks;
    private size_t _summarized; // the records its blocks hold: the first ones

    this(TimeBlocks blocks)
    {
        _blocks = blocks;
        _summarized = blocks.exists ? blocks.blockLength * blocks.length : 0;
    }

    // Records in a block; 0: no summary
    size_t blockLength() const => _summarized ? _blocks.blockLength : 0;

    // The block of the summary that starts at `record` and ends by `end`, if there is one
    bool startingAt(size_t record, size_t end, out TimeBlock block) const
    {
        if (record >= _summarized || record % _blocks.blockLength != 0 || record + _blocks.blockLength > end)
            return false;
        block = _blocks[record / _blocks.blockLength];
        return true;
    }

    // The effective time of the last record of `block`, `before` that of the record before it
    static long lastOf(TimeBlock block, long before) pure => block.timed ? block.last : before;

    // The most of the effective times of a block of a run (whose times never go back), `before` that of the
    // record before it
    static long mostOf(TimeBlock block, long before) pure => block.timed ? block.max : before;
}

// Appends to `runStarts` the first record of each run: the records in a row whose effective times never
// go back (a record without one takes the time of the one before it), the first run from record 0. The
// blocks of the summary in order and at their seams are passed whole, the others read record by record.
// `timed`: some record has a time. False if the sort is cancelled (work)
private bool findRuns(TimesOfRecords times, ref Work work, ref BigBuffer!uint runStarts, out bool timed)
{
    if (times.length == 0)
        return true;
    runStarts.append(0);
    const summary = SummaryBlocks(times.blocks);
    size_t nextBlock = summary.blockLength ? 0 : size_t.max; // the record the next block to try starts at
    long effective = long.min;
    for (size_t record = 0; record < times.length;)
    {
        if (record == nextBlock)
        {
            nextBlock += summary.blockLength;
            TimeBlock block;
            if (summary.startingAt(record, times.length, block) && (block.timed == 0 || (block.ordered
                && block.first >= effective)))
            {
                effective = SummaryBlocks.lastOf(block, effective);
                record += summary.blockLength;
                if (!work.add(summary.blockLength))
                    return false;
                continue;
            }
        }
        long time;
        if (times.timeOf(record, time))
        {
            if (time < effective)
                runStarts.append(cast(uint) record);
            effective = time;
        }
        ++record;
        if (!work.add(1))
            return false;
    }
    timed = effective != long.min;
    return true;
}

// A run being merged: its next record and the effective time of it
private struct Run
{
    long time; // effective
    uint at; // its next record
    uint end; // the record after its last one
}

// The runs being merged, a heap of them by their next records, by (effective time, record): the top the least
private struct RunHeap
{
    private BigBuffer!Run _runs;
    private BigBuffer!uint _heap; // places in _runs

    // A run more, before build
    void add(Run run)
    {
        _runs.append(run);
    }

    // The heap of the runs added
    void build()
    {
        _heap.reserve(_runs.length);
        foreach (i; 0 .. _runs.length)
            _heap.append(cast(uint) i);
        foreach_reverse (i; 0 .. _heap.length / 2)
            siftDown(i);
    }

    size_t length() const => _heap.length;

    // The least run, while there is one
    ref Run top() return
    {
        return _runs[_heap[0]];
    }

    // The least of the runs but the top, while there are two
    ref const(Run) second() const return
    {
        const at = _heap.length > 2 && less(_heap[2], _heap[1]) ? _heap[2] : _heap[1];
        return _runs[at];
    }

    // The top went on (its `at` moved): gone at its end, else the time of its next record read; its place anew
    void advanced(TimesOfRecords times)
    {
        auto run = &top();
        if (run.at == run.end)
        {
            _heap[0] = _heap[_heap.length - 1];
            _heap.shrink(_heap.length - 1);
        }
        else
        {
            long time;
            if (times.timeOf(run.at, time))
                run.time = time;
        }
        if (_heap.length)
            siftDown(0);
    }

    private bool less(uint a, uint b) const
    {
        const x = &_runs[a], y = &_runs[b];
        return x.time < y.time || (x.time == y.time && x.at < y.at);
    }

    private void siftDown(size_t i)
    {
        const n = _heap.length;
        for (;;)
        {
            const left = 2 * i + 1, right = left + 1;
            size_t least = i;
            if (left < n && less(_heap[left], _heap[least]))
                least = left;
            if (right < n && less(_heap[right], _heap[least]))
                least = right;
            if (least == i)
                return;
            const swapped = _heap[i];
            _heap[i] = _heap[least];
            _heap[least] = swapped;
            i = least;
        }
    }
}

// Merges the runs that start at `runStarts` into `spans` by a heap of their next records, by (effective
// time, record). From the run on top, a block of the summary whose times are all before the next record
// of the other runs comes out whole, unread; the last run left, all its records at once. Records of a run
// that come out one after another make one span
private TimeSortEnd merge(TimesOfRecords times, const(uint)[] runStarts, ref Work work,
    ref BigBuffer!RecordSpan spans)
{
    RunHeap heap;
    foreach (i, start; runStarts)
    {
        const end = i + 1 < runStarts.length ? runStarts[i + 1] : cast(uint) times.length;
        // A run but the first starts with a record with a time, unless the records were lost since
        long time = long.min;
        times.timeOf(start, time);
        heap.add(Run(time, start, end));
    }
    heap.build();

    TimeSortEnd ended; // sorted: not yet

    // Appends [from, to), joined to the last span if it continues it. False if the merge ends (`ended`)
    bool emit(uint from, uint to)
    {
        if (!spans.length || spans[spans.length - 1].to != from)
            spans.append(RecordSpan(from, from));
        spans[spans.length - 1].to = to;
        if (!work.add(to - from))
        {
            ended = TimeSortEnd.cancelled;
            return false;
        }
        return true;
    }

    const summary = SummaryBlocks(times.blocks);
    while (heap.length)
    {
        auto run = &heap.top();
        if (heap.length == 1)
        {
            emit(run.at, run.end);
            break;
        }
        const next = heap.second; // the next record of the other runs
        // Whole blocks of the summary first
        bool passed;
        TimeBlock block;
        while (summary.startingAt(run.at, run.end, block))
        {
            const most = SummaryBlocks.mostOf(block, run.time);
            if (!(most < next.time || (most == next.time && run.at < next.at)))
                break;
            if (!emit(run.at, run.at + cast(uint) summary.blockLength))
                return ended;
            run.time = SummaryBlocks.lastOf(block, run.time);
            run.at += summary.blockLength;
            passed = true;
        }
        if (!passed)
        {
            // Its next record
            if (!emit(run.at, run.at + 1))
                return ended;
            ++run.at;
        }
        heap.advanced(times);
    }
    return ended;
}

version (unittest)
{
    import domain.index.time_summary : TimeBlock, TimeSummary, TimeSummaryOptions;

    enum long none = 0; // no time, in the lists of the tests (a time of 0 is none: timeSet)

    // The records of `times` by stable sort of their effective times: the expected order
    private uint[] expectedOrder(const(long)[] times)
    {
        import std.algorithm : sort;
        import std.typecons : tuple;

        long effective = long.min;
        auto keyed = new typeof(tuple(long.min, uint.max))[times.length];
        foreach (i, t; times)
        {
            if (t != none)
                effective = t;
            keyed[i] = tuple(effective, cast(uint) i);
        }
        keyed.sort();
        auto r = new uint[times.length];
        foreach (i, k; keyed)
            r[i] = k[1];
        return r;
    }

    private uint[] recordsByRank(ref const RecordOrder order)
    {
        uint[] r;
        foreach (rank; 0 .. order.length)
            r ~= order.recordAt(rank);
        return r;
    }

    // A summary of the first `summarized` records of `times`, by blocks of `blockLength`
    private TimeSummary summaryOf(const(long)[] times, size_t blockLength, size_t summarized)
    {
        auto summary = TimeSummary(0, TimeSummaryOptions(blockLength));
        for (size_t i = 0; i + blockLength <= summarized; i += blockLength)
        {
            TimeBlock block;
            foreach (t; times[i .. i + blockLength])
                if (t != none)
                    block.add(t);
            assert(summary.append(block));
        }
        return summary;
    }

    // Sorts `times`, summarized by blocks of `blockLength` up to `summarized` records (0: none),
    // the times read counted into `reads`
    private TimeSortEnd sorted(const(long)[] times, size_t blockLength, size_t summarized, ref RecordOrder order,
        out size_t reads)
    {
        auto summary = summaryOf(times, blockLength, summarized);
        size_t count;
        auto input = TimesOfRecords(times.length, summarized ? summary.blocks(times.length) : TimeBlocks.init,
            (size_t record, out long ns) {
                ++count;
                ns = times[record];
                return ns != none;
            });
        const end = sortByTime(input, () => false, null, order);
        reads = count;
        return end;
    }

    // Checks the order of `times` against expectedOrder, with no summary and with one of some block lengths
    private void check(const(long)[] times, string what)
    {
        import std.format : format;

        const expected = expectedOrder(times);
        foreach (blockLength; [0, 1, 2, 3, 4, 16])
            foreach (summarized; blockLength ? [times.length, times.length / 2] : [size_t(0)])
            {
                RecordOrder order;
                size_t reads;
                const end = sorted(times, blockLength ? blockLength : 1, summarized, order, reads);
                assert(end == TimeSortEnd.sorted, format("%s, blocks of %s: %s", what, blockLength, end));
                assert(recordsByRank(order) == expected, format("%s, blocks of %s over %s records: %s, not %s",
                    what, blockLength, summarized, recordsByRank(order), expected));
            }
    }
}

@("sortByTime: the order of logs in order, jittered, with jumps of the clock and shuffled, stable")
unittest
{
    check([5], "one record");
    check([1, 2, 2, 3, 5, 8, 13, 21], "in order");
    check([none, none, 4, 2, none, 3], "no time before the first one: first");
    check([3, none, 1, none, none, 2, none], "a record without a time comes right after the one before it");
    check([1, 3, 2, 4, 6, 5, 7, 9, 8, 10], "jittered");
    check([10, 11, 12, 13, 1, 2, 3, 4, 14, 15], "a jump of the clock back");
    check([5, 5, 3, 5, 3, 5], "equal times keep the order of the file");

    import std.random : Random, uniform;

    auto random = Random(11);
    foreach (round; 0 .. 20)
    {
        auto times = new long[uniform(1, 200, random)];
        foreach (ref t; times)
            t = uniform(0, 4, random) == 0 ? none : uniform(1, 30, random);
        check(times, "shuffled");
    }
}

@("sortByTime: a log of no time at all, or empty, has nothing to sort by: noTimes, the order left")
unittest
{
    foreach (blockLength; [0, 2])
        foreach (const long[] times; [[], [none, none, none], [none, none, none, none, none]])
        {
            RecordOrder order;
            size_t reads;
            assert(sorted(times, blockLength ? blockLength : 1, blockLength ? times.length : 0, order, reads)
                == TimeSortEnd.noTimes);
            assert(order.isIdentity && order.length == 0, "unchanged");
        }
}

@("sortByTime: a log in order is the order of the file, read by its blocks without a time read")
unittest
{
    long[] times;
    foreach (i; 0 .. 64)
        times ~= i % 5 == 0 ? none : 100 + i;
    RecordOrder order;
    size_t reads;
    assert(sorted(times, 8, times.length, order, reads) == TimeSortEnd.sorted);
    assert(order.isIdentity && order.length == times.length);
    assert(reads == 0, "every block in order and at its seams");
}

@("sortByTime: two runs in order are merged by their blocks, the times of a few records read")
unittest
{
    long[] times;
    foreach (i; 0 .. 64)
        times ~= 1000 + i;
    foreach (i; 0 .. 64)
        times ~= 1 + i; // a jump of the clock back: before all of the first run
    RecordOrder order;
    size_t reads;
    assert(sorted(times, 8, times.length, order, reads) == TimeSortEnd.sorted);
    assert(recordsByRank(order) == expectedOrder(times) && order.spans == 2);
    assert(reads < 16, "the blocks of a run before the other one's head come out whole");
}

@("sortByTime: progress counts the records gone through, twice each, up to twice the records")
unittest
{
    auto times = new long[10 * stopCheckRecords];
    foreach (i, ref t; times)
        t = 1 + (i * 7919) % 1000;
    auto input = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ns = times[record];
        return true;
    });
    auto progress = new ScanProgress;
    RecordOrder order;
    assert(sortByTime(input, () => false, progress, order) == TimeSortEnd.sorted);
    assert(progress.positions == 2 * times.length, "the runs, then the merge");
}

@("sortByTime: records in order already end the progress whole, the merge they need not counted done")
unittest
{
    auto times = new long[10 * stopCheckRecords];
    foreach (i, ref t; times)
        t = 1 + i;
    auto input = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ns = times[record];
        return true;
    });
    auto progress = new ScanProgress;
    RecordOrder order;
    assert(sortByTime(input, () => false, progress, order) == TimeSortEnd.sorted && order.isIdentity);
    assert(progress.positions == 2 * times.length, "no merge to go: done");
}

@("sortByTime: what the sort and its order took goes back to the system once let go")
unittest
{
    import utils.big_memory : footprint;

    // 8M records in pairs swapped: 4M spans, 48 MB of order and more of buffers on the way. What the
    // process takes meanwhile is counted too: the margin of 16 MB holds since the tests run on one thread
    // (unit-threaded, dub.sdl), the sort takes nothing of the GC and the times are taken before `before`
    enum n = 8 << 20;
    auto times = new long[n];
    foreach (i, ref t; times)
        t = i ^ 1;
    auto input = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ns = times[record];
        return true;
    });
    const before = footprint();
    {
        RecordOrder order;
        assert(sortByTime(input, () => false, null, order) == TimeSortEnd.sorted);
        assert(order.recordAt(0) == 1 && order.spans > 1);
    }
    version (OSX)
    {
        import std.format : format;

        const after = footprint();
        assert(after < before + (16 << 20), format!"given back, but for a few MB: %s MB more"(
            (cast(long) after - cast(long) before) / 1e6));
    }
}

@("sortByTime: cancelled() stops it soon after it comes true, the order unchanged")
unittest
{
    auto times = new long[10 * stopCheckRecords];
    foreach (i, ref t; times)
        t = 1 + (i * 7919) % 1000;
    size_t reads;
    auto input = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ++reads;
        ns = times[record];
        return true;
    });
    foreach (cancelAt; [size_t(0), times.length / 2, times.length + times.length / 2])
    {
        reads = 0;
        size_t readsAtCancel = size_t.max;
        RecordOrder order;
        const end = sortByTime(input, () {
            if (reads >= cancelAt && readsAtCancel == size_t.max)
                readsAtCancel = reads;
            return readsAtCancel != size_t.max;
        }, null, order);
        assert(end == TimeSortEnd.cancelled, "cancelled");
        assert(reads - readsAtCancel <= stopCheckRecords + 1, "soon after");
        assert(order.isIdentity && order.length == 0, "unchanged");
    }
}

@("sortByTime: the records lost between the runs and the merge (read as no time) end it without an assert")
unittest
{
    const long[] times = [3, 1, 2, 5, 4];
    size_t reads;
    auto input = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        // The runs read each record once; after them every record reads as none, as zeros of a lost file
        ns = ++reads <= times.length ? times[record] : 0;
        return ns != 0;
    });
    RecordOrder order;
    assert(sortByTime(input, () => false, null, order) == TimeSortEnd.sorted,
        "an order of some kind: the caller sees the file lost and drops it");
}

@("sortByTime: memory not taken is an OutOfMemoryError, the order left: the app ends (utils/fatal)")
unittest
{
    import core.exception : OutOfMemoryError;
    import std.exception : assertThrown;
    import utils.big_memory : withAllocationsFailing;

    const long[] times = [3, 1, 2, 5, 4];
    RecordOrder order;
    size_t reads;
    withAllocationsFailing({
        assertThrown!OutOfMemoryError(sorted(times, 1, 0, order, reads));
    });
    assert(order.isIdentity && order.length == 0, "unchanged");
}

version (unittest)
{
    // The effective times of `times` (a record without one takes the time of the record before it)
    private long[] effectiveTimes(const(long)[] times)
    {
        long effective = long.min;
        long[] r;
        foreach (t; times)
        {
            if (t != none)
                effective = t;
            r ~= effective;
        }
        return r;
    }

    private TimesOfRecords timesOf(const(long)[] times)
    {
        return TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
            ns = times[record];
            return ns != none;
        });
    }

    // The order of the first `length` records of `times`, sorted by them
    private void orderOfFirst(const(long)[] times, size_t length, ref RecordOrder order)
    {
        uint[] ranked = expectedOrder(times[0 .. length]);
        RecordSpan[] spans;
        foreach (r; ranked)
            if (spans.length && spans[$ - 1].to == r)
                ++spans[$ - 1].to;
            else
                spans ~= RecordSpan(r, r + 1);
        assert(order.build(spans));
    }
}

@("effectiveTime: a record's time, else that of the last record before it with one; none before: long.min")
unittest
{
    const long[] times = [none, none, 5, none, none, 3, none];
    foreach (record, expected; effectiveTimes(times))
        assert(effectiveTime(timesOf(times), record) == expected);
}

@("firstMovedRank: the first rank whose effective time is past a time; the length if none is")
unittest
{
    import std.random : Random, uniform;

    auto rnd = Random(5);
    foreach (round; 0 .. 100)
    {
        long[] times;
        foreach (i; 0 .. uniform(0, 40, rnd))
            times ~= uniform(0, 4, rnd) == 0 ? none : uniform(1L, 30L, rnd);
        RecordOrder order;
        orderOfFirst(times, times.length, order);
        const effective = effectiveTimes(times);
        foreach (least; [long.min, 0, 1, 7, 15, 29, 30, long.max])
        {
            size_t expected = times.length;
            foreach (rank; 0 .. times.length)
                if (effective[order.recordAt(rank)] > least)
                {
                    expected = rank;
                    break;
                }
            assert(firstMovedRank(order, order.length, timesOf(times), least) == expected);
        }
    }
}

@("mergeAdded: the tail of an order merged with the records after it is the order of all, sorted anew")
unittest
{
    import std.format : format;
    import std.random : Random, uniform;

    auto rnd = Random(9);
    // In order, jittered, with jumps back, with records of no time, a record far in the future amid them
    long[] makeTimes(size_t n, size_t kind)
    {
        long[] t;
        long clock = 1000;
        foreach (i; 0 .. n)
        {
            clock += uniform(0, 3, rnd);
            long time = clock;
            if (kind == 1)
                time += uniform(-5, 6, rnd);
            if (kind == 2 && uniform(0, 15, rnd) == 0)
                clock -= uniform(10, 200, rnd);
            if (kind == 3 && i == n / 3)
                time = 1_000_000;
            t ~= uniform(0, 5, rnd) == 0 ? none : time;
        }
        return t;
    }

    foreach (kind; 0 .. 4)
        foreach (round; 0 .. 60)
        {
            const times = makeTimes(uniform(1, 120, rnd), kind);
            const length = uniform(0, times.length + 1, rnd);
            RecordOrder order;
            orderOfFirst(times, length, order);
            const effective = effectiveTimes(times);
            long least = long.max;
            foreach (e; effective[length .. $])
                least = e < least ? e : least;
            if (length == times.length)
                continue; // none added
            const moved = firstMovedRank(order, order.length, timesOf(times), least);
            {
                TailSpans tail;
                size_t rank;
                assert(mergeAdded(order, order.length, timesOf(times), () => false, rank, tail));
                assert(rank == moved, "from the first rank they go before");
                uint[] merged;
                foreach (r; 0 .. rank)
                    merged ~= order.recordAt(r);
                foreach (span; tail[])
                    foreach (r; span.from .. span.to)
                        merged ~= r;
                assert(merged == expectedOrder(times), format("kind %s, round %s, %s of %s from rank %s: %s, not %s",
                    kind, round, length, times.length, rank, merged, expectedOrder(times)));
                foreach (i; 1 .. tail[].length)
                    assert(tail[][i].from != tail[][i - 1].to, "spans that continue each other: one");
            }
        }
}

@("mergeAdded: the spans of the tail after the records added are taken without their times")
unittest
{
    // Jittered so that the order is of many spans, then a record that goes back before them all
    enum n = 10_000;
    auto times = new long[n + 1];
    foreach (i, ref t; times[0 .. n])
        t = 1000 + 10 * cast(long) i + (i % 2 ? 3 : -3) * cast(long)(i % 5);
    times[n] = 0;
    RecordOrder order;
    orderOfFirst(times, n, order);
    assert(order.spans > n / 4, "many spans");
    size_t reads;
    auto counted = TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
        ++reads;
        ns = times[record];
        return true;
    });
    TailSpans tail;
    size_t rank;
    assert(mergeAdded(order, order.length, counted, () => false, rank, tail) && rank == 0);
    assert(tail[][0] == RecordSpan(n, n + 1), "the one added first");
    assert(reads < 100, "the spans after it: no time read of each");
}

@("mergeAdded: cancelled, it ends false")
unittest
{
    auto times = new long[4 * stopCheckRecords];
    foreach (i, ref t; times)
        t = 1 + (i * 7919) % 100_000;
    RecordOrder order;
    orderOfFirst(times, times.length / 2, order);
    TailSpans tail;
    size_t rank;
    assert(!mergeAdded(order, order.length, timesOf(times), () => true, rank, tail));
}
