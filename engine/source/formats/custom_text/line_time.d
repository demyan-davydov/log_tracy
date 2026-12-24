//! The time at the start of a text, in the ways logs write it: which way (TimeStyle) is told by a
//! template of lines (formats/custom_text/line_template), never guessed for one line alone.
module formats.custom_text.line_time;

import formats.custom_text.line_signs : isDigit, isLetter;
import log_core.log_message : TimeKind;
import log_core.text.text_parsing : dropUntold, isValidDate, noYear, readChar, readClfDateTime, readDigits, readFraction, readMonthName,
    readNumber, skipSpaces, toEpochNs;

//! A way to write a time; the names are those of a template ({time:ymd})
enum TimeStyle : ubyte
{
    ymd, //!< 2026-10-24 07:56:46,123 +03:00; `/` and `.` in the date, `T` before the time, no zone too; 20261024T075646
    dmy, //!< 24.10.2026 07:56:46; `/` and `-` too, one digit, a year of two, AM and PM
    mdy, //!< 10/24/2026 07:56:46 PM; as dmy, the month first
    yymd, //!< 26/10/24 07:56:46: a year of two digits first; `-` and `.` too
    month, //!< Oct 24 07:56:46, a day of the week before it, a year after it (the name of a zone before that is passed over: "07:56:46 EEST 2026") or after the day ("Oct 24, 2026 07:56:46") or not
    dayMonth, //!< 24 Oct 2026 07:56:46 +0300; `-` and `/` too
    md, //!< 10-24 07:56:46: no year, the month first; `/` too
    dm, //!< 24/10 07:56:46: as md, the day first
    clf, //!< 24/Oct/2026:07:56:46 +0300
    clock, //!< 07:56:46.123: no date
    epoch, //!< since 1970: seconds (a fraction too), ms, us or ns, by the count of digits
}

//! @returns the kind of time `style` is read as unless the lines say another (a zone, a year): the one of a
//!   template that names none
TimeKind usualKind(TimeStyle style) pure nothrow @nogc @safe
{
    final switch (style)
    {
    case TimeStyle.ymd, TimeStyle.dmy, TimeStyle.mdy, TimeStyle.yymd, TimeStyle.dayMonth:
        return TimeKind.Local;
    case TimeStyle.month, TimeStyle.md, TimeStyle.dm:
        return TimeKind.LocalNoYear;
    case TimeStyle.clf, TimeStyle.epoch:
        return TimeKind.Absolute;
    case TimeStyle.clock:
        return TimeKind.LocalNoDate;
    }
}

//! @returns true if a time of `style` may be read as `kind`
bool canHaveKind(TimeStyle style, TimeKind kind) pure nothrow @nogc @safe
{
    if (style == TimeStyle.month)
        return kind == TimeKind.LocalNoYear || kind == TimeKind.Local;
    return kind == usualKind(style) || (usualKind(style) == TimeKind.Local && kind == TimeKind.Absolute);
}

//! What the lines of a log write after the time with a space before it. The words of a message may look the same
//! ("-10 dBm", "PM: suspend", "2048 bytes"), so each is read only if the log is known to write it; the same
//! right after the time ("07:56:46Z", "7:56:46PM") is always of it
struct TimeTail
{
    bool zone; //!< " +0300", " UTC"
    bool halfDay; //!< " PM"
    bool year; //!< TimeStyle.month: " 2026", " EEST 2026"
    //! A comma right after the seconds parts the time from the next cell of a table (",1407,INFO"): no fraction, as it is otherwise
    bool commaParts;

    //! Whatever may be there: to look for a time, not to split a line
    enum TimeTail any = TimeTail(true, true, true);

    //! @returns the tail of the times most of which are read as `kind`
    static TimeTail of(TimeStyle style, TimeKind kind, bool halfDay, bool commaParts) pure nothrow @nogc @safe
    {
        return TimeTail(kind == TimeKind.Absolute, halfDay, style == TimeStyle.month && kind == TimeKind.Local, commaParts);
    }
}

private enum long second = 1_000_000_000L;
private enum long day = 24 * 3600 * second;

//! A date of numbers; its year is log_core's noYear if none is written
struct DateNumbers
{
    uint year, month, day;
}

//! @returns true if `s` begins with a date of numbers that is one in the order of `style` (dmy, mdy, yymd, md, dm):
//!   readTime takes a date of the other order too, if it can be no other
bool isOfOrder(const(char)[] s, TimeStyle style, out DateNumbers date) pure nothrow @nogc @safe
{
    const read = style == TimeStyle.md || style == TimeStyle.dm ? readShortDate(s, style, date.month, date.day)
        : readDate(s, style, date.year, date.month, date.day);
    if (style == TimeStyle.md || style == TimeStyle.dm)
        date.year = noYear;
    return read && isValidDate(date.year, date.month, date.day);
}

//! @brief Reads a time written as `style` from the front of `s`, past it: a word of its own, there is none
//! in "12:30:45abc"
//! @param tail - what may follow the time after a space
//! @param ns, kind - as LogMessage.timeNs and timeKind; a zone makes it Absolute, a year of no time (0001) None
//! @returns false if there is none; `s` is moved partly then
bool readTime(ref const(char)[] s, TimeStyle style, TimeTail tail, out long ns, out TimeKind kind) pure nothrow @nogc @safe
{
    final switch (style)
    {
    case TimeStyle.ymd:
    case TimeStyle.dmy:
    case TimeStyle.mdy:
    case TimeStyle.yymd:
        uint year, month, dayOf;
        long clock;
        auto afterDate = s; // digits that are no compact date are read anew: "2026-1-2"
        const compact = style == TimeStyle.ymd && s.length > 8 && !isDigit(s[8]) && readDigits(afterDate, 8, year);
        if (compact)
        {
            s = afterDate;
            dayOf = year % 100;
            month = year / 100 % 100;
            year /= 10_000;
        }
        if ((!compact && !readDate(s, style, year, month, dayOf)) || !readDateEnd(s)
            || !(compact && readCompactClock(s, tail, clock) || readClock(s, tail, clock)))
            return false;
        // No such month: the date is in the other order, which the first lines of the log may not have told
        if ((style == TimeStyle.dmy || style == TimeStyle.mdy) && month > 12)
            swap(month, dayOf);
        if (!isValidDate(year, month, dayOf))
            return false;
        ns = toEpochNs(year, month, dayOf, clock);
        kind = TimeKind.Local;
        readZone(s, tail.zone, ns, kind);
        dropUntold(ns, kind);
        return ended(s);
    case TimeStyle.month:
        return readMonthTime(s, tail, ns, kind) && ended(s);
    case TimeStyle.dayMonth:
        uint yearOf, monthOf, dayNumber;
        long clockOf;
        if (!readNumber(s, dayNumber) || !readBetween(s) || !readMonthName(s, monthOf) || !readBetween(s)
            || !readNumber(s, yearOf) || yearOf < 1970 || yearOf > 2099 || !readDateEnd(s) || !readClock(s, tail, clockOf)
            || !isValidDate(yearOf, monthOf, dayNumber))
            return false;
        ns = toEpochNs(yearOf, monthOf, dayNumber, clockOf);
        kind = TimeKind.Local;
        readZone(s, tail.zone, ns, kind);
        return ended(s);
    case TimeStyle.md:
    case TimeStyle.dm:
        uint m, d;
        long c;
        if (!readShortDate(s, style, m, d) || !readDateEnd(s) || !readClock(s, tail, c))
            return false;
        if (m > 12) // as above
            swap(m, d);
        if (!isValidDate(noYear, m, d))
            return false;
        ns = toEpochNs(noYear, m, d, c);
        kind = TimeKind.LocalNoYear;
        return ended(s);
    case TimeStyle.clf:
        kind = TimeKind.Absolute;
        if (!readClfDateTime(s, ns))
            return false;
        dropUntold(ns, kind);
        return ended(s);
    case TimeStyle.clock:
        long clock;
        if (!readClock(s, tail, clock))
            return false;
        ns = toEpochNs(noYear, 1, 1, clock);
        kind = TimeKind.LocalNoDate;
        return ended(s);
    case TimeStyle.epoch:
        kind = TimeKind.Absolute;
        return readEpoch(s, ns) && ended(s);
    }
}

// A time is a word of its own: "12:30:45abc" is none
private bool ended(const(char)[] s) pure nothrow @nogc @safe
{
    return s.length == 0 || !(isDigit(s[0]) || isLetter(s[0]) || s[0] == '_');
}

//! @returns true if `s` begins with a date and a time, of any style of TimeStyle with a date but yymd and epoch: they read
//!   as too much else, as does a date of two numbers with the day first (it is taken past the 12th, when it can be no
//!   other); "[" before them or not
bool beginsWithDatedTime(const(char)[] s) pure nothrow @nogc @safe
{
    static immutable TimeStyle[] ofNumbers = [TimeStyle.ymd, TimeStyle.dmy, TimeStyle.dayMonth, TimeStyle.md, TimeStyle.clf];
    static bool reads(const(char)[] left, TimeStyle style)
    {
        long ns;
        TimeKind kind;
        return readTime(left, style, TimeTail.any, ns, kind);
    }

    readChar(s, '[');
    // Asked of every line that goes on with a record: most are told by the first signs
    if (s.length < "10-24 07:56:46".length)
        return false;
    if (isLetter(s[0]))
        return beginsWithThreeLetters(s) && reads(s, TimeStyle.month);
    if (!mayBeginWithDate(s))
        return false;
    foreach (style; ofNumbers)
        if (reads(s, style))
            return true;
    return false;
}

// Whether a date may be in the number at the start of `s`: a sign of dates after 1, 2 or 4 digits, or spaces and the name of a
// month ("12 more" is told here: it would go through every style), or a compact date of 8
private bool mayBeginWithDate(const(char)[] s) pure nothrow @nogc @safe
{
    size_t digits;
    while (digits < s.length && isDigit(s[digits]))
        ++digits;
    if (digits == 8)
        return true;
    if ((digits != 1 && digits != 2 && digits != 4) || digits == s.length)
        return false;
    auto rest = s[digits .. $];
    if (rest[0] == '-' || rest[0] == '/' || rest[0] == '.')
        return true;
    uint month;
    return skipSpaces(rest) && beginsWithThreeLetters(rest) && readMonthName(rest, month);
}

// Whether the word at the start of `s` is as long as the names of months and of days of the week ("Oct", "Sat"): the
// cheapest sign that it is none of them
private bool beginsWithThreeLetters(const(char)[] s) pure nothrow @nogc @safe
{
    return s.length > 3 && isLetter(s[0]) && !isLetter(s[3]);
}

//! @returns true if `s` begins with a time since a start that is past a day ("24:00:01", "125:00:01"): no time of day
bool beginsWithLongClock(const(char)[] s) pure nothrow @nogc @safe
{
    uint hours, minutes, seconds;
    const before = s.length;
    return readNumber(s, hours) && hours > 23 && before - s.length <= 4 && readChar(s, ':') && readDigits(s, 2, minutes)
        && minutes < 60 && readChar(s, ':') && readDigits(s, 2, seconds) && seconds < 60 && ended(s);
}

// Three numbers and one sign between them; the year has four digits (at the end two do, and in front for yymd: of this
// century), the others one or two
private bool readDate(ref const(char)[] s, TimeStyle style, out uint year, out uint month, out uint dayOf) pure nothrow @nogc @safe
{
    const yearFirst = style == TimeStyle.ymd || style == TimeStyle.yymd;
    uint[3] parts;
    bool ofCentury; // the year is written with two digits
    char sign;
    foreach (i, ref part; parts)
    {
        const before = s.length;
        if (!readNumber(s, part))
            return false;
        const digits = before - s.length;
        const isYear = i == (yearFirst ? 0 : 2);
        if (!isYear ? digits > 2 : style == TimeStyle.yymd ? digits != 2 : digits != 4 && (yearFirst || digits != 2))
            return false;
        ofCentury |= isYear && digits == 2;
        if (i == 2)
            break;
        if (s.length == 0 || (i == 0 ? s[0] != '-' && s[0] != '/' && s[0] != '.' : s[0] != sign))
            return false;
        sign = s[0];
        s = s[1 .. $];
    }
    year = parts[yearFirst ? 0 : 2];
    if (ofCentury)
        year += 2000;
    month = parts[style == TimeStyle.mdy ? 0 : 1];
    dayOf = parts[yearFirst ? 2 : style == TimeStyle.dmy ? 0 : 1];
    return true;
}

// Two numbers of two digits, `-` or `/` between them: a date with no year (md, dm)
private bool readShortDate(ref const(char)[] s, TimeStyle style, out uint month, out uint dayOf) pure nothrow @nogc @safe
{
    uint first, last;
    if (!readDigits(s, 2, first) || !(readChar(s, '-') || readChar(s, '/')) || !readDigits(s, 2, last))
        return false;
    month = style == TimeStyle.md ? first : last;
    dayOf = style == TimeStyle.md ? last : first;
    return true;
}

private void swap(ref uint a, ref uint b) pure nothrow @nogc @safe
{
    const had = a;
    a = b;
    b = had;
}

// What parts a day from the name of its month, and that from the year
private bool readBetween(ref const(char)[] s) pure nothrow @nogc @safe
{
    return readChar(s, '-') || readChar(s, '/') || skipSpaces(s);
}

// What parts a date from its time: "T", or a comma or none and spaces
private bool readDateEnd(ref const(char)[] s) pure nothrow @nogc @safe
{
    if (readChar(s, 'T'))
        return true;
    readChar(s, ',');
    return skipSpaces(s);
}

// The no-break spaces some libraries write before AM and PM (Intl of JavaScript: U+202F); no words of a message are parted so
private void skipNoBreakSpace(ref const(char)[] s) pure nothrow @nogc @safe
{
    if (s.length >= 3 && s[0 .. 3] == "\u202F")
        s = s[3 .. $];
    else if (s.length >= 2 && s[0 .. 2] == "\u00A0")
        s = s[2 .. $];
}

// H:MM:SS, a fraction after `.`, `,` (not if tail.commaParts) or `:`, AM or PM (after a space if tail.halfDay)
private bool readClock(ref const(char)[] s, TimeTail tail, out long ns) pure nothrow @nogc @safe
{
    uint[3] parts;
    foreach (i, ref part; parts)
    {
        const before = s.length;
        if ((i > 0 && !readChar(s, ':')) || !readNumber(s, part))
            return false;
        const digits = before - s.length - (i > 0 ? 1 : 0);
        if (digits > 2 || (i > 0 && digits != 2))
            return false;
    }
    uint fraction;
    if (s.length > 1 && (s[0] == '.' || (s[0] == ',' && !tail.commaParts) || (s[0] == ':' && s.length > 3 && isDigit(s[2]) && isDigit(s[3])))
        && isDigit(s[1]))
    {
        s = s[1 .. $];
        if (!readFraction(s, fraction))
            return false;
    }
    auto rest = s;
    skipNoBreakSpace(rest);
    if (tail.halfDay)
        skipSpaces(rest);
    if (rest.length > 1 && (rest[1] | 0x20) == 'm' && ((rest[0] | 0x20) == 'a' || (rest[0] | 0x20) == 'p')
        && ended(rest[2 .. $]) && parts[0] >= 1 && parts[0] <= 12)
    {
        parts[0] = parts[0] % 12 + ((rest[0] | 0x20) == 'p' ? 12 : 0);
        s = rest[2 .. $];
    }
    if (parts[0] > 23 || parts[1] > 59 || parts[2] > 60) // 60: a leap second
        return false;
    ns = ((parts[0] * 60L + parts[1]) * 60 + parts[2]) * second + fraction;
    return true;
}

// HHMMSS and a fraction or not; with none `s` stays
private bool readCompactClock(ref const(char)[] s, TimeTail tail, out long ns) pure nothrow @nogc @safe
{
    auto rest = s;
    uint value, fraction;
    if (!readDigits(rest, 6, value) || (rest.length && isDigit(rest[0])))
        return false;
    if (rest.length > 1 && (rest[0] == '.' || (rest[0] == ',' && !tail.commaParts)) && isDigit(rest[1]))
    {
        rest = rest[1 .. $];
        if (!readFraction(rest, fraction))
            return false;
    }
    const hours = value / 10_000, minutes = value / 100 % 100, seconds = value % 100;
    if (hours > 23 || minutes > 59 || seconds > 60)
        return false;
    ns = ((hours * 60L + minutes) * 60 + seconds) * second + fraction;
    s = rest;
    return true;
}

// Z, UTC, GMT, +HH, +HHMM, +HH:MM, an offset after UTC and GMT too (UTC+3 then), if `spaced` after a space too (not Z and +HH then); with none `s` stays
private void readZone(ref const(char)[] s, bool spaced, ref long ns, ref TimeKind kind) pure nothrow @nogc @safe
{
    auto rest = s;
    if (spaced)
        skipSpaces(rest);
    const apart = rest.length != s.length;
    long offset;
    const named = rest.length >= 3 && (rest[0 .. 3] == "UTC" || rest[0 .. 3] == "GMT");
    if (named)
        rest = rest[3 .. $];
    const signed = rest.length >= 2 && (rest[0] == '+' || rest[0] == '-') && isDigit(rest[1]);
    const twoDigits = signed && rest.length >= 3 && isDigit(rest[2]);
    if (twoDigits || (named && signed))
    {
        const sign = rest[0] == '-' ? -1 : 1;
        const hours = twoDigits ? (rest[1] - '0') * 10 + rest[2] - '0' : rest[1] - '0';
        rest = rest[twoDigits ? 3 : 2 .. $];
        const colon = rest.length >= 3 && rest[0] == ':' ? 1 : 0;
        int minutes;
        if (rest.length >= 2 + colon && isDigit(rest[colon]) && isDigit(rest[colon + 1]))
        {
            minutes = (rest[colon] - '0') * 10 + rest[colon + 1] - '0';
            rest = rest[colon + 2 .. $];
        }
        else if ((apart && !named) || (rest.length > 1 && rest[0] == '.' && isDigit(rest[1])))
            return; // a number
        if (hours > 14 || minutes > 59)
            return;
        offset = sign * (hours * 60L + minutes) * 60 * second;
    }
    else if (rest.length && !apart && !named && rest[0] == 'Z')
        rest = rest[1 .. $];
    else if (!named)
        return;
    if (!ended(rest))
        return;
    s = rest;
    ns -= offset;
    kind = TimeKind.Absolute;
}

private bool readMonthTime(ref const(char)[] s, TimeTail tail, out long ns, out TimeKind kind) pure nothrow @nogc @safe
{
    static immutable string[7] week = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
    foreach (name; week)
        if (s.length > 3 && s[0 .. 3] == name)
        {
            s = s[3 .. $];
            readChar(s, ',');
            if (!skipSpaces(s))
                return false;
            break;
        }
    uint month, dayOf, year;
    long clock;
    if (!readMonthName(s, month) || !skipSpaces(s) || !readNumber(s, dayOf))
        return false;
    readChar(s, ',');
    if (!skipSpaces(s))
        return false;
    kind = readYear(s, year) && skipSpaces(s) ? TimeKind.Local : TimeKind.LocalNoYear;
    if (!readClock(s, tail, clock))
        return false;
    if (kind == TimeKind.LocalNoYear && tail.year)
    {
        auto rest = s;
        if (skipSpaces(rest) && (readYear(rest, year) || (skipZoneName(rest) && readYear(rest, year))))
        {
            s = rest;
            kind = TimeKind.Local;
        }
    }
    const written = kind == TimeKind.Local ? year : noYear;
    if (!isValidDate(written, month, dayOf))
        return false;
    ns = toEpochNs(written, month, dayOf, clock);
    return true;
}

// Four digits, a word of their own; `s` stays where it is without them
private bool readYear(ref const(char)[] s, out uint year) pure nothrow @nogc @safe
{
    auto rest = s;
    if (!readDigits(rest, 4, year) || year < 1970 || year >= 2100 || !ended(rest))
        return false;
    s = rest;
    return true;
}

// "EEST ", as `date` writes it before the year: a name tells no hours, the time stays as written
private bool skipZoneName(ref const(char)[] s) pure nothrow @nogc @safe
{
    size_t n;
    while (n < s.length && s[n] >= 'A' && s[n] <= 'Z')
        ++n;
    if (n < 3 || n > 5)
        return false;
    s = s[n .. $];
    return skipSpaces(s);
}

// The digits tell the unit: 10 are seconds (2001 to 2100), 13 ms, 16 us, 19 ns
private bool readEpoch(ref const(char)[] s, out long ns) pure nothrow @nogc @safe
{
    size_t digits;
    while (digits < s.length && isDigit(s[digits]))
        ++digits;
    if (digits != 10 && digits != 13 && digits != 16 && digits != 19)
        return false;
    ulong value;
    foreach (c; s[0 .. digits])
        value = value * 10 + (c - '0');
    foreach (_; digits .. 19)
        value *= 10;
    if (value < 1_000_000_000UL * second || value >= 4_102_444_800UL * second)
        return false;
    ns = cast(long) value;
    s = s[digits .. $];
    if (digits == 10 && s.length > 1 && s[0] == '.' && isDigit(s[1]))
    {
        uint fraction;
        s = s[1 .. $];
        if (!readFraction(s, fraction))
            return false;
        ns += fraction;
    }
    return true;
}

@("beginsWithDatedTime: a date of any order with a time; not a number, an address, a dump, a word")
unittest
{
    foreach (line; ["2026-10-24 07:56:46 x", "[2026/10/24 07:56:46] x", "20261024T075646 x", "24.10.2026 07:56:46", "24.10.26 07:56:46",
            "1/2/2026 7:56:46 PM", "Oct 24 07:56:46 x", "Sat Oct 24 07:56:46 EEST 2026", "Sat, Oct 24 07:56:46", "24 Oct 2026 07:56:46",
            "4-Oct-2026 07:56:46", "10-24 07:56:46", "24/10 07:56:46", "24/Oct/2026:07:56:46 +0300"])
        assert(beginsWithDatedTime(line), line);
    foreach (line; ["Caused by: java.io.IOException", "0000 48 65 6c 6c 6f 20 77 6f", "192.168.10.20 dev eth0 07:56:46", "12 | 4711 | some name",
            "12 more frames of the pool", "12 October 2026 07:56:46", "Saturday, Oct 24 07:56:46",
            "October 24 07:56:46", "March on 07:56:46", "2026 07:56:46 what", "07:56:46 what else", "10-24", "Octave 07:56:46 what", ""])
        assert(!beginsWithDatedTime(line), line);
}

@("readTime: every style, what follows the time left")
unittest
{
    import std.conv : to;

    static void check(string text, TimeStyle style, long want, TimeKind wantKind, string left = "")
    {
        const(char)[] s = text;
        long ns;
        TimeKind kind;
        assert(readTime(s, style, TimeTail.any, ns, kind), text);
        assert(ns == want, text ~ ": " ~ ns.to!string);
        assert(kind == wantKind, text);
        assert(s == left, text);
    }

    const at = toEpochNs(2026, 10, 24, (7 * 3600 + 56 * 60 + 46) * second);
    enum ms = 1_000_000L;
    with (TimeStyle)
    {
        check("2026-10-24 07:56:46 x", ymd, at, TimeKind.Local, " x");
        check("2026/10/24T07:56:46.5Z", ymd, at + 500 * ms, TimeKind.Absolute);
        check("2026-10-24 07:56:46,735 - x", ymd, at + 735 * ms, TimeKind.Local, " - x");
        check("2026-10-24 07:56:46:487|x", ymd, at + 487 * ms, TimeKind.Local, "|x");
        check("2026-10-24 07:56:46 +0300]", ymd, at - 3 * 3600 * second, TimeKind.Absolute, "]");
        check("2026-10-24 07:56:46-08:00", ymd, at + 8 * 3600 * second, TimeKind.Absolute);
        check("20261024T075646.2500 INFO", ymd, at + 250 * ms, TimeKind.Local, " INFO");
        check("20261024 07:56:46", ymd, at, TimeKind.Local);
        check("24.10.2026 7:56:46", dmy, at, TimeKind.Local);
        check("10/24/2026, 7:56:46 AM x", mdy, at, TimeKind.Local, " x");
        check("10/24/2026 12:56:46 AM", mdy, at - 7 * 3600 * second, TimeKind.Local);
        check("10/24/2026 12:56:46 PM", mdy, at + 5 * 3600 * second, TimeKind.Local);
        check("2026-10-24 07:56:46 UTC x", ymd, at, TimeKind.Absolute, " x");
        check("2026-10-24 07:56:46 GMT", ymd, at, TimeKind.Absolute);
        check("2026-10-24 07:56:46+03 x", ymd, at - 3 * 3600 * second, TimeKind.Absolute, " x");
        check("2026-10-24 07:56:46 +15:00", ymd, at, TimeKind.Local, " +15:00");
        check("10/24/2026 07:56:46 PM", mdy, at + day / 2, TimeKind.Local);
        check("Sat Oct 24 07:56:46 2026 x", month, at, TimeKind.Local, " x");
        check("Oct 24 07:56:46 host", month, toEpochNs(noYear, 10, 24, at % day), TimeKind.LocalNoYear, " host");
        check("Oct 24, 2026 7:56:46 PM x", month, at + day / 2, TimeKind.Local, " x");
        check("Oct 24 2026 07:56:46: x", month, at, TimeKind.Local, ": x");
        check("Sat Oct 24 07:56:46 EEST 2026 x", month, at, TimeKind.Local, " x"); // the name of a zone tells no hours
        check("Oct 24 07:56:46 HOST 26 x", month, toEpochNs(noYear, 10, 24, at % day), TimeKind.LocalNoYear, " HOST 26 x");
        check("24/10/2026 07:56:46", mdy, at, TimeKind.Local); // no month 24: this date is in the other order
        check("10.24.2026 07:56:46", dmy, at, TimeKind.Local);
        check("10/24/26 07:56:46]", mdy, at, TimeKind.Local, "]");
        check("24 Oct 2026 07:56:46 +0300 x", dayMonth, at - 3 * 3600 * second, TimeKind.Absolute, " x");
        check("24-Oct-2026 07:56:46", dayMonth, at, TimeKind.Local);
        check("26/10/24 07:56:46 x", yymd, at, TimeKind.Local, " x");
        check("2026-10-24 07:56:46 GMT+0300 x", ymd, at - 3 * 3600 * second, TimeKind.Absolute, " x");
        check("2026-10-24 07:56:46 UTC+03:00]", ymd, at - 3 * 3600 * second, TimeKind.Absolute, "]");
        check("2026-10-24 07:56:46 GMT-3 x", ymd, at + 3 * 3600 * second, TimeKind.Absolute, " x");
        check("2026-10-24 07:56:46 UTC - x", ymd, at, TimeKind.Absolute, " - x");
        check("10/24/2026, 7:56:46\u202FPM - x", mdy, at + 12 * 3600 * second, TimeKind.Local, " - x");
        check("10/24/2026, 7:56:46\u00A0AM", mdy, at, TimeKind.Local);
        check("2026-1-2 07:56:46 x", ymd, toEpochNs(2026, 1, 2, at % day), TimeKind.Local, " x");
        check("24/10 07:56:46 x", dm, toEpochNs(noYear, 10, 24, at % day), TimeKind.LocalNoYear, " x");
        check("24/10 07:56:46", md, toEpochNs(noYear, 10, 24, at % day), TimeKind.LocalNoYear); // no month 24
        check("10-24 07:56:46.5 x", md, toEpochNs(noYear, 10, 24, at % day) + 500 * ms, TimeKind.LocalNoYear, " x");
        check("24/Oct/2026:07:56:46 +0000]", clf, at, TimeKind.Absolute, "]");
        check("07:56:46.250", clock, toEpochNs(noYear, 1, 1, at % day) + 250 * ms, TimeKind.LocalNoDate);
        check("1645826414 - x", epoch, 1_645_826_414 * second, TimeKind.Absolute, " - x");
        check("1645826414250", epoch, 1_645_826_414 * second + 250 * ms, TimeKind.Absolute);
        check("1645826414.25", epoch, 1_645_826_414 * second + 250 * ms, TimeKind.Absolute);
    }
}

@("readTime: a word after a space is of the time only if the log writes it there; one right after always")
unittest
{
    static string leftOf(const(char)[] s, TimeStyle style, TimeTail tail)
    {
        long ns;
        TimeKind kind;
        assert(readTime(s, style, tail, ns, kind));
        return s.idup;
    }

    enum none = TimeTail.init;
    with (TimeStyle)
    {
        foreach (words; [" -10 dBm", " -1000 rpm", " UTC sync", " PM: suspend"])
            assert(leftOf("2026-10-24 07:56:46" ~ words, ymd, none) == words, words);
        assert(leftOf("Oct 24 07:56:46 2048 bytes", month, none) == " 2048 bytes");
        assert(leftOf("2026-10-24 07:56:46,370,x", ymd, none) == ",x", "a fraction");
        assert(leftOf("2026-10-24 07:56:46,370,x", ymd, TimeTail(commaParts: true)) == ",370,x", "a cell");
        assert(leftOf("20261024T075646,370,x", ymd, TimeTail(commaParts: true)) == ",370,x");
        assert(leftOf("2026-10-24 07:56:46.5,370,x", ymd, TimeTail(commaParts: true)) == ",370,x");
        assert(leftOf("Oct 24 07:56:46 2026 x", month, TimeTail(year: true)) == " x");
        foreach (end; ["Z", "UTC", "+03", "-0800", "PM"])
            assert(leftOf("2026-10-24 07:56:46" ~ end ~ " x", ymd, none) == " x", end);
        foreach (number; [" -10 dBm", " -12.5 V"])
            assert(leftOf("2026-10-24 07:56:46" ~ number, ymd, TimeTail.any) == number, "a zone after a space has its minutes");
    }
}

@("readTime: what is no time of the style")
unittest
{
    static bool reads(const(char)[] s, TimeStyle style)
    {
        long ns;
        TimeKind kind;
        return readTime(s, style, TimeTail.any, ns, kind);
    }

    with (TimeStyle)
    {
        static bool isOfOrder(const(char)[] s, TimeStyle style)
        {
            DateNumbers date;
            return .isOfOrder(s, style, date);
        }

        assert(isOfOrder("10/24/2026 x", mdy) && !isOfOrder("24/10/2026 x", mdy) && isOfOrder("24/10/2026", dmy));
        assert(isOfOrder("05/06/2026", mdy) && isOfOrder("05/06/2026", dmy) && !isOfOrder("x", dmy));
        assert(isOfOrder("26/10/24", yymd) && !isOfOrder("26/10/2024", yymd) && !isOfOrder("26/13/24", yymd));
        assert(isOfOrder("24/10 x", dm) && !isOfOrder("24/10 x", md) && isOfOrder("05-10", md));
        assert(!reads("2026-13-24 07:56:46", ymd) && !reads("2026-10-24", ymd) && !reads("", ymd));
        assert(!reads("32/13/2026 07:56:46", mdy) && !reads("32/13/2026 07:56:46", dmy));
        assert(!reads("24:56:46", clock) && !reads("12:30:45abc", clock) && !reads("12:30", clock));
        assert(!reads("1234567", epoch) && !reads("9999999999", epoch));
    }
}
