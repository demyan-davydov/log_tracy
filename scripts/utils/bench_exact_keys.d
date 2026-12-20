//! Measures the exact keys of the record sets (docs/experiments/2026-11-24-exact-keys.md):
//! LogSource.group by a value extracted (`id=(\d+)`, with the records or not) and by template, topMessages(10)
//! (the groups counted by template, then the keys of the 10 read from their first records and their records and
//! places found in a second pass over the set: LogSource.keysAt, LogSource.placesOfKeys) and topMessages of
//! all the groups, the least frequent first (top-messages-all: the second pass over every group),
//! blocks from `started` to `stopped` by the columns `ecu`, `app` or by the value extracted. The
//! store of a log loaded whole, a LeasedLog over it; one case a process (its peak memory, by
//! getrusage, is its own), the best of 3, GC.collect before each; what it found on its line
//! "answer:", which `bench` checks is the same on both sides.
//!
//! node scripts/build.mjs bench --bench exact-keys --against <rev> <log> <case> [threads]
//!
//! Cases: distinct-id groupby-id template top-messages top-messages-all blocks-cols blocks-id
//! (scripts/utils/bench.mjs)
import core.memory : GC;
import core.time : MonoTime;
import std.stdio : writefln;
import std.parallelism : TaskPool, totalCPUs;

import domain.document_id : DocumentId;
import domain.index.match_scan : ScanProgress;
import domain.index.record_store : RecordStore;
import formats.registry : detectFormat;
import log_algebra.caveats : Caveated;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.grouping : compile, Grouping;
import log_algebra.key : Key;
import log_algebra.leased_log : LeasedLog, ScanResources;
import log_algebra.log_ref : LogRef;
import log_algebra.log_source : GroupKeep, LogSource, LogSources;
import log_algebra.numbers : RecordNumbers, Run;
import log_algebra.predicate : Predicate;
import log_algebra.span_operations : blocks;
import log_core.byte_source : FileSource;
import log_core.condition_values : ModelValue;
import log_core.rule_filter : Check;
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
    long[4] times; // ru_utime, ru_stime
    long maxrss; // bytes on macOS
    long[13] rest;
}

extern (C) int getrusage(int who, Usage* usage) nothrow @nogc;

size_t peakMb()
{
    Usage usage;
    getrusage(0, &usage); // RUSAGE_SELF
    return cast(size_t) usage.maxrss >> 20;
}

void main(string[] args)
{
    const path = args[1], kase = args[2];
    auto source = new FileSource(path);
    auto format = detectFormat(path, source.data);
    auto store = new RecordStore(source, format);
    for (;;)
    {
        const bunch = store.findRecords(store.data, true);
        if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
            break;
        store.append(bunch);
    }
    import std.conv : to;

    const threads = args.length > 3 ? args[3].to!size_t : totalCPUs - 1;
    auto pool = new TaskPool(threads);
    scope (exit)
        pool.finish(true);
    auto log = new LeasedLog(LogRef(DocumentId(1), 1), store.lease, ScanResources(pool, new ScanProgress));
    const reading = log.reading;
    const all = ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, cast(uint)(reading.snapshot - 1))]));
    const columns = log.columns;
    GC.collect();
    const loadedMb = peakMb();

    long least = long.max;
    string answer;
    foreach (_; 0 .. 3)
    {
        import std.format : format;

        GC.collect();
        const at = MonoTime.currTime;
        final switch (kase)
        {
        case "distinct-id":
        case "groupby-id":
        case "template":
            const grouping = kase == "template" ? compile(Grouping.byTemplate(), columns, reading.clock, "x")
                : compile(Grouping.byExtract(PortableRegex.parse(`id=(\d+)`), 1), columns, reading.clock, "x");
            const groups = log.group(all, grouping, kase != "distinct-id" ? GroupKeep.records : GroupKeep.counts, "x");
            ulong firsts, counts;
            foreach (ref g; groups.groups)
            {
                firsts += g.first;
                counts += g.count;
            }
            answer = format!"%s groups, %s keyless, records %s, firsts %s"(groups.groups.length, groups.keyless,
                counts, firsts);
            break;
        case "top-messages", "top-messages-all":
            import log_algebra.aggregates : topMessages;
            import std.sumtype : match;

            const top = kase == "top-messages" ? topMessages(new OneLog(log), Caveated!ComputedRecords(all), 10).value
                : topMessages(new OneLog(log), Caveated!ComputedRecords(all), size_t.max, /* per */ null,
                    /* least */ true).value;
            import utils.hash64 : hashOf;

            const count = top.fieldIndex("count"), filled = top.fieldIndex("filled"),
                varying = top.fieldIndex("varying");
            long sum;
            string texts; // of the values of the places, where the side has them
            foreach (row; 0 .. top.rowCount)
            {
                sum += top.cell(row, count).match!((long n) => n, _ => 0L);
                foreach (field; [filled, varying])
                    if (field >= 0)
                        texts ~= top.cell(row, field).match!((string s) => s, _ => "") ~ "\n";
            }
            answer = format!"%s rows, records %s, places %016x"(top.rowCount, sum,
                hashOf(cast(const(ubyte)[]) texts));
            break;
        case "blocks-cols":
        case "blocks-id":
            const key = kase == "blocks-cols" ? Key.byColumns(["ecu", "app"])
                : Key.byExtract(PortableRegex.parse(`id=(\d+)`), PortableRegex.parse(`id=(\d+)`), 1);
            const open = Predicate.condition("payload", Check.Contains, ModelValue("started"));
            const close = Predicate.condition("payload", Check.Contains, ModelValue("stopped"));
            const s = blocks(new OneLog(log), Caveated!ComputedRecords(all), open, close, key);
            ulong firsts, lasts;
            foreach (ref span; s.value.spans)
            {
                firsts += span.records.first;
                lasts += span.records.last;
            }
            answer = format!"%s spans, firsts %s, lasts %s"(s.value.length, firsts, lasts);
            break;
        }
        const ms = (MonoTime.currTime - at).total!"msecs";
        if (ms < least)
            least = ms;
    }
    writefln("%s, %s threads: %s ms, peak %s MB, loaded %s MB", kase, threads, least, peakMb(), loadedMb);
    writefln("  answer: %s", answer);
}
