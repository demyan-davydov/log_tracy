//! Measures the sort of a log by time (domain/index/time_sort, docs/handover-time-sort.md): the order of its
//! records built over the time summary and the times read from the file, its runs and spans, the peak of the
//! memory taken while it is built (sampled at each check of the cancel), then what reads it: the rank of a
//! row to its record in a row (the rows of a table), a record to its rank, and the index of a filter of
//! every `every`-th record made one of ranks and back. The best of 3 (`--rounds`), GC.collect before each;
//! what it built on its line "answer:". Logs of the orders: `gen-log --time-order` (jitter, jumps, shuffled).
//!
//! node scripts/build.mjs bench --bench time-sort --against <rev> <log> [every]
//!
//! A ref without domain/index/time_sort (master before the feature) has nothing to measure: against a
//! commit of the branch time-sort or later.
import core.memory : GC;
import core.time : MonoTime;
import std.conv : to;
import std.getopt : getopt;
import std.parallelism : TaskPool, totalCPUs;
import std.stdio : writefln;

import domain.index.block_loop : ScanProgress;
import domain.index.record_order : RecordOrder;
import domain.index.record_store : Records, RecordStore;
import domain.index.time_scan : foldTimeBlocks;
import domain.index.time_sort : sortByTime, TimesOfRecords, TimeSortEnd;
import domain.index.time_summary : TimeBlock, TimeSummaryOptions;
import formats.registry : detectFormat;
import log_core.byte_source : FileSource;
import utils.sorted_numbers : SortedNumbers;

version (OSX)
{
    struct MallocStatistics
    {
        uint blocksInUse;
        size_t sizeInUse, maxSizeInUse, sizeAllocated;
    }

    extern (C) void malloc_zone_statistics(void* zone, MallocStatistics* stats) nothrow @nogc;
}
else version (linux)
{
    struct MallInfo2
    {
        size_t arena, ordblks, smblks, hblks, hblkhd, usmblks, fsmblks, uordblks, fordblks, keepcost;
    }

    extern (C) MallInfo2 mallinfo2() nothrow @nogc;
}

// The bytes malloc holds now, of every zone: what the sort takes is not of the GC; 0 where not measured
size_t mallocBytes() nothrow @nogc
{
    version (OSX)
    {
        MallocStatistics stats;
        malloc_zone_statistics(null, &stats);
        return stats.sizeInUse;
    }
    else version (linux)
    {
        const info = mallinfo2();
        return info.uordblks + info.hblkhd;
    }
    else
        return 0;
}

// The records of the log at `path` with the time summary built, as the stage of the index builds it
RecordStore load(string path, TaskPool pool)
{
    auto source = new FileSource(path);
    auto format = detectFormat(path, source.data);
    if (format is null)
        throw new Exception("no format reads " ~ path);
    auto store = new RecordStore(source, format, TimeSummaryOptions.init);
    for (;;)
    {
        const bunch = store.findRecords(store.data, true);
        if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
            break;
        store.append(bunch);
    }
    const range = store.timesToBuild;
    foldTimeBlocks(store.records, range[0], range[1], store.timeBlockLength, () => false,
        (ref const TimeBlock block) => store.appendTimeBlock(block), pool);
    return store;
}

TimesOfRecords timesOf(Records records)
{
    return TimesOfRecords(records.length, records.timeBlocks, (size_t record, out long ns) => records.timeOf(record,
        ns));
}

void main(string[] args)
{
    size_t rounds = 3;
    getopt(args, "rounds", &rounds);
    const path = args[1];
    const every = args.length > 2 ? args[2].to!size_t : 10;
    auto pool = new TaskPool(totalCPUs - 1);
    scope (exit)
        pool.finish(true);
    auto store = load(path, pool);
    const records = store.records;
    const n = records.length;
    writefln("log: %s records, %s blocks of the summary", n, records.timeBlocks.length);

    long[string] best;
    void keep(string name, long value)
    {
        if (name !in best || value < best[name])
            best[name] = value;
    }

    string answer;
    foreach (round; 0 .. rounds)
    {
        GC.collect();
        // The sort timed alone, then again with the memory sampled
        RecordOrder order;
        auto at = MonoTime.currTime;
        auto progress = new ScanProgress;
        long runsMs = -1;
        const end = sortByTime(timesOf(records), size_t.max, () {
            if (runsMs < 0 && progress.positions >= n)
                runsMs = (MonoTime.currTime - at).total!"msecs";
            return false;
        }, progress, order);
        keep("sort", (MonoTime.currTime - at).total!"msecs");
        keep("runs", runsMs < 0 ? (MonoTime.currTime - at).total!"msecs" : runsMs);
        if (end != TimeSortEnd.sorted)
            throw new Exception("the sort ended " ~ end.to!string);

        const before = mallocBytes();
        size_t peak = before;
        {
            RecordOrder sampled;
            sortByTime(timesOf(records), size_t.max, () {
                const now = mallocBytes();
                if (now > peak)
                    peak = now;
                return false;
            }, null, sampled);
            const now = mallocBytes();
            if (now > peak)
                peak = now;
        }
        keep("peak", (peak - before) >> 20);

        // Rank → record in a row, as the rows of a table
        RecordOrder.Cursor cursor;
        size_t sum;
        at = MonoTime.currTime;
        foreach (rank; 0 .. n)
            sum += order.recordAt(rank, cursor);
        keep("row", (MonoTime.currTime - at).total!"nsecs" * 1000 / (n ? n : 1)); // in ns/1000 rows
        // Record → rank, every `every`-th record
        at = MonoTime.currTime;
        for (size_t record = 0; record < n; record += every)
            sum += order.rankOf(cast(uint) record);
        keep("rankOf", (MonoTime.currTime - at).total!"nsecs" * every * 1000 / (n ? n : 1));
        // The index of a filter of every `every`-th record to ranks and back
        SortedNumbers filter, ranks, back;
        for (size_t record = 0; record < n; record += every)
            filter.append(cast(uint) record);
        at = MonoTime.currTime;
        if (!order.ranksOf(filter, ranks))
            throw new Exception("no memory for ranksOf");
        keep("ranksOf", (MonoTime.currTime - at).total!"msecs");
        at = MonoTime.currTime;
        if (!order.recordsOf(ranks, back))
            throw new Exception("no memory for recordsOf");
        keep("recordsOf", (MonoTime.currTime - at).total!"msecs");
        assert(back.length == filter.length);
        answer = "spans " ~ order.spans.to!string ~ ", identity " ~ order.isIdentity.to!string ~ ", sum "
            ~ sum.to!string;
        if (round == 0)
            writefln("order: %s spans, %s MB", order.spans, order.reservedBytes >> 20);
    }
    writefln("sort: %s ms", best["sort"]);
    writefln("  runs: %s ms", best["runs"]);
    writefln("  peak of malloc: %s MB", best["peak"]);
    writefln("read: rank to record in a row %s.%03s ns/row", best["row"] / 1000, best["row"] % 1000);
    writefln("  record to rank, every %s-th: %s.%03s ns/row", every, best["rankOf"] / 1000, best["rankOf"] % 1000);
    writefln("translate a filter of every %s-th record: to ranks %s ms", every, best["ranksOf"]);
    writefln("  back to records: %s ms", best["recordsOf"]);
    writefln("  answer: %s", answer);
}
