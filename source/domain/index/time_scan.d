//! The times of records folded in parallel (utils/parallel_scan), without decoding them
//! (Records.timeOf): foldTimes, and on it foldTimeBlocks, the blocks of the time summary of a
//! log (domain/index/time_summary) delivered in order, the stage of the index that builds
//! the summary on request (domain/log_index), and the reads by time of the record sets. It
//! reads the records through Records only, from the threads of the pool, so the caller keeps
//! them open until it returns.
module domain.index.time_scan;

import domain.index.match_scan : ScanProgress;
import domain.index.record_store : Records;
import domain.index.time_summary : TimeBlock;

import std.parallelism : TaskPool;

//! @brief Folds the times of the records of the positions [from, to) in parallel blocks of
//! `blockLength`, each block into an accumulator of its own (A.init), merged block by block in
//! order: foldRecords (domain/index/record_fold) by time alone, the records not decoded
//! (Records.timeOf). A record without a time is skipped. A block gives up at its next check
//! when `cancelled()` is true or the records are lost, closing or asked for (Records.givesUp): the fold
//! stops then, and no block is merged from then on (nor one read in a lost file as zeros).
//! @param recordAt - the record of a position; called from many threads at once
//! @param fold - `fold(acc, record, ns)`: the record `record` has the time `ns`; from many
//!   threads at once, for the records of a block in order
//! @param cancelled - called from many threads at once; once true, it stays true
//! @param merge - on the calling thread, the accumulator of the positions before `done` not
//!   merged yet; false stops the fold
//! @param pool - the threads the blocks run on; null: the shared task pool
//! @param progress - counts the positions of the blocks folded; null: none
//! @return false if the fold stopped before `to`
bool foldTimes(A)(Records records, size_t from, size_t to, size_t blockLength,
    scope size_t delegate(size_t position) recordAt, scope void delegate(ref A acc, size_t record, long ns) fold,
    scope bool delegate() cancelled, scope bool delegate(size_t done, ref A acc) merge, TaskPool pool = null,
    ScanProgress progress = null)
{
    import domain.index.match_scan : stopCheckRecords;
    import utils.parallel_scan : parallelFold, ScanStop;

    assert(from <= to);
    return parallelFold!A(to - from, blockLength,
        (size_t lo, size_t hi, ScanStop stop) {
            A acc;
            foreach (position; from + lo .. from + hi)
            {
                // A stop: this block is never merged (givesUp is checked again before)
                if ((position - from - lo) % stopCheckRecords == 0 && (records.givesUp(cancelled) || stop()))
                    return acc;
                const record = recordAt(position);
                long ns;
                if (records.timeOf(record, ns))
                    fold(acc, record, ns);
            }
            if (progress !is null)
                progress.add(hi - lo);
            return acc;
        },
        (size_t done, ref A acc) => !records.givesUp(cancelled) && merge(from + done, acc), pool);
}

//! @brief Folds the records [from, to), a whole number of blocks of `blockLength`, into a
//! TimeBlock each, delivered block by block in order (foldTimes)
//! @param deliver - on the calling thread, the block of the next records; false stops the fold
//! @return false if the fold stopped before `to`
bool foldTimeBlocks(Records records, size_t from, size_t to, size_t blockLength, scope bool delegate() cancelled,
    scope bool delegate(ref const TimeBlock block) deliver, TaskPool pool = null)
{
    assert(from <= to && from % blockLength == 0 && (to - from) % blockLength == 0, "whole blocks");
    return foldTimes!TimeBlock(records, from, to, blockLength, (size_t record) => record,
        (ref TimeBlock block, size_t, long ns) { block.add(ns); }, cancelled,
        (size_t, ref TimeBlock block) => deliver(block), pool);
}

version (unittest)
{
    import domain.index.test_store : summarizeTimes, TestSource;
    import domain.index.time_summary : TimeSummaryOptions;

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
}

@("foldTimeBlocks: a block of each blockLength records, of the times of its records, in order")
unittest
{
    import domain.index.test_store : storeOf;
    import formats.can.candump : CandumpFormat;

    auto store = storeOf(new TestSource(canLines([5, 3, noTime, 7, 8, 9, 10])), new CandumpFormat(),
        TimeSummaryOptions(2));
    TimeBlock[] blocks;
    assert(foldTimeBlocks(store.records, 2, 6, 2, () => false, (ref const TimeBlock b) {
            blocks ~= b;
            return true;
        }));
    assert(blocks.length == 2);
    assert(blocks[0].timed == 1 && blocks[0].first == 7 * second, "a record of no time left out");
    assert(blocks[1].min == 8 * second && blocks[1].max == 9 * second && blocks[1].ordered);
}

@("foldTimeBlocks: a fold cancelled, or of records lost, delivers nothing more and stops")
unittest
{
    import domain.index.test_store : storeOf;
    import formats.can.candump : CandumpFormat;

    auto source = new TestSource(canLines([1, 2, 3, 4]));
    auto store = storeOf(source, new CandumpFormat(), TimeSummaryOptions(2));
    size_t delivered;
    assert(!foldTimeBlocks(store.records, 0, 4, 2, () => true, (ref const TimeBlock b) {
            ++delivered;
            return true;
        }));
    assert(delivered == 0, "cancelled");
    source.lose();
    assert(!foldTimeBlocks(store.records, 0, 4, 2, () => false, (ref const TimeBlock b) {
            ++delivered;
            return true;
        }));
    assert(delivered == 0, "a lost file: its zeros are no time");
    assert(!foldTimeBlocks(storeOf(new TestSource(canLines([1, 2, 3, 4])), new CandumpFormat(),
            TimeSummaryOptions(2)).records, 0, 4, 2, () => false, (ref const TimeBlock b) => false),
        "deliver stops it");
}

@("foldTimes: the times of the records of positions, in blocks merged in order; records of no time left out")
unittest
{
    import domain.index.match_scan : ScanProgress;
    import domain.index.test_store : storeOf;
    import formats.can.candump : CandumpFormat;
    import std.typecons : Tuple;

    alias Timed = Tuple!(size_t, "record", long, "ns");
    auto store = storeOf(new TestSource(canLines([5, 3, noTime, 7, 8, 9, 10])), new CandumpFormat());
    const records = [6, 4, 2, 1]; // positions mapped to any records
    auto progress = new ScanProgress;
    Timed[] all;
    size_t[] dones;
    assert(foldTimes!(Timed[])(store.records, 0, records.length, 3, (size_t p) => cast(size_t) records[p],
        (ref Timed[] acc, size_t record, long ns) { acc ~= Timed(record, ns); }, () => false,
        (size_t done, ref Timed[] acc) {
            all ~= acc;
            dones ~= done;
            return true;
        }, null, progress));
    assert(all == [Timed(6, 10 * second), Timed(4, 8 * second), Timed(1, 3 * second)], "record 2 has no time");
    assert(dones == [3, 4], "blocks of 3 positions, merged in order");
    assert(progress.positions == 4);
}

@("foldTimes: cancelled or of records lost, nothing more merged")
unittest
{
    import domain.index.test_store : storeOf;
    import formats.can.candump : CandumpFormat;

    auto source = new TestSource(canLines([1, 2, 3, 4]));
    auto store = storeOf(source, new CandumpFormat());
    size_t merged;
    bool count(size_t, ref int)
    {
        ++merged;
        return true;
    }

    assert(!foldTimes!int(store.records, 0, 4, 2, (size_t p) => p, (ref int, size_t, long) {}, () => true, &count));
    source.lose();
    assert(!foldTimes!int(store.records, 0, 4, 2, (size_t p) => p, (ref int, size_t, long) {}, () => false, &count));
    assert(merged == 0);
}

@("summarizeTimes: the summary of a store, its full blocks read through Records")
unittest
{
    import domain.index.test_store : storeOf;
    import formats.can.candump : CandumpFormat;

    auto store = storeOf(new TestSource(canLines([5, 3, noTime, 7, 8])), new CandumpFormat(), TimeSummaryOptions(2));
    assert(store.records.timeBlocks.exists && store.records.timeBlocks.length == 0, "none built yet");
    assert(store.timesBehind);
    summarizeTimes(store);
    assert(!store.timesBehind && store.timesCovered == 4);
    const blocks = store.records.timeBlocks;
    assert(blocks.length == 2 && blocks[0].min == 3 * second && blocks[1].first == 7 * second);
}
