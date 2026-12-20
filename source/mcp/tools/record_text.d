//! The text of a record for the model: its number, then the value of each column chosen
//! (log_core/column_values) as text, `|` between them, on one line. Times in ISO 8601 (an
//! absolute one in the local zone with its offset, a time of unknown zone as it is),
//! levels and enumerations by name, durations and times since boot in milliseconds ("1500 ms"); a long text cut with what is left
//! said, line breaks written `\n`: the record as a line and as data (recordText).
module mcp.tools.record_text;

import domain.index.record_store : Records;
import log_core.log_format : ColumnInfo;
import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage, TimeKind;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
import mcp.time_text : durationMsText, timeText;

//! Writes the values of the columns of a record as one line of text: a column value writer
//! (log_core/column_values.isColumnValueWriter)
struct RecordLine
{
    private const(ColumnInfo)[] _columns;
    private size_t _maxChars;
    private immutable(TimeZone) _zone;
    private size_t _record;
    private string[] _values; // of the record started, by column

    //! @param columns - the columns written, in their order
    //! @param maxChars - the most characters of a text value; the rest is cut
    this(const(ColumnInfo)[] columns, size_t maxChars, immutable TimeZone zone)
    {
        _columns = columns;
        _maxChars = maxChars;
        _zone = zone;
    }

    //! @brief Starts the line of the record `record`
    void start(size_t record)
    {
        _record = record;
        _values = null;
    }

    //! @returns the columns written, in their order
    const(ColumnInfo)[] columns() const
    {
        return _columns;
    }

    //! @returns the line written since start(): `#1200 | value | value`
    string line() const
    {
        import std.array : join;
        import std.conv : to;

        return "#" ~ _record.to!string ~ (_values.length ? " | " ~ _values.join(" | ") : "");
    }

    //! @returns the values written since start(), by column
    const(string)[] values() const
    {
        return _values;
    }

    //! @brief Puts `value` in place of what was written for `column` since start()
    void replace(size_t column, string value)
    {
        _values[column] = value;
    }

    void nothing(size_t column)
    {
        put("-");
    }

    void time(size_t column, long nanoseconds, TimeKind kind)
    {
        put(timeText(nanoseconds, kind, _zone));
    }

    void level(size_t column, LogLevel level)
    {
        import log_core.rule_filter : levelNames;
        import std.conv : to;

        put(level < levelNames.length ? levelNames[level] : (cast(int) level).to!string);
    }

    void text(size_t column, const(wchar)[] value)
    {
        put(cutText(value, _maxChars));
    }

    void hex(size_t column, const(wchar)[] digits)
    {
        import std.conv : to;

        put(digits.to!string);
    }

    void number(size_t column, long value)
    {
        import log_core.log_format : ColumnKind;
        import std.conv : to;

        const info = &_columns[column];
        if (info.kind == ColumnKind.Duration)
            put(durationMsText(value, info.unitsPerSecond));
        else if (info.kind == ColumnKind.Enum && value >= 0 && value < info.labels.length)
            put(info.labels[value]);
        else
            put(value.to!string);
    }

    private void put(string value)
    {
        _values ~= value;
    }
}

//! @returns `value` with its line breaks as one `\n` each, cut after `maxChars` characters
//!   (code points: a pair is one) with how many are left: `… (6 chars more)`
string cutText(const(wchar)[] value, size_t maxChars)
{
    import std.array : appender;
    import std.format : formattedWrite;
    import utils.utf : isPairAt, utf8Of;

    // The characters of `value` (a line break of \r\n one too), and where the first maxChars end
    size_t total, end = value.length;
    for (size_t i = 0; i < value.length; ++total)
    {
        if (total == maxChars)
            end = i;
        const crlf = value[i] == '\r' && i + 1 < value.length && value[i + 1] == '\n';
        i += crlf || isPairAt(value, i) ? 2 : 1;
    }
    // The lines of the start kept in UTF-8 (utils/utf: a unit of a broken pair U+FFFD), each break as `\n`
    auto text = appender!string;
    size_t line = 0;
    foreach (i; 0 .. end)
        if (value[i] == '\r' || value[i] == '\n')
        {
            text ~= utf8Of(value[line .. i]);
            if (value[i] == '\r' || i == 0 || value[i - 1] != '\r')
                text ~= `\n`; // \r\n once
            line = i + 1;
        }
    text ~= utf8Of(value[line .. end]);
    if (total > maxChars)
        text.formattedWrite!"… (%s chars more)"(total - maxChars);
    return text.data;
}

//! @brief Writes the record `record` < records.length as a line of `line` and as data
//! (`{record, parts, values}`), decoded into `msg`
//! @param edit - may change the values written of the record decoded (`line.replace`)
//! @returns the line, with what it is joined of
string recordText(ref RecordLine line, ref const Records records, size_t record, ref LogMessage!wchar msg,
    out JSONValue item, scope void delegate(ref RecordLine, ref const LogMessage!wchar) edit = null)
{
    import log_core.column_values : writeColumnValues;
    import std.format : format;

    line.start(record);
    item = ["record": cast(long) record];
    JSONValue values = string[string].init;
    string text;
    if (records.decode(record, msg))
    {
        writeColumnValues(line, msg, line.columns);
        if (edit !is null)
            edit(line, msg);
        foreach (i, value; line.values)
            values[line.columns[i].id] = value;
        text = line.line;
    }
    else
        text = line.line ~ " (can't be read: not a valid record)";
    item["values"] = values;
    const parts = records.partsOf(record);
    if (parts > 1)
    {
        text ~= format!" [joined %s parts]"(parts);
        item["parts"] = cast(long) parts;
    }
    return text;
}

version (unittest)
{
    import std.datetime.timezone : UTC;

    // 2025-11-03T09:19:51Z, in nanoseconds since the epoch
    private enum long moment = 1_762_161_591L * 1_000_000_000;
}

@("RecordLine: the number, then the values by kind, | between them")
unittest
{
    import log_core.log_format : ColumnKind;

    auto columns = [ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 0, TimeKind.None, 10_000),
        ColumnInfo("ecu", "EcuId", ColumnKind.Text, 1), ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("type", "Type", ColumnKind.Enum, 2, TimeKind.None, 0, ["log", "trace"]),
        ColumnInfo("id", "Id", ColumnKind.Hex, 3), ColumnInfo("n", "N", ColumnKind.Integer, 4),
        ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    auto line = RecordLine(columns, 300, UTC());
    line.start(1200);
    line.time(0, moment, TimeKind.Absolute);
    line.number(1, 12_345);
    line.text(2, "ECU1"w);
    line.level(3, LogLevel.Warn);
    line.number(4, 1);
    line.hex(5, "FF"w);
    line.nothing(6);
    line.text(7, "Track changed"w);
    assert(line.line == "#1200 | 2025-11-03T09:19:51.000+00:00 | 1234.5 ms | ECU1 | warn | trace | FF | - | Track changed");

    line.start(1201);
    line.time(0, moment, TimeKind.Absolute);
    line.number(1, 0);
    line.text(2, ""w);
    line.level(3, LogLevel.None);
    line.number(4, 9); // a value without a label
    line.hex(5, "0"w);
    line.number(6, -3);
    line.text(7, "a"w);
    assert(line.line == "#1201 | 2025-11-03T09:19:51.000+00:00 | 0.0 ms |  | none | 9 | 0 | -3 | a");
}

@("cutText: a lone \\r, \\r at the start and \\r\\r\\n each a break of their own, \\r\\n one")
unittest
{
    assert(cutText("\ra\rb\r\r\nc\n"w, 20) == `\na\nb\n\nc\n`);
    assert(cutText("a\r\nb"w, 2) == `a\n… (1 chars more)`, "\\r\\n is one character");
}

@("RecordLine: a long text cut with what is left, line breaks written \\n")
unittest
{
    import log_core.log_format : ColumnKind;

    auto line = RecordLine([ColumnInfo("payload", "Payload", ColumnKind.Payload)], 10, UTC());
    line.start(5);
    line.text(0, "0123456789abcdef"w);
    assert(line.line == "#5 | 0123456789… (6 chars more)");
    line.start(6);
    line.text(0, "one\r\ntwo\nthree"w);
    assert(line.line == `#6 | one\ntwo\nth… (3 chars more)`);
    line.start(7);
    line.text(0, "a\tb"w);
    assert(line.line == "#7 | a\tb");
    line.start(9);
    line.text(0, "😀😀😀😀😀😀😀😀😀😀😀😀"w); // characters beyond the BMP count one each
    assert(line.line == "#9 | 😀😀😀😀😀😀😀😀😀😀… (2 chars more)");
    line.start(8);
    const wchar[] broken = ['x', cast(wchar) 0xDC00, 'y']; // half of a pair
    line.text(0, broken);
    assert(line.line == "#8 | x\uFFFDy");
}
