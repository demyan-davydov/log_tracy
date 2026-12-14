//! Times as the answers write them: the time of a record as text (timeText, durationText: ISO
//! 8601, an absolute time in the zone of the answers with its offset, a time of unknown zone as
//! the log wrote it, a time since boot and a duration in seconds), and a time of a time column
//! (columnTimeText; domain/time_column finds the time of a record in it); and the times of the server itself: a moment
//! (wallTimeText) and a span in minutes (minutesText).
module mcp.time_text;

import core.time : Duration;
import domain.time_column : TimeColumn;
import log_core.log_message : TimeKind;
import std.datetime.systime : SysTime;
import std.datetime.timezone : TimeZone;
import utils.time_steps : floorDiv;

//! @returns a time of a record as text: an absolute one (nanoseconds since the epoch, UTC)
//!   in `zone` with its UTC offset, `2025-11-03T10:19:51.123+01:00`; a local one as the log
//!   wrote it, without an offset (without a year for LocalNoYear: `11-03 10:19:51.123`); a
//!   time since boot in seconds. Milliseconds unless the time has finer digits: microseconds.
string timeText(long nanoseconds, TimeKind kind, immutable TimeZone zone)
{
    import std.datetime.systime : SysTime, unixTimeToStdTime;
    import std.datetime.timezone : UTC;
    import std.format : format;
    import utils.iso_time : fractionText, isoTimeText;

    if (kind == TimeKind.SinceBoot)
    {
        const micros = (nanoseconds < 0 ? -nanoseconds : nanoseconds) / 1000;
        return format!"%s%s.%06d"(nanoseconds < 0 ? "-" : "", micros / 1_000_000, micros % 1_000_000);
    }
    if (kind == TimeKind.Absolute)
        return isoTimeText(nanoseconds, zone);
    // A local time is stored as if it were UTC: it is written as it is, whatever the zone
    if (kind != TimeKind.LocalNoYear)
        return isoTimeText(nanoseconds, UTC(), false);
    const at = SysTime(unixTimeToStdTime(0) + floorDiv(nanoseconds, 100), UTC());
    return format!"%02d-%02d %02d:%02d:%02d.%s"(at.month, at.day, at.hour, at.minute, at.second,
        fractionText(nanoseconds));
}


//! @returns a duration of `units` 1/unitsPerSecond of a second, in seconds with the digits
//!   of its units: 12345 of 1/10000 s is `1.2345`
string durationText(long units, long unitsPerSecond)
{
    import std.conv : to;
    import std.format : format;

    if (unitsPerSecond <= 1)
        return units.to!string;
    size_t digits;
    long power = 1;
    while (power < unitsPerSecond)
    {
        power *= 10;
        digits++;
    }
    if (power != unitsPerSecond) // the digits of the units would mislead: microseconds
        return format!"%.6f"(cast(double) units / unitsPerSecond);
    const magnitude = units < 0 ? -units : units;
    return format!"%s%s.%0*d"(units < 0 ? "-" : "", magnitude / unitsPerSecond, digits, magnitude % unitsPerSecond);
}

//! @returns a time of the column `column` as the answers write it
string columnTimeText(in TimeColumn column, long time, immutable TimeZone zone)
{
    import log_core.log_format : ColumnKind;

    return column.info.kind == ColumnKind.Time ? timeText(time, column.info.timeKind, zone)
        : durationText(time, column.info.unitsPerSecond);
}

version (unittest)
{
    import core.time : hours, minutes;
    import std.datetime.timezone : SimpleTimeZone, UTC;

    // 2025-11-03T09:19:51Z, in nanoseconds since the epoch
    private enum long moment = 1_762_161_591L * 1_000_000_000;
}

@("timeText: an absolute time in the zone with its offset, milliseconds or finer")
unittest
{
    const plusOne = new immutable SimpleTimeZone(1.hours);
    assert(timeText(moment + 123_000_000, TimeKind.Absolute, plusOne) == "2025-11-03T10:19:51.123+01:00");
    assert(timeText(moment + 123_456_000, TimeKind.Absolute, plusOne) == "2025-11-03T10:19:51.123456+01:00");
    assert(timeText(moment, TimeKind.Absolute, UTC()) == "2025-11-03T09:19:51.000+00:00");
    const minus = new immutable SimpleTimeZone(-(5.hours + 30.minutes));
    assert(timeText(moment, TimeKind.Absolute, minus) == "2025-11-03T03:49:51.000-05:30");
    assert(timeText(-1_000_000, TimeKind.Absolute, UTC()) == "1969-12-31T23:59:59.999+00:00");
}

@("timeText: a local time as written, a time since boot in seconds")
unittest
{
    const plusOne = new immutable SimpleTimeZone(1.hours);
    // A local time is stored as if it were UTC: the zone of the reader changes nothing
    assert(timeText(moment + 5_000_000, TimeKind.Local, plusOne) == "2025-11-03T09:19:51.005");
    const noYear = 973_243_191L * 1_000_000_000; // 2000-11-03T09:19:51 as stored
    assert(timeText(noYear, TimeKind.LocalNoYear, plusOne) == "11-03 09:19:51.000");
    assert(timeText(1_234_567_890_000, TimeKind.SinceBoot, plusOne) == "1234.567890");
    assert(timeText(5_000_000, TimeKind.SinceBoot, plusOne) == "0.005000");
    assert(timeText(-500_000_000, TimeKind.SinceBoot, plusOne) == "-0.500000", "before the start: its sign");
}

@("durationText: seconds with the digits of the units")
unittest
{
    assert(durationText(12_345, 10_000) == "1.2345");
    assert(durationText(5, 10_000) == "0.0005");
    assert(durationText(-12_345, 10_000) == "-1.2345");
    assert(durationText(7, 1) == "7");
    assert(durationText(1500, 1000) == "1.500");
    assert(durationText(2047, 1024) == "1.999023"); // units not a power of ten: six digits
}

//! @returns a moment of the server (an investigation created, a task updated) in ISO 8601, UTC, as the answers write
//!   a time (utils/iso_time): `2026-12-11T10:00:00Z`
string wallTimeText(in SysTime time)
{
    import std.datetime.systime : unixTimeToStdTime;
    import utils.iso_time : isoUtcText;

    return isoUtcText((time.stdTime - unixTimeToStdTime(0)) * 100);
}

//! @returns `time` in whole minutes as text: "1 minute", "10 minutes"
string minutesText(Duration time)
{
    import std.conv : to;

    const minutes = time.total!"minutes";
    return minutes == 1 ? "1 minute" : minutes.to!string ~ " minutes";
}

@("wallTimeText, minutesText: a moment of the server in UTC, a span in minutes")
unittest
{
    import core.time : minutes, seconds;
    import std.algorithm.searching : canFind;

    assert(wallTimeText(SysTime.fromISOExtString("2026-12-11T12:00:00+02:00")).canFind("2026-12-11T10:00:00"));
    assert(minutesText(1.minutes + 30.seconds) == "1 minute" && minutesText(60.minutes) == "60 minutes");
}
