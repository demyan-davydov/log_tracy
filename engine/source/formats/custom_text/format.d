//! CustomTextFormat: a text log whose columns are told by a template of its lines
//! (formats/custom_text/line_template), the template by its first lines (template_guess) or by a choice made
//! before. A line that doesn't start a record (LineTemplate.startsRecord: a stack trace) goes on with the one before.
module formats.custom_text.format;

import formats.custom_text.line_signs : blankRun;
import formats.custom_text.line_template : isTextColumn, LineFields, LineTemplate, RuleKind;
import formats.custom_text.template_guess : enoughLines, guessTemplate, lineCount, minLines;
import log_core.log_format;
import log_core.log_message : LogMessage, TimeKind;
import log_core.text.text_format;

import utils.tr_text : trText;

//! How the user and the settings know CustomTextFormat
enum FormatInfo customTextFormatInfo = FormatInfo("custom-text", "Custom text", "CTX", readsAnyText: true, columnsByLog: true);

//! The columns of a template: the time, the level, its text columns (`c2`: the second in the table), the message.
//! With no template (a log of no bytes yet) a record is a line, its text the message
final class CustomTextFormat : TextFormat
{
    private immutable LineTemplate _template;
    private immutable(ColumnInfo)[] _columns;

    //! @param lineTemplate - LineTemplate.init: none
    this(immutable LineTemplate lineTemplate) pure @safe
    {
        super(lineTemplate.tellsStart);
        _template = lineTemplate;
        _columns = columnsOf(lineTemplate);
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return customTextFormatInfo;
    }

    override const(ColumnInfo)[] columns() const pure nothrow @nogc
    {
        return _columns;
    }

    protected override bool isRecordStart(const(char)[] line) const nothrow @nogc
    {
        LineFields fields;
        return _template.startsRecord(line, fields);
    }

    protected override bool readRecordStart(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
    {
        LineFields fields;
        if (!_template.startsRecord(line, fields))
            return false;
        ns = fields.timeNs;
        kind = fields.timeKind;
        return true;
    }

    protected override bool timeOfText(const(char)[] line, out long ns, out TimeKind kind) const nothrow @nogc
    {
        LineFields fields;
        // The start goes up to the time: a line that doesn't come to it has none
        if (!_template.isSet || !_template.startsRecord(line, fields) || fields.timeKind == TimeKind.None)
            return false;
        ns = fields.timeNs;
        kind = fields.timeKind;
        return true;
    }

    protected override bool columnsAreFinal(const(char)[] lineStart) const nothrow @nogc
    {
        return !_template.isSet || _template.splitIsFinal(lineStart);
    }

    protected override bool decodeText(ref LogMessage!wchar msg, const(char)[] text) const nothrow @nogc
    {
        msg.beginRecord();
        if (!_template.isSet)
            return decodeAsPlainText(msg, text);

        LineFields fields;
        const line = firstLine(text);
        // A line that breaks the template has its columns up to there, the rest in the message
        if (!_template.split(line, fields) && !fields.started)
            return decodeAsPlainText(msg, text); // a line of another time, or the first lines of a file, which go on with a record not in it

        msg.timeNs = fields.timeNs;
        msg.timeKind = fields.timeKind;
        msg.level = fields.level;
        foreach (i, field; fields.fields[0 .. fields.count])
            msg.setText(i, field);
        auto builder = msg.payloadBuilder();
        // The lines after the first one are of the message
        builder.appendUtf8(text[line.length - fields.rest.length .. $]);
        return true;
    }
}

private const(char)[] firstLine(const(char)[] text) pure nothrow @nogc @trusted
{
    import core.stdc.string : memchr;

    const end = cast(const(char)*) memchr(text.ptr, '\n', text.length);
    return end is null ? text : withoutLineBreak(text[0 .. end - text.ptr + 1]);
}

private immutable(ColumnInfo)[] columnsOf(immutable LineTemplate lineTemplate) pure @safe
{
    import std.conv : to;

    immutable(ColumnInfo)[] all;
    const titles = lineTemplate.titles, lineStarts = lineTemplate.lineStarts;
    int field;
    foreach (ref rule; lineTemplate.rules)
    {
        if (rule.kind == RuleKind.time)
            all ~= ColumnInfo("time", "Time", ColumnKind.Time, -1, rule.timeKind);
        else if (rule.kind == RuleKind.level)
            all ~= ColumnInfo("level", "Level", ColumnKind.Level);
        else if (isTextColumn(rule.kind))
        {
            all ~= ColumnInfo("c" ~ (all.length + 1).to!string, titles[field], ColumnKind.Text, field, lineStart: lineStarts[field]);
            ++field;
        }
    }
    all ~= ColumnInfo("payload", lineTemplate.isSet ? "Message" : "Text", ColumnKind.Payload);
    return all;
}

final class CustomTextDetector : TemplateDetector
{
    //! Above plain text, below every format that knows its own lines
    enum float guessedScore = 0.3f;

    override const(int)[] variants() const pure nothrow
    {
        return [0]; // its columns are those of the template
    }

    override FormatInfo info() const pure nothrow @nogc
    {
        return customTextFormatInfo;
    }

    override Detection detect(string path, const(ubyte)[] head) const
    {
        if (!looksLikeText(head))
            return Detection(0);
        const guess = guessTemplate(cast(const(char)[]) head);
        return guess.text.length ? Detection(guessedScore, 0, guess.text) : Detection(0);
    }

    //! The format with no template: for its info and columns
    override LogFormat create(int variant, const(ubyte)[] head) const
    {
        return new CustomTextFormat(immutable LineTemplate());
    }

    override LogFormat createBy(string lineTemplate, const(ubyte)[] head) const
    {
        LineTemplate made;
        if (lineTemplate.length)
        {
            try
                made = LineTemplate.parse(lineTemplate);
            catch (Exception) // of the settings: another build wrote it
                throw new FormatException(FormatException.Kind.unreadable, trText("not a log of a format Log Tracy can read"));
        }
        if (head.length && !(made.isSet && fits(made, head)))
            throw new FormatException(FormatException.Kind.unreadable, trText("no columns are found in the lines of the log"));
        return new CustomTextFormat(immutable LineTemplate(made.tupleof));
    }

    override LinesToTell linesToTell(bool columnsFound, const(ubyte)[] head) const
    {
        const lines = lineCount(cast(const(char)[]) head);
        if (lines >= enoughLines)
            return LinesToTell.enough;
        return lines >= minLines && !columnsFound ? LinesToTell.early : LinesToTell.tooFew;
    }
}

// Whether the log is still written by the template: a file may be another log since. Half of the lines that start
// a record by its time or level, fewer than a guess asks for: the first lines of a log that grew are not all it was told by
private bool fits(const LineTemplate made, const(ubyte)[] head)
{
    size_t lines, starts, whole;
    LineFields fields;
    forEachSampleLine(head, (const(char)[] line) {
        if (blankRun(line) == line.length)
            return; // not counted by the guess either
        ++lines;
        // `started` is false for a line of another time: it starts a record, but the guess doesn't count it, and a template
        // just guessed would be refused
        if (made.tellsStart && !(made.startsRecord(line, fields) && fields.started))
            return;
        ++starts;
        whole += made.split(line, fields);
    });
    return lines == 0 || (whole > 0 && whole * 2 >= starts);
}

version (unittest)
{
    import std.conv : to;

    private enum string testTemplate = "{time:ymd} [{word:Thread}] {level} {word}: {rest}";
    private enum string testLog = "2026-10-24 07:56:46,123 [main] INFO net: up\n"
        ~ "2026-10-24 07:56:47,000 [io] ERROR disk: failed\r\n\tat a.b(c)\n\tat d.e(f)\r\n"
        ~ "2026-10-24 07:56:48,000 [io] WARN it is slow\n";

    private CustomTextFormat formatBy(string text)
    {
        return cast(CustomTextFormat) new CustomTextDetector().createBy(text, null);
    }
}

@("CustomTextFormat: the columns of the template, by its order")
unittest
{
    import std.algorithm : equal, map;

    const columns = formatBy(testTemplate).columns;
    assert(columns.map!(c => c.id).equal(["time", "c2", "level", "c4", "payload"]));
    assert(columns.map!(c => c.title).equal(["Time", "Thread", "Level", "C4", "Message"]));
    assert(columns[0].timeKind == TimeKind.Local && columns[3].field == 1);
    assert(formatBy("{time:clock} {rest}").columns[0].timeKind == TimeKind.LocalNoDate);
    assert(formatBy("").columns.map!(c => c.id).equal(["payload"]));
}

@("CustomTextFormat: the start of a line up to a text column is the same however its values are read")
unittest
{
    string startOfC2(string text)
    {
        return formatBy(text).columns[1].lineStart;
    }

    const start = startOfC2("{time:ymd} [{word:Thread}] {level} {rest}");
    assert(start.length && startOfC2("{time:mdy} [{text}] {word}: {rest}") == start, "the same place, read otherwise");
    string startOfLast(string text)
    {
        return formatBy(text).columns[$ - 2].lineStart;
    }

    assert(startOfLast("{time:ymd} [{level} ] {word}: {rest}") == startOfLast("{time:ymd} [{level}] {word} {rest}"), "levels padded");
    assert(startOfLast("{level}{sep:-:}{word} {rest}") == startOfLast("{level}{sep:-:|}{word} {rest}"), "more signs seen");
    assert(startOfLast("{level} - {word} {rest}") == startOfLast("{level}{sep:->}{word} {rest}"), "one sign seen in most lines");
    assert(startOfC2("{time:ymd} {word:Thread} {level} {rest}") != start, "no bracket");
    assert(startOfC2("[{level}] {word} {time:ymd} {rest}") != start);
    const columns = formatBy(testTemplate).columns;
    assert(!columns[0].lineStart.length && !columns[2].lineStart.length && !columns[$ - 1].lineStart.length,
        "the time, the level and the message are the same in every log");
    assert(columns[3].lineStart != columns[1].lineStart);
}

@("CustomTextFormat: the times found with the records are those of timeOf, in any encoding, a bunch at a time")
unittest
{
    import log_core.text_encoding : TextEncoding;
    import std.utf : toUTF16;

    enum log = "a banner\n22:00:01 a\n  more\n\n23:59:59 b\n00:00:02 c\nno time\n00:00:03 d";
    foreach (encoding; [TextEncoding.utf8, TextEncoding.utf16le])
    {
        const format = cast(const ScanTimedFormat) inEncoding(formatBy("{time:clock} {rest}"), encoding);
        const data = encoding == TextEncoding.utf8 ? cast(const(ubyte)[]) log : cast(const(ubyte)[]) log.toUTF16;
        size_t[2] offsets;
        long[2] times;
        size_t pos, records, timed;
        while (pos < data.length)
        {
            const found = format.scanTimes(data, pos, offsets[], times[], true);
            size_t[2] plain;
            assert((cast(const LogFormat) format).scanRecords(data, pos, plain[], true) == found);
            assert(plain[0 .. found.count] == offsets[0 .. found.count]);
            foreach (i, offset; offsets[0 .. found.count])
            {
                long ns;
                TimeKind kind;
                const has = format.timeOf(data, offset, ns, kind);
                assert(times[i] == (has ? ns : ScanTimedFormat.noTime));
                timed += has;
            }
            records += found.count;
            pos = found.next;
        }
        assert(records == 5 && timed == 4, "the banner has none");
    }
}

@("CustomTextFormat: a line of a year that is no time (0001, 9999) is a record of its own with no time")
unittest
{
    const data = cast(const(ubyte)[]) ("2026-10-24 07:56:46,123 [main] INFO net: up\n"
        ~ "0001-01-01 00:00:00,000 [io] ERROR disk: a\n9999-12-31 23:59:59,000 [io] ERROR disk: b\n");
    const format = formatBy(testTemplate);
    size_t[4] offsets;
    const found = format.scanRecords(data, 0, offsets[], true);
    assert(found.count == 3);
    LogMessage!wchar msg;
    foreach (offset; offsets[1 .. 3])
    {
        assert(format.decode(msg, format.recordAt(data, offset)));
        assert(msg.timeKind == TimeKind.None && msg.text(0) == "io"w);
    }
}

@("CustomTextFormat: the lines with no time go on with the record before, a line that breaks the template keeps what it has")
unittest
{
    import log_core.log_level : LogLevel;

    auto format = formatBy(testTemplate);
    const data = cast(const(ubyte)[]) ("\tat the.end(of)\n" ~ testLog);
    size_t[8] offsets;
    const r = format.scanRecords(data, 0, offsets[], true);
    assert(r.count == 4);

    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, offsets[0])));
    assert(msg.payloadText == "\tat the.end(of)"w && msg.timeKind == TimeKind.None, "of a record not in the file");
    assert(format.decode(msg, format.recordAt(data, offsets[1])));
    assert(msg.text(0) == "main"w && msg.text(1) == "net"w && msg.level == LogLevel.Info && msg.payloadText == "up"w);
    assert(format.decode(msg, format.recordAt(data, offsets[2])));
    assert(msg.payloadText == "failed\r\n\tat a.b(c)\n\tat d.e(f)"w && msg.level == LogLevel.Error);
    assert(format.decode(msg, format.recordAt(data, offsets[3])));
    assert(msg.text(0) == "io"w && msg.level == LogLevel.Warn && msg.timeKind == TimeKind.Local);
    assert(!msg.hasField(1) && msg.payloadText == "it is slow"w);
}

@("CustomTextFormat: a date that is not of the order guessed begins a record all the same")
unittest
{
    auto format = formatBy("{time:mdy} {level} {rest}");
    const data = cast(const(ubyte)[]) "05/06/2026 10:00:00 INFO a\n13/06/2026 10:00:00 INFO b\n\tgoes on\n";
    size_t[8] offsets;
    assert(format.scanRecords(data, 0, offsets[], true).count == 2);
    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, offsets[1])));
    assert(msg.timeKind == TimeKind.Local && msg.payloadText == "b\n\tgoes on"w);
}

@("CustomTextDetector: the template it finds, none for a text or for binary data")
unittest
{
    auto detector = new CustomTextDetector;
    const lines = "2026-10-24 07:56:46 [main] INFO net: up\n2026-10-24 07:56:47 [io] WARN disk: slow\n"
        ~ "2026-10-24 07:56:48 [io] INFO disk: fine\n";
    const found = detector.detect("a.log", cast(const(ubyte)[]) lines);
    assert(found.score == CustomTextDetector.guessedScore && found.lineTemplate == "{time:ymd} [{word}] {level} {word}: {rest}");
    assert(detector.detect("a.log", cast(const(ubyte)[]) "a note\nof a few\nlines\nof text\n").score == 0);
    assert(detector.detect("a.bin", [1, 0, 2]).score == 0 && detector.detect("a.log", null).score == 0);
}

@("CustomTextDetector.createBy: refused by a log of other lines, by a template broken or none")
unittest
{
    import std.exception : assertThrown;

    auto detector = new CustomTextDetector;
    const head = cast(const(ubyte)[]) testLog;
    assert(detector.createBy(testTemplate, head) !is null);
    enum blankLines = " \n \n \n";
    assert(detector.createBy(testTemplate, cast(const(ubyte)[]) (blankLines ~ testLog)) !is null);
    assert(detector.createBy("{text}; {text}; {rest}", cast(const(ubyte)[]) ("a; b; c\n" ~ blankLines)) !is null,
        "lines of spaces are not counted, as the guess doesn't");
    assert(detector.createBy(testTemplate, head[0 .. 10]) !is null, "no whole line yet");
    assertThrown!FormatException(detector.createBy(testTemplate, cast(const(ubyte)[]) "another log\nof other lines\n"));
    assertThrown!FormatException(detector.createBy("{word", head));
    assertThrown!FormatException(detector.createBy("", head));
    assert(detector.createBy("", null) !is null, "a log of no bytes yet");
}

@("CustomTextDetector.createBy: the template guessed of a log is not refused by its lines of other times")
unittest
{
    import std.array : replicate;

    auto detector = new CustomTextDetector;
    const head = cast(const(ubyte)[]) ("2026-10-24 07:56:46 INFO net: connected\n".replicate(40)
        ~ "Oct 24, 2026 7:56:49 AM org.example.Server start\n".replicate(30)
        ~ "24/Oct/2026:07:56:49 +0300 GET /index\n".replicate(30));
    const guess = detector.detect("a.log", head);
    assert(guess.lineTemplate == "{time:ymd} {level} {word}: {rest}", guess.lineTemplate);
    assert(detector.createBy(guess.lineTemplate, head) !is null);
}

@("CustomTextFormat: the key of a layout is the start of the line up to the last column, however it ends")
unittest
{
    import log_core.column_layout : layoutKey;

    static string keyOf(string lineTemplate)
    {
        auto format = formatBy(lineTemplate);
        return layoutKey(format.info, format.columns);
    }

    // What the text column after them begins with is their key too: one notation
    foreach (start; ["{time:ymd} ", "{level} ", "{time:ymd} {level} ", "{level} {time:clock} "])
        assert(keyOf(start ~ "{word} {rest}") == keyOf(start ~ "{rest}") ~ "{}", start);
}

@("CustomTextFormat: a date written otherwise than the template begins a record with no time, in the message whole")
unittest
{
    auto format = formatBy(testTemplate);
    foreach (line; [
        "Oct 24, 2026 7:56:49 AM a.B c", "24.10.2026 07:56:49 x", "[2026-10-24 07:56:49] x", "10/24/2026 07:56:49 x",
        "24/Oct/2026:07:56:49 +0300 x"
    ])
    {
        const data = cast(const(ubyte)[]) (testLog ~ line ~ "\n\tgoes on\n");
        size_t[8] offsets;
        assert(format.scanRecords(data, 0, offsets[], true).count == 4, line);
        LogMessage!wchar msg;
        assert(format.decode(msg, format.recordAt(data, offsets[3])));
        assert(msg.timeKind == TimeKind.None && !msg.hasField(0) && msg.payloadText == line.to!wstring ~ "\n\tgoes on"w, line);
    }
    // A time or a number alone, a date not at the start of the line, are of the message
    foreach (line; ["07:56:49 x", "1645826414 x", "at 2026-10-24 07:56:49", "\t2026-10-24 07:56:49", "10 files", "Oct fest"])
    {
        size_t[8] offsets;
        const data = cast(const(ubyte)[]) (testLog ~ line ~ "\n");
        assert(format.scanRecords(data, 0, offsets[], true).count == 3, line);
    }
}

@("CustomTextFormat: a time since a start, past 24 hours, begins a record with no time of day")
unittest
{
    auto format = formatBy("{time:clock} {level} {rest}");
    const data = cast(const(ubyte)[]) "23:59:59.900 INFO a\n24:00:01.000 INFO b\n\tgoes on\n125:00:01 INFO c\n24:00:1 d\n";
    size_t[8] offsets;
    assert(format.scanRecords(data, 0, offsets[], true).count == 3);
    LogMessage!wchar msg;
    assert(format.decode(msg, format.recordAt(data, offsets[1])));
    assert(msg.timeKind == TimeKind.None && msg.payloadText == "24:00:01.000 INFO b\n\tgoes on"w);
}
