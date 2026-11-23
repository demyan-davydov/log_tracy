//! Windows of time on the common axis of the logs of an evaluation (TimeWindows): a window
//! given (window), the neighbourhoods by time of records (around). They have no log: laid on
//! a log, they are the records of it whose time by its clock falls in them (within). They
//! remember the logs whose times made them, with their clocks, to mark what relates them to
//! a log of a clock not aligned (log_algebra/caveats).
module log_algebra.time_windows;

import log_algebra.caveats : Caveats;
import log_algebra.log_ref : LogReading;

public import domain.time_search : TimeInterval; // a window: from, to, both included, ns

//! @brief Windows of time on the common axis, in order and apart (those that overlapped are
//! joined), with the readings of the logs whose times made them. Immutable: copies share the arrays
struct TimeWindows
{
    private immutable(TimeInterval)[] _intervals;
    private immutable(LogReading)[] _sources;
    private Caveats _caveats;

    //! @returns the windows `intervals`, in any order, ordered and joined where they overlap;
    //!   made of the times of the logs `sources` (none: given), with the caveats `caveats`
    static TimeWindows of(const(TimeInterval)[] intervals, const(LogReading)[] sources = null,
        const Caveats caveats = Caveats.init) pure nothrow
    {
        import std.algorithm.sorting : sort;
        import std.exception : assumeUnique;

        auto sorted = intervals.dup;
        sorted.sort!((a, b) => a.from < b.from);
        TimeInterval[] joined;
        foreach (interval; sorted)
        {
            assert(interval.from <= interval.to);
            if (joined.length && interval.from <= joined[$ - 1].to)
            {
                if (interval.to > joined[$ - 1].to)
                    joined[$ - 1].to = interval.to;
            }
            else
                joined ~= interval;
        }
        TimeWindows w;
        w._intervals = assumeUnique(joined);
        w._sources = sources.idup;
        w._caveats = caveats;
        return w;
    }

    //! @returns the windows, in order and apart
    immutable(TimeInterval)[] intervals() const pure nothrow @nogc
    {
        return _intervals;
    }

    //! @returns the readings of the logs whose times made them, with their clocks
    immutable(LogReading)[] sources() const pure nothrow @nogc
    {
        return _sources;
    }

    //! @returns their caveats
    Caveats caveats() const pure nothrow @nogc
    {
        return _caveats;
    }
}

@("TimeWindows.of: the windows in order, those that overlap joined")
unittest
{
    const w = TimeWindows.of([TimeInterval(10, 20), TimeInterval(0, 5), TimeInterval(15, 30), TimeInterval(30, 31),
        TimeInterval(40, 40)]);
    assert(w.intervals == [TimeInterval(0, 5), TimeInterval(10, 31), TimeInterval(40, 40)]);
    assert(TimeWindows.of(null).intervals.length == 0);
}

@("TimeWindows.of: the readings of the logs that made them and their caveats, kept")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;

    const reading = LogReading(LogRef(DocumentId(1), 1), 10);
    const w = TimeWindows.of([TimeInterval(1, 2)], [reading], Caveats(null, true));
    assert(w.sources == [reading] && w.caveats == Caveats(null, true));
}
