//! Measures what the growth of a log sorted by time costs (the last stage of the time sort): the records added after the
//! order joined at once while they go on in time (order_growth.inOrderEnd, order_tail.planTail/applyTail), the rest
//! merged a batch at a time (order_growth.mergeIntoTail off the lock, ViewIndexes.replaceOrderTail under it).
//! Synthetic times, no log, no format: the views of `n` records sorted from scratch, then four batches of 65 536
//! records each of three kinds, the main view filtered (every second record) or not, the search every tenth one:
//!   jitter - the clock jitters by ±`jitter` µs around 1 ms a record: most records go on, a few go back;
//!   jump   - the clock of the records added starts again at 0: each batch goes before the whole order;
//!   future - one record of the order far in the future: none goes on after it, every batch is merged.
//! Notes of a run: docs/experiments/2026-12-16-time-sort-growth.md. Not of `build.mjs bench`: it reads no log, and
//! there is no side to compare with (the growth of a sorted order is new in the time sort), so it is built by hand.
//!
//! ldc2 -O3 -release -enable-inlining -i -preview=in -preview=dip1000 -preview=dtorfields -Iengine/source -Iutils/source \
//!     scripts/utils/bench_grow.d -of=build/bench_grow && build/bench_grow [n] [jitter]
//! (n: 20 000 000 records by default; jitter: 5000 µs)
module bench_grow;

import core.time : MonoTime;
import domain.index.order_growth : inOrderEnd, mergeIntoTail, MergedTail;
import domain.index.order_tail : OrderTailPlan, planTail;
import domain.index.record_order : RecordSpan;
import domain.index.time_sort : TimesOfRecords;
import domain.index.time_sort_run : OrderChangeEnd, orderViews, ViewOrder;
import domain.index.time_summary : TimeBlocks;
import domain.index.views : OrderedIndexes, ViewIndexes;
import std.conv : to;
import std.exception : enforce;
import std.random : Random, uniform;
import std.stdio : writefln;
import utils.big_memory : BigBuffer;

__gshared long[] times; // of the records, ns: read by timesOf

TimesOfRecords timesOf(size_t n)
{
    return TimesOfRecords(n, TimeBlocks.init, (size_t r, out long ns) nothrow @nogc {
        ns = times[r];
        return true;
    });
}

double msSince(MonoTime start)
{
    return (MonoTime.currTime - start).total!"usecs" / 1000.0;
}

// The records of the filter and the search among [from, to) as the views of `run` hold them
bool inFilter(size_t record) => record % 2 == 0;
bool inSearch(size_t record, bool filtered) => (!filtered || inFilter(record)) && record % 10 == 0;

void run(string kind, size_t n, size_t batch, bool filtered, long jitter)
{
    enum rounds = 4;
    auto rnd = Random(1);
    times = new long[n + rounds * batch];
    foreach (i; 0 .. times.length)
    {
        long t = cast(long) i * 1000 + uniform(-jitter, jitter + 1, rnd);
        if (kind == "jump" && i >= n)
            t = cast(long)(i - n) * 1000 + uniform(-jitter, jitter + 1, rnd); // the clock back to 0
        if (kind == "future" && i == 100)
            t = long.max / 2;
        times[i] = t;
    }
    ViewIndexes views;
    views.filterMain(filtered);
    {
        uint[] main, search;
        foreach (uint r; 0 .. cast(uint) n)
        {
            if (filtered && inFilter(r))
                main ~= r;
            if (inSearch(r, filtered))
                search ~= filtered ? cast(uint) main.length - 1 : r;
        }
        if (filtered)
            enforce(views.appendMain(main));
        enforce(views.appendSearch(search));
    }
    OrderedIndexes next;
    auto start = MonoTime.currTime;
    const end = orderViews(ViewOrder.byTime, timesOf(n), views, () => false, null, next);
    enforce(end == OrderChangeEnd.shown, end.to!string);
    views.exchange(next);
    const sortMs = msSince(start);
    const spans = views.order.spans;

    foreach (round; 0 .. rounds)
    {
        const length = views.order.length;
        const records = n + (round + 1) * batch;
        start = MonoTime.currTime;
        const head = inOrderEnd(timesOf(records), views.order);
        double applyMs = 0;
        if (head > length)
        {
            RecordSpan[1] span = [RecordSpan(cast(uint) length, cast(uint) head)];
            OrderTailPlan plan;
            enforce(views.order.planTail(length, span[], plan));
            const applied = MonoTime.currTime;
            views.appendOrderTail(plan);
            applyMs = msSince(applied);
        }
        const inOrderMs = msSince(start);
        if (head == records)
        {
            writefln("%-7s r%s: all in order, %.2f ms (under the lock %.2f ms)", kind, round, inOrderMs, applyMs);
            continue;
        }
        MergedTail tail;
        start = MonoTime.currTime;
        enforce(mergeIntoTail(timesOf(records), views, views.order.length, () => false,
            (size_t from, size_t to, ref BigBuffer!uint filterRecords, ref BigBuffer!uint searchRecords) {
                foreach (r; from .. to)
                {
                    if (filtered && inFilter(r))
                        filterRecords.append(cast(uint) r);
                    if (inSearch(r, filtered))
                        searchRecords.append(cast(uint) r);
                }
                return true;
            }, tail));
        const offLockMs = msSince(start);
        start = MonoTime.currTime;
        enforce(views.replaceOrderTail(tail.rank, tail.order, tail.filter, tail.search, tail.times));
        const lockMs = msSince(start);
        writefln("%-7s r%s filtered=%s: sort %.0f ms, %s spans; in order %s, %.2f ms; tail of %s ranks, %s spans; "
            ~ "merge off the lock %.1f ms; under the lock %.2f ms; order %s MB",
            kind, round, filtered, sortMs, spans, head - length, inOrderMs, records - tail.rank, tail.spans[].length,
            offLockMs, lockMs, views.order.reservedBytes / 1_000_000);
    }
}

void main(string[] args)
{
    const n = args.length > 1 ? args[1].to!size_t : 20_000_000;
    const jitter = args.length > 2 ? args[2].to!long : 5000;
    foreach (kind; ["jitter", "jump", "future"])
        foreach (filtered; [false, true])
            run(kind, n, 65_536, filtered, jitter);
}
