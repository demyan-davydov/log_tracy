//! The clock of a log as the record sets read it (docs/stories/record-sets.md, the explicit
//! clocks of logs): how its time is read (TimeKind: UTC, local without a zone, without a year
//! or a date, since boot) and the offset that puts it on the common axis of the logs of an evaluation; whether
//! the offset was checked. The axis is the first Time column of a log for now. The clocks are
//! given by the evaluation (OpenedLog.clock), the binding keeps them per log.
module log_algebra.clock;

import log_algebra.log_ref : LogRef;
import log_core.log_format : ColumnInfo;
import log_core.log_message : isCounted, TimeKind;
import std.typecons : Nullable;

//! @brief How the record sets read the time of a log. LogClock.init: as its time column, no offset
struct LogClock
{
    TimeKind reading; //!< how the time of the log is read; None: as its time column (of())
    long offset; //!< ns: a time of the log plus it is on the common axis
    bool checked; //!< the offset was checked (given by the model): the clock is aligned with other checked ones

    //! @returns the clock of a log whose times are written in the zone `minutes` east of UTC
    //!   (+120: UTC+2), read as its time column; checked: the zone was given
    static LogClock zoned(int minutes) pure nothrow @nogc
    {
        enum long minute = 60 * 1_000_000_000L;
        return LogClock(TimeKind.None, -minutes * minute, true);
    }

    //! @returns the zone of the log by this clock (read as its time column, of()): the minutes east
    //!   of UTC given (zoned), 0 for a log written in UTC; none if no zone was given to a log of
    //!   another time, or the offset given is no zone
    Nullable!int zoneMinutes() const pure nothrow @nogc
    {
        enum long minute = 60 * 1_000_000_000L;
        if (!checked)
            return reading == TimeKind.Absolute ? Nullable!int(0) : Nullable!int.init;
        if (offset % minute != 0 || offset / minute < -int.max || offset / minute > int.max)
            return Nullable!int.init;
        return Nullable!int(cast(int)(-offset / minute));
    }

    //! @returns true if a zone may be given to the log by this clock (read as its time column):
    //!   its time has a date with a year, written in UTC or local; not one without a year or a date (the
    //!   axis is not common whatever the zone), since boot (another axis) or of no time
    bool takesZone() const pure nothrow @nogc
    {
        return reading == TimeKind.Absolute || reading == TimeKind.Local;
    }

    //! @returns the clock, read as `column` (the kind of the log's time column) if it says nothing
    LogClock of(TimeKind column) const pure nothrow @nogc
    {
        LogClock clock = this;
        if (clock.reading == TimeKind.None)
            clock.reading = column;
        return clock;
    }

    //! @returns the time `ns` of the log on the common axis, saturated at its ends
    long onAxis(long ns) const pure nothrow @nogc
    {
        return plus(ns, offset);
    }

    //! @returns the time `t` of the common axis in the log's own time, saturated at its ends
    long ofAxis(long t) const pure nothrow @nogc
    {
        return offset == long.min ? (t >= 0 ? long.max : plus(t + 1, long.max)) : plus(t, -offset);
    }

    //! @returns true if its time is since boot and no boot of the device was given (checked): on no
    //!   axis of dates, its times are given since boot (histogram, durations, the start of a span)
    bool bootTimeOnly() const pure nothrow @nogc
    {
        return reading == TimeKind.SinceBoot && !checked;
    }

    //! @returns the time `ns` of the log as values give it: its own time since boot by a clock of a
    //!   time since boot alone (bootTimeOnly), else on the common axis (onAxis)
    long valueTime(long ns) const pure nothrow @nogc
    {
        return bootTimeOnly ? ns : onAxis(ns);
    }

    //! @returns true if its times lack their date or year, which is counted from the first record of the log: a time
    //!   written alike in another log may be of another day or year here
    bool datesCounted() const pure nothrow @nogc
    {
        return isCounted(reading);
    }

    //! @returns true if its times are UTC: the log is written in UTC (needs no check), or its
    //!   offset was given (checked: the model was told the zone or the boot of the device)
    bool utc() const pure nothrow @nogc
    {
        return checked || reading == TimeKind.Absolute;
    }
}

//! @returns the clock `clock` read as the first Time column of `columns`, the axis (LogClock.of)
LogClock axisClock(LogClock clock, const(ColumnInfo)[] columns) pure nothrow @nogc
{
    import log_core.column_lookup : firstTimeColumn;

    const axis = firstTimeColumn(columns);
    return clock.of(axis < 0 ? TimeKind.None : columns[axis].timeKind);
}

//! @returns `a + b` saturated at the ends of long, not wrapped: a time plus a duration or an
//!   offset given by a script may be anything
long plus(long a, long b) pure nothrow @nogc
{
    import utils.saturated : saturatedAdd;

    return saturatedAdd(a, b);
}

//! @returns `a - b` saturated at the ends of long, not wrapped: the length between two times
long minus(long a, long b) pure nothrow @nogc
{
    import utils.saturated : saturatedSub;

    return saturatedSub(a, b);
}

//! @returns true if the times of the logs `a` and `b` by their clocks are on one axis: one log,
//!   or both clocks UTC or checked. Else an operation across them goes on, its result marked
//!   (log_algebra/caveats)
bool aligned(in LogRef a, in LogClock clockA, in LogRef b, in LogClock clockB) pure nothrow @nogc
{
    return a.sameLog(b) || (clockA.utc && clockB.utc);
}

@("LogClock: a time of the log on the common axis and back, by its offset")
unittest
{
    const clock = LogClock(TimeKind.Local, -3600 * 1_000_000_000L, true);
    assert(clock.onAxis(5_000_000_000_000) == 5_000_000_000_000 - 3600 * 1_000_000_000L);
    assert(clock.ofAxis(clock.onAxis(77)) == 77);
}

@("LogClock.onAxis: saturated, not wrapped, at the ends of the axis")
unittest
{
    assert(LogClock(TimeKind.Absolute, long.max).onAxis(5) == long.max);
    assert(LogClock(TimeKind.Absolute, long.min).onAxis(-5) == long.min);
    assert(LogClock(TimeKind.Absolute, -10).ofAxis(long.max) == long.max);
}

@("plus: a sum saturated at the ends of long")
unittest
{
    assert(plus(1, 2) == 3 && plus(long.max, 1) == long.max && plus(long.min, -1) == long.min);
    assert(plus(long.max, long.min) == -1);
}

@("minus: a difference saturated at the ends of long")
unittest
{
    assert(minus(5, 3) == 2 && minus(long.max, -1) == long.max && minus(long.min, 1) == long.min);
    assert(minus(0, long.min) == long.max);
}

@("LogClock.utc: a log written in UTC, or one whose offset was given; not a local time or one since boot alone")
unittest
{
    assert(LogClock(TimeKind.Absolute).utc && LogClock(TimeKind.Absolute, 5).utc);
    assert(!LogClock(TimeKind.Local).utc && !LogClock(TimeKind.LocalNoYear).utc && !LogClock(TimeKind.SinceBoot).utc);
    assert(!LogClock(TimeKind.None).utc, "a log without a time");
    assert(LogClock(TimeKind.Local, -3600, true).utc && LogClock(TimeKind.SinceBoot, 5, true).utc, "an offset given");
}

@("LogClock.of: a clock of no reading reads as the time column of its log")
unittest
{
    assert(LogClock().of(TimeKind.Absolute) == LogClock(TimeKind.Absolute));
    assert(LogClock(TimeKind.None, 5).of(TimeKind.Local) == LogClock(TimeKind.Local, 5));
    assert(LogClock(TimeKind.Local, 0, true).of(TimeKind.Absolute) == LogClock(TimeKind.Local, 0, true), "given: kept");
}

@("LogClock.zoned: a log written in a zone east of UTC is on the axis less that much, checked")
unittest
{
    const clock = LogClock.zoned(120);
    assert(clock.checked && clock.reading == TimeKind.None);
    assert(clock.onAxis(3 * 3600 * 1_000_000_000L) == 3600 * 1_000_000_000L, "10:00 at UTC+2 is 08:00 UTC");
    assert(LogClock.zoned(-300).onAxis(0) == 5 * 3600 * 1_000_000_000L);
}

@("LogClock.zoneMinutes: the zone given; 0 for a log written in UTC; none for one of no zone given")
unittest
{
    assert(LogClock.zoned(180).of(TimeKind.Local).zoneMinutes.get == 180);
    assert(LogClock.zoned(-90).of(TimeKind.Absolute).zoneMinutes.get == -90, "a zone given to a log of UTC");
    assert(LogClock.zoned(0).of(TimeKind.Local).zoneMinutes.get == 0);
    assert(LogClock().of(TimeKind.Absolute).zoneMinutes.get == 0);
    assert(LogClock().of(TimeKind.Local).zoneMinutes.isNull && LogClock().of(TimeKind.SinceBoot).zoneMinutes.isNull);
}

@("LogClock.takesZone: a log of a date and a time, of UTC or local; not one without a year, since boot or of no time")
unittest
{
    assert(LogClock().of(TimeKind.Absolute).takesZone && LogClock().of(TimeKind.Local).takesZone);
    assert(LogClock.zoned(60).of(TimeKind.Local).takesZone);
    assert(!LogClock().of(TimeKind.LocalNoYear).takesZone && !LogClock().of(TimeKind.SinceBoot).takesZone);
    assert(!LogClock().of(TimeKind.None).takesZone);
}

@("aligned: one log; two logs of UTC or of offsets checked; else not")
unittest
{
    import domain.document_id : DocumentId;

    const a = LogRef(DocumentId(1), 1), b = LogRef(DocumentId(2), 1);
    const utc = LogClock(TimeKind.Absolute), local = LogClock(TimeKind.Local), checked = LogClock(TimeKind.Local, 7, true);
    assert(aligned(a, local, a, local), "one log");
    assert(aligned(a, utc, b, utc));
    assert(aligned(a, utc, b, checked) && aligned(a, checked, b, checked));
    assert(!aligned(a, utc, b, local) && !aligned(a, local, b, local));
    assert(!aligned(a, LogClock(TimeKind.SinceBoot), b, LogClock(TimeKind.SinceBoot)));
}

@("LogClock.bootTimeOnly: a log whose time is since boot and no boot of the device given; not one of a date")
unittest
{
    assert(LogClock(TimeKind.SinceBoot).bootTimeOnly);
    assert(!LogClock(TimeKind.SinceBoot, 5, true).bootTimeOnly, "the boot given: on the axis of dates");
    assert(!LogClock(TimeKind.Absolute).bootTimeOnly && !LogClock(TimeKind.Local).bootTimeOnly);
}

@("LogClock.valueTime: a time of the log as values give it: since boot of a log of a time since boot alone, else on the axis")
unittest
{
    assert(LogClock(TimeKind.SinceBoot, 5).valueTime(100) == 100, "since boot: its own time");
    assert(LogClock(TimeKind.SinceBoot, 5, true).valueTime(100) == 105, "the boot given: on the axis");
    assert(LogClock(TimeKind.Local, 7, true).valueTime(100) == 107);
}
