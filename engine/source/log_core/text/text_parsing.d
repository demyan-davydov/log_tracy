//! Small parsers for the headers of text log lines. Each one reads from the
//! front of `s` and moves it past what it read; on failure `s` may be moved
//! partly, the caller gives up on the line then. No allocation.
module log_core.text.text_parsing;

import log_core.log_message : TimeKind;

//! Reads up to `maxDigits` (at most 9) decimal digits
//! @returns the number of digits read
private size_t readDigitRun(ref const(char)[] s, size_t maxDigits, out uint value) pure nothrow @nogc @safe
{
    size_t n = 0;
    uint result = 0;
    while (n < s.length && n < maxDigits && s[n] >= '0' && s[n] <= '9')
    {
        result = result * 10 + (s[n] - '0');
        ++n;
    }
    value = result;
    s = s[n .. $];
    return n;
}

//! Reads exactly `digits` decimal digits (at most 9)
bool readDigits(ref const(char)[] s, size_t digits, out uint value) pure nothrow @nogc @safe
{
    return readDigitRun(s, digits, value) == digits;
}

//! Reads 1 to 9 decimal digits
bool readNumber(ref const(char)[] s, out uint value) pure nothrow @nogc @safe
{
    return readDigitRun(s, 9, value) > 0;
}

//! Reads 1 to 18 decimal digits, for values past uint (microseconds since boot)
bool readNumber64(ref const(char)[] s, out ulong value) pure nothrow @nogc @safe
{
    size_t n = 0;
    ulong result = 0;
    while (n < s.length && n < 18 && s[n] >= '0' && s[n] <= '9')
    {
        result = result * 10 + (s[n] - '0');
        ++n;
    }
    if (n == 0)
        return false;
    value = result;
    s = s[n .. $];
    return true;
}

//! Reads 1 to `maxDigits` (at most 16) hex digits, in any case
//! @returns the number of digits read, 0 if there was none
size_t readHex(ref const(char)[] s, size_t maxDigits, out ulong value) pure nothrow @nogc @safe
{
    size_t n = 0;
    ulong result = 0;
    while (n < s.length && n < maxDigits && n < 16)
    {
        const c = s[n];
        uint digit;
        if (c >= '0' && c <= '9')
            digit = c - '0';
        else if (c >= 'a' && c <= 'f')
            digit = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F')
            digit = c - 'A' + 10;
        else
            break;
        result = result << 4 | digit;
        ++n;
    }
    value = result;
    s = s[n .. $];
    return n;
}

//! Reads the character `c`
bool readChar(ref const(char)[] s, char c) pure nothrow @nogc @safe
{
    if (s.length == 0 || s[0] != c)
        return false;
    s = s[1 .. $];
    return true;
}

//! Skips spaces; @returns false if there was none
bool skipSpaces(ref const(char)[] s) pure nothrow @nogc @safe
{
    size_t n = 0;
    while (n < s.length && s[n] == ' ')
        ++n;
    s = s[n .. $];
    return n > 0;
}

//! Reads a fraction of a second after the separator: 1 to 9 digits
//! @returns nanoseconds
bool readFraction(ref const(char)[] s, out uint nanoseconds) pure nothrow @nogc @safe
{
    uint value;
    const n = readDigitRun(s, 9, value);
    if (n == 0)
        return false;
    foreach (_; n .. 9)
        value *= 10;
    nanoseconds = value;
    return true;
}

//! Reads an English month abbreviation: "Jan" .. "Dec", in any case
//! @returns the month, 1 to 12
bool readMonthName(ref const(char)[] s, out uint month) pure nothrow @nogc @safe
{
    import std.ascii : toLower;

    static immutable string[12] names = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"
    ];
    if (s.length < 3)
        return false;
    foreach (i, name; names)
    {
        if (toLower(s[0]) == name[0] && toLower(s[1]) == name[1] && toLower(s[2]) == name[2])
        {
            month = cast(uint) i + 1;
            s = s[3 .. $];
            return true;
        }
    }
    return false;
}

//! Reads "Mmm dd hh:mm:ss[.fraction]": a month name, a day padded with a
//! space or a zero, a time of day (syslog, dmesg -T)
bool readMonthDayTime(ref const(char)[] s, out uint month, out uint day, out long timeOfDayNs) pure nothrow @nogc @safe
{
    return readMonthName(s, month) && skipSpaces(s) && readNumber(s, day) && skipSpaces(s)
        && readTimeOfDay(s, timeOfDayNs);
}

//! Reads a word up to the next space, not empty
bool readWord(ref const(char)[] s, out const(char)[] word) pure nothrow @nogc @safe
{
    size_t n = 0;
    while (n < s.length && s[n] != ' ')
        ++n;
    if (n == 0)
        return false;
    word = s[0 .. n];
    s = s[n .. $];
    return true;
}

//! Reads the time of the Common Log Format: "10/Oct/2026:13:55:36 -0700"
//! @returns the moment, nanoseconds since the epoch in UTC
bool readClfDateTime(ref const(char)[] s, out long timeNs) pure nothrow @nogc @safe
{
    uint day, month, year, zoneHours, zoneMinutes;
    long timeOfDay;
    if (!readDigits(s, 2, day) || !readChar(s, '/') || !readMonthName(s, month) || !readChar(s, '/')
        || !readDigits(s, 4, year) || !readChar(s, ':') || !readTimeOfDay(s, timeOfDay)
        || !readChar(s, ' ') || s.length == 0 || (s[0] != '+' && s[0] != '-'))
        return false;
    const sign = s[0] == '-' ? -1 : 1;
    s = s[1 .. $];
    if (!readDigits(s, 2, zoneHours) || !readDigits(s, 2, zoneMinutes) || zoneHours > 23
        || zoneMinutes > 59 || !isValidDate(year, month, day))
        return false;
    const offset = sign * (zoneHours * 60L + zoneMinutes) * 60 * 1_000_000_000L;
    timeNs = toEpochNs(year, month, day, timeOfDay) - offset;
    return true;
}

//! Reads "HH:MM:SS" and an optional ".fraction"
//! @returns nanoseconds since midnight
bool readTimeOfDay(ref const(char)[] s, out long nanoseconds) pure nothrow @nogc @safe
{
    uint hours, minutes, seconds, fraction;
    if (!readDigits(s, 2, hours) || !readChar(s, ':') || !readDigits(s, 2, minutes)
        || !readChar(s, ':') || !readDigits(s, 2, seconds))
        return false;
    if (hours > 23 || minutes > 59 || seconds > 60) // 60: a leap second
        return false;
    if (s.length && (s[0] == '.' || s[0] == ','))
    {
        s = s[1 .. $];
        if (!readFraction(s, fraction))
            return false;
    }
    nanoseconds = ((hours * 60L + minutes) * 60 + seconds) * 1_000_000_000L + fraction;
    return true;
}

//! Reads an ISO 8601 date and time: "YYYY-MM-DDTHH:MM:SS[.fraction]" and an
//! optional zone: "Z", "+HH:MM", "+HHMM", "+HH" (or "-"). A space instead of "T" too.
//! @param timeNs - the time as written, nanoseconds since the epoch as if in UTC
//! @param hasZone - a zone was given: timeNs - zoneOffsetNs is the moment in UTC
bool readIsoDateTime(ref const(char)[] s, out long timeNs, out bool hasZone, out long zoneOffsetNs) pure nothrow @nogc @safe
{
    uint year, month, day;
    long timeOfDay;
    if (!readDigits(s, 4, year) || !readChar(s, '-') || !readDigits(s, 2, month) || !readChar(s, '-')
        || !readDigits(s, 2, day) || s.length == 0 || (s[0] != 'T' && s[0] != ' '))
        return false;
    s = s[1 .. $];
    if (!readTimeOfDay(s, timeOfDay) || !isValidDate(year, month, day))
        return false;
    timeNs = toEpochNs(year, month, day, timeOfDay);

    if (s.length && s[0] == 'Z')
    {
        s = s[1 .. $];
        hasZone = true;
    }
    else if (s.length && (s[0] == '+' || s[0] == '-'))
    {
        const sign = s[0] == '-' ? -1 : 1;
        s = s[1 .. $];
        uint hours, minutes;
        if (!readDigits(s, 2, hours))
            return false;
        // +HH:MM, +HHMM or +HH
        if (readChar(s, ':'))
        {
            if (!readDigits(s, 2, minutes))
                return false;
        }
        else if (s.length >= 2 && s[0] >= '0' && s[0] <= '9')
        {
            if (!readDigits(s, 2, minutes))
                return false;
        }
        if (hours > 23 || minutes > 59)
            return false;
        zoneOffsetNs = sign * (hours * 60L + minutes) * 60 * 1_000_000_000L;
        hasZone = true;
    }
    return true;
}

//! Days since 1970-01-01 of a date of the proleptic Gregorian calendar
//! (H. Hinnant's days_from_civil). Not std.datetime's Date.dayOfGregorianCal:
//! the Date constructor throws, and the callers are nothrow @nogc.
long daysFromCivil(int year, uint month, uint day) pure nothrow @nogc @safe
{
    year -= month <= 2;
    const long era = (year >= 0 ? year : year - 399) / 400;
    const uint yoe = cast(uint)(year - era * 400);
    const uint doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1;
    const uint doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146_097 + doe - 719_468;
}

//! @returns true if the date exists
bool isValidDate(int year, uint month, uint day) pure nothrow @nogc @safe
{
    import std.datetime.date : valid;

    // valid!"days" halts the process on a month out of 1..12 (an assert(0)
    // in std.datetime, kept in release builds): check the month first
    return month >= 1 && month <= 12 && valid!"days"(year, month, day);
}

//! @returns nanoseconds since the epoch of a date and a time of day, as if in UTC; of a date they can't tell (the
//! year 0001 some write for "no time", 9999 for "never") a value dropUntold knows, a zone added to it too
long toEpochNs(int year, uint month, uint day, long timeOfDayNs) pure nothrow @nogc @safe
{
    // The whole years a long of nanoseconds since 1970 holds
    if (year < 1678 || year > 2261)
        return untoldNs;
    return daysFromCivil(year, month, day) * dayNs + timeOfDayNs;
}

private enum long dayNs = 86_400_000_000_000;
private enum long untoldNs = long.min + 2 * dayNs; // toEpochNs: a date it can't tell

//! @brief Seconds and nanoseconds of the second as nanoseconds: since the epoch or since a start
//! @returns false if they don't fit in a long: a broken number, no time
bool secondsToNs(ulong seconds, uint fractionNs, out long ns) pure nothrow @nogc @safe
{
    enum ulong most = long.max / 1_000_000_000 - 1;
    if (seconds > most)
        return false;
    ns = cast(long) seconds * 1_000_000_000 + fractionNs;
    return true;
}

//! @brief The time of a record whose date toEpochNs couldn't tell is none: `ns` is 0 and `kind` None then. For what
//! reads the time of a line, once the zone is counted: the line keeps its other fields
void dropUntold(ref long ns, ref TimeKind kind) pure nothrow @nogc @safe
{
    if (ns >= untoldNs + 2 * dayNs) // more than any zone away: 1678 is months after it
        return;
    ns = 0;
    kind = TimeKind.None;
}

//! @returns up to 8 bytes as a number, another for other bytes of the same length: to compare a few of them at once
ulong bytesKey(const(char)[] bytes) pure nothrow @nogc @safe
in (bytes.length <= 8)
{
    ulong key;
    foreach (c; bytes)
        key = key << 8 | c;
    return key;
}

//! The year of LocalNoYear times (log_message.noYearStart): a leap year, so that Feb 29 exists
enum int noYear = 2000;

@("text parsing: numbers, fractions and times")
unittest
{
    const(char)[] s = "0042x";
    uint v;
    assert(readDigits(s, 4, v) && v == 42 && s == "x");
    s = "12a";
    assert(!readDigits(s, 3, v));
    s = "12345 rest";
    assert(readNumber(s, v) && v == 12345 && s == " rest");
    s = "123";
    assert(readFraction(s, v) && v == 123_000_000);

    long ns;
    s = "14:22:01.123456 x";
    assert(readTimeOfDay(s, ns) && s == " x");
    assert(ns == ((14 * 60 + 22) * 60 + 1) * 1_000_000_000L + 123_456_000);
    s = "14:22:01,5";
    assert(readTimeOfDay(s, ns) && ns % 1_000_000_000 == 500_000_000);
    s = "25:00:00";
    assert(!readTimeOfDay(s, ns));
}

@("text parsing: dates")
unittest
{
    assert(daysFromCivil(1970, 1, 1) == 0);
    assert(daysFromCivil(2000, 3, 1) == 11_017);
    assert(toEpochNs(2026, 11, 3, 0) / 1_000_000_000 == 1_793_664_000);
    assert(isValidDate(2000, 2, 29));
    assert(!isValidDate(2001, 2, 29));
    assert(!isValidDate(2026, 4, 31));
    assert(!isValidDate(2026, 13, 1));
}

@("text parsing: month 0 and day 0 are not dates (and don't halt std.datetime)")
unittest
{
    assert(!isValidDate(2000, 0, 5));
    assert(!isValidDate(2000, 5, 0));
    assert(!isValidDate(2000, 0, 0));
}

@("text parsing: a date nanoseconds since the epoch can't tell is read, its time is none")
unittest
{
    static TimeKind kindOf(string text)
    {
        const(char)[] s = text;
        long ns, zone;
        bool hasZone;
        assert(readIsoDateTime(s, ns, hasZone, zone) && s.length == 0, text);
        ns -= zone;
        auto kind = TimeKind.Absolute;
        dropUntold(ns, kind);
        assert(kind != TimeKind.None || ns == 0);
        return kind;
    }

    foreach (text; ["0001-01-01T00:00:00Z", "0001-01-01T00:00:00+14:00", "1677-12-31 23:59:59-23:59", "2262-01-01 00:00:00",
            "9999-12-31 23:59:59+23:59"])
        assert(kindOf(text) == TimeKind.None, text);
    foreach (text; ["1678-01-01T00:00:00+23:59", "2261-12-31T23:59:59-23:59"])
        assert(kindOf(text) == TimeKind.Absolute, text);
}

@("text parsing: the first moment of the year of times without one is noYearStart")
unittest
{
    import log_core.log_message : noYearLength, noYearStart;

    assert(toEpochNs(noYear, 1, 1, 0) == noYearStart && toEpochNs(noYear + 1, 1, 1, 0) == noYearStart + noYearLength);
}

@("text parsing: month names")
unittest
{
    const(char)[] s = "Nov  3";
    uint month;
    assert(readMonthName(s, month) && month == 11 && s == "  3");
    s = "jan";
    assert(readMonthName(s, month) && month == 1, "any case");
    s = "Foo";
    assert(!readMonthName(s, month));
    s = "No";
    assert(!readMonthName(s, month), "too short");
}

@("text parsing: ISO 8601 date and time with or without a zone")
unittest
{
    enum long second = 1_000_000_000L;
    const local = toEpochNs(2026, 11, 3, ((14 * 60 + 22) * 60 + 1) * second);
    long t, offset;
    bool zone;

    const(char)[] s = "2026-11-03T14:22:01 rest";
    assert(readIsoDateTime(s, t, zone, offset) && s == " rest");
    assert(t == local && !zone);

    s = "2026-11-03T14:22:01.123456+01:00 x";
    assert(readIsoDateTime(s, t, zone, offset) && s == " x");
    assert(t == local + 123_456_000 && zone && offset == 3600 * second);

    s = "2026-11-03T14:22:01Z";
    assert(readIsoDateTime(s, t, zone, offset) && zone && offset == 0 && s.length == 0);

    s = "2026-11-03T14:22:01-0530"; // journalctl short-iso writes no colon
    assert(readIsoDateTime(s, t, zone, offset) && zone && offset == -(5 * 3600 + 30 * 60) * second);

    s = "2026-11-03 14:22:01,5";
    assert(readIsoDateTime(s, t, zone, offset) && t == local + second / 2);

    foreach (bad; ["2026-13-03T14:22:01", "2026-11-03", "2026-11-03T14:22", "Nov  3 14:22:01",
            "2026-11-03T14:22:01+1"])
    {
        s = bad;
        assert(!readIsoDateTime(s, t, zone, offset), bad);
    }
}

@("text parsing: an ISO 8601 zone of hours only")
unittest
{
    long t, offset;
    bool zone;
    const(char)[] s = "2026-11-03T14:22:01+01 host";
    assert(readIsoDateTime(s, t, zone, offset) && s == " host");
    assert(zone && offset == 3600 * 1_000_000_000L);

    s = "2026-11-03T14:22:01-05";
    assert(readIsoDateTime(s, t, zone, offset) && offset == -5 * 3600 * 1_000_000_000L);
}

@("text parsing: 64-bit numbers")
unittest
{
    const(char)[] s = "12345678901,x";
    ulong v;
    assert(readNumber64(s, v) && v == 12_345_678_901 && s == ",x");
    s = "999999999999999999";
    assert(readNumber64(s, v) && v == 999_999_999_999_999_999);
    s = "x";
    assert(!readNumber64(s, v));
}

@("text parsing: month, day and time; words")
unittest
{
    uint month, day;
    long time;
    const(char)[] s = "Nov  3 14:22:01.5 host";
    assert(readMonthDayTime(s, month, day, time) && s == " host");
    assert(month == 11 && day == 3 && time == ((14 * 60 + 22) * 60 + 1) * 1_000_000_000L + 500_000_000);
    s = "Jan 03 00:00:00";
    assert(readMonthDayTime(s, month, day, time) && day == 3);
    s = "Nov 3";
    assert(!readMonthDayTime(s, month, day, time));

    const(char)[] word;
    s = "host rest";
    assert(readWord(s, word) && word == "host" && s == " rest");
    s = " leading";
    assert(!readWord(s, word));
}

@("text parsing: the time of the Common Log Format")
unittest
{
    enum long hour = 3600 * 1_000_000_000L;
    long t;
    const(char)[] s = "10/Oct/2026:13:55:36 -0700]";
    assert(readClfDateTime(s, t) && s == "]");
    assert(t == toEpochNs(2026, 10, 10, ((13 * 60 + 55) * 60 + 36) * 1_000_000_000L) + 7 * hour);

    s = "01/Jan/2026:00:00:00 +0100";
    assert(readClfDateTime(s, t) && t == toEpochNs(2026, 1, 1, 0) - hour);

    foreach (bad; ["10/Foo/2026:13:55:36 -0700", "32/Oct/2026:13:55:36 -0700", "10/Oct/2026:13:55:36"])
    {
        s = bad;
        assert(!readClfDateTime(s, t), bad);
    }
}

@("text parsing: hex numbers")
unittest
{
    const(char)[] s = "18fef100#01";
    ulong v;
    assert(readHex(s, 8, v) == 8 && v == 0x18FEF100 && s == "#01");
    s = "DEADBEEF";
    assert(readHex(s, 2, v) == 2 && v == 0xDE && s == "ADBEEF", "at most maxDigits");
    s = "#";
    assert(readHex(s, 8, v) == 0 && s == "#");
    s = "FFFFFFFFFFFFFFFF";
    assert(readHex(s, 16, v) == 16 && v == ulong.max);
}
