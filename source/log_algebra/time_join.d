//! The records of one set nearest in time to each record of another (nearestOf): the one at
//! or before it and the one at or after it, a record never its own. What relates sets by
//! time in memory builds on it: the neighbours (precededBy, followedBy and their negations),
//! the offsets of clocks (clockOffsets), and later the next record of another set (ASOF).
//! Pure: the times are read before (LogSource.timesOf), put on one axis by the caller.
module log_algebra.time_join;

import domain.document_id : DocumentId;

//! A record of a log at a time on the axis of the caller
struct TimePoint
{
    long t;
    DocumentId log;
    uint record;
}

//! The times of the records nearest to one: at or before it, at or after it
struct Nearest
{
    bool hasBefore;
    long before;
    bool hasAfter;
    long after;
}

//! @brief Orders `points` by their time
void byTime(TimePoint[] points) pure nothrow
{
    import std.algorithm.sorting : sort;

    points.sort!((a, b) => a.t < b.t);
}

//! @returns the times of the records of `ys` (in the order of their times, byTime) nearest to
//!   `x`, at or before and at or after its time; `x` itself is never one
Nearest nearestOf(in TimePoint x, const(TimePoint)[] ys) pure nothrow @nogc
{
    // The first of ys past x's time, and the first at it or past it
    size_t past = ys.length, reaching = ys.length;
    {
        size_t lo = 0, hi = ys.length;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (ys[mid].t > x.t)
                hi = mid;
            else
                lo = mid + 1;
        }
        past = lo;
        lo = 0;
        hi = past;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (ys[mid].t >= x.t)
                hi = mid;
            else
                lo = mid + 1;
        }
        reaching = lo;
    }
    bool self(size_t i) => ys[i].log == x.log && ys[i].record == x.record;

    Nearest n;
    // At or before: the last of [0, past) not x
    for (size_t i = past; i > 0; --i)
        if (!self(i - 1))
        {
            n.hasBefore = true;
            n.before = ys[i - 1].t;
            break;
        }
    // At or after: the first of [reaching, $) not x
    foreach (i; reaching .. ys.length)
        if (!self(i))
        {
            n.hasAfter = true;
            n.after = ys[i].t;
            break;
        }
    return n;
}

@("nearestOf: the nearest records at or before and at or after a time, a record not its own")
unittest
{
    const one = DocumentId(1), two = DocumentId(2);
    const ys = [TimePoint(1, one, 0), TimePoint(3, one, 1), TimePoint(3, one, 2), TimePoint(7, one, 3)];
    assert(nearestOf(TimePoint(3, one, 1), ys) == Nearest(true, 3, true, 3), "the other one of the same time");
    assert(nearestOf(TimePoint(3, two, 1), ys) == Nearest(true, 3, true, 3));
    assert(nearestOf(TimePoint(5, two, 0), ys) == Nearest(true, 3, true, 7));
    assert(nearestOf(TimePoint(0, two, 0), ys) == Nearest(false, 0, true, 1));
    assert(nearestOf(TimePoint(8, two, 0), ys) == Nearest(true, 7, false, 0));
    assert(nearestOf(TimePoint(1, one, 0), ys[0 .. 1]) == Nearest.init, "only itself");
    assert(nearestOf(TimePoint(1, one, 0), null) == Nearest.init);
}

@("byTime: points in the order of their times")
unittest
{
    const one = DocumentId(1);
    auto points = [TimePoint(5, one, 0), TimePoint(1, one, 1), TimePoint(3, one, 2)];
    byTime(points);
    assert(points == [TimePoint(1, one, 1), TimePoint(3, one, 2), TimePoint(5, one, 0)]);
}
