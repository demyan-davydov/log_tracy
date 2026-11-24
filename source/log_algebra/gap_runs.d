//! Runs of records by gaps (gapRunsOf): the records of a set, by their key or all together, in
//! runs where no record comes more than a gap of time after the most time of its run so far;
//! the second stage of `gapRuns` (log_algebra/span_operations), pure. A time going back makes
//! no gap, nor does one far back split a run; a run spans the least and the most of its times.
module log_algebra.gap_runs;

import domain.document_id : DocumentId;
import log_algebra.spans : Span, SpanTime;

import log_algebra.log_source : KeyedTime;

//! A record with a time (in the log's own time), and the number of its key
alias GapPoint = KeyedTime;

//! @returns the runs of the records `points` (with a time, in the order of their numbers) of
//!   the log `log` where none comes more than `gap` ns after the most time of the run so far
//!   (of its key if `keyed`); in any order
//! @param points - GapPoint (with a key), or any record with a time (`record`, `ns`: TimedRecord),
//!   not keyed then
Span[] gapRunsOf(Point)(DocumentId log, const(Point)[] points, long gap, bool keyed = false) pure
in (keyed ? is(typeof(Point.init.key)) : true, "a run by a key of points without one")
{
    import log_algebra.clock : minus;
    import utils.interval_set : Interval;

    // The run going of each key, by its number (0 without one): grown as keys come
    static struct Going
    {
        bool going;
        Span run;
    }

    Going[] going;
    Span[] spans;
    foreach (ref point; points)
    {
        static if (is(typeof(point.key)))
            const uint key = keyed ? point.key : 0;
        else
            const uint key = 0;
        if (key >= going.length)
            going.length = key + 1;
        if (going[key].going)
        {
            auto run = &going[key].run;
            // Judged by the most the run reached: a time going back makes no gap, nor does the
            // record after one far back
            if (minus(point.ns, run.time.end) <= gap)
            {
                run.records.last = point.record;
                if (point.ns < run.time.start)
                    run.time.start = point.ns;
                if (point.ns > run.time.end)
                    run.time.end = point.ns;
                continue;
            }
            spans ~= *run;
        }
        Span span;
        span.log = log;
        span.records = Interval(point.record, point.record);
        span.time = SpanTime(point.ns, point.ns);
        going[key] = Going(true, span);
    }
    foreach (ref one; going)
        if (one.going)
            spans ~= one.run;
    return spans;
}

version (unittest)
{
    import utils.interval_set : Interval;

    private Span[] runsOf(const(GapPoint)[] points, long gap, bool keyed = false)
    {
        import std.algorithm.sorting : sort;

        auto spans = gapRunsOf(DocumentId(1), points, gap, keyed);
        spans.sort!((a, b) => a.records.first < b.records.first);
        return spans;
    }
}

@("gapRunsOf: a new run when a record comes more than the gap after the one before it")
unittest
{
    const spans = runsOf([GapPoint(0, 10), GapPoint(1, 12), GapPoint(3, 20), GapPoint(4, 24), GapPoint(7, 27)], 5);
    assert(spans.length == 2);
    assert(spans[0].records == Interval(0, 1) && spans[0].time.start == 10 && spans[0].time.end == 12);
    assert(spans[1].records == Interval(3, 7) && spans[1].time.start == 20 && spans[1].time.end == 27);
    assert(runsOf(null, 5).length == 0);
}

@("gapRunsOf: a time going back makes no gap; the run spans the least and the most of its times")
unittest
{
    const spans = runsOf([GapPoint(0, 10), GapPoint(1, 12), GapPoint(2, 9), GapPoint(3, 13)], 5);
    assert(spans.length == 1 && spans[0].time.start == 9 && spans[0].time.end == 13);
}

@("gapRunsOf: by key, the runs of each key apart, the records of others between them")
unittest
{
    const spans = runsOf([GapPoint(0, 10, 1), GapPoint(1, 11, 2), GapPoint(2, 12, 1), GapPoint(3, 30, 2),
        GapPoint(4, 31, 1)], 5, true);
    assert(spans.length == 4);
    assert(spans[0].records == Interval(0, 2), "a run of its key");
    assert(spans[1].records == Interval(1, 1), "the other key apart");
    assert(spans[2].records == Interval(3, 3) && spans[3].records == Interval(4, 4));
}

@("gapRunsOf: records with their time alone (no key), as timesOf gives them")
unittest
{
    import log_algebra.log_source : TimedRecord;

    auto spans = gapRunsOf(DocumentId(1), [TimedRecord(0, 10), TimedRecord(1, 12), TimedRecord(3, 30)], 5);
    assert(spans.length == 2);
}

@("gapRunsOf: a record far back in time doesn't split a run: the next is judged by the most the run reached")
unittest
{
    const spans = runsOf([GapPoint(0, 10), GapPoint(1, 12), GapPoint(2, 0), GapPoint(3, 14)], 5);
    assert(spans.length == 1 && spans[0].time.start == 0 && spans[0].time.end == 14);
}

@("gapRunsOf: times at the ends of the axis: a gap not wrapped")
unittest
{
    const spans = runsOf([GapPoint(0, long.min + 1), GapPoint(1, long.max)], 5);
    assert(spans.length == 2, "the whole axis apart: a gap");
}

