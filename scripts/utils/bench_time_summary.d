//! Measures the pass that builds the time summary of the records (docs/backlog.md, «Сводка времени:
//! что осталось») by the size of its block (TimeSummaryOptions.blockLength). The log is its own, a
//! candump file of RUNS runs of RUN_LENGTH records, the time of each run from 0 again (a time since
//! the start of a program run several times), written once into the temp folder; the log argument
//! of `bench` is not read. The best of 3, GC.collect before each; what it built on its line
//! "answer:", which `bench` checks is the same on both sides. (The search of a span over the
//! summary it measured too went with the tool time_range.)
//!
//! node scripts/build.mjs bench --bench time-summary --against <rev> <log> [build] [blockLength] [threads]
//!
//! blockLength: 4096 by default (the options' own), the threads of the pool: all but one.
import core.time : MonoTime;
import std.conv : to;
import std.parallelism : TaskPool, totalCPUs;
import std.stdio : writefln;

import domain.index.record_store : RecordStore;
import domain.index.time_scan : foldTimeBlocks;
import domain.index.time_summary : TimeBlock, TimeSummaryOptions;
import formats.can.candump : CandumpFormat;
import log_core.byte_source : FileSource;

enum size_t runs = 8; // the runs of the log
enum size_t runLength = 1_000_000; // records of a run, a second each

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

    const kase = args.length > 2 ? args[2] : "build";
    if (kase != "build")
        throw new Exception("the one case is build (search and scan-all went with the tool time_range)");
    const blockLength = args.length > 3 ? args[3].to!size_t : TimeSummaryOptions.init.blockLength;
    const threads = args.length > 4 ? args[4].to!size_t : totalCPUs - 1;
    const path = logPath();
    auto pool = new TaskPool(threads);
    scope (exit)
        pool.finish(true);

    long least = long.max;
    string answer;
    foreach (_; 0 .. 3)
    {
        auto store = load(path, blockLength);
        GC.collect();
        const at = MonoTime.currTime;
        const range = summarize(store, pool);
        answer = "blocks " ~ ((range[1] - range[0]) / blockLength).to!string;
        const ms = (MonoTime.currTime - at).total!"msecs";
        if (ms < least)
            least = ms;
    }
    writefln("%s, block %s, %s threads: %s ms", kase, blockLength, threads, least);
    writefln("  answer: %s", answer);
}
