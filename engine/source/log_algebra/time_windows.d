//! Windows of time on the common axis of the logs of an evaluation (TimeWindows): a window
//! given (window), the neighbourhoods by time of records (around). They have no log: laid on
//! a log, they are the records of it whose time by its clock falls in them (within). They
//! remember the logs whose times made them, with their clocks, to mark what relates them to
//! a log of a clock not aligned (log_algebra/caveats).
//! A window is [from, end) to a program and to the model: its end is the first time past it. It is
//! kept with both of its times in (TimeInterval [from, end - 1], as domain/time_search searches);
//! upTo makes one of what is given, endOf tells its end, inOwnTime lays them on a log's own time.
//! A window around a record is [t - before, t + after) too; a window of a span holds its last
//! record: it ends a microsecond past it (through), a time the model sees to the microsecond and
//! gives back as it is.
module log_algebra.time_windows;

import log_algebra.clock : LogClock;
import log_algebra.log_ref : LogReading;

import domain.time_search : TimeInterval; // a window kept: from, to, both included, ns

//! @brief Windows of time on the common axis, in order and apart (those that overlapped are
//! joined), with the readings of the logs whose times made them. Immutable: copies share the arrays
struct TimeWindows
{
    private immutable(TimeInterval)[] _intervals;
    private immutable(LogReading)[] _sources;

    //! @returns the windows `intervals`, in any order, ordered and joined where they overlap or
    //!   touch (one ends where the next begins); made of the times of the logs `sources` (none: given)
    static TimeWindows of(const(TimeInterval)[] intervals, const(LogReading)[] sources = null) pure nothrow
    {
        import std.algorithm.sorting : sort;
        import std.exception : assumeUnique;

        auto sorted = intervals.dup;
        sorted.sort!((a, b) => a.first < b.first);
        TimeInterval[] joined;
        foreach (interval; sorted)
        {
            import utils.saturated : saturatedAdd;

            assert(interval.first <= interval.last);
            if (joined.length && interval.first <= saturatedAdd(joined[$ - 1].last, 1))
            {
                if (interval.last > joined[$ - 1].last)
                    joined[$ - 1].last = interval.last;
            }
            else
                joined ~= interval;
        }
        TimeWindows w;
        w._intervals = assumeUnique(joined);
        w._sources = sources.idup;
        return w;
    }

    //! @returns the windows, in order and apart
    immutable(TimeInterval)[] intervals() const pure nothrow @nogc
    {
        return _intervals;
    }

    //! @returns the window [from, end) as it is kept, both of its times in (from < end)
    static TimeInterval upTo(long from, long end) pure nothrow @nogc @safe
    {
        assert(from < end);
        return TimeInterval(from, end - 1);
    }

    //! @returns the window from `from` through the time `last`, `last` in it: its end a microsecond
    //!   past it, a time the model sees (in text, to the microsecond) and gives back as it is
    static TimeInterval through(long from, long last) pure nothrow @nogc @safe
    {
        import utils.saturated : saturatedAdd;

        assert(from <= last);
        return upTo(from, saturatedAdd(last, 1000));
    }

    //! @returns the end of the window `window` kept: the first time past it; long.max at the end of
    //!   the axis
    static long endOf(in TimeInterval window) pure nothrow @nogc @safe
    {
        import utils.saturated : saturatedAdd;

        return saturatedAdd(window.last, 1);
    }

    //! @returns true if they are given (timeWindow), made of the times of no log
    bool given() const pure nothrow @nogc
    {
        return _sources.length == 0;
    }

    //! @returns true if each log they are made of has a time since boot alone (LogClock.bootTimeOnly): such a clock has no
    //!   offset, so their ends are times since boot, no dates. Of logs of both kinds, or given: false, the ends are read
    //!   as dates
    bool sinceBoot() const pure nothrow @nogc
    {
        foreach (ref made; _sources)
            if (!made.clock.bootTimeOnly)
                return false;
        return !given;
    }

    //! @returns the readings of the logs whose times made them, with their clocks
    immutable(LogReading)[] sources() const pure nothrow @nogc
    {
        return _sources;
    }

    //! @returns the windows in the own time of a log read by `clock` (LogClock.ofAxis), in order
    //!   and apart as LogSource.inTimes takes them: those an end of the log's time made meet are
    //!   joined. An end of the axis is the end of the log's own time: the axis saturates there,
    //!   its time stands for every own time past it
    TimeInterval[] inOwnTime(in LogClock clock) const pure nothrow
    {
        TimeInterval[] own;
        own.reserve(_intervals.length);
        foreach (w; _intervals)
        {
            const window = TimeInterval(w.first == long.min ? long.min : clock.ofAxis(w.first),
                w.last == long.max ? long.max : clock.ofAxis(w.last));
            if (own.length && window.first <= own[$ - 1].last)
                own[$ - 1].last = window.last > own[$ - 1].last ? window.last : own[$ - 1].last;
            else
                own ~= window;
        }
        return own;
    }
}

@("TimeWindows.of: the windows in order, those that overlap or touch joined")
unittest
{
    const w = TimeWindows.of([TimeInterval(10, 20), TimeInterval(0, 5), TimeInterval(15, 30), TimeInterval(30, 31),
        TimeInterval(32, 33), TimeInterval(40, 40)]);
    assert(w.intervals == [TimeInterval(0, 5), TimeInterval(10, 33), TimeInterval(40, 40)]);
    assert(TimeWindows.of([TimeInterval(0, long.max), TimeInterval(long.max, long.max)]).intervals
        == [TimeInterval(0, long.max)], "at the end of the axis");
    assert(TimeWindows.of(null).intervals.length == 0);
}

@("TimeWindows: a window [from, end) as the outside gives and sees it, kept with both of its times in")
unittest
{
    assert(TimeWindows.upTo(10, 20) == TimeInterval(10, 19));
    assert(TimeWindows.endOf(TimeInterval(10, 19)) == 20);
    assert(TimeWindows.endOf(TimeInterval(10, 10)) == 11, "a window of one time");
    assert(TimeWindows.endOf(TimeInterval(10, long.max)) == long.max, "saturated");
}

@("TimeWindows.through: a window through its last time, its end a microsecond past it")
unittest
{
    assert(TimeWindows.endOf(TimeWindows.through(10, 20)) == 1020);
    assert(TimeWindows.through(10, 10) == TimeInterval(10, 1009), "a point: the microsecond from it");
    assert(TimeWindows.endOf(TimeWindows.through(10, long.max - 5)) == long.max, "saturated");
}

@("TimeWindows.of: the readings of the logs that made them, kept")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;

    const reading = LogReading(LogRef(DocumentId(1), 1), 10);
    const w = TimeWindows.of([TimeInterval(1, 2)], [reading]);
    assert(w.sources == [reading]);
}

@("TimeWindows.inOwnTime: an end of the axis stays an end of the log's own time")
unittest
{
    import log_core.log_message : TimeKind;

    enum long second = 1_000_000_000;
    const late = LogClock(TimeKind.None, 10 * second, true);
    assert(TimeWindows.of([TimeInterval(long.max - 1, long.max)]).inOwnTime(late)
        == [TimeInterval(long.max - 1 - 10 * second, long.max)]);
    const early = LogClock(TimeKind.None, -10 * second, true);
    assert(TimeWindows.of([TimeInterval(long.min, long.min + 1)]).inOwnTime(early)
        == [TimeInterval(long.min, long.min + 1 + 10 * second)]);
}
