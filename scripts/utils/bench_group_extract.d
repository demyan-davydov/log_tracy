//! Measures LogSource.group of the record sets by a value extracted (one regular expression a
//! record) against a scan by the same expression, a group by template, and a where then a group
//! (two passes): the store of a log loaded whole, a LeasedLog over it, a pool of all the cores
//! but one (or the threads given), the best of 3 (docs/experiments/2026-11-23-group-extract.md;
//! the log of DLT of `gen-log`, with its `id=<n>` and `failed`).
//!
//! ldc2 -O3 -release -enable-inlining -i -preview=in -preview=dip1000 -preview=dtorfields -Isource \
//!     -I ~/.dub/packages/dxml/0.4.5/dxml/source -J. -Jresources \
//!     scripts/utils/bench_group_extract.d -of=/tmp/bench_group_extract && /tmp/bench_group_extract <log> [threads]
import core.time : MonoTime;
import std.stdio : writefln;
import std.parallelism : TaskPool, totalCPUs;

import domain.document_id : DocumentId;
import domain.index.match_scan : ScanProgress;
import domain.index.record_store : RecordStore;
import formats.registry : detectFormat;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.grouping : compile, Grouping;
import log_algebra.leased_log : LeasedLog, ScanResources;
import log_algebra.log_ref : LogRef;
import log_algebra.log_source : Direction, noLimit;
import log_algebra.numbers : RecordNumbers, Run;
import log_algebra.predicate : compile, Predicate;
import log_core.byte_source : FileSource;
import utils.portable_regex : PortableRegex;

void main(string[] args)
{
    const path = args[1];
    auto source = new FileSource(path);
    auto format = detectFormat(path, source.data);
    auto store = new RecordStore(source, format);
    auto started = MonoTime.currTime;
    for (;;)
    {
        const bunch = store.findRecords(store.data, true);
        if (bunch.found.count == 0 && bunch.found.next == store.scannedBytes)
            break;
        store.append(bunch);
    }
    writefln("%s: %s records, loaded in %s ms", path, store.records.length,
        (MonoTime.currTime - started).total!"msecs");

    import std.conv : to;

    auto pool = new TaskPool(args.length > 2 ? args[2].to!size_t : totalCPUs - 1);
    scope (exit)
        pool.finish(true);
    auto log = new LeasedLog(LogRef(DocumentId(1), 1), store.lease, ScanResources(pool, new ScanProgress));
    const reading = log.reading;
    const all = ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, cast(uint)(reading.snapshot - 1))]));
    const columns = log.columns;

    long best(scope void delegate() run)
    {
        long least = long.max;
        foreach (_; 0 .. 3)
        {
            const at = MonoTime.currTime;
            run();
            const ms = (MonoTime.currTime - at).total!"msecs";
            if (ms < least)
                least = ms;
        }
        return least;
    }

    const idRe = PortableRegex.parse(`id=(\d+)`);
    const failedRe = PortableRegex.parse(`(failed)`);
    const idFilter = compile(Predicate.matching("payload", PortableRegex.parse(`id=\d+`)), columns, "where");
    const failedFilter = compile(Predicate.matching("payload", PortableRegex.parse(`failed`)), columns, "where");
    const byId = compile(Grouping.byExtract(idRe, 1), columns, reading.clock, "groupBy");
    const byTemplate = compile(Grouping.byTemplate(), columns, reading.clock, "topMessages");

    size_t found, groups;
    writefln("where id=\\d+ (one regex): %s ms, %s records", best({
        found = log.scan(all, idFilter, noLimit, Direction.forward, "where").numbers.length;
    }), found);
    writefln("where failed: %s ms, %s records", best({
        found = log.scan(all, failedFilter, noLimit, Direction.forward, "where").numbers.length;
    }), found);
    writefln("group by extract id, no records (distinct): %s ms, %s groups", best({
        groups = log.group(all, byId, false, "distinct").groups.length;
    }), groups);
    writefln("group by extract id, with records (groupBy): %s ms, %s groups", best({
        groups = log.group(all, byId, true, "groupBy").groups.length;
    }), groups);
    writefln("group by template, with records (topMessages): %s ms, %s groups", best({
        groups = log.group(all, byTemplate, true, "topMessages").groups.length;
    }), groups);
    writefln("where failed, then group by extract id (two passes): %s ms, %s groups", best({
        const base = log.scan(all, failedFilter, noLimit, Direction.forward, "where");
        groups = log.group(base, byId, true, "groupBy").groups.length;
    }), groups);
    writefln("group by extract (failed) on all, with records: %s ms, %s groups", best({
        groups = log.group(all, compile(Grouping.byExtract(failedRe, 1), columns, reading.clock, "groupBy"), true,
            "groupBy").groups.length;
    }), groups);
}
