//! The text of a record for the model: its number, then the value of each column chosen
//! (log_core/column_values) as text, `|` between them, on one line. Times in ISO 8601 (an
//! absolute one in the local zone with its offset, a time of unknown zone as it is),
//! levels and enumerations by name, durations in seconds; a long text cut with what is left
//! said, line breaks written `\n`. And what every tool that answers records shares: the
//! record as a line and as data (recordText), the columns the model chose (chosenColumns),
//! the size of an answer (answerBudget).
module mcp.record_text;

import core.time : Duration;
import domain.index.record_store : Records;
import log_core.log_format : ColumnInfo;
import log_core.log_level : LogLevel;
import log_core.log_message : LogMessage, TimeKind;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
import mcp.time_text : durationText, timeText;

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
            put(durationText(value, info.unitsPerSecond));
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

//! @returns the part of `value` around [start, end) (UTF-16 units of a match), about
//!   `maxChars` characters, with what is left out on each side said in characters as cutText
//!   counts them: `(120 chars before) …text MATCH text… (300 chars more)`; the whole value cut
//!   as cutText when it fits or the match is at its start
string snippetText(const(wchar)[] value, size_t start, size_t end, size_t maxChars)
{
    import std.algorithm.comparison : min;
    import std.format : format;

    assert(start <= end && end <= value.length);
    if (value.length <= maxChars || charCount(value) <= maxChars)
        return cutText(value, maxChars);
    // The match in the middle of the window, as much of it as fits
    const side = maxChars > end - start ? (maxChars - (end - start)) / 2 : 0;
    size_t begin = start > side ? start - side : 0;
    if (begin == 0)
        return cutText(value, maxChars);
    size_t stop = min(value.length, begin + maxChars);
    if (stop == value.length)
        begin = value.length - maxChars;
    // Not between the halves of a pair or of a \r\n line break
    if (begin > 0 && (isLowSurrogate(value[begin]) || value[begin] == '\n' && value[begin - 1] == '\r'))
        begin++;
    if (stop < value.length && (isHighSurrogate(value[stop - 1]) || value[stop - 1] == '\r' && value[stop] == '\n'))
        stop--;
    auto text = format!"(%s chars before) …"(charCount(value[0 .. begin])) ~ cutText(value[begin .. stop], stop - begin);
    if (stop < value.length)
        text ~= format!"… (%s chars more)"(charCount(value[stop .. $]));
    return text;
}

// The characters of `value` as cutText counts them: a pair is one, \r\n is one
private size_t charCount(const(wchar)[] value) pure nothrow @nogc @safe
{
    size_t count;
    for (size_t i = 0; i < value.length; i++, count++)
        if (i + 1 < value.length && (value[i] == '\r' && value[i + 1] == '\n'
                || isHighSurrogate(value[i]) && isLowSurrogate(value[i + 1])))
            i++;
    return count;
}

private bool isHighSurrogate(wchar c) pure nothrow @nogc @safe
{
    return c >= 0xD800 && c <= 0xDBFF;
}

private bool isLowSurrogate(wchar c) pure nothrow @nogc @safe
{
    return c >= 0xDC00 && c <= 0xDFFF;
}

//! @returns `value` with its line breaks as one `\n` each, cut after `maxChars` characters
//!   (code points: a pair is one) with how many are left: `… (6 chars more)`
string cutText(const(wchar)[] value, size_t maxChars)
{
    import std.array : appender;
    import std.format : formattedWrite;
    import std.utf : encode;

    auto text = appender!string;
    size_t taken, total;
    bool cut;
    for (size_t i = 0; i < value.length; i++)
    {
        wchar c = value[i];
        if (c == '\r')
        {
            if (i + 1 < value.length && value[i + 1] == '\n')
                i++;
            c = '\n';
        }
        total++;
        const pair = c >= 0xD800 && c <= 0xDBFF && i + 1 < value.length && value[i + 1] >= 0xDC00
            && value[i + 1] <= 0xDFFF;
        if (cut || taken == maxChars)
        {
            cut = true;
            if (pair)
                i++; // one character
            continue;
        }
        taken++;
        if (c == '\n')
            text ~= `\n`;
        else if (pair)
        {
            const dchar code = 0x10000 + ((c - 0xD800) << 10) + (value[i + 1] - 0xDC00);
            char[4] bytes;
            text ~= bytes[0 .. encode(bytes, code)];
            i++;
        }
        else
        {
            char[4] bytes;
            const dchar code = c >= 0xD800 && c <= 0xDFFF ? '\uFFFD' : c; // a unit of a broken pair
            text ~= bytes[0 .. encode(bytes, code)];
        }
    }
    if (total > taken)
        text.formattedWrite!"… (%s chars more)"(total - taken);
    return text.data;
}


//! The most characters of the records of one answer: clients cut a larger one (Claude Code at
//! about 25 thousand tokens), and the same goes again as data
enum size_t answerBudget = 40_000;

//! @returns the columns `ids` of `columns` (those of the log `log`), in that order; all of
//!   them if none are given
//! @throws ToolError for an id the log has no column of, naming those it has
const(ColumnInfo)[] chosenColumns(return const(ColumnInfo)[] columns, const(string)[] ids, uint log)
{
    import log_core.column_lookup : columnIndex;

    if (ids.length == 0)
        return columns;
    const(ColumnInfo)[] chosen;
    foreach (id; ids)
    {
        const at = columnIndex(columns, id);
        if (at < 0)
            throw noColumnError(columns, id, log);
        chosen ~= columns[at];
    }
    return chosen;
}

//! @returns the error (a ToolError) of a column `id` the log `log` of `columns` hasn't,
//!   naming those it has
Exception noColumnError(const(ColumnInfo)[] columns, string id, uint log)
{
    import log_core.column_lookup : columnIdsText;
    import mcp.session : ToolError;
    import std.format : format;

    return new ToolError(format!`no column "%s" in log %s; its columns: %s`(id, log, columnIdsText(columns)));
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
    assert(line.line == "#1200 | 2025-11-03T09:19:51.000+00:00 | 1.2345 | ECU1 | warn | trace | FF | - | Track changed");

    line.start(1201);
    line.time(0, moment, TimeKind.Absolute);
    line.number(1, 0);
    line.text(2, ""w);
    line.level(3, LogLevel.None);
    line.number(4, 9); // a value without a label
    line.hex(5, "0"w);
    line.number(6, -3);
    line.text(7, "a"w);
    assert(line.line == "#1201 | 2025-11-03T09:19:51.000+00:00 | 0.0000 |  | none | 9 | 0 | -3 | a");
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

@("snippetText: the part around a match, what is left out said on both sides")
unittest
{
    const text = "0123456789 the error happened here 0123456789"w;
    const at = 15; // "error"
    assert(snippetText(text, at, at + 5, 100) == cutText(text, 100), "it fits");
    assert(snippetText(text, at, at + 5, 15) == "(10 chars before) … the error happ… (20 chars more)");
    assert(snippetText(text, 0, 4, 10) == cutText(text, 10), "a match at the start");
    assert(snippetText(text, 40, 45, 10) == "(35 chars before) …0123456789", "a match at the end");
    // Characters before and after are counted as cutText counts them: a pair, a \r\n is one
    const wide = "😀😀😀😀😀\r\n\r\n error 😀😀😀😀😀\r\n"w;
    assert(snippetText(wide, 15, 20, 7) == "(7 chars before) … error … (6 chars more)", snippetText(wide, 15, 20, 7));
    assert(snippetText(wide, 15, 20, 9) == "(7 chars before) … error … (6 chars more)", "not between \\r and \\n, nor the halves of a pair");
    assert(snippetText("ab😀"w, 0, 1, 3) == "ab😀", "fits in characters, not in units");
}
