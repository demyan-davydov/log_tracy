//! Measures the time summary of the records (docs/backlog.md, «Сводка времени: что осталось»): the
//! cost of the pass that builds it by the size of its block (TimeSummaryOptions.blockLength), and
//! what a search of a span of time costs over it: the runs TimeSearch.crossing leaves to scan, their
//! records, the scan of them as mcp/time_range.SpanScan does it (one foldRecords a run, in turn), by
//! the gap that merges close runs (mergeGap). The log is its own, a candump file of RUNS runs
//! of RUN_LENGTH records, the time of each run from 0 again (a time since the start of a program run
//! several times: the span is in every run, the worst case of a scan by runs), written once into
//! the temp folder; the log argument of `bench` is not read. One case a process, the best of 3,
//! GC.collect before each; what it found on its line "answer:", which `bench` checks is the same on
//! both sides.
//!
//! node scripts/build.mjs bench --bench time-summary --against <rev> <log> <case> [blockLength] [mergeGap] [threads]
//!
//! Cases: build (the pass of the summary), search (crossing and the scan of its runs), scan-all (the
//! scan of every record, with no summary: what the search is to beat). blockLength: 4096 by default
//! (the options' own), mergeGap: 16384 (scanBlockLength), the threads of the pool: all but one.
import core.time : MonoTime;
import std.conv : to;
import std.parallelism : TaskPool, totalCPUs;
import std.algorithm.iteration : map, sum;
import std.stdio : writefln;

import domain.index.match_scan : scanBlockLength;
import domain.index.record_fold : foldRecords;
import domain.index.record_store : RecordStore, Records;
import domain.index.time_scan : foldTimeBlocks;
import domain.index.time_summary : TimeBlock, TimeSummaryOptions;
import domain.time_search : RecordRun, TimeSearch;
import formats.can.candump : CandumpFormat;
import log_core.byte_source : FileSource;
import log_core.log_message : LogMessage;
import mcp.time_range : SpanFound;
import mcp.time_text : timeColumnOf;

enum size_t runs = 8; // the runs of the log
enum size_t runLength = 1_000_000; // records of a run, a second each
enum long spanFrom = 400_000, spanTo = 409_999; // seconds in every run: 1% of it

// The log, written once: `runs` runs of `runLength` lines, the second of a line its place in its run
string logPath()
{
    import std.file : exists, tempDir;
    import std.path : buildPath;
    import std.stdio : File;

    const path = buildPath(tempDir(), "log_tracy_bench_time_summary.can");
    if (path.exists)
        return path;
    const partial = path ~ ".part";
    auto file = File(partial, "wb");
    char[] text;
    foreach (run; 0 .. runs)
    {
        foreach (second; 0 .. runLength)
        {
            text.length = 0;
            text ~= '(';
            text ~= (1_700_000_000 + second).to!string;
            text ~= ".000000) can0 123#00\n";
            file.rawWrite(text);
        }
    }
    file.close();
    import std.file : rename;

    rename(partial, path);
    return path;
}

// The pass of the summary, as the stage of the index runs it (domain/log_index)
size_t[2] summarize(RecordStore store, TaskPool pool)
{
    const range = store.timesToBuild;
    foldTimeBlocks(store.records, range[0], range[1], store.timeBlockLength, () => false,
        (ref const TimeBlock block) => store.appendTimeBlock(block), pool);
    return range;
}

RecordStore load(string path, size_t blockLength)
{
    auto source = new FileSource(path);
    auto store = new RecordStore(source, new CandumpFormat(), TimeSummaryOptions(blockLength));
    for (;;)
    {
        const bunch = store.findRecords(store.data, true);
        if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
            break;
        store.append(bunch);
    }
    return store;
}

void main(string[] args)
{
    import core.memory : GC;

    const kase = args.length > 2 ? args[2] : "search";
    const blockLength = args.length > 3 ? args[3].to!size_t : TimeSummaryOptions.init.blockLength;
    const mergeGap = args.length > 4 ? args[4].to!size_t : scanBlockLength;
    const threads = args.length > 5 ? args[5].to!size_t : totalCPUs - 1;
    const path = logPath();
    auto pool = new TaskPool(threads);
    scope (exit)
        pool.finish(true);

    long least = long.max;
    string answer, scanned;
    foreach (_; 0 .. 3)
    {
        auto store = load(path, blockLength);
        GC.collect();
        MonoTime at = MonoTime.currTime;
        final switch (kase)
        {
        case "build":
            const range = summarize(store, pool);
            answer = "blocks " ~ ((range[1] - range[0]) / blockLength).to!string;
            break;
        case "search":
        case "scan-all":
            summarize(store, pool); // the pass: timed by "build" alone
            at = MonoTime.currTime;
            const records = store.records;
            const column = timeColumnOf(records.columns, null, 1);
            const search = TimeSearch(records, column);
            const long[2] spanNs = [spanFrom * 1_000_000_000 + 1_700_000_000L * 1_000_000_000,
                spanTo * 1_000_000_000 + 1_700_000_000L * 1_000_000_000];
            const toScan = kase == "search" ? search.crossing(spanNs[0], spanNs[1], mergeGap)
                : [RecordRun(0, records.length)];
            const found = scan(records, column, toScan, spanNs, pool);
            answer = found.count.to!string ~ " in the span";
            scanned = toScan.length.to!string ~ " runs, " ~ toScan.map!(r => r.end - r.begin).sum.to!string ~ " records";
            break;
        }
        const ms = (MonoTime.currTime - at).total!"msecs";
        if (ms < least)
            least = ms;
    }
    writefln("%s, block %s, gap %s, %s threads: %s ms", kase, blockLength, mergeGap, threads, least);
    if (scanned.length)
        writefln("  scanned: %s", scanned);
    writefln("  answer: %s", answer);
}

// SpanFound over `runs` of `records`, one foldRecords a run, as mcp/time_range.SpanScan does
SpanFound scan(Records records, TimeColumnT column, const(RecordRun)[] runs, const long[2] span, TaskPool pool)
{
    SpanFound all;
    foreach (run; runs)
    {
        foldRecords!SpanFound(records, run.begin, run.end, (size_t p) => p,
            (ref SpanFound acc, size_t record, ref const(LogMessage!wchar) msg) {
                long time;
                if (column.timeOf(msg, time))
                    acc.add(record, time >= span[0] && time <= span[1]);
            },
            () => false,
            (size_t done, ref SpanFound block) {
                all.merge(block);
                return true;
            }, pool);
    }
    return all;
}

import domain.time_column : TimeColumn;

alias TimeColumnT = TimeColumn;
