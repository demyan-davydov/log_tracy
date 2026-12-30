//! LogcatFormat: the output of Android `adb logcat` (threadtime, brief) as a LogFormat.
module formats.logcat;

import log_core.log_format;
import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage, TimeKind;
import log_core.text.text_format;
import log_core.text.text_parsing;

//! Field indexes of a logcat record in LogMessage
enum LogcatField : ubyte
{
    Pid, // number
    Tid, // number
    Tag, // text
}

//! How the user and the settings know LogcatFormat
enum FormatInfo logcatFormatInfo = FormatInfo("logcat", "Android logcat", "ADB");

//! Output of Android `adb logcat`, a record per line:
//!   threadtime (default): "11-03 14:22:01.123  1234  1250 I Tag     : message"
//!                         "2026-11-03 14:22:01.123 ..." with -v year
//!   brief:                "I/Tag     ( 1234): message"
//! Lines that don't fit ("--------- beginning of main") keep their text as
//! the payload.
final class LogcatFormat : TextFormat
{
    //! How most lines are written: the time column is of the kind of their times. Both variants with a time read a
    //! line of the other too, which keeps its own kind. Kept by the settings: a new one goes last
    enum Variant
    {
        Threadtime, // most times without a year
        Brief, // no time, no thread
        ThreadtimeYear, // most times with a year (-v year)
    }

    private immutable Variant _variant;

    private static ColumnInfo[] threadtimeColumns(TimeKind kind) pure => [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, kind),
        ColumnInfo("pid", "PID", ColumnKind.Integer, LogcatField.Pid, hint: "Process ID"),
        ColumnInfo("tid", "TID", ColumnKind.Integer, LogcatField.Tid, hint: "Thread ID"),
        ColumnInfo("level", "Level", ColumnKind.Level, -1),
        ColumnInfo("tag", "Tag", ColumnKind.Text, LogcatField.Tag, isApp: true),
        ColumnInfo("payload", "Message", ColumnKind.Payload),
    ];
    private static immutable ColumnInfo[] _noYearColumns = threadtimeColumns(TimeKind.LocalNoYear);
    private static immutable ColumnInfo[] _yearColumns = threadtimeColumns(TimeKind.Local);

    private static immutable ColumnInfo[] _briefColumns = [
        ColumnInfo("pid", "PID", ColumnKind.Integer, LogcatField.Pid, hint: "Process ID"),
        ColumnInfo("level", "Level", ColumnKind.Level, -1),
        ColumnInfo("tag", "Tag", ColumnKind.Text, LogcatField.Tag, isApp: true),
        ColumnInfo("payload", "Message", ColumnKind.Payload),
    ];

    this(Variant variant) pure nothrow @nogc @safe
    {
        super(false); // every line has its own header
        _variant = variant;
    }

    Variant variant() const pure nothrow @nogc @property
    {
        return _variant;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return logcatFormatInfo;
    }

    override const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        final switch (_variant)
        {
        case Variant.Threadtime:
            return _noYearColumns;
        case Variant.ThreadtimeYear:
            return _yearColumns;
        case Variant.Brief:
            return _briefColumns;
        }
    }

    //! The time of a line decodeText takes, by its head and the end of its tag, nothing built: asked of every
    //! record. A line of brief has none
    protected override bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
    {
        ThreadtimeHead head;
        if (_variant == Variant.Brief || !readThreadtimeHead(line, head) || tagEnd(line[head.tagAt .. $]) == noTag)
            return false;
        ns = head.timeNs;
        kind = head.timeKind;
        return kind != TimeKind.None;
    }

    //! The "):" of brief ends its tag; the ':' of threadtime does with the space after it, which may not have come (tagEnd)
    protected override bool columnsAreFinal(const(char)[] lineStart) const nothrow @nogc
    {
        LogcatLine line;
        if (_variant == Variant.Brief)
            return parseBrief(lineStart, line);
        ThreadtimeHead head;
        if (!readThreadtimeHead(lineStart, head))
            return false;
        const end = tagEnd(lineStart[head.tagAt .. $]);
        return end != noTag && head.tagAt + end + 1 < lineStart.length;
    }

    override bool givesDateKeys() const pure nothrow @nogc
    {
        return _variant == Variant.Threadtime;
    }

    mixin DateKeysBy!dateKey;

    //! "12-31 " as its bytes; a line with a year ("2026-12-31 ") has no such date
    private static ulong dateKey(const(char)[] start) pure nothrow @nogc @safe
    {
        import log_core.text.text_parsing : bytesKey;

        if (start.length > 4 && start[4] == '-')
            return noDate;
        return start.length >= 6 && start[2] == '-' && start[5] == ' ' ? bytesKey(start[0 .. 5]) : 0;
    }

    protected override bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc
    {
        msg.beginRecord();

        LogcatLine line;
        if (!parse(text, line))
            return decodeAsPlainText(msg, text);

        msg.timeNs = line.timeNs;
        msg.timeKind = line.timeKind;
        msg.level = line.level;
        msg.setNumber(LogcatField.Pid, line.pid);
        msg.setNumber(LogcatField.Tid, line.tid);
        msg.setText(LogcatField.Tag, line.tag);
        auto builder = msg.payloadBuilder();
        builder.appendUtf8(line.message);
        return true;
    }

    //! Parses a line of the variant (decodeText); timeOfText reads the same head and tag of threadtime
    private bool parse(const(char)[] text, out LogcatLine line) const nothrow @nogc
    {
        return _variant == Variant.Brief ? parseBrief(text, line) : parseThreadtime(text, line);
    }
}

final class LogcatDetector : FormatDetector
{
    override const(int)[] variants() const pure nothrow
    {
        import std.traits : EnumMembers;

        int[] all;
        foreach (variant; EnumMembers!(LogcatFormat.Variant))
            all ~= variant;
        return all;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return logcatFormatInfo;
    }

    override Detection detect(string path, const(ubyte)[] head) const
    {
        size_t lines, threadtime, withYear, brief;
        LogcatLine parsed;
        forEachSampleLine(head, (const(char)[] line) {
            if (line.length == 0 || isDivider(line))
                return;
            ++lines;
            if (parseThreadtime(line, parsed))
            {
                ++threadtime;
                withYear += parsed.timeKind != TimeKind.LocalNoYear; // None: a year that is no time
            }
            else if (parseBrief(line, parsed))
                ++brief;
        });
        auto variant = withYear * 2 > threadtime ? LogcatFormat.Variant.ThreadtimeYear : LogcatFormat.Variant.Threadtime;
        size_t best = threadtime;
        if (brief > best)
        {
            variant = LogcatFormat.Variant.Brief;
            best = brief;
        }

        return detectionByShare(best, lines, variant);
    }

    override LogFormat create(int variant, const(ubyte)[] head) const
    {
        import std.conv : to;

        return new LogcatFormat(variant.to!(LogcatFormat.Variant)); // throws for a variant it has not
    }
}

// ─── Line parsing ───────────────────────────────────────────────────────────

private struct LogcatLine
{
    long timeNs;
    TimeKind timeKind;
    uint pid;
    uint tid;
    LogLevel level;
    const(char)[] tag;
    const(char)[] message;
}

//! "--------- beginning of main" and the like
private bool isDivider(const(char)[] line) pure nothrow @nogc @safe
{
    return line.length >= 10 && line[0 .. 10] == "--------- ";
}

private bool levelOf(char c, out LogLevel level) pure nothrow @nogc @safe
{
    switch (c)
    {
    case 'V':
        level = LogLevel.Verbose;
        return true;
    case 'D':
        level = LogLevel.Debug;
        return true;
    case 'I':
        level = LogLevel.Info;
        return true;
    case 'W':
        level = LogLevel.Warn;
        return true;
    case 'E':
        level = LogLevel.Error;
        return true;
    case 'F':
    case 'A': // assert
        level = LogLevel.Fatal;
        return true;
    default:
        return false;
    }
}

//! tagEnd of a line with no ": " after its tag
private enum size_t noTag = size_t.max;

//! @returns where the tag of "Tag   : message" ends: its first ':' followed by a space or by the end of the
//!   line, noTag if none
private size_t tagEnd(const(char)[] s) pure nothrow @nogc @trusted
{
    import core.stdc.string : memchr;

    size_t from = 0;
    while (from < s.length)
    {
        const found = cast(const(char)*) memchr(s.ptr + from, ':', s.length - from);
        if (found is null)
            return noTag;
        const i = found - s.ptr;
        if (i + 1 == s.length || s[i + 1] == ' ')
            return i;
        from = i + 1;
    }
    return noTag;
}

//! Splits "Tag   : message" at the first ": " (tagEnd); the tag loses its padding
private bool splitTag(const(char)[] s, out const(char)[] tag, out const(char)[] message) pure nothrow @nogc @safe
{
    const end = tagEnd(s);
    if (end == noTag)
        return false;
    size_t padded = end;
    while (padded > 0 && s[padded - 1] == ' ')
        --padded;
    tag = s[0 .. padded];
    message = end + 2 <= s.length ? s[end + 2 .. $] : s[$ .. $];
    return true;
}

//! What a threadtime line has before its tag: "[YYYY-]MM-DD HH:MM:SS.mmm  PID  TID L "
private struct ThreadtimeHead
{
    long timeNs;
    TimeKind timeKind;
    uint pid;
    uint tid;
    LogLevel level;
    size_t tagAt; //!< where the tag starts in the line
}

//! @brief Reads the head of a threadtime line: what parseThreadtime and LogcatFormat.timeOfText take a line by
//! @returns false if the line has none
private bool readThreadtimeHead(const(char)[] line, out ThreadtimeHead head) pure nothrow @nogc @safe
{
    const(char)[] s = line;
    if (!readThreadtimeTime(s, head.timeNs, head.timeKind))
        return false;
    if (!skipSpaces(s) || !readNumber(s, head.pid) || !skipSpaces(s) || !readNumber(s, head.tid)
        || !skipSpaces(s) || s.length < 2 || !levelOf(s[0], head.level) || s[1] != ' ')
        return false;
    s = s[2 .. $];
    skipSpaces(s);
    head.tagAt = line.length - s.length;
    return true;
}

//! @brief Reads the time at the start of a threadtime line, "[YYYY-]MM-DD HH:MM:SS.mmm", and moves past it: the
//! usual "MM-DD HH:MM:SS.mmm " by its fixed places (readUsualTime), any other by the readers of text_parsing
private bool readThreadtimeTime(ref const(char)[] s, out long ns, out TimeKind kind) pure nothrow @nogc @safe
{
    bool valid;
    if (readUsualTime(s, ns, valid))
    {
        kind = TimeKind.LocalNoYear;
        return valid;
    }
    return readAnyTime(s, ns, kind);
}

//! @brief Reads "MM-DD HH:MM:SS.mmm " by its fixed places, the time of most lines
//! @param valid - the time is one (no month 13, no hour 24): what readAnyTime tells of the same line
//! @returns true if the line has this shape, digits in all of its places: `s` moved past it, `valid` telling if it
//!   is a time; false: another shape, `s` as it was (readAnyTime reads it)
private bool readUsualTime(ref const(char)[] s, out long ns, out bool valid) pure nothrow @nogc @safe
{
    if (s.length > 18 && s[2] == '-' && s[5] == ' ' && s[8] == ':' && s[11] == ':' && s[14] == '.' && s[18] == ' ')
    {
        static uint digits(const(char)[] d) pure nothrow @nogc @safe
        {
            uint value = 0;
            foreach (c; d)
            {
                const digit = cast(uint)(c - '0');
                if (digit > 9)
                    return uint.max;
                value = value * 10 + digit;
            }
            return value;
        }

        const month = digits(s[0 .. 2]), day = digits(s[3 .. 5]), hours = digits(s[6 .. 8]);
        const minutes = digits(s[9 .. 11]), seconds = digits(s[12 .. 14]), millis = digits(s[15 .. 18]);
        // A place not of digits: another shape (a fraction cut short reads as a shorter one there)
        foreach (value; [month, day, hours, minutes, seconds, millis])
            if (value == uint.max)
                return false;
        // As readTimeOfDay takes them (60: a leap second)
        valid = hours <= 23 && minutes <= 59 && seconds <= 60 && isValidDate(noYear, month, day);
        if (valid)
            ns = toEpochNs(noYear, month, day, ((hours * 60L + minutes) * 60 + seconds) * 1_000_000_000L
                + millis * 1_000_000L);
        s = s[18 .. $];
        return true;
    }
    return false;
}

//! @brief Reads the time of a threadtime line of any shape, "[YYYY-]MM-DD HH:MM:SS[.fraction]", and moves past it
private bool readAnyTime(ref const(char)[] s, out long ns, out TimeKind kind) pure nothrow @nogc @safe
{
    kind = TimeKind.LocalNoYear;
    int year = noYear;
    uint value, month, day;
    if (s.length > 4 && s[4] == '-')
    {
        if (!readDigits(s, 4, value) || !readChar(s, '-'))
            return false;
        year = value;
        kind = TimeKind.Local;
    }
    long timeOfDay;
    if (!readDigits(s, 2, month) || !readChar(s, '-') || !readDigits(s, 2, day)
        || !skipSpaces(s) || !readTimeOfDay(s, timeOfDay) || !isValidDate(year, month, day))
        return false;
    ns = toEpochNs(year, month, day, timeOfDay);
    dropUntold(ns, kind);
    return true;
}

//! "[YYYY-]MM-DD HH:MM:SS.mmm  PID  TID L Tag: message"
private bool parseThreadtime(const(char)[] s, out LogcatLine line) pure nothrow @nogc @safe
{
    ThreadtimeHead head;
    if (!readThreadtimeHead(s, head))
        return false;
    line.timeNs = head.timeNs;
    line.timeKind = head.timeKind;
    line.pid = head.pid;
    line.tid = head.tid;
    line.level = head.level;
    return splitTag(s[head.tagAt .. $], line.tag, line.message);
}

//! "L/Tag( PID): message"
private bool parseBrief(const(char)[] s, out LogcatLine line) pure nothrow @nogc @safe
{
    if (s.length < 2 || !levelOf(s[0], line.level) || s[1] != '/')
        return false;
    s = s[2 .. $];

    // The PID is in the parentheses before the first "): "
    foreach (i; 0 .. s.length)
    {
        if (s[i] != ')' || i + 1 >= s.length || s[i + 1] != ':')
            continue;
        size_t open = i;
        while (open > 0 && s[open - 1] != '(')
            --open;
        if (open == 0)
            return false;
        const(char)[] pid = s[open .. i];
        skipSpaces(pid);
        if (!readNumber(pid, line.pid) || pid.length != 0)
            return false;

        size_t tagEnd = open - 1;
        while (tagEnd > 0 && s[tagEnd - 1] == ' ')
            --tagEnd;
        line.tag = s[0 .. tagEnd];
        size_t messageStart = i + 2; // after "):"
        if (messageStart < s.length && s[messageStart] == ' ')
            ++messageStart;
        line.message = s[messageStart .. $];
        return true;
    }
    return false;
}

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    private const(ubyte)[] bytes(string s)
    {
        return cast(const(ubyte)[]) s;
    }

    private bool decodeLine(const(LogcatFormat) format, string text, ref LogMessage!wchar msg)
    {
        return format.decode(msg, bytes(text));
    }
}

@("LogcatFormat threadtime: header fields and message")
unittest
{
    auto format = new LogcatFormat(LogcatFormat.Variant.Threadtime);
    LogMessage!wchar msg;
    assert(decodeLine(format, "11-03 14:22:01.123  1234  1250 I ActivityManager: Start proc 4321:com.foo\n", msg));

    assert(msg.timeKind == TimeKind.LocalNoYear);
    assert(msg.timeNs == toEpochNs(noYear, 11, 3, ((14 * 60 + 22) * 60 + 1) * 1_000_000_000L + 123_000_000));
    assert(msg.number(LogcatField.Pid) == 1234);
    assert(msg.number(LogcatField.Tid) == 1250);
    assert(msg.level == LogLevel.Info);
    assert(msg.text(LogcatField.Tag) == "ActivityManager"w);
    assert(msg.payloadText == "Start proc 4321:com.foo"w, "a colon in the message stays");
}

@("LogcatFormat threadtime: a line of the year 0001 has no time and keeps its fields")
unittest
{
    auto format = new LogcatFormat(LogcatFormat.Variant.ThreadtimeYear);
    LogMessage!wchar msg;
    enum line = "0001-01-01 00:00:00.000   1     2 E Tag     : m";
    assert(decodeLine(format, line, msg));
    assert(msg.timeKind == TimeKind.None && msg.level == LogLevel.Error && msg.text(LogcatField.Tag) == "Tag"w);
    long ns;
    TimeKind kind;
    assert(!format.timeOf(cast(const(ubyte)[]) line, 0, ns, kind));
}

@("LogcatDetector: lines of the year 0001 are lines with a year")
unittest
{
    import std.array : replicate;

    const head = cast(const(ubyte)[]) ("0001-01-01 00:00:00.000   1     2 E Tag     : m\n".replicate(6)
        ~ "2026-02-28 00:00:00.000   1     2 E Tag     : m\n".replicate(4));
    assert(new LogcatDetector().detect("a.log", head).variant == LogcatFormat.Variant.ThreadtimeYear);
}

@("LogcatFormat threadtime: padded tag, empty message, year, microseconds")
unittest
{
    auto format = new LogcatFormat(LogcatFormat.Variant.Threadtime);
    LogMessage!wchar msg;

    assert(decodeLine(format, "2026-02-28 00:00:00.000123   1     2 E Tag     : ", msg));
    assert(msg.timeKind == TimeKind.Local);
    assert(msg.timeNs == toEpochNs(2026, 2, 28, 123_000));
    assert(msg.level == LogLevel.Error);
    assert(msg.text(LogcatField.Tag) == "Tag"w);
    assert(msg.payloadText.length == 0);
}

@("LogcatFormat: a line that doesn't fit keeps its text")
unittest
{
    auto format = new LogcatFormat(LogcatFormat.Variant.Threadtime);
    LogMessage!wchar msg;
    assert(decodeLine(format, "--------- beginning of main", msg));
    assert(msg.payloadText == "--------- beginning of main"w);
    assert(msg.timeKind == TimeKind.None);
    assert(msg.level == LogLevel.None);
    assert(msg.text(LogcatField.Tag) is null);
}

@("LogcatFormat brief: level, tag and pid")
unittest
{
    auto format = new LogcatFormat(LogcatFormat.Variant.Brief);
    LogMessage!wchar msg;
    assert(decodeLine(format, "W/Some Tag( 4321): low memory (x): y", msg));
    assert(msg.level == LogLevel.Warn);
    assert(msg.text(LogcatField.Tag) == "Some Tag"w);
    assert(msg.number(LogcatField.Pid) == 4321);
    assert(msg.payloadText == "low memory (x): y"w);
    assert(msg.timeKind == TimeKind.None);
    foreach (variant; [LogcatFormat.Variant.Brief, LogcatFormat.Variant.Threadtime, LogcatFormat.Variant.ThreadtimeYear])
        assert(appColumnId(new LogcatFormat(variant).columns) == "tag");
}

@("LogcatDetector: recognises the variants, not other text")
unittest
{
    import formats.plain_text : PlainTextDetector;

    auto detector = new LogcatDetector();
    auto threadtime = bytes("--------- beginning of main\n"
            ~ "11-03 14:22:01.123  1234  1250 I Tag: a\n"
            ~ "11-03 14:22:01.124  1234  1250 W Tag: b\n");
    auto d = detector.detect("x.txt", threadtime);
    assert(d.score == 1.0f && d.variant == LogcatFormat.Variant.Threadtime);

    d = detector.detect("x.log", bytes("2026-11-03 14:22:01.123  1  2 D T: a\n"));
    assert(d.score == 1.0f && d.variant == LogcatFormat.Variant.ThreadtimeYear, "-v year");

    d = detector.detect("x.log", bytes("I/Tag( 12): a\nE/Other(  3): b\nnoise\n"));
    assert(d.score > PlainTextDetector.fallbackScore && d.variant == LogcatFormat.Variant.Brief);

    assert(detector.detect("x.log", bytes("just some\ntext lines\n")).score == 0);
    assert(detector.detect("x.log", bytes("Nov  3 14:22:01 host app[1]: syslog\n")).score == 0);
}

@("LogcatDetector: the time column is of the kind of the times of most lines, with a year or without")
unittest
{
    enum noYearLine = "11-03 14:22:01.123  1  2 I T: x\n", yearLine = "2026-" ~ noYearLine;
    auto detector = new LogcatDetector();
    LogMessage!wchar msg;
    foreach (line, other; [noYearLine: yearLine, yearLine: noYearLine])
        foreach (log; [line, "--------- beginning of main\n" ~ other ~ line ~ line])
        {
            const d = detector.detect("x.log", bytes(log));
            assert(d.score == 1.0f, log);
            const format = cast(const(LogcatFormat)) detector.create(d.variant, bytes(log));
            assert(decodeLine(format, line, msg));
            assert(format.columns[0].kind == ColumnKind.Time && format.columns[0].timeKind == msg.timeKind, log);
        }
}

@("LogcatDetector: a line of threadtime that decode takes counts, a broken one doesn't, of any width of time")
unittest
{
    auto detector = new LogcatDetector();
    // Two lines of each: decode takes the first ones, the second ones it keeps as text
    const good = ["11-03 14:22:01.123  1234  1250 I Tag: usual", "11-03 14:22:01.1234567  1 2 I Tag: a long fraction",
        "11-03 14:22:01  1 2 I Tag: no fraction", "11-03  14:22:01.5 1 2 D T: two spaces", "2026-11-03 14:22:01.123  1 2 W Tag: a year",
        "11-03 14:22:01.123 1234 1250 I Tag:"];
    const broken = ["11-03 14:22:01.123  12a4  1250 I Tag: a pid not a number",
        "11-03 14:22:01.123  1234  1250 X Tag: no level", "11-03 14:22:01.123  1234  1250 I no tag ends",
        "11-03 14:22:01.123", "13-03 14:22:01.123  1234  1250 I Tag: no month",
        "02-30 14:22:01.123  1234  1250 I Tag: no day", "11-03 24:22:01.123  1234  1250 I Tag: no hour",
        "11-03 14:22:01.12a  1234  1250 I Tag: not a digit", "11-03 14:22:01.5 1 2 D T:x"];
    string head;
    foreach (line; good ~ broken)
        head ~= line ~ "\n";
    const d = detector.detect("x.log", bytes(head));
    const expected = detectionByShare(good.length, good.length + broken.length, LogcatFormat.Variant.Threadtime);
    assert(d.score == expected.score && d.variant == expected.variant);
    LogcatLine line;
    foreach (text; good)
        assert(parseThreadtime(text, line), text);
    foreach (text; broken)
        assert(!parseThreadtime(text, line), text);
}

@("LogcatFormat brief: a message right after the colon keeps its first character")
unittest
{
    auto format = new LogcatFormat(LogcatFormat.Variant.Brief);
    LogMessage!wchar msg;
    assert(decodeLine(format, "I/Tag( 123):started", msg));
    assert(msg.payloadText == "started"w);
}

@("LogcatFormat threadtime: lines with and without a year keep their fields, each its time kind")
unittest
{
    LogMessage!wchar msg;
    auto format = new LogcatFormat(LogcatFormat.Variant.Threadtime);

    assert(decodeLine(format, "11-03 14:22:01.123  1  2 I T: x", msg));
    assert(msg.timeKind == TimeKind.LocalNoYear && msg.number(LogcatField.Pid) == 1);

    assert(decodeLine(format, "2026-11-03 14:22:01.123  1  2 I T: x", msg));
    assert(msg.timeKind == TimeKind.Local, "the year is shown for this line");
    assert(msg.number(LogcatField.Pid) == 1 && msg.text(LogcatField.Tag) == "T"w);
}

@("Logcat: a line with month 00 is text, for the detector and the decoder")
unittest
{
    enum line = "00-05 12:00:00.000  1  2 I Tag: x";
    assert(new LogcatDetector().detect("x.log", bytes(line ~ "\n")).score == 0);

    auto format = new LogcatFormat(LogcatFormat.Variant.Threadtime);
    LogMessage!wchar msg;
    assert(decodeLine(format, line, msg));
    assert(msg.timeKind == TimeKind.None && msg.payloadText == line ~ ""w);
}


@("readUsualTime: the time readAnyTime reads of a line of the usual shape")
unittest
{
    foreach (line; ["11-03 14:22:01.123  1234", "02-29 00:00:00.000 x", "12-31 23:59:60.999 x", "13-03 14:22:01.123 x",
            "02-30 14:22:01.123 x", "00-03 14:22:01.123 x", "11-00 14:22:01.123 x", "11-03 24:22:01.123 x",
            "11-03 14:60:01.123 x", "11-03 14:22:61.123 x"])
    {
        const(char)[] usual = line, any = line;
        long fast, slow;
        bool valid;
        TimeKind kind;
        assert(readUsualTime(usual, fast, valid), line);
        const read = readAnyTime(any, slow, kind);
        assert(valid == read && (!valid || fast == slow && kind == TimeKind.LocalNoYear), line);
        assert(!valid || usual == any, line);
    }
    const(char)[] other = "2026-11-03 14:22:01.123 x";
    long ns;
    bool valid;
    assert(!readUsualTime(other, ns, valid) && other.length == 25, "a year: another shape, not moved past");
    other = "11-03 14:22:01.1234 x";
    assert(!readUsualTime(other, ns, valid), "another width of the fraction");
    other = "11-03 14:22:01.12a x";
    assert(!readUsualTime(other, ns, valid), "not digits: readAnyTime tells");
}
