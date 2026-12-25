//! Measures how long the indexes of a log take to build: the offset index, then
//! a filter and a search with the given query over it, each a few rounds.
//!
//! ldc2 -O3 -release -enable-inlining -i -preview=in -preview=dip1000 -preview=dtorfields -Isource -Iengine/source -Iutils/source \
//!     scripts/utils/bench_index.d -of=/tmp/bench_index && /tmp/bench_index <log> [query] [text|regex|like] [ic|cs]
//! (the query is a text that ignores case by default)
//!
//! Options:
//!   --rounds=N     filters and searches of each kind (3); with many, the summary
//!                  shows whether the later ones are slower than the first
//!   --threads=N    worker threads of the task pool (by default the cores - 1)
//!   --generate=N   first writes to <log> N short lines, all of them "a" and a
//!                  number: decoding is cheap there, so the cost of collecting
//!                  the matches shows most
//!   --search-only  no filter rounds
//!   --view-filter=Q the searches run over the main view filtered by the text Q (ignoring
//!                  case), the cost of reading a filtered view's rows in a scan
//!   --regex=R      one more chip, a regular expression ignoring case; repeated for
//!                  more: a record matching none tries each chip in turn
//!   --fold=G       only on an older tree that has mcp/counts (gone with count_by):
//!                  a count of an AI agent over the whole log first, a few
//!                  rounds on a pool of half the cores: G is a column id (count_by) or
//!                  "templates" (top_messages); with the groups counted and the memory
//!   --agent-fold=G the filters and searches run while that count runs again and again on
//!                  its pool: how much an agent slows the window down
//!   --agent-priority=low  the pool of the agent at the lowest priority of its threads
//!
//! A sign that collecting the matches costs (docs/stories/parallel-indexing.md):
//! on --generate lines, a query every record matches ("a") is slower than one
//! nothing matches ("zzz"), gets slower round after round, or scales worse
//! with --threads.
//!
//! `node scripts/build.mjs bench` reads what this prints (scripts/utils/bench.mjs, parseMetrics):
//! a measure is a number with its unit (ms, ns/row, MB), named by its line up to the colon
//! and its part between commas, semicolons and brackets; an indented line belongs to the
//! unindented one above it. A number printed without its unit drops out of the comparison.
module bench_index;

import core.memory : GC;
import core.thread : Thread;
import core.time : msecs, MonoTime;
import std.algorithm : map, sort, sum;
import std.array : array;
import std.getopt : getopt;
import std.stdio : writefln;

import domain.anchors : Anchors;
import domain.document : Document, OperationFinished;
import domain.log_index : LogIndex;
import formats.registry : detectFormat;
import log_core.byte_source : FileSource;
import log_core.search_filter : SearchChip, SearchFilter;
import utils.event_bus.event_bus_async : EventBusAsync;

// A chip of the kind named "text", "regex" or "like". An older tree tells a regex by a flag and has no like chips
SearchChip chipOf(string text, string kind, bool ignoreCase)
{
    import std.conv : to;
    import std.exception : enforce;

    auto chip = SearchChip(text);
    chip.ignoreCase = ignoreCase;
    static if (__traits(hasMember, SearchChip, "kind"))
        chip.kind = kind.to!(typeof(chip.kind));
    else
    {
        enforce(kind == "text" || kind == "regex", "this tree has no chips of the kind " ~ kind);
        chip.isRegex = kind == "regex";
    }
    return chip;
}

void main(string[] args)
{
    size_t rounds = 3, generate = 0;
    uint threads = 0;
    bool searchOnly = false;
    string[] moreRegexes;
    string fold, agentFold, agentPriority, viewFilter;
    getopt(args, "rounds", &rounds, "threads", &threads, "generate", &generate,
        "search-only", &searchOnly, "regex", &moreRegexes, "fold", &fold, "agent-fold", &agentFold,
        "agent-priority", &agentPriority, "view-filter", &viewFilter);

    const path = args[1];
    const text = args.length > 2 ? args[2] : "error";
    const kind = args.length > 3 ? args[3] : "text";
    const ignoreCase = !(args.length > 4 && args[4] == "cs");

    if (threads > 0)
    {
        import std.parallelism : defaultPoolThreads;

        defaultPoolThreads = threads; // before the pool is first used
    }
    if (generate > 0)
        writeShortLines(path, generate);

    auto source = new FileSource(path);
    auto format = detectFormat(path, source.data);
    auto events = new EventBusAsync();
    // The file measures the working tree and the ref it is compared with
    // (build.mjs bench): an index built by passes (runPass), or by an
    // operation per index before that
    enum byPasses = __traits(hasMember, LogIndex, "runPass");
    size_t ended; // the passes or the operations that ended
    static if (byPasses)
    {
        import domain.log_index : PassFinished;

        events.subscribe((const PassFinished e) { ++ended; });
    }
    else
        events.subscribe((const OperationFinished e) { ++ended; });

    void waitEnd()
    {
        const before = ended;
        while (ended == before)
        {
            events.dispatch();
            Thread.sleep(1.msecs);
        }
    }

    auto start = MonoTime.currTime;
    auto index = LogIndex(source, format, events);
    waitEnd();

    void buildFilter(SearchFilter filter)
    {
        static if (byPasses)
        {
            index.setViewFilter(filter, Anchors.init);
            index.runPass();
        }
        else
            index.runBuildFilterIndex(filter, Anchors.init);
        waitEnd();
    }

    void buildSearch(SearchFilter filter)
    {
        static if (byPasses)
        {
            index.setSearchFilter(filter, Anchors.init);
            index.runPass();
        }
        else
            index.runBuildSearchIndex(filter, Anchors.init);
        waitEnd();
    }

    writefln("offsets: %s records in %.1f ms", index.messageCount, msSince(start));
    // The time summary: the pass of the load builds it, or a pass of its own after it (a tree with wantTimes)
    static if (__traits(hasMember, LogIndex, "wantTimes"))
    {
        index.wantTimes();
        if (index.runPass())
            waitEnd();
    }
    writefln("offsets and time summary: %s blocks in %.1f ms", index.leaseRecords.records.timeBlocks.length,
        msSince(start));

    static if (!hasCounts)
        if (fold.length || agentFold.length)
            writefln("fold: not measured: this tree has no mcp/counts (count_by is gone; the groupBy of a program: "
                ~ "scripts/utils/script-passes.mjs)");
    static if (hasCounts)
    {
        import core.atomic : atomicLoad, atomicOp, atomicStore;
        import std.parallelism : TaskPool, totalCPUs;

        auto agentPool = new TaskPool(totalCPUs / 2 > 0 ? totalCPUs / 2 : 1);
        agentPool.isDaemon = true;
        if (agentPriority == "low")
            agentPool.priority = Thread.PRIORITY_MIN;
        auto lease = index.leaseRecords();
        if (fold.length)
        {
            double[] foldTimes;
            foreach (round; 0 .. rounds)
            {
                start = MonoTime.currTime;
                const groups = countAll(lease.records, format.columns, fold, agentPool, () => false);
                foldTimes ~= msSince(start);
                writefln("fold %s: %s groups in %.1f ms, max RSS %s MB", fold, groups, foldTimes[$ - 1], maxRssMb);
            }
            summarize("fold", foldTimes);
        }
        shared bool stopAgent;
        shared size_t agentFolds;
        Thread agent;
        if (agentFold.length)
        {
            agent = new Thread({
                while (!atomicLoad(stopAgent))
                {
                    countAll(lease.records, format.columns, agentFold, agentPool, () => atomicLoad(stopAgent));
                    atomicOp!"+="(agentFolds, 1);
                }
            });
            agent.start();
            writefln("an agent counts by %s meanwhile (priority %s)", agentFold, agentPriority.length ? agentPriority
                : "normal");
        }
        scope (exit)
        {
            if (agent !is null)
            {
                atomicStore(stopAgent, true);
                agent.join();
                writefln("agent folds done meanwhile: %s", atomicLoad(agentFolds));
            }
            destroy(lease);
        }
    }

    auto chips = [chipOf(text, kind, ignoreCase)];
    foreach (more; moreRegexes)
        chips ~= chipOf(more, "regex", true);
    auto filter = SearchFilter.fromChips(chips);
    double[] times;

    // The memory the rows of the views take: told by the index, or a chunk of 256 KB (64K rows) per
    // index started where the index can't tell (each holds 4 bytes a row in chunks of 64K)
    double rowsMb()
    {
        static if (__traits(hasMember, LogIndex, "viewRowsBytes"))
            const bytes = index.viewRowsBytes;
        else
        {
            static size_t chunks(size_t rows) { return (rows + 65_535) / 65_536; }
            const counts = index.viewCounts;
            const bytes = (chunks(counts.filtered ? counts.shown : 0) + chunks(counts.found))
                * 65_536 * uint.sizeof;
        }
        return bytes / (1024.0 * 1024.0);
    }

    // The memory the first round's rows took, the index empty before it: of the rows, and of the process
    // (NaN: not told; after the filter rounds the allocator reuses what they freed, so a search's says nothing)
    void tellMemory(string what, double rowsBefore, double footprintBefore = double.nan)
    {
        writefln("%s memory: rows %.2f MB", what, rowsMb - rowsBefore);
        import std.math : isNaN;

        const taken = footprintMb - footprintBefore;
        if (!taken.isNaN)
            writefln("%s memory: process %.2f MB", what, taken);
    }

    if (!searchOnly)
    {
        foreach (round; 0 .. rounds)
        {
            const rowsBefore = rowsMb, before = footprintMb;
            start = MonoTime.currTime;
            buildFilter(filter);
            times ~= msSince(start);
            writefln("filter: %s shown in %.1f ms", index.mainViewItemsCount, times[$ - 1]);
            if (round == 0)
                tellMemory("filter", rowsBefore, before);
        }
        summarize("filter", times);
        buildFilter(null);
    }

    if (viewFilter.length)
    {
        const viewIgnoresCase = true;
        buildFilter(SearchFilter.fromChips([chipOf(viewFilter, "text", viewIgnoresCase)]));
        writefln("view filter %s: %s shown", viewFilter, index.mainViewItemsCount);
    }

    times = null;
    foreach (round; 0 .. rounds)
    {
        const rowsBefore = rowsMb;
        start = MonoTime.currTime;
        buildSearch(filter);
        times ~= msSince(start);
        writefln("search: %s found in %.1f ms", index.searchViewItemsCount, times[$ - 1]);
        if (round == 0)
            tellMemory("search", rowsBefore);
    }
    summarize("search", times);
}

//! The memory of the process as Activity Monitor shows it (macOS phys_footprint), NaN elsewhere
double footprintMb()
{
    version (OSX)
    {
        enum taskVmInfo = 22, physFootprint = 18; // task_vm_info as 64-bit words: [18] phys_footprint
        ulong[64] info;
        uint count = info.sizeof / 4;
        if (task_info(mach_task_self(), taskVmInfo, cast(int*) info.ptr, &count) == 0)
            return info[physFootprint] / (1024.0 * 1024.0);
    }
    return double.nan;
}

version (OSX)
{
    extern (C) uint mach_task_self();
    extern (C) int task_info(uint task, int flavor, int* info, uint* count);
}

// The counts of an AI agent (mcp/counts, gone with count_by), where the tree measured has them: an older one
enum hasCounts = __traits(compiles, { import mcp.counts : Grouping; });

static if (hasCounts)
{
    import domain.index.record_store : Records;
    import log_core.log_format : ColumnInfo;
    import std.parallelism : TaskPool;

    //! Counts the records of `records` by `groupBy` (a column id, or "templates") on `pool`,
    //! as count_by or top_messages do; returns the groups
    size_t countAll(Records records, const(ColumnInfo)[] columns, string groupBy, TaskPool pool,
        scope bool delegate() cancelled)
    {
        import domain.index.record_fold : foldRecords;
        import log_core.log_message : LogMessage;
        import mcp.counts : CountQuery, Counted, Grouping, maxGroupsDefault;
        import utils.group_table : GroupTable;

        CountQuery query;
        if (groupBy == "templates")
            query.counted = Counted.messages;
        else
            query.groupBy = groupBy;
        const grouping = Grouping.of(columns, query, 1);
        GroupTable all;
        foldRecords!GroupTable(records, 0, records.length, (size_t p) => p,
            (ref GroupTable acc, size_t record, ref const(LogMessage!wchar) msg) { acc.add(grouping.keyOf(msg), record); },
            cancelled, (size_t done, ref GroupTable block) => all.merge(block, maxGroupsDefault), pool);
        return all.length;
    }

    //! The most memory the process has held so far, in megabytes; 0 where it isn't known
    size_t maxRssMb()
    {
        version (Posix)
        {
            return posixMaxRssMb();
        }
        else
            return 0;
    }

    version (Posix) private size_t posixMaxRssMb()
    {
        import core.stdc.config : c_long;
        import core.sys.posix.sys.time : timeval;

        // struct rusage as the systems lay it out (druntime's of macOS lacks the fields)
        static struct Usage
        {
            timeval utime, stime;
            c_long maxrss;
            c_long[13] rest;
        }

        pragma(mangle, "getrusage") static extern (C) int getrusage(int who, Usage* usage) nothrow @nogc;
        Usage usage;
        getrusage(0, &usage); // RUSAGE_SELF
        version (OSX)
            return usage.maxrss / (1024 * 1024); // bytes
        else
            return usage.maxrss / 1024; // kilobytes
    }
}

//! Prints the spread of the times of the rounds, the later ones against the first
//! ones, and what the GC did so far
void summarize(string what, double[] times)
{
    if (times.length < 2)
        return;
    auto sorted = times.dup;
    sort(sorted);
    const third = (times.length + 2) / 3;
    const first = cast(double) times[0 .. third].sum / third;
    const last = cast(double) times[$ - third .. $].sum / third;
    const stats = GC.stats;
    writefln("%s summary: min %.1f ms, median %.1f ms, max %.1f ms; last third / first third: %.2f;"
        ~ " GC: %s collections, %s MB used",
        what, sorted[0], sorted[$ / 2], sorted[$ - 1], last / first,
        GC.profileStats.numCollections, stats.usedSize / (1024 * 1024));
}

//! Milliseconds since `start`, to a tenth: a step of 1 ms is a few percent of a search
double msSince(MonoTime start)
{
    return (MonoTime.currTime - start).total!"usecs" / 1000.0;
}

//! Writes `lines` lines "a <number>"
void writeShortLines(string path, size_t lines)
{
    import std.stdio : File;

    auto file = File(path, "w");
    foreach (i; 0 .. lines)
        file.writefln("a %s", i);
}
