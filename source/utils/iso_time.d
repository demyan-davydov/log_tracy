//! A time as ISO 8601 text: nanoseconds since the epoch in a zone, with its offset or as a local
//! time without one (isoTimeText, isoUtcText), the fraction in milliseconds unless the time has
//! finer digits: microseconds (fractionText). One writer for the answers of the MCP tools
//! (mcp/time_text) and for a time a program writes out (log_script, Time.toJSON), so that the
//! model reads one time one way. A time as the script takes it: milliseconds since the epoch (unixMsecs).
module utils.iso_time;

import std.datetime.systime : SysTime;
import std.datetime.timezone : TimeZone;

//! @returns `ns` nanoseconds since the epoch as `2025-11-03T10:19:51.123+01:00` in `zone`, with
//!   its offset; without it (`withOffset` false), as a local time the zone tells
string isoTimeText(long ns, immutable TimeZone zone, bool withOffset = true)
{
    import std.datetime.systime : SysTime, unixTimeToStdTime;
    import std.format : format;
    import utils.time_steps : floorDiv;

    const at = SysTime(unixTimeToStdTime(0) + floorDiv(ns, 100), zone);
    auto text = format!"%04d-%02d-%02dT%02d:%02d:%02d.%s"(at.year, at.month, at.day, at.hour, at.minute, at.second,
        fractionText(ns));
    if (!withOffset)
        return text;
    const offset = at.utcOffset.total!"minutes";
    const sign = offset < 0 ? '-' : '+';
    const magnitude = offset < 0 ? -offset : offset;
    return text ~ format!"%s%02d:%02d"(sign, magnitude / 60, magnitude % 60);
}

//! @returns `ns` nanoseconds since the epoch as UTC: `2025-11-03T09:19:51.123+00:00`
string isoUtcText(long ns)
{
    import std.datetime.timezone : UTC;

    return isoTimeText(ns, UTC());
}

//! @returns the fraction of the second of `ns`: `123` (milliseconds), or `123456` (microseconds)
//!   if the time has finer digits than milliseconds
string fractionText(long ns)
{
    import std.format : format;
    import utils.time_steps : floorMod;

    const micros = floorMod(ns, 1_000_000_000) / 1000;
    return micros % 1000 ? format!"%06d"(micros) : format!"%03d"(micros / 1000);
}

//! @returns `time` as the milliseconds since 1970 in UTC, as the script takes a time (new Date(ms)), whatever its zone
long unixMsecs(SysTime time)
{
    import std.datetime.systime : unixTimeToStdTime;

    enum hnsecsPerMsec = 10_000;
    return (time.stdTime - unixTimeToStdTime(0)) / hnsecsPerMsec;
}

@("unixMsecs: the milliseconds since 1970 in UTC, as Date of the script takes them")
unittest
{
    import core.time : hours, msecs;
    import std.datetime.date : DateTime;
    import std.datetime.timezone : SimpleTimeZone, UTC;

    assert(unixMsecs(SysTime(DateTime(1970, 1, 1), UTC())) == 0);
    assert(unixMsecs(SysTime(DateTime(2026, 12, 13, 10, 41), UTC()) + 7.msecs) == 1_797_158_460_007);
    assert(unixMsecs(SysTime(DateTime(2026, 12, 13, 11, 41), new immutable SimpleTimeZone(1.hours)))
        == 1_797_158_460_000, "the same moment in another zone");
}

@("isoUtcText: UTC with its offset, milliseconds unless finer digits")
unittest
{
    enum long second = 1_000_000_000;
    const at = 1_762_161_591L * second; // 2025-11-03T09:19:51Z
    assert(isoUtcText(at + 123_000_000) == "2025-11-03T09:19:51.123+00:00");
    assert(isoUtcText(at + 123_456_000) == "2025-11-03T09:19:51.123456+00:00");
    assert(isoUtcText(at + 123_456_789) == "2025-11-03T09:19:51.123456+00:00", "nanoseconds below a microsecond cut");
    assert(isoUtcText(-1_000_000) == "1969-12-31T23:59:59.999+00:00", "before the epoch");
}

@("isoTimeText: in a zone with its offset, or as a local time without one")
unittest
{
    import core.time : minutes;
    import std.datetime.timezone : SimpleTimeZone;

    const at = 1_762_161_591L * 1_000_000_000;
    immutable plusOne = new immutable SimpleTimeZone(60.minutes);
    assert(isoTimeText(at, plusOne) == "2025-11-03T10:19:51.000+01:00");
    immutable minusHalf = new immutable SimpleTimeZone(-(5 * 60 + 30).minutes);
    assert(isoTimeText(at, minusHalf) == "2025-11-03T03:49:51.000-05:30");
    assert(isoTimeText(at, plusOne, false) == "2025-11-03T10:19:51.000");
}
