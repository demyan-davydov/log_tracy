//! Measures what the lazy engine is to be compared with (docs/stories/lazy-engine.md, stage 0;
//! the notes docs/experiments/2026-12-09-lazy-chains-baseline.md and -scan-queue.md): chains of
//! sets on a log (`where` then `count` / `slice`, `where` with blocks, two `where`s; each step over a set
//! computed, or one tree), what a call per record costs in a stack of filters, and what two scans of two logs
//! cost one after the other, together, and in portions. The store of a log is loaded whole from
//! its mapped file, a LeasedLog over it, a pool of the threads given (the lowest priority, as
//! AgentScans makes it); one case a process, its repeats inside (cold files: one repeat, the
//! driver purges between processes). Prints `result:` (the times of the repeats, the CPU, the
//! positions read, the peak memory) and `answer:` lines, which the driver reads.
//!
//! node scripts/utils/bench-lazy.mjs --help   (the driver); by hand, once built:
//! build/tools/bench_lazy <log> <case> [--threads N] [--reps N] [--log2 file]
//!
//! Cases (a predicate is a name of `candidates` or an alias of `aliases`):
//!   rates                      matches and the place of the fifth of every candidate
//!   chain:count-numbers:P      where(P) then the size of the set (numbers built)
//!   chain:count-only:P         the same scan, the matches only counted (no set)
//!   chain:slice5:P             where(P) then slice(0, 5)
//!   chain:first5:P             first(P, 5)
//!   chain:tree-count:P         where(P) as a tree, counted (countTree: no number kept)
//!   chain:tree-scan-count:P    the same tree scanned for its numbers (scanTree), as count() of a program with room
//!   chain:and:A:B              where(all, allOf(A, B))
//!   chain:where2:A:B           where(where(all, A), B)
//!   within:post:P:O:C:K        where(P) then within(blocks of O to C, key K: cols or none)
//!   within:pre:P:O:C:K         where(P) over within(blocks)
//!   within:blocks:P:O:C:K      the blocks alone (P unused)
//!   call:decode:A,B,..         every record decoded, none matches (the floor)
//!   call:and:A,B,..            the compiled allOf, as the engine does now
//!   call:wrap:A,B,..           a filter for each predicate, nested, each calling the next (a cursor stack)
//!   call:stages:A,B,..         a pass of the block for each predicate over what the one before kept
//!   neighbours:X:Y:DT:S        notFollowedBy(x, y, DT ns): x the X records from the middle of the log, or eN
//!                              every N-th record of it; y the Y records from its quarter; X, Y 0: every record.
//!                              S: summary (the time summary built first) or none
//!   queue:...                  see queueCase
import core.memory : GC;
import core.time : dur, Duration, MonoTime;
import std.algorithm : map, sort;
import std.array : array, split;
import std.conv : to;
import std.format : format;
import std.parallelism : TaskPool, totalCPUs;
import std.stdio : stderr, writefln, writeln;
import std.typecons : Nullable;

import domain.anchors : Anchors;
import domain.document_id : DocumentId;
import domain.index.match_scan : scanBlockLength, scanMatches, ScanProgress;
import domain.index.record_store : Records, RecordStore;
import formats.registry : detectFormat;
import log_algebra.caveats : Caveated;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.key : Key;
import log_algebra.leased_log : LeasedLog, ScanResources;
import log_algebra.log_ref : LogRef;
import log_algebra.log_source : Direction, LogSource, LogSources, noLimit;
import log_algebra.record_node : RecordNode;
import log_algebra.numbers : RecordNumbers, Run;
import log_algebra.operations : slice, within;
import log_algebra.node_uses : NodeUses;
import log_algebra.tree_cache : TreeCache;
import log_algebra.predicate : compile, Predicate;
import log_algebra.span_operations : blocks;
import log_core.byte_source : FileSource;
import log_core.condition_values : ModelValue;
import log_core.log_filter : LogFilter;
import log_core.log_message : LogMessage;
import log_core.rule_filter : Check;
import mcp.agent_scans : AgentPool, AgentScans, AgentThreads;
import utils.parallel_scan : ScanTurns;
import utils.portable_regex : PortableRegex;

final class OneLog : LogSources
{
    import log_algebra.clock : LogClock;
    import log_algebra.log_source : LogOutline;

    override LogOutline outline(DocumentId, string) => LogOutline(log.columns, log.reading.clock);
    // Without "override": `bench --against` builds this file against a ref that has other methods
    string snapshotBy(DocumentId) => "bench";

    void release()
    {
    }

    override void reclock(DocumentId, LogClock clock, string)
    {
        log.reclock(clock);
    }

    LogSource log;

    this(LogSource log)
    {
        this.log = log;
    }

    override LogSource of(DocumentId, string)
    {
        return log;
    }
}

// The rusage of Darwin, whole: druntime's has no ru_maxrss
struct Usage
{
    long[2] user; // seconds, microseconds
    long[2] system;
    long maxrss; // bytes on macOS
    long[12] rest;
}

extern (C) int getrusage(int who, Usage* usage) nothrow @nogc;

size_t peakMb()
{
    Usage usage;
    getrusage(0, &usage); // RUSAGE_SELF
    return cast(size_t) usage.maxrss >> 20;
}

double cpuMs()
{
    Usage usage;
    getrusage(0, &usage);
    return (usage.user[0] + usage.system[0]) * 1000.0 + (usage.user[1] + usage.system[1]) / 1000.0;
}

double msOf(Duration d) => d.total!"usecs" / 1000.0;

// The predicates a case names
Predicate contains(string text) => Predicate.condition("payload", Check.Contains, ModelValue(text));

Predicate[string] candidates()
{
    return [
        "failed": contains("failed"),
        "request": contains("request"),
        "timeout": contains("timeout"),
        "id4242": contains("id=4242"),
        "id42": contains("id=42"),
        "id43": contains("id=43"),
        "id99999": contains("id=99999"),
        "none": contains("zzzz_none"),
        "idre": Predicate.matching("payload", PortableRegex.parse(`id=\d+`)),
        "error": Predicate.condition("level", Check.Equals, ModelValue("error")),
        "warn+": Predicate.range("level", ModelValue("fatal"), ModelValue("warn")),
        "le-info": Predicate.range("level", ModelValue("fatal"), ModelValue("info")),
        "le-debug": Predicate.range("level", ModelValue("fatal"), ModelValue("debug")),
        "info": Predicate.condition("level", Check.Equals, ModelValue("info")),
        "debug": Predicate.condition("level", Check.Equals, ModelValue("debug")),
    ];
}

// The names a case uses for a rare, a middle and a frequent predicate, a regular expression: by the rates of
// `rates` on the logs of the benchmark (the note says which)
enum string[string] aliases = [
        "rare": "id4242",
        "mid": "id42",
        "freq": "request",
        "late": "id99999",
        "regex": "idre",
        "rare-level": "error",
        "mid-level": "warn+",
        "freq-level": "info",
    ];

Predicate predicateOf(string name)
{
    const key = name in aliases ? aliases[name] : name;
    auto all = candidates;
    if (auto p = key in all)
        return *p;
    throw new Exception("no predicate " ~ name);
}

// A filter over a filter: one more call per record, as a cursor over a cursor makes
final class Wrap : LogFilter!wchar
{
    const(LogFilter!wchar) own, inner;

    this(const(LogFilter!wchar) own, const(LogFilter!wchar) inner)
    {
        this.own = own;
        this.inner = inner;
    }

    override bool matches(scope ref const(LogMessage!wchar) item) const
    {
        return own.matches(item) && (inner is null || inner.matches(item));
    }

    override Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
    {
        return Nullable!uint.init;
    }

    // Without "override", as OneLog.snapshotBy
    bool needsPayload() const pure nothrow @nogc => true;

    override immutable(LogFilter!wchar) idup() const pure
    {
        assert(0);
    }

    override LogFilter!wchar dup() const pure
    {
        assert(0);
    }
}

// Nothing matches: the cost of decoding and of one call
final class Nothing : LogFilter!wchar
{
    override bool matches(scope ref const(LogMessage!wchar) item) const => false;

    override Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
    {
        return Nullable!uint.init;
    }

    // Without "override", as OneLog.snapshotBy
    bool needsPayload() const pure nothrow @nogc => true;

    override immutable(LogFilter!wchar) idup() const pure
    {
        assert(0);
    }

    override LogFilter!wchar dup() const pure
    {
        assert(0);
    }
}

struct Setup
{
    string path, path2;
    FileSource source; // of the log: its mapping
    RecordStore store;
    LeasedLog log;
    ScanProgress progress;
    TaskPool pool;
    ComputedRecords all;
    size_t threads;
}

RecordStore loaded(string path, ref FileSource source)
{
    source = new FileSource(path);
    auto format = detectFormat(path, source.data);
    auto store = new RecordStore(source, format);
    for (;;)
    {
        const bunch = store.findRecords(store.data, true);
        if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
            break;
        store.append(bunch);
    }
    return store;
}

LeasedLog leasedLog(RecordStore store, TaskPool pool, ScanProgress progress, uint id)
{
    return new LeasedLog(LogRef(DocumentId(id), 1), store.lease, ScanResources(pool, progress));
}

ComputedRecords allOf(LeasedLog log)
{
    const reading = log.reading;
    return ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, cast(uint)(reading.snapshot - 1))]));
}

// Scans of the whole log with a filter, the matches counted only: what a fold that builds no set would cost
size_t countOnly(Setup s, const(LogFilter!wchar) filter, size_t from = 0, size_t to = size_t.max)
{
    Anchors anchors;
    auto records = s.store.lease.records;
    size_t found;
    if (to > records.length)
        to = records.length;
    scanMatches!uint(records, from, to, (size_t p) => p, filter, anchors, () => false,
        (size_t, const(uint)[] block) { found += block.length; return true; }, s.pool, s.progress);
    return found;
}

// countOnly in portions, each on a turn of `turns` (the engine of the agents' scans)
size_t countOnlyTurns(Setup s, const(LogFilter!wchar) filter, size_t from, size_t to, ScanTurns turns)
{
    Anchors anchors;
    auto records = s.store.lease.records;
    size_t found;
    if (to > records.length)
        to = records.length;
    scanMatches!uint(records, from, to, (size_t p) => p, filter, anchors, () => false,
        (size_t, const(uint)[] block) { found += block.length; return true; }, null, s.progress, turns);
    return found;
}

void main(string[] args)
{
    if (args.length < 3)
    {
        stderr.writeln("usage: bench_lazy <log> <case> [--threads N] [--reps N] [--log2 file]");
        return;
    }
    Setup s;
    s.path = args[1];
    const kase = args[2];
    size_t reps = 5;
    string temp = "hot"; // hot; cold: each repeat on files the system has let go of (purge: sudo, the driver asks for
                         // it once); mixed (queue): the files of the first log hot, those of the second cold
    s.threads = totalCPUs / 2;
    for (size_t i = 3; i < args.length; i += (args[i] == "--cold" ? 1 : 2))
        switch (args[i])
        {
        case "--cold":
            temp = "cold";
            break;
        case "--temp":
            temp = args[i + 1];
            break;
        case "--threads":
            s.threads = args[i + 1].to!size_t;
            break;
        case "--reps":
            reps = args[i + 1].to!size_t;
            break;
        case "--log2":
            s.path2 = args[i + 1];
            break;
        default:
            throw new Exception("unknown option " ~ args[i]);
        }

    FileSource source;
    s.store = loaded(s.path, source);
    s.source = source;
    s.pool = new TaskPool(s.threads);
    s.pool.isDaemon = true;
    import core.thread : Thread;

    s.pool.priority = Thread.PRIORITY_MIN; // as AgentScans makes it
    scope (exit)
        s.pool.finish(true);
    if (wantsSummary(kase))
        buildTimeSummary(s);
    s.progress = new ScanProgress;
    s.log = leasedLog(s.store, s.pool, s.progress, 1);
    s.all = allOf(s.log);
    GC.collect();
    const loadedMb = peakMb();

    string delegate() body_;
    if (kase == "rates")
    {
        rates(s);
        return;
    }
    if (kase.length > 6 && kase[0 .. 6] == "queue:")
    {
        queueCase(s, kase[6 .. $], reps, temp);
        return;
    }
    body_ = caseOf(s, kase);

    double[] times, cpus;
    size_t read;
    string answer;
    foreach (rep; 0 .. reps)
    {
        GC.collect();
        if (temp == "cold")
            coldStart(source);
        const positions = s.progress.positions;
        const cpu = cpuMs();
        const at = MonoTime.currTime;
        const got = body_();
        times ~= msOf(MonoTime.currTime - at);
        cpus ~= cpuMs() - cpu;
        read = s.progress.positions - positions;
        if (rep > 0 && got != answer)
            writefln("answer MISMATCH: %s != %s", got, answer);
        answer = got;
    }
    writefln("result: %s threads=%s ms=%s cpu=%s read=%s peak=%s loaded=%s", kase, s.threads,
        times.map!(t => format!"%.1f"(t)).array.join(","), cpus.map!(t => format!"%.0f"(t)).array.join(","), read,
        peakMb(), loadedMb);
    writefln("answer: %s", answer);
}

import std.array : join;

// Whether the case reads the log by its time summary: built before the log is leased (the store loaded has none)
// by buildTimeSummary
bool wantsSummary(string kase)
{
    const parts = kase.split(":");
    return parts[0] == "neighbours" && parts[$ - 1] == "summary";
}

// Builds the time summary of the whole log as the stage of the index does (domain/log_index), not stopped
// @throws Exception if the store took not every block (a summary that can't grow is seen by no reader:
//   the case would measure the log without one)
void buildTimeSummary(ref Setup s)
{
    import domain.index.time_scan : foldTimeBlocks;
    import domain.index.time_summary : TimeBlock;

    const range = s.store.timesToBuild;
    if (!foldTimeBlocks(s.store.records, range[0], range[1], s.store.timeBlockLength, () => false,
            (ref const TimeBlock block) => s.store.appendTimeBlock(block), s.pool))
        throw new Exception("the time summary was not built whole");
}

// The file as the system has it after a long time or a memory shortage: its pages let go of by this process
// (madvise) and by the system (purge, which asks for root: `sudo -v` by the driver, here `sudo -n`)
void coldStart(FileSource source)
{
    letGo(source);
    purge();
}

void letGo(FileSource source)
{
    const data = source.data;
    madvise(cast(void*) data.ptr, data.length, 4); // MADV_DONTNEED
}

void purge()
{
    import std.process : executeShell;

    const purged = executeShell("sudo -n purge");
    if (purged.status != 0)
        throw new Exception("purge failed (sudo -v first): " ~ purged.output);
}

extern (C) int madvise(void* address, size_t length, int advice) nothrow @nogc;

// The records of `base` that `p` matches, up to `limit` of its first ones, as a set: a tree of one step over it
Caveated!ComputedRecords where(LogSources logs, const Caveated!ComputedRecords base, const Predicate p,
    size_t limit = noLimit)
{
    auto source = logs.of(base.value.reading.log.log, "where");
    return Caveated!ComputedRecords(source.scanTree(RecordNode.where(RecordNode.of(base.value), p), null, limit,
        Direction.forward, "where"));
}

string delegate() caseOf(Setup s, string kase)
{
    const parts = kase.split(":");
    auto logs = new OneLog(s.log);
    const all = Caveated!ComputedRecords(s.all);
    const columns = s.log.columns;

    switch (parts[0])
    {
    case "chain":
        const kind = parts[1];
        switch (kind)
        {
        case "count-numbers":
            return () => format!"%s records"(where(logs, all, predicateOf(parts[2])).value.numbers.length);
        case "count-only":
            return () => format!"%s records"(countOnly(s, compile(predicateOf(parts[2]), columns, "where")));
        case "slice5":
            return () {
                const set = slice(where(logs, all, predicateOf(parts[2])), 0, 5).value.numbers;
                return format!"%s records, %s"(set.length, set.length ? set.at(set.length - 1) : -1);
            };
        case "first5":
            return () {
                const set = where(logs, all, predicateOf(parts[2]), 5).value.numbers;
                return format!"%s records, last %s"(set.length, set.length ? set.at(set.length - 1) : -1);
            };
        // The tree of the plan (stage 2): run at once, no set of a step made
        case "tree-count":
            return () => format!"%s records"(s.log.countTree(RecordNode.where(RecordNode.all(s.log.reading.log),
                predicateOf(parts[2])), null, "where").count);
        // count() of a program with room for the numbers: the set scanned and kept (scanTree), its length told
        case "tree-scan-count":
            return () => format!"%s records"(s.log.scanTree(RecordNode.where(RecordNode.all(s.log.reading.log),
                predicateOf(parts[2])), null, noLimit, Direction.forward, "count").numbers.length);
        case "tree-first5":
            return () {
                const set = s.log.scanTree(RecordNode.where(RecordNode.all(s.log.reading.log), predicateOf(parts[2])), null, 5,
                    Direction.forward, "first").numbers;
                return format!"%s records, last %s"(set.length, set.length ? set.at(set.length - 1) : -1);
            };
        case "tree-slice5":
            return () {
                const set = s.log.scanTree(RecordNode.slice(RecordNode.where(RecordNode.all(s.log.reading.log),
                    predicateOf(parts[2])), 0, 5), null, noLimit, Direction.forward, "slice").numbers;
                return format!"%s records, %s"(set.length, set.length ? set.at(set.length - 1) : -1);
            };
        case "tree-where2":
            return () => format!"%s records"(s.log.countTree(RecordNode.where(RecordNode.where(RecordNode.all(
                s.log.reading.log), predicateOf(parts[2])), predicateOf(parts[3])), null, "where").count);
        // Two sets built on one: it is read once for them both
        case "branch":
            return () {
                auto base = RecordNode.where(RecordNode.all(s.log.reading.log), predicateOf(parts[2]));
                auto a = RecordNode.where(base, predicateOf(parts[3])), b = RecordNode.where(base,
                    predicateOf(parts[4]));
                // the uses of a program that made `a` and `b` its values: `base` is shared before either is asked
                auto uses = new NodeUses;
                uses.count(a);
                uses.count(b);
                auto cache = new TreeCache(uses);
                return format!"%s records, %s"(s.log.countTree(a, cache, "where").count,
                    s.log.countTree(b, cache, "where").count);
            };
        case "and":
            return () => format!"%s records"(where(logs, all, Predicate.allOf(predicateOf(parts[2]),
                predicateOf(parts[3]))).value.numbers.length);
        case "where2":
            return () => format!"%s records"(where(logs, where(logs, all, predicateOf(parts[2])),
                predicateOf(parts[3])).value.numbers.length);
        default:
            throw new Exception("no chain " ~ kind);
        }
    case "neighbours":
        {
            import log_algebra.operations : numbers;
            import log_algebra.time_operations : notFollowedBy;
            import log_algebra.value : Elapsed;

            import log_algebra.numbers : RecordNumbers;

            const n = all.value.numbers.length;
            Caveated!ComputedRecords spread(uint every)
            {
                uint[] picked;
                for (uint i = 0; i < n; i += every)
                    picked ~= i;
                return Caveated!ComputedRecords(ComputedRecords(all.value.reading,
                    RecordNumbers.ofSorted(cast(immutable) picked)), all.caveats);
            }

            const yn = parts[2].to!uint;
            const x = parts[1][0] == 'e' ? spread(parts[1][1 .. $].to!uint) : parts[1] == "0" ? all
                : numbers(all, cast(uint)(n / 2), n / 2 + parts[1].to!uint);
            const y = yn == 0 ? all : numbers(all, cast(uint)(n / 4), n / 4 + yn);
            const dt = Elapsed(parts[3].to!long);
            return () => format!"%s records"(notFollowedBy(logs, x, y, dt).value.numbers.length);
        }
    case "within":
        // within:<kind>:<P>:<open>:<close>:<key>, the key cols (ecu, app) or none
        const open = predicateOf(parts[3]), close = predicateOf(parts[4]);
        const key = parts[5] == "cols" ? Key.byColumns(["ecu", "app"]) : Key.init;
        auto spansOf() => blocks(logs, all, open, close, key);
        switch (parts[1])
        {
        case "blocks":
            return () {
                const spans = spansOf;
                return format!"%s spans, %s records inside"(spans.value.length, within(all, spans).value.numbers.length);
            };
        case "post":
            return () {
                const spans = spansOf;
                const set = within(where(logs, all, predicateOf(parts[2])), spans).value.numbers;
                return format!"%s records"(set.length);
            };
        case "pre":
            return () {
                const spans = spansOf;
                const inside = within(all, spans);
                const set = where(logs, inside, predicateOf(parts[2])).value.numbers;
                return format!"%s records, inside %s"(set.length, inside.value.numbers.length);
            };
        case "tree-post":
            // the filter over every record meets the set of the spans: a leapfrog the filter leads
            return () {
                const spans = spansOf;
                const inside = within(all, spans).value;
                return format!"%s records"(s.log.countTree(RecordNode.intersect(RecordNode.where(RecordNode.all(
                    s.log.reading.log), predicateOf(parts[2])), RecordNode.of(inside)), null, "where").count);
            };
        case "tree-pre":
            // the filter over the records of the spans only
            return () {
                const spans = spansOf;
                const inside = within(all, spans).value;
                return format!"%s records"(s.log.countTree(RecordNode.where(RecordNode.of(inside),
                    predicateOf(parts[2])), null, "where").count);
            };
        default:
            throw new Exception("no within " ~ parts[1]);
        }
    case "sparse":
        // sparse:<base|axis>:<N>:<P>: N records spread evenly (a fixed seed) of the log, those a predicate matches
        const set = sparseSet(s.log.reading.snapshot, parts[2].to!size_t);
        const filter = compile(predicateOf(parts[3]), columns, "where");
        if (parts[1] == "base")
            return () => format!"%s records"(sparseByBase(s, set, filter));
        if (parts[1].length > 3 && (parts[1][0 .. 3] == "buf" || parts[1][0 .. 3] == "ada"))
        {
            // buf64, buf256, adapt64, adapt256: the filter's cursor read ahead N at a time, leaping with the set
            const adaptive = parts[1][0 .. 3] == "ada";
            const big = parts[1][$ - 3 .. $] == "256";
            return () {
                size_t decodes;
                const found = big ? leapfrogCount!256(s, set, filter, adaptive, decodes)
                    : leapfrogCount!64(s, set, filter, adaptive, decodes);
                return format!"%s records, %s decodes"(found, decodes);
            };
        }
        return () {
            size_t blocks;
            const found = sparseByAxis(s, set, filter, blocks);
            return format!"%s records, %s blocks opened"(found, blocks);
        };
    case "call":
        const names = parts[2].split(",");
        const(LogFilter!wchar)[] each = names.map!(n => cast(const(LogFilter!wchar)) compile(predicateOf(n), columns,
            "where")).array;
        switch (parts[1])
        {
        case "decode":
            return () => format!"%s records"(countOnly(s, new Nothing));
        case "and":
            const flat = compile(Predicate.allOf(names.map!(n => predicateOf(n)).array), columns, "where");
            return () => format!"%s records"(countOnly(s, flat));
        case "wrap":
            LogFilter!wchar nest;
            foreach_reverse (filter; each)
                nest = new Wrap(filter, nest);
            const(LogFilter!wchar) nested = nest;
            return () => format!"%s records"(countOnly(s, nested));
        case "stages":
            return () => format!"%s records"(stagedCount(s, each));
        case "batch":
            // the filters merged into one (adjacent where are one), a cursor that gives its records a batch at a time
            LogFilter!wchar merged;
            foreach_reverse (filter; each)
                merged = new Wrap(filter, merged);
            const(LogFilter!wchar) one = merged;
            return () {
                size_t decodes;
                const found = batchCount(s, one, decodes);
                return format!"%s records, %s decodes"(found, decodes);
            };
        case "buffered64", "buffered256":
            LogFilter!wchar merged2;
            foreach_reverse (filter; each)
                merged2 = new Wrap(filter, merged2);
            const(LogFilter!wchar) one2 = merged2;
            const big = parts[1] == "buffered256";
            return () {
                size_t decodes;
                const found = big ? bufferedCount!256(s, one2, decodes) : bufferedCount!64(s, one2, decodes);
                return format!"%s records, %s decodes"(found, decodes);
            };
        case "cursor":
            return () {
                size_t decodes;
                const found = cursorCount(s, each, decodes);
                return format!"%s records, %s decodes"(found, decodes);
            };
        default:
            throw new Exception("no call " ~ parts[1]);
        }
    default:
        throw new Exception("no case " ~ kase);
    }
}

// A pass of the block for each filter over the records the one before it kept (each decoded again)
size_t stagedCount(Setup s, const(LogFilter!wchar)[] filters)
{
    import utils.parallel_scan : parallelScan, ScanStop;

    auto records = s.store.lease.records;
    size_t found;
    parallelScan!uint(records.length, scanBlockLength, (size_t lo, size_t hi, uint[] room, ScanStop stop) {
        LogMessage!wchar msg;
        size_t n = hi - lo;
        foreach (i; 0 .. n)
            room[i] = cast(uint)(lo + i);
        foreach (filter; filters)
        {
            size_t kept;
            foreach (i; 0 .. n)
            {
                const record = room[i];
                if (records.decode(record, msg) && filter.matches(msg))
                    room[kept++] = record;
            }
            n = kept;
        }
        s.progress.add(hi - lo);
        return n;
    }, (size_t, const(uint)[] block) { found += block.length; return true; }, s.pool);
    return found;
}

// ---- The cursors of the plan (stage 2): a pull chain over a block, a record decoded once per chain ----

// A block of records: what the cursors of its chain share: the record decoded last (a slot, no more)
struct BlockContext
{
    Records records;
    LogMessage!wchar message;
    uint decoded = uint.max;
    bool decodedOk;
    size_t decodes;

    // The message of record `n`, decoded if it is not the one in the slot; false if it can't be decoded
    bool decode(uint n)
    {
        if (decoded != n)
        {
            decoded = n;
            decodedOk = records.decode(n, message);
            ++decodes;
        }
        return decodedOk;
    }
}

interface RecordCursor
{
    bool empty();
    uint front();
    void popFront();
}

// Every record of [lo, hi)
final class AllCursor : RecordCursor
{
    private uint _at, _end;

    this(uint lo, uint hi)
    {
        _at = lo;
        _end = hi;
    }

    override bool empty() => _at >= _end;
    override uint front() => _at;
    override void popFront()
    {
        ++_at;
    }
}

// The records of its source that a filter matches
final class WhereCursor : RecordCursor
{
    private RecordCursor _source;
    private BlockContext* _block;
    private const(LogFilter!wchar) _filter;

    this(RecordCursor source, BlockContext* block, const(LogFilter!wchar) filter)
    {
        _source = source;
        _block = block;
        _filter = filter;
        settle();
    }

    override bool empty() => _source.empty;
    override uint front() => _source.front;

    override void popFront()
    {
        _source.popFront();
        settle();
    }

    // To the next record of the source that matches, or its end
    private void settle()
    {
        while (!_source.empty)
        {
            const n = _source.front;
            if (_block.decode(n) && _filter.matches(_block.message))
                return;
            _source.popFront();
        }
    }
}

// A cursor that gives the next records a batch at a time: a call per batch, not per record
interface BatchCursor
{
    // Puts the next records in `room`; returns how many (0 at the end)
    size_t fill(uint[] room);

    // The next records are those from `n` on
    void skipTo(uint n);
}

final class AllBatch : BatchCursor
{
    private uint _at, _end;

    this(uint lo, uint hi)
    {
        _at = lo;
        _end = hi;
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length && _at < _end)
            room[n++] = _at++;
        return n;
    }

    override void skipTo(uint n)
    {
        if (n > _at)
            _at = n < _end ? n : _end;
    }
}

final class WhereBatch : BatchCursor
{
    override void skipTo(uint n)
    {
        _source.skipTo(n);
    }

    private BatchCursor _source;
    private BlockContext* _block;
    private const(LogFilter!wchar) _filter;
    private uint[256] _candidates;

    this(BatchCursor source, BlockContext* block, const(LogFilter!wchar) filter)
    {
        _source = source;
        _block = block;
        _filter = filter;
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length)
        {
            const got = _source.fill(_candidates[0 .. room.length - n < 256 ? room.length - n : 256]);
            if (got == 0)
                break;
            foreach (candidate; _candidates[0 .. got])
                if (_block.decode(candidate) && _filter.matches(_block.message))
                    room[n++] = candidate;
        }
        return n;
    }
}

// A cursor of the plan that reads a batch cursor an element at a time: the records read ahead are in its buffer, its
// `empty`, `front` and `popFront` are a few instructions (a struct, no virtual call). After a skip the first batch is
// small (`adaptive`), so what was read ahead is not much for a skip that wastes it
struct Buffered(size_t N)
{
    private BatchCursor _source;
    private uint[N] _buffer;
    private size_t _at, _length, _want;
    private bool _adaptive;

    @disable this(this);

    this(BatchCursor source, bool adaptive)
    {
        _source = source;
        _adaptive = adaptive;
        _want = adaptive ? 8 : N;
        refill();
    }

    bool empty() const => _at >= _length;
    uint front() const => _buffer[_at];

    void popFront()
    {
        if (++_at >= _length)
            refill();
    }

    // The first record at or after `n`
    void skipTo(uint n)
    {
        while (_at < _length && _buffer[_at] < n)
            ++_at;
        if (_at < _length)
            return;
        _source.skipTo(n);
        _want = _adaptive ? 8 : N;
        refill();
    }

    private void refill()
    {
        _length = _source.fill(_buffer[0 .. _want]);
        _at = 0;
        if (_want < N)
            _want *= 2;
    }
}

size_t bufferedCount(size_t N)(Setup s, const(LogFilter!wchar) filter, out size_t decodes)
{
    import utils.parallel_scan : parallelFold, ScanStop;

    auto records = s.store.lease.records;
    size_t found, decoded;
    parallelFold!size_t(records.length, scanBlockLength, (size_t lo, size_t hi, ScanStop stop) {
        BlockContext block;
        block.records = records;
        auto cursor = Buffered!N(new WhereBatch(new AllBatch(cast(uint) lo, cast(uint) hi), &block, filter), false);
        size_t count;
        for (; !cursor.empty; cursor.popFront())
            ++count;
        s.progress.add(hi - lo);
        synchronized
            decoded += block.decodes;
        return count;
    }, (size_t, ref size_t block) { found += block; return true; }, s.pool);
    decodes = decoded;
    return found;
}

// The records of a set that a filter matches: the filter's cursor and the set's leap to each other
size_t leapfrogCount(size_t N)(Setup s, RecordNumbers set, const(LogFilter!wchar) filter, bool adaptive,
    out size_t decodes)
{
    import utils.parallel_scan : parallelFold, ScanStop;

    auto records = s.store.lease.records;
    size_t found, decoded;
    parallelFold!size_t(records.length, scanBlockLength, (size_t lo, size_t hi, ScanStop stop) {
        auto numbers = set.cursor;
        numbers.advance(cast(uint) lo);
        if (numbers.empty || numbers.front >= hi)
            return size_t(0);
        BlockContext block;
        block.records = records;
        auto matches = Buffered!N(new WhereBatch(new AllBatch(cast(uint) lo, cast(uint) hi), &block, filter), adaptive);
        size_t count;
        while (!numbers.empty && numbers.front < hi && !matches.empty)
        {
            const a = matches.front, b = numbers.front;
            if (a == b)
            {
                ++count;
                matches.popFront();
                numbers.popFront();
            }
            else if (a < b)
                matches.skipTo(b);
            else
                numbers.advance(a);
        }
        s.progress.add(hi - lo);
        synchronized
            decoded += block.decodes;
        return count;
    }, (size_t, ref size_t block) { found += block; return true; }, s.pool);
    decodes = decoded;
    return found;
}

size_t batchCount(Setup s, const(LogFilter!wchar) filter, out size_t decodes)
{
    import utils.parallel_scan : parallelFold, ScanStop;

    auto records = s.store.lease.records;
    size_t found, decoded;
    parallelFold!size_t(records.length, scanBlockLength, (size_t lo, size_t hi, ScanStop stop) {
        BlockContext block;
        block.records = records;
        BatchCursor cursor = new WhereBatch(new AllBatch(cast(uint) lo, cast(uint) hi), &block, filter);
        uint[256] room;
        size_t count;
        for (size_t got; (got = cursor.fill(room[])) != 0;)
            count += got;
        s.progress.add(hi - lo);
        synchronized
            decoded += block.decodes;
        return count;
    }, (size_t, ref size_t block) { found += block; return true; }, s.pool);
    decodes = decoded;
    return found;
}

// The matches of `filters`, each over the records of the one before it, counted: a block a chain of cursors
size_t cursorCount(Setup s, const(LogFilter!wchar)[] filters, out size_t decodes)
{
    import utils.parallel_scan : parallelFold, ScanStop;

    auto records = s.store.lease.records;
    size_t found, decoded;
    parallelFold!size_t(records.length, scanBlockLength, (size_t lo, size_t hi, ScanStop stop) {
        BlockContext block;
        block.records = records;
        RecordCursor cursor = new AllCursor(cast(uint) lo, cast(uint) hi);
        foreach (filter; filters)
            cursor = new WhereCursor(cursor, &block, filter);
        size_t count;
        for (; !cursor.empty; cursor.popFront())
            ++count;
        s.progress.add(hi - lo);
        synchronized
            decoded += block.decodes;
        return count;
    }, (size_t, ref size_t block) { found += block; return true; }, s.pool);
    decodes = decoded;
    return found;
}

// `count` numbers of [0, length) at random (a fixed seed), in order
RecordNumbers sparseSet(size_t length, size_t count)
{
    import std.random : Random, uniform;

    auto rng = Random(7);
    bool[uint] chosen;
    while (chosen.length < count)
        chosen[uniform(0, cast(uint) length, rng)] = true;
    auto numbers = chosen.keys;
    numbers.sort();
    return RecordNumbers.of(numbers);
}

// What a scan does now: the positions of the base, the record of a position by `at`
size_t sparseByBase(Setup s, RecordNumbers set, const(LogFilter!wchar) filter)
{
    Anchors anchors;
    auto records = s.store.lease.records;
    size_t found;
    scanMatches!uint(records, 0, set.length, (size_t p) => set.at(p), filter, anchors, () => false,
        (size_t, const(uint)[] block) { found += block.length; return true; }, s.pool, s.progress);
    return found;
}

// Blocks by record numbers: a block that has no number of the set opens nothing
size_t sparseByAxis(Setup s, RecordNumbers set, const(LogFilter!wchar) filter, out size_t opened)
{
    import utils.parallel_scan : parallelFold, ScanStop;

    auto records = s.store.lease.records;
    size_t found;
    size_t blocksOpened;
    parallelFold!size_t(records.length, scanBlockLength, (size_t lo, size_t hi, ScanStop stop) {
        auto cursor = set.cursor;
        cursor.advance(cast(uint) lo);
        if (cursor.empty || cursor.front >= hi)
            return size_t(0);
        BlockContext block; // a context only for a block that has records
        block.records = records;
        size_t count;
        for (; !cursor.empty && cursor.front < hi; cursor.popFront())
            if (block.decode(cursor.front) && filter.matches(block.message))
                ++count;
        s.progress.add(hi - lo);
        synchronized
            ++blocksOpened;
        return count;
    }, (size_t, ref size_t block) { found += block; return true; }, s.pool);
    opened = blocksOpened;
    return found;
}

void rates(Setup s)
{
    auto logs = new OneLog(s.log);
    const all = Caveated!ComputedRecords(s.all);
    const columns = s.log.columns;
    writefln("%s: %s records, columns %s", s.path, s.log.reading.snapshot, columns.map!(c => c.id).array);
    foreach (name, p; candidates)
    {
        try
        {
            const filter = compile(p, columns, "where");
            const at = MonoTime.currTime;
            const matches = countOnly(s, filter);
            const ms = msOf(MonoTime.currTime - at);
            const fifth = where(logs, all, p, 5).value.numbers;
            writefln("rate: %-8s %10s matches %6.2f %%  fifth at record %s  (%.0f ms)", name, matches,
                100.0 * matches / s.log.reading.snapshot, fifth.length == 5 ? fifth.at(4).to!string : "none", ms);
        }
        catch (Exception e)
            writefln("rate: %-8s %s", name, e.msg);
    }
}

// ---- The scan queue (stage 1 of the plan): two logs, a scan of each a `count-only` of a predicate ----

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;

// A queue of turns served in the order they were asked for: what the scans of agents would wait in, a turn a portion
final class Turns
{
    private Mutex _lock;
    private Condition _changed;
    private ulong _next, _serving;

    this()
    {
        _lock = new Mutex;
        _changed = new Condition(_lock);
    }

    void acquire()
    {
        synchronized (_lock)
        {
            const mine = _next++;
            while (mine != _serving)
                _changed.wait();
        }
    }

    void release()
    {
        synchronized (_lock)
        {
            _serving++;
            _changed.notifyAll();
        }
    }
}

// The pages of the file read once, in the memory of the system: the file a scan finds hot
void touch(FileSource source)
{
    const data = source.data;
    ubyte sum;
    for (size_t at = 0; at < data.length; at += 4096)
        sum += data[at];
    if (sum == 1 && data.length == 3) // so that the loop stays
        writeln();
}

// [from, to) scanned as portions of `portion` records, a turn each (turns null: no queue)
size_t scanPortions(Setup s, const(LogFilter!wchar) filter, size_t from, size_t to, size_t portion, Turns turns)
{
    size_t found;
    for (size_t at = from; at < to; at += portion)
    {
        const end = at + portion < to ? at + portion : to;
        if (turns !is null)
            turns.acquire();
        scope (exit)
            if (turns !is null)
                turns.release();
        found += countOnly(s, filter, at, end);
    }
    return found;
}

// The second log, loaded as the first
Setup secondOf(Setup first, string path)
{
    Setup second = first;
    second.path = path;
    FileSource source;
    second.store = loaded(path, source);
    second.source = source;
    second.progress = new ScanProgress;
    second.log = leasedLog(second.store, first.pool, second.progress, 2);
    second.all = allOf(second.log);
    return second;
}

// What a case of the queue prints: the primary number of every repeat (`ms`, the milliseconds of what the case
// asks for), the others as `metric:` lines
struct QueueRun
{
    double primary;
    double[string] metrics;
    string answer;
}

// queue:<kind>:...
//   turns:P            the scans of the two logs one after the other: ms the total; first, second the times they end
//   split:P            at once, each on a pool of its own, the threads divided by two
//   shared:P           at once, on the one pool
//   portions:T:P       one scan of the first log in portions of about T ms of work (0: the whole), no one else
//   real:T:O:P         the latency case through the real AgentScans (mcp/agent_scans), portions of T ms (0: its own, 50);
//                      the short run O ms after the long one began: ms its latency; metric `long`
//   latency:M:T:O:P    a long scan of the first log (portions of T ms, M: all|portion|free; free: no turns) and, O ms
//                      after it began, a short one of the second log: ms its latency; metric `long`, the time the long
//                      one took; the short one: the first 1.4 million records
void queueCase(Setup first, string kase, size_t reps, string temp)
{
    import std.algorithm.comparison : max;

    const parts = kase.split(":");
    auto second = secondOf(first, first.path2);
    const filter1 = compile(predicateOf(parts[$ - 1]), first.log.columns, "where");
    const filter2 = compile(predicateOf(parts[$ - 1]), second.log.columns, "where");
    const records1 = first.log.reading.snapshot, records2 = second.log.reading.snapshot;

    // How many records go in a millisecond of the pool, hot: a portion is told by time, not by records
    double perMs;
    {
        const at = MonoTime.currTime;
        countOnly(first, filter1);
        perMs = records1 / msOf(MonoTime.currTime - at);
    }
    const shortRecords = size_t(1_400_000);
    const shortFilter = compile(predicateOf("late"), second.log.columns, "where");

    QueueRun once()
    {
        QueueRun run;
        const at = MonoTime.currTime;
        switch (parts[0])
        {
        case "turns":
            countOnly(first, filter1);
            run.metrics["first"] = msOf(MonoTime.currTime - at);
            countOnly(second, filter2);
            run.metrics["second"] = msOf(MonoTime.currTime - at);
            run.primary = run.metrics["second"];
            break;
        case "split", "shared":
            auto a = first, b = second;
            TaskPool extra1, extra2;
            if (parts[0] == "split")
            {
                const half = max(1, first.threads / 2);
                extra1 = new TaskPool(first.threads - half > 0 ? first.threads - half : 1);
                extra2 = new TaskPool(half);
                extra1.priority = Thread.PRIORITY_MIN;
                extra2.priority = Thread.PRIORITY_MIN;
                a.pool = extra1;
                b.pool = extra2;
            }
            scope (exit)
                foreach (p; [extra1, extra2])
                    if (p !is null)
                        p.finish(true);
            double endA, endB;
            auto ta = new Thread({ countOnly(a, filter1); endA = msOf(MonoTime.currTime - at); });
            auto tb = new Thread({ countOnly(b, filter2); endB = msOf(MonoTime.currTime - at); });
            ta.start();
            tb.start();
            ta.join();
            tb.join();
            run.metrics["first"] = endA;
            run.metrics["second"] = endB;
            run.primary = max(endA, endB);
            break;
        case "portions":
            const ms = parts[1].to!double;
            const portion = ms == 0 ? records1 : max(size_t(1), cast(size_t)(perMs * ms));
            const found = scanPortions(first, filter1, 0, records1, portion, null);
            run.primary = msOf(MonoTime.currTime - at);
            run.metrics["portions"] = (records1 + portion - 1) / portion;
            run.answer = format!"%s records"(found);
            break;
        case "latency":
            const mode = parts[1];
            const ms = parts[2].to!double;
            const offset = parts[3].to!double;
            const portion = mode == "portion" ? max(size_t(1), cast(size_t)(perMs * ms)) : records1;
            auto turns = mode == "free" ? null : new Turns;
            double longEnd, shortStart, shortEnd;
            auto tLong = new Thread({
                scanPortions(first, filter1, 0, records1, portion, turns);
                longEnd = msOf(MonoTime.currTime - at);
            });
            auto tShort = new Thread({
                Thread.sleep(dur!"usecs"(cast(long)(offset * 1000)));
                shortStart = msOf(MonoTime.currTime - at);
                if (turns !is null)
                    turns.acquire();
                countOnly(second, shortFilter, 0, shortRecords < records2 ? shortRecords : records2);
                if (turns !is null)
                    turns.release();
                shortEnd = msOf(MonoTime.currTime - at);
            });
            tLong.start();
            tShort.start();
            tLong.join();
            tShort.join();
            run.primary = shortEnd - shortStart;
            run.metrics["long"] = longEnd;
            break;
        case "real":
            // The same long and short scans through the real AgentScans: a run each, portions by its time
            const ms = parts[1].to!double;
            const offset = parts[2].to!double;
            auto scans = new AgentScans(AgentPool(AgentThreads.count, first.threads, false));
            scope (exit)
                scans.finish();
            if (ms > 0)
                scans.portionTime = dur!"usecs"(cast(long)(ms * 1000));
            double longEnd, shortStart, shortEnd;
            auto tLong = new Thread({
                scans.run((ScanTurns turns) { countOnlyTurns(first, filter1, 0, records1, turns); });
                longEnd = msOf(MonoTime.currTime - at);
            });
            auto tShort = new Thread({
                Thread.sleep(dur!"usecs"(cast(long)(offset * 1000)));
                shortStart = msOf(MonoTime.currTime - at);
                scans.run((ScanTurns turns) {
                    countOnlyTurns(second, shortFilter, 0, shortRecords < records2 ? shortRecords : records2, turns);
                });
                shortEnd = msOf(MonoTime.currTime - at);
            });
            tLong.start();
            tShort.start();
            tLong.join();
            tShort.join();
            run.primary = shortEnd - shortStart;
            run.metrics["long"] = longEnd;
            break;
        default:
            throw new Exception("no queue case " ~ parts[0]);
        }
        return run;
    }

    double[] primary, cpus;
    double[][string] metrics;
    size_t read;
    foreach (rep; 0 .. reps)
    {
        GC.collect();
        if (temp == "cold" || temp == "mixed")
        {
            letGo(first.source);
            letGo(second.source);
            purge();
            if (temp == "mixed")
                touch(first.source);
        }
        const positions = first.progress.positions + second.progress.positions;
        const cpu = cpuMs();
        const run = once();
        cpus ~= cpuMs() - cpu;
        primary ~= run.primary;
        foreach (name, value; run.metrics)
            metrics[name] ~= value;
        read = first.progress.positions + second.progress.positions - positions;
    }
    writefln("result: queue:%s threads=%s ms=%s cpu=%s read=%s peak=%s loaded=%s", kase, first.threads,
        primary.map!(t => format!"%.1f"(t)).array.join(","), cpus.map!(t => format!"%.0f"(t)).array.join(","), read,
        peakMb(), peakMb());
    foreach (name; metrics.keys.sort)
        writefln("metric: %s %s", name, metrics[name].map!(t => format!"%.1f"(t)).array.join(","));
    writefln("answer: %s", "temp " ~ temp);
}
