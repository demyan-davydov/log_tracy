//! foldTimeBlocks: the blocks of the time summary of a log (domain/index/time_summary) folded
//! from the times of their records in parallel (utils/parallel_scan) and delivered in order:
//! the stage of the index that builds the summary on request (domain/log_index). It reads
//! the records through Records only (Records.timeOf: no decoding), from the threads of the
//! pool, so the caller keeps them open until it returns.
module domain.index.time_scan;

import domain.index.record_store : Records;
import domain.index.time_summary : TimeBlock;

import std.parallelism : TaskPool;

//! @brief Folds the records [from, to), a whole number of blocks of `blockLength`, into a
//! TimeBlock each, delivered block by block in order. A block gives up at its next check when
//! `cancelled()` is true or the records are lost or closing (Records.givesUp): the fold stops
//! then, and no block is delivered from then on (nor one read in a lost file as zeros).
//! @param cancelled - called from many threads at once; once true, it stays true
//! @param deliver - on the calling thread, the block of the next records; false stops the fold
//! @param pool - the threads the blocks run on; null: the shared task pool
//! @return false if the fold stopped before `to`
bool foldTimeBlocks(Records records, size_t from, size_t to, size_t blockLength, scope bool delegate() cancelled,
    scope bool delegate(ref const TimeBlock block) deliver, TaskPool pool = null)
{
    import domain.index.match_scan : stopCheckRecords;
    import utils.parallel_scan : parallelFold, ScanStop;

    assert(from <= to && from % blockLength == 0 && (to - from) % blockLength == 0, "whole blocks");
    return parallelFold!TimeBlock(to - from, blockLength,
        (size_t lo, size_t hi, ScanStop stop) {
            TimeBlock block;
            foreach (record; from + lo .. from + hi)
            {
                // A stop: this block is never delivered (givesUp is checked again before)
                if ((record - from - lo) % stopCheckRecords == 0 && (records.givesUp(cancelled) || stop()))
                    return block;
                long ns;
                if (records.timeOf(record, ns))
                    block.add(ns);
            }
            return block;
        },
        (size_t done, ref TimeBlock block) => !records.givesUp(cancelled) && deliver(block), pool);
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
