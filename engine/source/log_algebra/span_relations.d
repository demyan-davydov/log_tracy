//! Relations in time between two lists of spans (overlapping, containing, during): for each
//! span of the first, one span of the second it relates to, if any. Pure: the times are put on
//! one axis by the caller (log_algebra/span_operations). Sorted once and searched: no pair of
//! spans compared one by one.
module log_algebra.span_relations;

import domain.time_search : TimeInterval;

//! @returns for each span of `s`, the index in `t` of a span it shares a time with (bounds
//!   included), or -1
ptrdiff_t[] overlapping(const(TimeInterval)[] s, const(TimeInterval)[] t) pure nothrow
{
    const byStart = Prefix.of(t);
    auto witness = new ptrdiff_t[s.length];
    foreach (i, span; s)
    {
        // Of the spans of t that start by its end, the one that ends last
        const k = byStart.lastStartingBy(span.last);
        witness[i] = k >= 0 && byStart.latestEnd[k].last >= span.first ? byStart.latestEnd[k].index : -1;
    }
    return witness;
}

//! @returns for each span of `s`, the index in `t` of a span that lies within it, or -1
ptrdiff_t[] containing(const(TimeInterval)[] s, const(TimeInterval)[] t) pure nothrow
{
    const byStart = Prefix.of(t);
    auto witness = new ptrdiff_t[s.length];
    foreach (i, span; s)
    {
        // Of the spans of t that start at its start or later, the one that ends first
        const k = byStart.firstStartingFrom(span.first);
        witness[i] = k < t.length && byStart.earliestEnd[k].last <= span.last ? byStart.earliestEnd[k].index : -1;
    }
    return witness;
}

//! @returns for each span of `s`, the index in `t` of a span it lies within, or -1
ptrdiff_t[] during(const(TimeInterval)[] s, const(TimeInterval)[] t) pure nothrow
{
    const byStart = Prefix.of(t);
    auto witness = new ptrdiff_t[s.length];
    foreach (i, span; s)
    {
        // Of the spans of t that start by its start, the one that ends last
        const k = byStart.lastStartingBy(span.first);
        witness[i] = k >= 0 && byStart.latestEnd[k].last >= span.last ? byStart.latestEnd[k].index : -1;
    }
    return witness;
}

// The spans of t by their start, with the latest end of those up to each and the earliest end
// of those from each on
private struct Prefix
{
    static struct End
    {
        long last; // the last time of the span, in it
        ptrdiff_t index; // in t
    }

    long[] starts; // in order
    End[] latestEnd; // of the spans [0, k]
    End[] earliestEnd; // of the spans [k, $)

    static Prefix of(const(TimeInterval)[] t) pure nothrow
    {
        import std.algorithm.sorting : sort;

        auto order = new size_t[t.length];
        foreach (i; 0 .. t.length)
            order[i] = i;
        order.sort!((a, b) => t[a].first < t[b].first);
        Prefix p;
        p.starts = new long[t.length];
        p.latestEnd = new End[t.length];
        p.earliestEnd = new End[t.length];
        foreach (k, i; order)
        {
            p.starts[k] = t[i].first;
            p.latestEnd[k] = k > 0 && p.latestEnd[k - 1].last >= t[i].last ? p.latestEnd[k - 1] : End(t[i].last, i);
        }
        foreach_reverse (k, i; order)
            p.earliestEnd[k] = k + 1 < t.length && p.earliestEnd[k + 1].last <= t[i].last ? p.earliestEnd[k + 1]
                : End(t[i].last, i);
        return p;
    }

    // The first span that starts at `time` or later, or starts.length
    size_t firstStartingFrom(long time) const pure nothrow @nogc
    {
        size_t lo = 0, hi = starts.length;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] < time)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo;
    }

    // The last span that starts at `time` or before, or -1
    ptrdiff_t lastStartingBy(long time) const pure nothrow @nogc
    {
        size_t lo = 0, hi = starts.length;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= time)
                lo = mid + 1;
            else
                hi = mid;
        }
        return cast(ptrdiff_t) lo - 1;
    }
}

@("overlapping: a span of t that shares a time with each span of s, bounds included")
unittest
{
    const s = [TimeInterval(0, 5), TimeInterval(10, 12), TimeInterval(20, 30), TimeInterval(40, 41)];
    const t = [TimeInterval(25, 26), TimeInterval(12, 15), TimeInterval(0, 100)];
    assert(overlapping(s[0 .. 3], t[0 .. 2]) == [-1, 1, 0]);
    assert(overlapping(s, t)[3] == 2);
    assert(overlapping(s, null) == [-1, -1, -1, -1]);
}

@("containing: a span of t that lies within each span of s")
unittest
{
    const s = [TimeInterval(0, 10), TimeInterval(20, 22), TimeInterval(30, 40)];
    const t = [TimeInterval(21, 23), TimeInterval(2, 3), TimeInterval(30, 40)];
    assert(containing(s, t) == [1, -1, 2], "bounds included: equal spans contain each other");
}

@("during: a span of t each span of s lies within")
unittest
{
    const s = [TimeInterval(2, 3), TimeInterval(21, 23), TimeInterval(30, 40)];
    const t = [TimeInterval(20, 22), TimeInterval(0, 10), TimeInterval(30, 40)];
    assert(during(s, t) == [1, -1, 2]);
}

@("containing: a span from the start of the axis")
unittest
{
    assert(containing([TimeInterval(long.min, 10)], [TimeInterval(5, 6)]) == [0]);
}

