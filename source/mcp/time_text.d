//! Times as the model reads and writes them: the time of a record as text (timeText,
//! durationText: ISO 8601, an absolute time in the zone of the answers with its offset, a
//! time of unknown zone as the log wrote it, a time since boot and a duration in seconds),
//! and a time the model gives, read back into what a record stores (readTime, readSeconds:
//! log_core/log_message.TimeKind; a local time is stored as if it were UTC, one without a
//! year in the year 2000). Both ways in one place, so that what an answer shows reads back;
//! and the time column a tool names, its times written and read (domain/time_column finds
//! the time of a record in it).
module mcp.time_text;

import domain.time_column : TimeColumn;
import log_core.log_format : ColumnInfo;
import log_core.log_message : TimeKind;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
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

//! @returns the column of a log named `id`, or its first Time column if `id` is empty
//!   (domain/time_column)
//! @throws ToolError if there is none
TimeColumn timeColumnOf(const(ColumnInfo)[] columns, string id, uint log)
{
    import domain.time_column : NoTimeColumn;
    import mcp.record_text : noColumnError;
    import mcp.session : ToolError;
    import std.format : format;

    TimeColumn column;
    final switch (TimeColumn.find(columns, id, column))
    {
    case NoTimeColumn.none:
        return column;
    case NoTimeColumn.noTimeColumn:
        throw new ToolError(format!"log %s has no time column"(log));
    case NoTimeColumn.unknownColumn:
        throw noColumnError(columns, id, log);
    case NoTimeColumn.notTime:
        throw new ToolError(format!"column %s of log %s is no time: give a time or duration column"(id, log));
    }
}

//! @returns a time of the column `column` as the answers write it
string columnTimeText(in TimeColumn column, long time, immutable TimeZone zone)
{
    import log_core.log_format : ColumnKind;

    return column.info.kind == ColumnKind.Time ? timeText(time, column.info.timeKind, zone)
        : durationText(time, column.info.unitsPerSecond);
}

//! @returns a time the model gave, in the terms of the column `column`; `dateOfLog` set if it
//!   named the time of day only. `day`: a time of the log, for that date
//! @throws ToolError for a wrong one
long readColumnTime(in TimeColumn column, const JSONValue value, string name, immutable TimeZone zone, long day,
    ref bool dateOfLog)
{
    import log_core.log_format : ColumnKind;
    import mcp.session : ToolError;

    const text = givenTimeText(value, name);
    if (column.moment)
    {
        const read = readTime(text, column.info.timeKind, zone, day);
        dateOfLog |= read.dateOfLog;
        return read.nanoseconds;
    }
    try
        return readSeconds(text, column.info.kind == ColumnKind.Time ? 1_000_000_000 : column.info.unitsPerSecond);
    catch (ToolError e)
        throw new ToolError(`"` ~ name ~ `": ` ~ e.msg ~ ": the column " ~ column.info.id ~ " counts seconds");
}

//! @returns the text of a time the model gave: a text, or seconds as a number
//! @throws ToolError for another kind of value
string givenTimeText(const JSONValue value, string name)
{
    import mcp.session : ToolError;
    import std.json : JSONType;

    switch (value.type)
    {
    case JSONType.string:
        return value.str;
    case JSONType.integer:
    case JSONType.uinteger:
    case JSONType.float_:
        return value.toString;
    default:
        throw new ToolError(`"` ~ name ~ `" is a time as a text, or seconds as a number`);
    }
}

//! @returns whether the seconds `from` the model gave are fewer than `to`, as given: before they
//!   are rounded up to the units of a column (readSeconds), where two of one unit become the same
bool secondsBefore(const JSONValue from, const JSONValue to)
{
    import std.conv : convert = to;

    return givenTimeText(from, "from_time").convert!double < givenTimeText(to, "to_time").convert!double;
}

//! A time the model gave, read
struct TimeRead
{
    long nanoseconds; // as a record of its kind stores it
    bool dateOfLog; // it named no date or no year: those are the log's
}

//! @brief Reads a time the model gave for a column of `kind` (Absolute, Local, LocalNoYear):
//! `2025-11-03T10:19:51.123` (or a space for T), with `Z` or an offset `+01:00` for an
//! absolute time (without one: in `zone`); `11-03 10:19:51` without a year (the year of
//! `day`, a time of the log as stored); the time of day only, `10:19` or `10:19:51.123`, on
//! the date of `day`. Seconds and their fraction may be left out.
//! @throws ToolError naming what was wrong and what to give
TimeRead readTime(string text, TimeKind kind, immutable TimeZone zone, long day)
{
    import core.time : minutes;
    import std.datetime.date : Date, DateTime;
    import std.datetime.systime : SysTime, unixTimeToStdTime;
    import std.datetime.timezone : SimpleTimeZone, UTC;
    import mcp.session : ToolError;
    import std.format : format;

    assert(kind == TimeKind.Absolute || kind == TimeKind.Local || kind == TimeKind.LocalNoYear);
    auto reader = TextReader(text);
    void wrong()
    {
        throw new ToolError(format!(`"%s" is no time: give %s (seconds and their fraction may be left out), or the `
            ~ `time of day only, 10:19:51`)(text, kind == TimeKind.LocalNoYear ? "11-03 10:19:51.123"
            : kind == TimeKind.Absolute ? "2025-11-03T10:19:51.123, an offset (+01:00 or Z) after it or not"
            : "2025-11-03T10:19:51.123"));
    }

    TimeRead read;
    // The date of the log, for a time without its date or its year
    const logDay = SysTime(unixTimeToStdTime(0) + floorDiv(day, 100), kind == TimeKind.Absolute ? zone : UTC());
    int year = 2000, month, dayOfMonth;
    bool timeOnly;
    if (reader.digitsAhead == 4 && reader.peek(4) == '-')
    {
        year = reader.number(4);
        reader.take('-') || assert(0);
        month = reader.number(2);
        if (!reader.take('-'))
            wrong();
        dayOfMonth = reader.number(2);
    }
    else if (reader.digitsAhead == 2 && reader.peek(2) == '-')
    {
        month = reader.number(2);
        reader.take('-') || assert(0);
        dayOfMonth = reader.number(2);
        year = logDay.year; // without a year: the log's (2000 for LocalNoYear, as it is stored)
        read.dateOfLog = kind != TimeKind.LocalNoYear;
    }
    else
    {
        // The time of day only: the date of the log
        year = logDay.year;
        month = logDay.month;
        dayOfMonth = logDay.day;
        read.dateOfLog = timeOnly = true;
    }
    if (month < 0 || dayOfMonth < 0)
        wrong();
    if (!timeOnly && !reader.take('T') && !reader.take(' '))
        wrong();
    const hour = reader.number(2);
    if (hour < 0 || !reader.take(':'))
        wrong();
    const minute = reader.number(2);
    if (minute < 0)
        wrong();
    int second;
    long fraction; // nanoseconds
    if (reader.take(':'))
    {
        second = reader.number(2);
        if (second < 0)
            wrong();
        if (reader.take('.'))
        {
            const digits = reader.digitsAhead;
            if (digits == 0 || digits > 9)
                wrong();
            fraction = reader.number(digits);
            foreach (_; digits .. 9)
                fraction *= 10;
        }
    }
    bool hasOffset;
    int offset; // minutes
    if (reader.take('Z'))
        hasOffset = true;
    else if (reader.peek(0) == '+' || reader.peek(0) == '-')
    {
        const sign = reader.peek(0) == '-' ? -1 : 1;
        reader.skip();
        const hours = reader.number(2);
        if (hours < 0 || !reader.take(':'))
            wrong();
        const mins = reader.number(2);
        if (mins < 0 || hours > 23 || mins > 59)
            wrong();
        offset = sign * (hours * 60 + mins);
        hasOffset = true;
    }
    if (!reader.ended)
        wrong();
    if (hasOffset && kind != TimeKind.Absolute)
        throw new ToolError(format!(`"%s": the times of this log have no zone, so no offset: give the time as the log `
            ~ `writes it`)(text));
    if (kind == TimeKind.LocalNoYear)
        year = 2000; // stored so
    // The month first: std.datetime halts the process on a month past 12 (valid!"days")
    if (month < 1 || month > 12)
        throw new ToolError(format!`"%s": no month %s`(text, month));
    if (dayOfMonth < 1 || dayOfMonth > Date(year, month, 1).daysInMonth)
        throw new ToolError(format!`"%s": no day %s in that month`(text, dayOfMonth));
    if (hour > 23)
        throw new ToolError(format!`"%s": no hour %s`(text, hour));
    if (minute > 59)
        throw new ToolError(format!`"%s": no minute %s`(text, minute));
    if (second > 59)
        throw new ToolError(format!`"%s": no second %s`(text, second));

    const wall = DateTime(year, month, dayOfMonth, hour, minute, second);
    immutable TimeZone in_ = kind != TimeKind.Absolute ? UTC() : hasOffset ? new immutable SimpleTimeZone(offset.minutes)
        : zone;
    const at = SysTime(wall, in_);
    read.nanoseconds = (at.stdTime - unixTimeToStdTime(0)) * 100 + fraction;
    return read;
}

// Reads a text from its start
private struct TextReader
{
    string text;
    size_t at;

    // The character `ahead` past the one read next; 0 past the end
    char peek(size_t ahead) const pure nothrow @nogc @safe
    {
        return at + ahead < text.length ? text[at + ahead] : 0;
    }

    // How many digits follow
    size_t digitsAhead() const pure nothrow @nogc @safe
    {
        size_t n;
        while (at + n < text.length && text[at + n] >= '0' && text[at + n] <= '9')
            ++n;
        return n;
    }

    // The number of the `digits` digits next; -1 if there aren't that many (nothing is read then)
    int number(size_t digits) pure nothrow @nogc @safe
    {
        if (digitsAhead < digits)
            return -1;
        int value;
        foreach (_; 0 .. digits)
            value = value * 10 + (text[at++] - '0');
        return value;
    }

    // true and past it if `c` is next
    bool take(char c) pure nothrow @nogc @safe
    {
        if (peek(0) != c)
            return false;
        ++at;
        return true;
    }

    void skip() pure nothrow @nogc @safe
    {
        ++at;
    }

    bool ended() const pure nothrow @nogc @safe
    {
        return at == text.length;
    }
}

//! @returns seconds the model gave (`12.5`) in 1/unitsPerSecond of a second: a time since
//!   boot (unitsPerSecond 10⁹: nanoseconds) or a duration column. Up to a whole unit: a bound of
//!   [from, to) between two units takes in no record outside it. A whole unit written exactly
//!   (0.3 s in tenths), which a double may hold a hair above, stays itself
//! @throws ToolError if it is no number of seconds
long readSeconds(string text, long unitsPerSecond)
{
    import mcp.session : ToolError;
    import std.conv : ConvException, to;
    import std.math : isFinite;
    import utils.saturated : saturatedRound;

    double value;
    try
        value = text.to!double;
    catch (ConvException)
        throw new ToolError(`"` ~ text ~ `" is no number of seconds`);
    if (!isFinite(value))
        throw new ToolError(`"` ~ text ~ `" is no number of seconds`);
    import std.math : abs, ceil, round;

    const units = value * (unitsPerSecond > 0 ? unitsPerSecond : 1);
    const whole = round(units);
    // the error of the text read and multiplied: a few steps of a double at the size of `units`
    const error = 4 * double.epsilon * (abs(units) > 1 ? abs(units) : 1);
    return saturatedRound(abs(units - whole) <= error ? whole : ceil(units));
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


@("readTime: an absolute time with its date, with an offset, Z or in the zone")
unittest
{
    import core.time : hours;
    import std.datetime.timezone : SimpleTimeZone, UTC;

    const plusOne = new immutable SimpleTimeZone(1.hours);
    assert(readTime("2025-11-03T10:19:51+01:00", TimeKind.Absolute, UTC(), 0) == TimeRead(moment));
    assert(readTime("2025-11-03T09:19:51Z", TimeKind.Absolute, plusOne, 0) == TimeRead(moment));
    assert(readTime("2025-11-03 10:19:51.123", TimeKind.Absolute, plusOne, 0) == TimeRead(moment + 123_000_000));
    assert(readTime("2025-11-03T10:19:51.123456789", TimeKind.Absolute, plusOne, 0) == TimeRead(moment + 123_456_789));
    assert(readTime("2025-11-03T10:19", TimeKind.Absolute, plusOne, 0) == TimeRead(moment - 51_000_000_000));
    // What timeText writes reads back
    assert(readTime(timeText(moment + 5_000_000, TimeKind.Absolute, plusOne), TimeKind.Absolute, UTC(), 0)
        == TimeRead(moment + 5_000_000));
}

@("readTime: the time of day only takes the date of the log, in its zone")
unittest
{
    import core.time : hours;
    import std.datetime.timezone : SimpleTimeZone;

    const plusOne = new immutable SimpleTimeZone(1.hours);
    // The log's day: 2025-11-03 at +01:00 (moment is 10:19:51 there)
    assert(readTime("10:19:51", TimeKind.Absolute, plusOne, moment + 7_200_000_000_000) == TimeRead(moment, true));
    assert(readTime("10:19:51.5", TimeKind.Absolute, plusOne, moment) == TimeRead(moment + 500_000_000, true));
    // A date without a year: the year of the log
    assert(readTime("11-03 10:19:51", TimeKind.Absolute, plusOne, moment) == TimeRead(moment, true));
    assert(readTime("11-03T09:19:51", TimeKind.Local, plusOne, moment) == TimeRead(moment, true));
}

@("readTime: a local time as written, without an offset; one without a year in 2000")
unittest
{
    import core.time : hours;
    import std.datetime.timezone : SimpleTimeZone;

    const plusOne = new immutable SimpleTimeZone(1.hours);
    assert(readTime("2025-11-03T09:19:51", TimeKind.Local, plusOne, 0) == TimeRead(moment), "stored as if UTC");
    const noYear = 973_243_191L * 1_000_000_000; // 2000-11-03T09:19:51 as stored
    assert(readTime("11-03 09:19:51", TimeKind.LocalNoYear, plusOne, 0) == TimeRead(noYear));
    assert(readTime(timeText(noYear, TimeKind.LocalNoYear, plusOne), TimeKind.LocalNoYear, plusOne, 0)
        == TimeRead(noYear));
    assert(readTime("09:19:51", TimeKind.LocalNoYear, plusOne, noYear + 3_600_000_000_000) == TimeRead(noYear, true));
}

@("readTime: a wrong time says why and what to give")
unittest
{
    import mcp.tool_testing : errorOf;
    import std.algorithm.searching : canFind;
    import std.datetime.timezone : UTC;

    assert(errorOf(() { readTime("yesterday", TimeKind.Absolute, UTC(), 0); }).canFind("2025-11-03T10:19:51"));
    assert(errorOf(() { readTime("2025-13-03T10:19:51", TimeKind.Absolute, UTC(), 0); }).canFind("month"),
        "a month past 12 is an error, not a halt");
    assert(errorOf(() { readTime("2025-02-30T10:19", TimeKind.Absolute, UTC(), 0); }).canFind("day"));
    assert(errorOf(() { readTime("25:00", TimeKind.Absolute, UTC(), 0); }).canFind("hour"));
    assert(errorOf(() { readTime("10:61", TimeKind.Absolute, UTC(), 0); }).canFind("minute"));
    assert(errorOf(() { readTime("2025-11-03T10:19+01:00", TimeKind.Local, UTC(), 0); }).canFind("offset"));
}

@("readSeconds: seconds in the units of a column, up to a whole unit")
unittest
{
    import mcp.tool_testing : errorOf;

    assert(readSeconds("12.5", 1_000_000_000) == 12_500_000_000);
    assert(readSeconds("1.2345", 10_000) == 12_345);
    assert(readSeconds("1.23454", 10_000) == 12_346, "up to a whole unit");
    assert(readSeconds("1.23451", 10_000) == 12_346);
    assert(readSeconds("0.3", 10) == 3, "a whole unit written exactly: none above it");
    assert(readSeconds("-0.5", 1000) == -500);
    assert(readSeconds("-0.0005", 1000) == 0);
    assert(readSeconds("1000.00041", 10_000) == 10_000_005, "up, of a large value too");
    assert(readSeconds("100000.3", 10) == 1_000_003, "a whole unit of a large value: itself");
    assert(readSeconds("7", 1) == 7);
    assert(readSeconds("1e12", 1_000_000_000) == long.max && readSeconds("-1e12", 1_000_000_000) == long.min);
    assert(errorOf(() { readSeconds("soon", 1000); }).length);
    assert(errorOf(() { readSeconds("nan", 1000); }).length);
}
