//! Syslog files, a record per line:
//!   BSD (RFC 3164), journalctl short: "Nov  3 14:22:01 host sshd[812]: message"
//!   ISO (rsyslog, journalctl short-iso): "2026-11-03T14:22:01.123456+01:00 host app[1]: message"
//!   RFC 5424: "<165>1 2026-11-03T14:22:01.003Z host app procid msgid [data] message"
//! BSD and ISO lines may start with a "<priority>". A time with a zone is a
//! moment (shown in the user's zone), one without is shown as written: each
//! record has its own kind of time, the time column that of most lines of the
//! head (SyslogDetector). The host may be left out ("... sshd[812]: message").
//! Lines that don't fit keep their text as the payload.
module formats.syslog.syslog;

import log_core.log_format;
import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage, TimeKind;
import log_core.text.text_format;
import log_core.text.text_parsing;
import formats.syslog.priority : readPriority;

//! Field indexes of a syslog record in LogMessage
enum SyslogField : ubyte
{
    Host, // text
    App, // text: the tag, the APP-NAME of RFC 5424
    Pid, // number
    MsgId, // text: RFC 5424
    Data, // text: the structured data of RFC 5424, as written
    ProcId, // text: the PROCID of RFC 5424, not always a number
}

//! How the user and the settings know SyslogFormat
enum FormatInfo syslogFormatInfo = FormatInfo("syslog", "Syslog", "SYS");

final class SyslogFormat : TextFormat
{
    //! How most lines are written. Both ISO ones read a line of the other too, which keeps its own kind of time.
    //! Kept by the settings (variantOf): a new one goes last
    enum Kind
    {
        Bsd, // "Mmm dd hh:mm:ss": no year
        Iso, // ISO 8601, most with a zone: a moment
        Rfc5424,
        IsoLocal, // ISO 8601, most without a zone: as written
    }

    private immutable Kind _kind;
    private immutable bool _hasPriority;

    //! @param hasPriority - the lines start with <priority>: a Level column
    this(Kind kind, bool hasPriority) pure nothrow @nogc @safe
    {
        super(false); // every line has its own header
        _kind = kind;
        _hasPriority = hasPriority || kind == Kind.Rfc5424;
    }

    //! The variant of a detection: kind and priority in one number
    static int variantOf(Kind kind, bool hasPriority) pure nothrow @nogc @safe
    {
        return kind * 2 + (hasPriority ? 1 : 0);
    }

    Kind kind() const pure nothrow @nogc @property
    {
        return _kind;
    }

    bool hasPriority() const pure nothrow @nogc @property
    {
        return _hasPriority;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return syslogFormatInfo;
    }

    override const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        final switch (_kind)
        {
        case Kind.Bsd:
            return _hasPriority ? bsdLevelColumns : bsdColumns;
        case Kind.Iso:
            return _hasPriority ? isoLevelColumns : isoColumns;
        case Kind.IsoLocal:
            return _hasPriority ? isoLocalLevelColumns : isoLocalColumns;
        case Kind.Rfc5424:
            return rfc5424Columns;
        }
    }

    protected override bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
    {
        SyslogLine parsed;
        if (!parseLine(_kind, line, parsed))
            return false;
        ns = parsed.timeNs;
        kind = parsed.timeKind;
        return kind != TimeKind.None;
    }

    //! A tag may turn out to be a part of a longer word, a host too ("sshd[812]:x"), till a space after it: the message has
    //! begun after one. Without a tag its first word may yet become one ("ker" of "kernel: ") till it ends
    protected override bool columnsAreFinal(const(char)[] lineStart) const nothrow @nogc
    {
        import std.string : indexOf;

        SyslogLine line;
        if (!parseLine(_kind, lineStart, line) || line.message.length == 0)
            return false;
        if (_kind == Kind.Rfc5424)
            return true; // the message has begun: each field before it ended with its space
        return line.app.length ? lineStart[$ - line.message.length - 1] == ' ' : line.message.indexOf(' ') >= 0;
    }

    override bool givesDateKeys() const pure nothrow @nogc
    {
        return _kind == Kind.Bsd;
    }

    mixin DateKeysBy!dateKey;

    //! "Dec 31", "Jan  1" as its bytes, after the priority
    private static ulong dateKey(const(char)[] start) pure nothrow @nogc @safe
    {
        import log_core.text.text_parsing : bytesKey;

        if (start.length && start[0] == '<')
        {
            size_t end = 1;
            while (end < start.length && start[end] != '>')
                ++end;
            start = end < start.length ? start[end + 1 .. $] : null;
        }
        // The day is whole in the six bytes: a digit is the last of them, or the one before the space
        const whole = start.length >= 7 && (start[6] == ' ' ? start[5] != ' ' : start[5] == ' ' && start[4] != ' ');
        return whole ? bytesKey(start[0 .. 6]) : 0;
    }

    protected override bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc
    {
        msg.beginRecord();

        SyslogLine line;
        if (!parseLine(_kind, text, line))
            return decodeAsPlainText(msg, text);

        msg.timeNs = line.timeNs;
        msg.timeKind = line.timeKind;
        msg.level = line.level;
        if (line.host.length)
            msg.setText(SyslogField.Host, line.host);
        if (line.app.length)
            msg.setText(SyslogField.App, line.app);
        if (line.hasPid)
            msg.setNumber(SyslogField.Pid, line.pid);
        if (line.procId.length)
            msg.setText(SyslogField.ProcId, line.procId);
        if (line.msgId.length)
            msg.setText(SyslogField.MsgId, line.msgId);
        if (line.data.length)
            msg.setText(SyslogField.Data, line.data);
        auto builder = msg.payloadBuilder();
        builder.appendUtf8(line.message);
        return true;
    }
}

// ─── Columns ────────────────────────────────────────────────────────────────

private enum ColumnInfo hostColumn = ColumnInfo("host", "Host", ColumnKind.Text, SyslogField.Host);
private enum ColumnInfo appColumn = ColumnInfo("app", "App", ColumnKind.Text, SyslogField.App, isApp: true);
private enum ColumnInfo pidColumn = ColumnInfo("pid", "PID", ColumnKind.Integer, SyslogField.Pid, hint: "Process ID");
private enum ColumnInfo levelColumn = ColumnInfo("level", "Level", ColumnKind.Level, -1);
private enum ColumnInfo payloadColumn = ColumnInfo("payload", "Message", ColumnKind.Payload);

private ColumnInfo timeColumn(TimeKind kind)
{
    return ColumnInfo("time", "Time", ColumnKind.Time, -1, kind);
}

// Of the lines that may start with a "<priority>": the level is told by it
private ColumnInfo[] lineColumns(TimeKind kind, bool withLevel)
{
    return [timeColumn(kind), hostColumn, appColumn, pidColumn] ~ (withLevel ? [levelColumn] : null) ~ payloadColumn;
}

private static immutable ColumnInfo[] bsdColumns = lineColumns(TimeKind.LocalNoYear, false);
private static immutable ColumnInfo[] bsdLevelColumns = lineColumns(TimeKind.LocalNoYear, true);
private static immutable ColumnInfo[] isoColumns = lineColumns(TimeKind.Absolute, false);
private static immutable ColumnInfo[] isoLevelColumns = lineColumns(TimeKind.Absolute, true);
private static immutable ColumnInfo[] isoLocalColumns = lineColumns(TimeKind.Local, false);
private static immutable ColumnInfo[] isoLocalLevelColumns = lineColumns(TimeKind.Local, true);
private static immutable ColumnInfo[] rfc5424Columns = [
    timeColumn(TimeKind.Absolute), hostColumn, appColumn,
    ColumnInfo("pid", "PID", ColumnKind.Text, SyslogField.ProcId, hint: "Process ID"),
    ColumnInfo("msgid", "MsgID", ColumnKind.Text, SyslogField.MsgId, hint: "Message ID"), levelColumn,
    ColumnInfo("data", "Data", ColumnKind.Text, SyslogField.Data, hint: "Structured data"), payloadColumn
];

final class SyslogDetector : FormatDetector
{
    override const(int)[] variants() const pure nothrow
    {
        import std.traits : EnumMembers;

        int[] all;
        foreach (kind; EnumMembers!(SyslogFormat.Kind))
            all ~= [SyslogFormat.variantOf(kind, false), SyslogFormat.variantOf(kind, true)];
        return all;
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return syslogFormatInfo;
    }

    //! ISO lines without tags: under a file with nothing in it (PlainTextDetector.emptyScore), so any format
    //! takes them before; the variant is told all the same, for the user to choose the format
    private enum float untaggedScore = 0.02f;

    override Detection detect(string path, const(ubyte)[] head) const
    {
        alias Kind = SyslogFormat.Kind;
        static immutable Kind[3] kinds = [Kind.Rfc5424, Kind.Iso, Kind.Bsd];

        size_t lines;
        size_t withZone, withoutZone; // of the ISO lines, all counted as Kind.Iso; one of a year that is no time is neither
        size_t[Kind.max + 1] fits, withPriority;
        size_t isoTagged; // a word in brackets for the host is of an application ("[main]")
        SyslogLine parsed;
        forEachSampleLine(head, (const(char)[] line) {
            if (line.length == 0)
                return;
            ++lines;
            foreach (kind; kinds)
            {
                if (parseLine(kind, line, parsed))
                {
                    ++fits[kind];
                    if (parsed.hasPriority)
                        ++withPriority[kind];
                    isoTagged += kind == Kind.Iso && parsed.app.length && !(parsed.host.length && parsed.host[0] == '[');
                    withZone += kind == Kind.Iso && parsed.timeKind == TimeKind.Absolute;
                    withoutZone += kind == Kind.Iso && parsed.timeKind == TimeKind.Local;
                    break;
                }
            }
        });
        size_t best = 0;
        foreach (kind, count; fits)
            if (count > fits[best])
                best = kind;
        const bool priority = withPriority[best] * 2 > fits[best];
        const kind = best == Kind.Iso && withoutZone > withZone ? Kind.IsoLocal : cast(Kind) best;
        const found = detectionByShare(fits[best], lines, SyslogFormat.variantOf(kind, priority));
        // Many programs begin a line with an ISO time (databases, containers, build servers), and any word after it
        // passes for a host. A BSD time is of syslog alone, whose lines often have no tag (small devices, routers)
        if (found.score > 0 && best == Kind.Iso && isoTagged * 2 < fits[best])
            return Detection(untaggedScore, found.variant);
        return found;
    }

    override LogFormat create(int variant, const(ubyte)[] head) const
    {
        import std.conv : to;

        if (variant < 0)
            throw new Exception("no syslog variant " ~ variant.to!string);
        return new SyslogFormat((variant / 2).to!(SyslogFormat.Kind), (variant & 1) != 0); // throws for a kind it has not
    }
}

// ─── Line parsing ───────────────────────────────────────────────────────────

private struct SyslogLine
{
    long timeNs;
    TimeKind timeKind;
    LogLevel level;
    bool hasPriority;
    const(char)[] host;
    const(char)[] app;
    bool hasPid;
    uint pid;
    const(char)[] procId;
    const(char)[] msgId;
    const(char)[] data;
    const(char)[] message;
}

private bool parseLine(SyslogFormat.Kind kind, const(char)[] s, out SyslogLine line) pure nothrow @nogc @safe
{
    string facility;
    if (!readPriority(s, line.hasPriority, line.level, facility))
        return false;

    final switch (kind)
    {
    case SyslogFormat.Kind.Bsd:
        if (!readBsdTime(s, line.timeNs))
            return false;
        line.timeKind = TimeKind.LocalNoYear;
        break;
    case SyslogFormat.Kind.Iso:
    case SyslogFormat.Kind.IsoLocal: // a line of the other kind keeps its fields
        long time, offset;
        bool hasZone;
        // Syslog writes a 'T' (rsyslog, journalctl): application logs a space
        if (s.length <= 10 || s[10] != 'T')
            return false;
        if (!readIsoDateTime(s, time, hasZone, offset))
            return false;
        line.timeNs = time - offset;
        line.timeKind = hasZone ? TimeKind.Absolute : TimeKind.Local;
        dropUntold(line.timeNs, line.timeKind);
        break;
    case SyslogFormat.Kind.Rfc5424:
        return line.hasPriority && parseRfc5424(s, line);
    }

    if (!readChar(s, ' '))
        return false;
    skipSpaces(s);
    const afterTime = s;
    if (!readWord(s, line.host))
        return false;
    // No host: the tag is right after the time. The last sign tells it cheaply, every line pays for it
    if (line.host[$ - 1] == ':')
    {
        readTag(afterTime, line);
        if (line.app.length)
        {
            line.host = null;
            return !isLevelWord(line.app);
        }
    }
    // An application log has a level where syslog has the host
    if (isLevelWord(withoutBrackets(line.host)))
        return false;
    readChar(s, ' ');
    readTag(s, line);
    return true;
}

//! "[notice]": notice; another word as it is
private const(char)[] withoutBrackets(return scope const(char)[] word) pure nothrow @nogc @safe
{
    return word.length > 2 && word[0] == '[' && word[$ - 1] == ']' ? word[1 .. $ - 1] : word;
}

//! @returns true if `word` is a level as application logs write it, in any case
private bool isLevelWord(const(char)[] word) pure nothrow @nogc @safe
{
    import utils.ascii_text : equalsLower;

    static immutable string[13] levels = [
        "trace", "debug", "info", "notice", "warn", "warning", "err", "error",
        "crit", "critical", "fatal", "severe", "verbose"
    ];
    // Not std.uni.sicmp: asked of every BSD and ISO line, it took more than half of the time of reading one
    foreach (level; levels)
        if (equalsLower(word, level))
            return true;
    return false;
}

//! "Mmm dd hh:mm:ss[.fraction]": no year
private bool readBsdTime(ref const(char)[] s, out long timeNs) pure nothrow @nogc @safe
{
    uint month, day;
    long timeOfDay;
    if (!readMonthDayTime(s, month, day, timeOfDay) || !isValidDate(noYear, month, day))
        return false;
    timeNs = toEpochNs(noYear, month, day, timeOfDay);
    return true;
}

//! "tag[pid]: message" or "tag: message"; without a tag the rest is the message
private void readTag(const(char)[] s, ref SyslogLine line) pure nothrow @nogc @safe
{
    line.message = s;
    size_t i = 0;
    while (i < s.length && s[i] != ':' && s[i] != '[' && s[i] != ' ')
        ++i;
    if (i == 0 || i == s.length || s[i] == ' ')
        return; // no tag

    const(char)[] rest = s[i .. $];
    bool hasPid;
    uint pid;
    if (rest[0] == '[')
    {
        rest = rest[1 .. $];
        if (!readNumber(rest, pid) || !readChar(rest, ']'))
            return;
        hasPid = true;
    }
    if (!readChar(rest, ':'))
        return;
    // "tag: message": a colon inside a word ("12:30", "Error:disk") is not a tag
    if (!hasPid && rest.length && rest[0] != ' ')
        return;
    readChar(rest, ' ');

    line.app = s[0 .. i];
    line.hasPid = hasPid;
    line.pid = pid;
    line.message = rest;
}

//! After "<priority>": "1 TIMESTAMP HOST APP PROCID MSGID DATA [MESSAGE]",
//! "-" for an absent value
private bool parseRfc5424(const(char)[] s, ref SyslogLine line) pure nothrow @nogc @safe
{
    uint version_;
    if (!readNumber(s, version_) || !readChar(s, ' '))
        return false;

    if (s.length && s[0] == '-')
        s = s[1 .. $]; // no time
    else
    {
        long time, offset;
        bool hasZone;
        if (!readIsoDateTime(s, time, hasZone, offset) || !hasZone)
            return false;
        line.timeNs = time - offset;
        line.timeKind = TimeKind.Absolute;
        dropUntold(line.timeNs, line.timeKind);
    }

    if (!readChar(s, ' ') || !readField(s, line.host) || !readChar(s, ' ') || !readField(s, line.app)
        || !readChar(s, ' ') || !readField(s, line.procId) || !readChar(s, ' ') || !readField(s, line.msgId)
        || !readChar(s, ' ') || !readStructuredData(s, line.data))
        return false;
    if (s.length && s[0] != ' ')
        return false; // the data must end the line or be followed by a space

    readChar(s, ' ');
    if (s.length >= 3 && s[0 .. 3] == "\xEF\xBB\xBF")
        s = s[3 .. $]; // the BOM that marks a UTF-8 message
    line.message = s;
    return true;
}

//! A field of RFC 5424: empty for "-"
private bool readField(ref const(char)[] s, out const(char)[] value) pure nothrow @nogc @safe
{
    if (!readWord(s, value))
        return false;
    if (value == "-")
        value = null;
    return true;
}

//! "-" or "[id param="value"...]" elements, a value may hold "\]"
private bool readStructuredData(ref const(char)[] s, out const(char)[] data) pure nothrow @nogc @safe
{
    if (s.length && s[0] == '-')
    {
        s = s[1 .. $];
        return true;
    }
    size_t n = 0;
    while (n < s.length && s[n] == '[')
    {
        bool quoted = false;
        for (++n; n < s.length; ++n)
        {
            if (s[n] == '\\' && quoted)
                ++n; // an escaped character
            else if (s[n] == '"')
                quoted = !quoted;
            else if (s[n] == ']' && !quoted)
                break;
        }
        if (n >= s.length)
            return false; // not closed
        ++n;
    }
    if (n == 0)
        return false;
    data = s[0 .. n];
    s = s[n .. $];
    return true;
}

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    private const(ubyte)[] bytes(string s)
    {
        return cast(const(ubyte)[]) s;
    }

    private void decodeLine(SyslogFormat.Kind kind, string text, ref LogMessage!wchar msg, bool priority = false)
    {
        assert(new SyslogFormat(kind, priority).decode(msg, bytes(text)));
    }

    private enum long second = 1_000_000_000L;
    private enum long minute = 60 * second;
    private enum long hour = 60 * minute;
}

@("SyslogFormat BSD: time without year, host, tag with pid, message")
unittest
{
    LogMessage!wchar msg;
    decodeLine(SyslogFormat.Kind.Bsd, "Nov  3 14:22:01 headunit sshd[812]: Accepted key for root\n", msg);
    assert(msg.timeKind == TimeKind.LocalNoYear);
    assert(msg.timeNs == toEpochNs(noYear, 11, 3, 14 * hour + 22 * minute + second));
    assert(msg.text(SyslogField.Host) == "headunit"w);
    assert(msg.text(SyslogField.App) == "sshd"w);
    assert(msg.number(SyslogField.Pid) == 812);
    assert(msg.level == LogLevel.None);
    assert(msg.payloadText == "Accepted key for root"w);
}

@("SyslogFormat BSD: a tag without pid, a message without tag, fractions of journalctl")
unittest
{
    LogMessage!wchar msg;
    decodeLine(SyslogFormat.Kind.Bsd, "Nov 13 14:22:01 host kernel: [    1.0] usb: x", msg);
    assert(msg.text(SyslogField.App) == "kernel"w && !msg.hasField(SyslogField.Pid));
    assert(msg.payloadText == "[    1.0] usb: x"w);

    decodeLine(SyslogFormat.Kind.Bsd, "Nov  3 14:22:01 host -- MARK --", msg);
    assert(msg.text(SyslogField.Host) == "host"w && !msg.hasField(SyslogField.App));
    assert(msg.payloadText == "-- MARK --"w);

    decodeLine(SyslogFormat.Kind.Bsd, "Nov 03 14:22:01.123456 host systemd[1]: Started x", msg);
    assert(msg.timeNs == toEpochNs(noYear, 11, 3, 14 * hour + 22 * minute + second + 123_456_000));
    assert(msg.number(SyslogField.Pid) == 1);
}

@("SyslogFormat BSD: the priority gives the level")
unittest
{
    LogMessage!wchar msg;
    decodeLine(SyslogFormat.Kind.Bsd, "<34>Nov  3 14:22:01 host su: 'su root' failed", msg, true);
    assert(msg.level == LogLevel.Fatal, "34 = auth (4) * 8 + crit (2)");
    assert(msg.text(SyslogField.App) == "su"w);
    assert(msg.payloadText == "'su root' failed"w);
}

@("SyslogFormat ISO: a zone makes a moment, no zone the time as written")
unittest
{
    LogMessage!wchar msg;
    const local = toEpochNs(2026, 11, 3, 14 * hour + 22 * minute + second);

    decodeLine(SyslogFormat.Kind.Iso, "2026-11-03T14:22:01.123456+01:00 host app[1]: m", msg);
    assert(msg.timeKind == TimeKind.Absolute);
    assert(msg.timeNs == local + 123_456_000 - hour, "the moment in UTC");
    assert(msg.text(SyslogField.Host) == "host"w && msg.text(SyslogField.App) == "app"w);
    assert(msg.payloadText == "m"w);

    // The same file may have lines without a zone: each keeps its fields
    decodeLine(SyslogFormat.Kind.Iso, "2026-11-03T14:22:01 host app: m", msg);
    assert(msg.timeKind == TimeKind.Local && msg.timeNs == local);
    assert(msg.text(SyslogField.Host) == "host"w && msg.payloadText == "m"w);
}

@("SyslogFormat: a line of a year that is no time (0001, 9999) has none and keeps its fields")
unittest
{
    LogMessage!wchar msg;
    foreach (kind, line; [SyslogFormat.Kind.Iso: "0001-01-01T00:00:00Z host app[7]: m",
            SyslogFormat.Kind.Rfc5424: "<165>1 9999-12-31T23:59:59Z host app 7 - - m"])
    {
        decodeLine(kind, line, msg);
        assert(msg.timeKind == TimeKind.None && msg.timeNs == 0);
        assert(msg.text(SyslogField.Host) == "host"w && msg.text(SyslogField.App) == "app"w && msg.payloadText == "m"w);
        long ns;
        TimeKind timeKind;
        assert(!new SyslogFormat(kind, kind == SyslogFormat.Kind.Rfc5424).timeOf(cast(const(ubyte)[]) line, 0, ns, timeKind));
    }
}

@("SyslogDetector: lines of a year that is no time don't tell whether the log has zones")
unittest
{
    import std.array : replicate;

    const unset = "0001-01-01T00:00:00 host app: m\n".replicate(6);
    foreach (time, kind; ["2026-11-03T14:22:01": SyslogFormat.Kind.IsoLocal, "2026-11-03T14:22:01Z": SyslogFormat.Kind.Iso])
    {
        const head = cast(const(ubyte)[]) (unset ~ (time ~ " host app: m\n").replicate(4));
        assert(new SyslogDetector().detect("a.log", head).variant == SyslogFormat.variantOf(kind, false), time);
    }
}

@("SyslogFormat RFC 5424: all the fields")
unittest
{
    LogMessage!wchar msg;
    decodeLine(SyslogFormat.Kind.Rfc5424, `<165>1 2026-11-03T14:22:01.003Z mymachine evntslog - ID47 `
            ~ `[exampleSDID@32473 iut="3" eventSource="App"] An application event`, msg);
    assert(msg.level == LogLevel.Info, "165 = local4 (20) * 8 + notice (5)");
    assert(msg.timeKind == TimeKind.Absolute);
    assert(msg.timeNs == toEpochNs(2026, 11, 3, 14 * hour + 22 * minute + second + 3_000_000));
    assert(msg.text(SyslogField.Host) == "mymachine"w);
    assert(msg.text(SyslogField.App) == "evntslog"w);
    assert(!msg.hasField(SyslogField.ProcId), "NILVALUE");
    assert(msg.text(SyslogField.MsgId) == "ID47"w);
    assert(msg.text(SyslogField.Data) == `[exampleSDID@32473 iut="3" eventSource="App"]`w);
    assert(msg.payloadText == "An application event"w);
}

@("SyslogFormat RFC 5424: NILVALUEs, several data elements, an escaped bracket")
unittest
{
    LogMessage!wchar msg;
    decodeLine(SyslogFormat.Kind.Rfc5424, "<34>1 2026-11-03T22:14:15Z host su 77 - - 'su root' failed", msg);
    assert(msg.text(SyslogField.ProcId) == "77"w);
    assert(!msg.hasField(SyslogField.MsgId) && !msg.hasField(SyslogField.Data));
    assert(msg.payloadText == "'su root' failed"w);

    decodeLine(SyslogFormat.Kind.Rfc5424, `<14>1 - host app - - [a x="1\]2"][b y="3"] text`, msg);
    assert(msg.timeKind == TimeKind.None, "no time: NILVALUE");
    assert(msg.text(SyslogField.Data) == `[a x="1\]2"][b y="3"]`w);
    assert(msg.payloadText == "text"w);

    decodeLine(SyslogFormat.Kind.Rfc5424, "<14>1 2026-11-03T22:14:15Z host app - - -", msg);
    assert(msg.text(SyslogField.Host) == "host"w && msg.payloadText.length == 0, "no message");
}

@("SyslogFormat: a line that doesn't fit keeps its text")
unittest
{
    LogMessage!wchar msg;
    foreach (kind; [SyslogFormat.Kind.Bsd, SyslogFormat.Kind.Iso, SyslogFormat.Kind.IsoLocal, SyslogFormat.Kind.Rfc5424])
    {
        decodeLine(kind, "    a continued line", msg);
        assert(msg.timeKind == TimeKind.None && msg.level == LogLevel.None);
        assert(!msg.hasField(SyslogField.Host));
        assert(msg.payloadText == "    a continued line"w);
    }
}

@("SyslogFormat: the columns of each variant")
unittest
{
    string[] ids(SyslogFormat.Kind kind, bool priority)
    {
        string[] result;
        foreach (column; new SyslogFormat(kind, priority).columns)
            result ~= column.id;
        return result;
    }

    assert(ids(SyslogFormat.Kind.Bsd, false) == ["time", "host", "app", "pid", "payload"]);
    assert(ids(SyslogFormat.Kind.Bsd, true) == ["time", "host", "app", "pid", "level", "payload"]);
    assert(ids(SyslogFormat.Kind.Rfc5424, false)
            == ["time", "host", "app", "pid", "msgid", "level", "data", "payload"], "always a priority");
    foreach (kind; [SyslogFormat.Kind.Bsd, SyslogFormat.Kind.Iso, SyslogFormat.Kind.IsoLocal, SyslogFormat.Kind.Rfc5424])
        assert(appColumnId(new SyslogFormat(kind, true).columns) == "app");
    assert(new SyslogFormat(SyslogFormat.Kind.Bsd, false).columns[0].timeKind == TimeKind.LocalNoYear);
    assert(new SyslogFormat(SyslogFormat.Kind.Iso, false).columns[0].timeKind == TimeKind.Absolute);
    assert(new SyslogFormat(SyslogFormat.Kind.IsoLocal, false).columns[0].timeKind == TimeKind.Local);
    assert(new SyslogFormat(SyslogFormat.Kind.IsoLocal, true).columns[0].timeKind == TimeKind.Local);
    assert(ids(SyslogFormat.Kind.IsoLocal, true) == ids(SyslogFormat.Kind.Iso, true));
    assert(new SyslogFormat(SyslogFormat.Kind.Rfc5424, false).columns[0].timeKind == TimeKind.Absolute);
}

@("SyslogDetector: recognises the variants, not other logs")
unittest
{
    import formats.plain_text : PlainTextDetector;

    alias Kind = SyslogFormat.Kind;
    auto detector = new SyslogDetector();
    void expect(string sample, Kind kind, bool priority)
    {
        const d = detector.detect("syslog", bytes(sample));
        assert(d.score > PlainTextDetector.fallbackScore, sample);
        assert(d.variant == SyslogFormat.variantOf(kind, priority), sample);
    }

    expect("Nov  3 14:22:01 host sshd[812]: a\nNov  3 14:22:02 host kernel: b\n", Kind.Bsd, false);
    expect("<34>Nov  3 14:22:01 host su: a\n<13>Nov  3 14:22:02 host x: b\n", Kind.Bsd, true);
    expect("2026-11-03T14:22:01.1+01:00 host app[1]: a\n", Kind.Iso, false);
    expect("2026-11-03T14:22:01 host app[1]: a\n", Kind.IsoLocal, false);
    expect("<34>2026-11-03T14:22:01 host app[1]: a\n", Kind.IsoLocal, true);
    expect("<165>1 2026-11-03T14:22:01.003Z host app - ID47 - a\n", Kind.Rfc5424, true);

    foreach (other; ["11-03 14:22:01.123  1234  1250 I Tag: logcat\n", "[    0.000000] Linux version\n",
            "just some\ntext lines\n"])
        assert(detector.detect("x.log", bytes(other)).score == 0, other);
}

@("SyslogDetector: the time column of ISO lines is of the kind of the times of most, with a zone or without")
unittest
{
    enum zoned = "2026-11-03T14:22:01.5+01:00 host app[1]: a\n", local = "2026-11-03T14:22:01.5 host app[1]: a\n";
    auto detector = new SyslogDetector();
    LogMessage!wchar msg;
    foreach (line, other; [zoned: local, local: zoned])
        foreach (log; [line, other ~ line ~ line])
        {
            const d = detector.detect("syslog", bytes(log));
            assert(d.score == detector.detect("syslog", bytes(zoned)).score, "the lines of both kinds fit: " ~ log);
            const format = detector.create(d.variant, bytes(log));
            assert(format.decode(msg, bytes(line)));
            assert(format.columns[0].kind == ColumnKind.Time && format.columns[0].timeKind == msg.timeKind, log);
        }
}

@("SyslogFormat: a line with a level, in any case, in place of the host is not syslog; one whose host only looks like a level is")
unittest
{
    static bool hasTime(string host)
    {
        const format = new SyslogFormat(SyslogFormat.Kind.Bsd, false);
        long ns;
        TimeKind kind;
        return format.timeOf(bytes("Nov  3 14:22:01 " ~ host ~ " app: x\n"), 0, ns, kind);
    }

    foreach (level; ["trace", "INFO", "Warn", "wARNING", "err", "Error", "CRITICAL", "verbose"])
        assert(!hasTime(level), level);
    foreach (host; ["info1", "inf", "errors", "xerr", "server", "web-01"])
        assert(hasTime(host), host);
}

@("SyslogDetector: application logs with an ISO time are not syslog")
unittest
{
    auto detector = new SyslogDetector();
    foreach (sample; [
        "2026-11-03 14:22:01,123 INFO server: started\n2026-11-03 14:22:02,500 WARN db: slow\n",
        "2026-11-03T14:22:01.123Z INFO server: started\n2026-11-03T14:22:02.500Z ERROR db: down\n",
    ])
        assert(detector.detect("app.log", bytes(sample)).score == 0, sample);
}

@("SyslogFormat BSD: a word with a colon is not a tag unless a space follows")
unittest
{
    LogMessage!wchar msg;
    decodeLine(SyslogFormat.Kind.Bsd, "Nov  3 14:22:01 host 12:30 backup done", msg);
    assert(!msg.hasField(SyslogField.App) && msg.payloadText == "12:30 backup done"w);

    decodeLine(SyslogFormat.Kind.Bsd, "Nov  3 14:22:01 host Error:disk full", msg);
    assert(!msg.hasField(SyslogField.App) && msg.payloadText == "Error:disk full"w);

    decodeLine(SyslogFormat.Kind.Bsd, "Nov  3 14:22:01 host kernel:", msg);
    assert(msg.text(SyslogField.App) == "kernel"w && msg.payloadText.length == 0, "a tag at the end");
}

@("SyslogFormat RFC 5424: the structured data must be followed by a space or the end")
unittest
{
    import std.conv : to;

    LogMessage!wchar msg;
    foreach (line; [`<14>1 - host app - - -oops`, `<14>1 - host app - - [a x="1"]junk`])
    {
        decodeLine(SyslogFormat.Kind.Rfc5424, line, msg);
        assert(!msg.hasField(SyslogField.Host) && msg.payloadText == line.to!wstring,
            line ~ ": a malformed line is text");
    }
}

@("SyslogFormat RFC 5424: a PROCID is text, not only a number")
unittest
{
    LogMessage!wchar msg;
    decodeLine(SyslogFormat.Kind.Rfc5424, "<14>1 2026-11-03T22:14:15Z host app worker-1 - - msg", msg);
    assert(msg.text(SyslogField.ProcId) == "worker-1"w);

    const pid = new SyslogFormat(SyslogFormat.Kind.Rfc5424, true).columns[3];
    assert(pid.id == "pid" && pid.kind == ColumnKind.Text && pid.field == SyslogField.ProcId);
}

@("SyslogDetector: ISO lines most of which have no tag are of an application, not syslog")
unittest
{
    import formats.plain_text : PlainTextDetector;

    alias Kind = SyslogFormat.Kind;
    auto detector = new SyslogDetector();
    foreach (sample; [
        "2026-11-03T14:22:01.123456Z 0 [System] [MY-010116] [Server] starting as process 1\n"
            ~ "2026-11-03T14:22:01.623456Z 1 [Warning] [MY-013576] [InnoDB] InnoDB: it has started\n", // a database
        "2026-11-03T14:22:01.123456789Z server listening on 80\n2026-11-03T14:22:01.2Z ready: yes\n"
            ~ "2026-11-03T14:22:01.2Z \tat a.b(c)\n", // of a container
        "2026-11-03T14:22:01.123456789Z stdout F started\n2026-11-03T14:22:02.1Z stderr F down\n",
        "2026-11-03T14:22:01.1234567Z ##[group]Run make\n2026-11-03T14:22:01.1234567Z make all\n",
        "2026-11-03T14:22:01.123 [main] net.Client: up\n2026-11-03T14:22:01.200 [io-1] net.Client: down\n",
    ])
        assert(detector.detect("app.log", bytes(sample)).score < PlainTextDetector.emptyScore, sample);

    // Chosen by the user, the lines are read as ISO all the same
    const some = detector.detect("app.log", bytes("2026-11-03T14:22:01 host -- MARK --\n"));
    assert(some.score > 0 && some.variant == SyslogFormat.variantOf(Kind.IsoLocal, false));

    // A few lines with no tag are usual, and BSD lines need none: other programs hardly write such a time
    foreach (sample; [
        "2026-11-03T14:22:01Z host -- MARK --\n2026-11-03T14:22:01Z host app[1]: a\n2026-11-03T14:22:01Z host kernel: b\n",
        "Nov  3 14:22:01 router daemon.info dnsmasq started\nNov  3 14:22:02 router user.notice up\n",
        "Oct 10 07:55:38 [167.240.252.1.171.228] 1103: link up\n",
    ])
        assert(detector.detect("syslog", bytes(sample)).score > PlainTextDetector.fallbackScore, sample);
}

@("SyslogFormat: a level in brackets in place of the host is not syslog")
unittest
{
    auto detector = new SyslogDetector();
    assert(detector.detect("x.log", bytes("Oct 08 00:38:49.495 [notice] Bootstrapped 100%\nOct 08 00:38:50.100 [warn] slow\n")).score == 0);
}

@("SyslogFormat: a line with no host has its tag after the time")
unittest
{
    alias Kind = SyslogFormat.Kind;
    static struct Sample
    {
        Kind kind;
        string line;
        wstring host, app, message;
        long pid; // 0: none
    }

    LogMessage!wchar msg;
    foreach (s; [
        Sample(Kind.Bsd, "Nov  3 14:22:01 sshd[812]: Accepted key", null, "sshd"w, "Accepted key"w, 812),
        Sample(Kind.Bsd, "Nov  3 14:22:01 kernel: eth0: up", null, "kernel"w, "eth0: up"w),
        Sample(Kind.Iso, "2026-11-03T14:22:01+01:00 systemd[1]: Started", null, "systemd"w, "Started"w, 1),
        // What only looks like a tag is the host
        Sample(Kind.Bsd, "Nov  3 14:22:01 fe80::1 kernel: up", "fe80::1"w, "kernel"w, "up"w),
        Sample(Kind.Iso, "2026-11-03T14:22:01Z cpu3:2097)X: up", "cpu3:2097)X:"w, null, "up"w),
    ])
    {
        decodeLine(s.kind, s.line, msg);
        assert(msg.timeKind != TimeKind.None, s.line);
        assert(msg.text(SyslogField.Host) == s.host && msg.text(SyslogField.App) == s.app, s.line);
        assert(msg.payloadText == s.message, s.line);
        assert(s.pid ? msg.number(SyslogField.Pid) == s.pid : !msg.hasField(SyslogField.Pid), s.line);
    }

    decodeLine(Kind.Iso, "2026-11-03T14:22:01Z error: disk full", msg);
    assert(msg.timeKind == TimeKind.None, "a level is no tag");
}

@("SyslogFormat: the date of a record is told without the byte order mark of a file joined")
unittest
{
    import log_core.text_encoding : TextEncoding, utf16Bytes;

    foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16le, TextEncoding.utf16be])
    {
        enum text = "Nov  3 14:22:01 host app: a\n\uFEFFNov  3 14:22:01 host app: b\n\uFEFFNov  4 14:22:01 host app: c\n";
        auto data = encoding == TextEncoding.utf8 ? bytes(text) : utf16Bytes(text, encoding);
        auto format = inEncoding(new SyslogFormat(SyslogFormat.Kind.Bsd, false), encoding);
        size_t[4] offsets;
        ulong[4] keys;
        const found = format.scanRecords(data, 0, offsets[], true);
        assert(found.count == 3);
        (cast(const DatedFormat) format).dateKeysOf(data, offsets[0 .. 3], keys[0 .. 3]);
        assert(keys[0] != 0 && keys[1] == keys[0] && keys[2] != 0 && keys[2] != keys[1]);
    }
}
