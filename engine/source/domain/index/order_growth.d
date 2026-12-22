//! The growth of an order sorted by time as records are added to the log: those that go on in time after its
//! last rank (inOrderEnd, appended as they are), the rest merged into its tail with the ranks of the indexes of
//! the views there (mergeIntoTail: MergedTail, put in by ViewIndexes.replaceOrderTail). The records to
//! merge are told apart by their numbers: those from `kept` on. It is the length of the order, or less when its last records
//! were sorted by a time that changed since (a day not told then, SortedTimes): those are taken out and merged anew with the
//! ones added. Worked out off the holder's lock (LogIndex.growOrder).
module domain.index.order_growth;

import core.exception : onOutOfMemoryError;

import domain.index.order_tail : OrderTailPlan, planTail;
import domain.index.record_order : RecordOrder, RecordSpan;
import domain.index.time_sort : effectiveTime, mergeAdded, SortedTimes, TailSpans, TimesOfRecords;
import domain.index.views : ViewIndexes;
import utils.big_memory : BigBuffer;
import utils.sorted_numbers : SortedNumbers;

//! @brief The first record after `order` (sorted by time over the first order.length records of `times`)
//! whose effective time goes back: below that of the last rank, or of a record after the order before it;
//! times.length if none does. The records before it come after the last rank as they are
//! (ViewIndexes.appendOrderTail). Reads each record after the order once
size_t inOrderEnd(TimesOfRecords times, ref const RecordOrder order)
{
    const length = order.length;
    long most = length ? effectiveTime(times, order.recordAt(length - 1)) : long.min;
    long effective = length ? effectiveTime(times, length - 1) : long.min;
    foreach (record; length .. times.length)
    {
        long time;
        if (times.timeOf(record, time))
            effective = time;
        if (effective < most)
            return record;
        most = effective;
    }
    return times.length;
}

//! @brief The new tail of an order and of the indexes of the views in its ranks (mergeIntoTail), for
//! ViewIndexes.replaceOrderTail; not of the GC
struct MergedTail
{
    size_t rank; //!< the first rank replaced
    TailSpans spans; //!< the records from `rank` on, in the order shown
    OrderTailPlan order; //!< the order with them, worked out (order_tail.planTail)
    //! the ranks the filter index holds from SortedNumbers.bucketStart(rank) on (a filtered main view): those before
    //! `rank` as they were
    SortedNumbers filter;
    SortedNumbers search; //!< likewise of the search index
    SortedTimes times; //!< what the order is sorted by with them that may change
}

//! @brief Appends to `filterRecords` the records [from, to) the filter of the main view shows (if it is filtered
//! and checks them) and to `searchRecords` those the search view lists, both ascending
//! @return false if cancelled
alias BatchMatches = bool delegate(size_t from, size_t to, ref BigBuffer!uint filterRecords,
    ref BigBuffer!uint searchRecords);

//! @brief Builds into `tail` the records from `kept` on, those added after the order of `views` (sorted) and those of
//! it sorted by times that changed since (SortedTimes), merged into its tail from the
//! first rank they go before (time_sort.mergeAdded), and the ranks of both indexes there: those of the
//! records of the order moved by the records added before them, those of the records added `matches` found.
//! Costs the records added, the ranks of the tail and their spans. Read off the lock: nothing changes `views`
//! while it runs. Memory not taken: an OutOfMemoryError
//! @param times - the records: those of the order and the ones added after it
//! @param kept - the records of the order that stay as sorted: its length, if all do (time_sort.mergeAdded)
//! @param cancelled - asked as it merges (mergeAdded), after `matches`, as it plans the order (planTail) and builds the tails of the indexes
//!   (every `cancelChecks` ranks): true stops it, and stays true
//! @param tail - MergedTail.init
//! @return false if cancelled: `tail` of no use
bool mergeIntoTail(TimesOfRecords times, ref const ViewIndexes views, size_t kept, scope bool delegate() nothrow @nogc cancelled,
    scope BatchMatches matches, ref MergedTail tail)
{
    const order = &views.order();
    assert(views.sorted && kept <= order.length && kept < times.length, "records to merge into a sorted order");
    if (!mergeAdded(*order, kept, times, cancelled, tail.rank, tail.spans))
        return false;
    BigBuffer!uint filterRecords, searchRecords;
    if (!matches(kept, times.length, filterRecords, searchRecords) || cancelled())
        return false;
    if (!(*order).planTail(tail.rank, tail.spans[], tail.order, cancelled))
    {
        if (cancelled())
            return false;
        onOutOfMemoryError();
    }
    tail.times = SortedTimes(times);
    if (views.mainFiltered)
    {
        BigBuffer!uint old;
        views.filterRanksFrom(SortedNumbers.bucketStart(cast(uint) tail.rank), old);
        dropTakenOut(*order, kept, tail.rank, old);
        if (cancelled() || !indexTail(old[], tail.spans[], kept, tail.rank, filterRecords[], cancelled,
                tail.filter))
            return false;
    }
    BigBuffer!uint old;
    views.searchRanksFrom(SortedNumbers.bucketStart(cast(uint) tail.rank), old);
    dropTakenOut(*order, kept, tail.rank, old);
    return !cancelled() && indexTail(old[], tail.spans[], kept, tail.rank, searchRecords[], cancelled, tail.search);
}

//! The ranks of a tail of an index built between two asks of `cancelled` (mergeIntoTail): a trial value (2026-12-16),
//! the stride of the scans' checks (LogIndex.stopCheckRecords)
enum size_t cancelChecks = 1 << 16;

// Leaves in `ranks`, ranks of an index in `order` (ascending, some of them before `rank`), those of the records before
// `kept`, as if the others were never in the order: each moved back by the records taken out before it. None of these
// is before `rank`
private void dropTakenOut(ref const RecordOrder order, size_t kept, size_t rank, ref BigBuffer!uint ranks)
{
    if (kept == order.length)
        return;
    auto all = ranks[];
    size_t i;
    while (i < all.length && all[i] < rank)
        ++i;
    size_t left = i; // of `ranks`
    size_t at = rank, takenOut; // the rank gone over, the records taken out before it
    order.recordSpansOf(rank, order.length, (RecordSpan span) {
        const end = at + (span.to - span.from);
        const keptEnd = span.from >= kept ? at : span.to > kept ? at + (kept - span.from) : end;
        for (; i < all.length && all[i] < end; ++i)
            if (all[i] < keptEnd)
                all[left++] = cast(uint)(all[i] - takenOut);
        takenOut += end - keptEnd;
        at = end;
        return true;
    });
    ranks.shrink(left);
}

// The tail of an index for SortedNumbers.replaceFrom(rank) into `into`, of `old`, its ranks from the start of the
// bucket of `rank` on without those of the records taken out (dropTakenOut): those before `rank` as they are, then tailRanks. False if cancelled
private bool indexTail(const(uint)[] old, const(RecordSpan)[] spans, size_t kept, size_t rank,
    const(uint)[] addedRecords, scope bool delegate() nothrow @nogc cancelled, ref SortedNumbers into)
{
    size_t before;
    while (before < old.length && old[before] < rank)
        ++before;
    BigBuffer!uint ranks;
    if (!tailRanks(spans, kept, rank, old[before .. $], addedRecords, cancelled, ranks))
        return false;
    if (!into.append(old[0 .. before]) || !into.append(ranks[]))
        onOutOfMemoryError();
    return true;
}

// Appends to `into` the ranks of an index in the new tail `spans` from `rank` on of an order that keeps its records
// before `kept`, ascending: of `oldRanks` (those of the kept ones from `rank` on, as dropTakenOut left them) moved by the
// records merged before them, and of `addedRecords` (the records from `kept` on the index holds, ascending). False if cancelled (asked every cancelChecks ranks)
private bool tailRanks(const(RecordSpan)[] spans, size_t kept, size_t rank, const(uint)[] oldRanks,
    const(uint)[] addedRecords, scope bool delegate() nothrow @nogc cancelled, ref BigBuffer!uint into)
{
    size_t work; // ranks and spans gone over since the last ask
    bool stops()
    {
        if (++work < cancelChecks)
            return false;
        work = 0;
        return cancelled();
    }

    // The records of the order keep their order in the tail (the merge is stable): the rank of one is its old one
    // and the records added before it. The ranks come ascending as they are: the spans go by rank, the records of a
    // span too, whether of the order or added
    into.reserve(oldRanks.length + addedRecords.length);
    size_t i; // of oldRanks
    size_t oldRank = rank, newRank = rank; // of the next record of the order in the tail, before and now
    foreach (span; spans)
    {
        size_t from = span.from;
        if (from < kept)
        {
            const end = span.to < kept ? span.to : kept;
            const count = end - from;
            for (; i < oldRanks.length && oldRanks[i] < oldRank + count; ++i)
            {
                into.append(cast(uint)(newRank + (oldRanks[i] - oldRank)));
                if (stops())
                    return false;
            }
            oldRank += count;
            newRank += count;
            from = end;
        }
        if (from < span.to)
        {
            // Records added: those the index holds, by their records
            import std.range : assumeSorted;

            const first = assumeSorted(addedRecords).lowerBound(cast(uint) from).length;
            foreach (record; addedRecords[first .. $])
            {
                if (record >= span.to)
                    break;
                into.append(cast(uint)(newRank + (record - from)));
                if (stops())
                    return false;
            }
            newRank += span.to - from;
        }
        if (stops())
            return false;
    }
    assert(i == oldRanks.length, "every rank of the tail moved");
    return true;
}

version (unittest)
{
    import domain.index.time_sort_run : OrderChangeEnd, orderViews, ViewOrder;
    import domain.index.time_summary : TimeBlocks;
    import domain.index.views : OrderedIndexes;

    private TimesOfRecords timesOf(const(long)[] times)
    {
        return TimesOfRecords(times.length, TimeBlocks.init, (size_t record, out long ns) {
            ns = times[record];
            return ns != 0; // 0: none
        });
    }

    // The records of the views by their rows: the main view, then the search view
    private size_t[][2] viewRows(ref ViewIndexes views, size_t records)
    {
        size_t[][2] r;
        foreach (p; views.mainFirst .. views.mainLength(records))
            r[0] ~= views.mainRecordAt(p);
        foreach (p; views.searchFirst .. views.searchLength)
            r[1] ~= views.searchRecordAt(p);
        return r;
    }

    // The views of the records [0, records) of `times` sorted by time from scratch: the filter shows the records
    // `inFilter` holds, the search those of `inSearch` it shows (filtered: the main view is filtered)
    private void sortedViews(const(long)[] times, size_t records, bool filtered, bool delegate(size_t) inFilter,
        bool delegate(size_t) inSearch, ref ViewIndexes views)
    {
        ViewIndexes inFile;
        inFile.filterMain(filtered);
        foreach (uint record; 0 .. cast(uint) records)
        {
            if (filtered && inFilter(record))
                assert(inFile.appendMain([record]));
            if ((!filtered || inFilter(record)) && inSearch(record))
                assert(inFile.appendSearch([record]));
        }
        import std.algorithm.mutation : move;

        OrderedIndexes next;
        const end = orderViews(ViewOrder.byTime, timesOf(times[0 .. records]), inFile, () => false, null, next);
        assert(end == OrderChangeEnd.shown || end == OrderChangeEnd.inOrder || end == OrderChangeEnd.noTimes);
        views = move(inFile); // in order, or no time: as they are
        if (end == OrderChangeEnd.shown)
            views.exchange(next);
    }
}

@("inOrderEnd: the records after the order that go on in time after its last rank, up to the first that goes back")
unittest
{
    // Sorted: 2 0 1 3 (times 20 30 40 50 at ranks); the last rank's time 50
    static immutable long[] times = [30, 40, 20, 50, 50, 0, 60, 55, 70];
    RecordOrder order;
    assert(order.build([RecordSpan(2, 3), RecordSpan(0, 2), RecordSpan(3, 4)]));
    assert(inOrderEnd(timesOf(times[0 .. 4]), order) == 4, "none after it");
    assert(inOrderEnd(timesOf(times), order) == 7, "50, none (50), 60, then 55 goes back");
    static immutable long[] noTimeFirst = [30, 50, 0, 60];
    RecordOrder byTime; // 0 1 by time: the last rank 50 is the last record, a record of no time takes 50
    assert(byTime.build([RecordSpan(0, 2)]) && byTime.isIdentity);
    assert(inOrderEnd(timesOf(noTimeFirst), byTime) == 4);
    static immutable long[] backFirst = [50, 30, 0, 60];
    RecordOrder swapped; // 1 0: the last record (30) before the last rank (50): one of no time after it goes back
    assert(swapped.build([RecordSpan(1, 2), RecordSpan(0, 1)]));
    assert(inOrderEnd(timesOf(backFirst), swapped) == 2);
}

@("SortedTimes: the records from the one in doubt on are to be merged anew once its time is another; none else")
unittest
{
    static immutable long[] before = [30, 40, 20, 900, 910], later = [30, 40, 20, 100, 110, 50];
    auto sorted = timesOf(before);
    sorted.decided = 3;
    const times = SortedTimes(sorted);
    assert(times.keptOf(timesOf(before), 5) == 5, "the same time");
    assert(times.keptOf(timesOf(later), 5) == 3, "another");
    assert(times.keptOf(timesOf(later), 3) == 3, "not of the order");
    assert(SortedTimes(timesOf(before)).keptOf(timesOf(later), 5) == 5, "none in doubt");
    assert(SortedTimes.init.keptOf(timesOf(later), 5) == 5);
}

@("mergeIntoTail: records of the order whose times changed are taken out of it and merged anew, in both indexes")
unittest
{
    import std.format : format;
    import std.random : Random, uniform;

    auto rnd = Random(8);
    size_t takenOut;
    foreach (round; 0 .. 300)
    {
        // The records from `kept` on were sorted a day later than they are
        enum long day = 1000;
        const n = uniform(3, 60, rnd);
        const length = uniform(2, n, rnd), kept = uniform(0, length, rnd);
        long[] times;
        foreach (i; 0 .. n)
            times ~= i != kept && uniform(0, 6, rnd) == 0 ? 0 : 100 + i + uniform(-9, 10, rnd);
        auto before = times[0 .. length].dup;
        foreach (ref time; before[kept .. $])
            time = time ? time + day : 0;
        const filtered = uniform(0, 2, rnd) == 1;
        const filterMod = uniform(1, 4, rnd), searchMod = uniform(1, 4, rnd);
        bool inFilter(size_t record) => record % filterMod == 0;
        bool inSearch(size_t record) => record % searchMod == 0;

        ViewIndexes views, expected;
        sortedViews(before, length, filtered, &inFilter, &inSearch, views);
        if (!views.sorted)
            continue;
        MergedTail tail;
        assert(mergeIntoTail(timesOf(times), views, kept, () => false,
            (size_t from, size_t to, ref BigBuffer!uint filterRecords, ref BigBuffer!uint searchRecords) {
                foreach (record; from .. to)
                {
                    if (inFilter(record))
                        filterRecords.append(cast(uint) record);
                    if ((!filtered || inFilter(record)) && inSearch(record))
                        searchRecords.append(cast(uint) record);
                }
                return true;
            }, tail));
        assert(views.replaceOrderTail(tail.rank, tail.order, tail.filter, tail.search, tail.times));
        sortedViews(times, n, filtered, &inFilter, &inSearch, expected);
        assert(viewRows(views, n) == viewRows(expected, n), format("round %s, %s of %s kept, %s in all: %s, not %s",
            round, kept, length, n, viewRows(views, n), viewRows(expected, n)));
        ++takenOut;
    }
    assert(takenOut > 100);
}

@("mergeIntoTail: the views of an order grown by records that go back in time are those sorted from scratch")
unittest
{
    import std.format : format;
    import std.random : Random, uniform;

    auto rnd = Random(21);
    foreach (round; 0 .. 150)
    {
        const n = uniform(2, 80, rnd);
        long[] times;
        long clock = 100;
        foreach (i; 0 .. n)
        {
            clock += uniform(0, 4, rnd);
            times ~= uniform(0, 6, rnd) == 0 ? 0 : clock + uniform(-6, 7, rnd);
        }
        const length = uniform(1, n, rnd);
        const filtered = uniform(0, 2, rnd) == 1;
        const filterMod = uniform(1, 4, rnd), searchMod = uniform(1, 4, rnd);
        bool inFilter(size_t record) => record % filterMod == 0;
        bool inSearch(size_t record) => record % searchMod == 1 || searchMod == 1;

        ViewIndexes views;
        sortedViews(times, length, filtered, &inFilter, &inSearch, views);
        if (!views.sorted)
            continue; // in order: nothing sorted
        const head = inOrderEnd(timesOf(times), views.order);
        if (head > length)
        {
            RecordSpan[1] span = [RecordSpan(cast(uint) length, cast(uint) head)];
            OrderTailPlan plan;
            assert(views.order.planTail(length, span[], plan));
            views.appendOrderTail(plan);
            // The filter and the search of the pass go over the ranks appended
            foreach (rank; length .. head)
            {
                const record = views.order.recordAt(rank);
                if (filtered && inFilter(record))
                    assert(views.appendMain([cast(uint) rank]));
                if ((!filtered || inFilter(record)) && inSearch(record))
                    assert(views.appendSearch([cast(uint) rank]));
            }
        }
        if (head < n)
        {
            MergedTail tail;
            const merged = mergeIntoTail(timesOf(times), views, views.order.length, () => false,
                (size_t from, size_t to, ref BigBuffer!uint filterRecords, ref BigBuffer!uint searchRecords) {
                    foreach (record; from .. to)
                    {
                        if (inFilter(record))
                            filterRecords.append(cast(uint) record);
                        if ((!filtered || inFilter(record)) && inSearch(record))
                            searchRecords.append(cast(uint) record);
                    }
                    return true;
                }, tail);
            assert(merged);
            assert(views.replaceOrderTail(tail.rank, tail.order, tail.filter, tail.search, tail.times));
        }
        ViewIndexes expected;
        sortedViews(times, n, filtered, &inFilter, &inSearch, expected);
        assert(viewRows(views, n) == viewRows(expected, n), format("round %s, %s of %s: %s, not %s", round, length,
            n, viewRows(views, n), viewRows(expected, n)));
    }
}

@("mergeIntoTail: a cancel told after the matches stops it amid the tail of the indexes, not at its end")
unittest
{
    // 200 000 records, every one in the search; the last 10 go back to the start: the tail is the whole order
    enum records = 200_000, back = 10;
    auto times = new long[records + back];
    foreach (i; 0 .. records)
        times[i] = 1000 + i;
    foreach (i; 0 .. back)
        times[records + i] = 1 + i;
    ViewIndexes views;
    sortedViews(times, records, false, (size_t) => true, (size_t) => true, views);
    // Sorted already: a record swapped to make the order not the identity
    if (!views.sorted)
    {
        times[0] = 1000 + records;
        sortedViews(times, records, false, (size_t) => true, (size_t) => true, views);
    }
    assert(views.sorted && views.searchLength == records);

    bool matched;
    size_t asked; // after the matches
    MergedTail tail;
    const merged = mergeIntoTail(timesOf(times), views, views.order.length, () => matched && ++asked > 1,
        (size_t from, size_t to, ref BigBuffer!uint filterRecords, ref BigBuffer!uint searchRecords) {
            foreach (record; from .. to)
                searchRecords.append(cast(uint) record);
            matched = true;
            return true;
        }, tail);
    assert(!merged, "stopped after the matches");
}
