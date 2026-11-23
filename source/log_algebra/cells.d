//! The values of the columns of a record as cells of a table of the record sets: a field
//! `col.<id>` per column, of a type by its kind, its value read by log_core/column_values (the
//! one reader of the values of a decoded record). Times of the log are put on the common axis
//! by its clock (the Time column is the time of the record: the axis); a duration is in
//! nanoseconds; a level, a text, the hex digits and the label of an enum are texts. What
//! materialize writes, and the cells of the key of a group by columns.
module log_algebra.cells;

import log_algebra.clock : LogClock;
import log_algebra.table : Cell, CellType, Field;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;

//! @returns the fields of the values of `columns`: `col.<id>` each, of the type of its kind
immutable(Field)[] columnFields(const(ColumnInfo)[] columns) pure nothrow
{
    import log_core.log_format : ColumnKind;
    import std.exception : assumeUnique;

    auto fields = new Field[columns.length];
    foreach (i, ref column; columns)
    {
        CellType type;
        final switch (column.kind)
        {
        case ColumnKind.Time:
            type = CellType.time;
            break;
        case ColumnKind.Duration:
            type = CellType.duration;
            break;
        case ColumnKind.Integer:
            type = CellType.integer;
            break;
        case ColumnKind.Level:
        case ColumnKind.Text:
        case ColumnKind.Payload:
        case ColumnKind.Hex:
        case ColumnKind.Enum:
            type = CellType.text;
            break;
        }
        fields[i] = Field("col." ~ column.id, type);
    }
    return assumeUnique(fields);
}

//! @returns the cells of the values of `columns` of the record `msg`, of the types of
//!   columnFields; its time on the common axis by `clock`
immutable(Cell)[] columnCells(ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns, in LogClock clock)
{
    import log_core.column_values : writeColumnValues;
    import std.exception : assumeUnique;

    auto writer = CellWriter(columns, clock, new Cell[columns.length]);
    writeColumnValues(writer, msg, columns);
    return assumeUnique(writer.cells);
}

//! @returns the cells of the bytes of a key (log_core/column_key): a key is the values as they
//!   are shown, so its cells are read back from it, its record not decoded again
immutable(Cell)[] keyCells(const(ubyte)[] bytes)
{
    import log_algebra.table : NoValue;
    import log_core.column_key : KeyTag;
    import std.exception : assumeUnique;

    Cell[] cells;
    size_t at = 0;
    long word() // in the byte order of the machine, as KeyBytes writes it
    {
        long value;
        (cast(ubyte*)&value)[0 .. 8] = bytes[at .. at + 8];
        at += 8;
        return value;
    }

    while (at < bytes.length)
    {
        const tag = cast(KeyTag) bytes[at++];
        final switch (tag)
        {
        case KeyTag.nothing:
            cells ~= Cell(NoValue());
            break;
        case KeyTag.time:
        case KeyTag.integer:
        case KeyTag.duration:
            cells ~= Cell(word());
            break;
        case KeyTag.text:
            uint units;
            (cast(ubyte*)&units)[0 .. 4] = bytes[at .. at + 4];
            at += 4;
            auto text = new wchar[units];
            (cast(ubyte*) text.ptr)[0 .. 2 * units] = bytes[at .. at + 2 * units];
            at += 2 * units;
            cells ~= Cell(utf8Of(text));
            break;
        }
    }
    return assumeUnique(cells);
}

//! @returns `text` in UTF-8, what is not UTF-16 (a lone surrogate: a text cut, a log that is
//!   not what it says) as U+FFFD: a text of a log is never refused
string utf8Of(scope const(wchar)[] text) pure nothrow @safe
{
    import std.typecons : Yes;
    import std.utf : encode, replacementDchar;

    // Not std.utf.byUTF with the replacement: a high surrogate alone takes the unit after it with it
    char[] utf8;
    utf8.reserve(text.length);
    for (size_t i = 0; i < text.length; ++i)
    {
        const unit = text[i];
        dchar c = unit;
        if (unit >= 0xD800 && unit <= 0xDBFF && i + 1 < text.length && text[i + 1] >= 0xDC00 && text[i + 1] <= 0xDFFF)
            c = 0x10000 + ((unit - 0xD800) << 10) + (text[++i] - 0xDC00);
        else if (unit >= 0xD800 && unit <= 0xDFFF)
            c = replacementDchar;
        char[4] buffer;
        utf8 ~= buffer[0 .. encode!(Yes.useReplacementDchar)(buffer, c)];
    }
    return (() @trusted => cast(string) utf8)();
}

// Writes the values of the columns as cells (log_core/column_values.isColumnValueWriter)
private struct CellWriter
{
    import log_core.log_level : LogLevel;
    import log_core.log_message : TimeKind;
    import log_algebra.table : NoValue;

    const(ColumnInfo)[] columns;
    LogClock clock;
    Cell[] cells;

    void nothing(size_t column)
    {
        cells[column] = Cell(NoValue());
    }

    void time(size_t column, long ns, TimeKind kind)
    {
        cells[column] = Cell(clock.onAxis(ns));
    }

    void level(size_t column, LogLevel level)
    {
        import log_core.rule_filter : levelNames;
        import std.conv : to;

        cells[column] = Cell(level < levelNames.length ? levelNames[level] : (cast(int) level).to!string);
    }

    void text(size_t column, const(wchar)[] value)
    {
        cells[column] = Cell(utf8Of(value));
    }

    void hex(size_t column, const(wchar)[] digits)
    {
        cells[column] = Cell(utf8Of(digits));
    }

    void number(size_t column, long value)
    {
        import log_core.column_values : durationNanoseconds;
        import log_core.log_format : ColumnKind;
        import std.conv : to;

        const info = columns[column];
        if (info.kind == ColumnKind.Duration)
            cells[column] = Cell(durationNanoseconds(value, info.unitsPerSecond));
        else if (info.kind == ColumnKind.Enum)
            cells[column] = Cell(value >= 0 && value < info.labels.length ? info.labels[value] : value.to!string);
        else
            cells[column] = Cell(value);
    }
}

version (unittest)
{
    import log_algebra.table : NoValue;
    import log_core.log_format : ColumnKind;
    import log_core.log_level : LogLevel;
    import log_core.log_message : TimeKind;
    import std.sumtype : match;

    private const ColumnInfo[] testColumns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("tag", "Tag", ColumnKind.Text, 0),
        ColumnInfo("pid", "Pid", ColumnKind.Integer, 1),
        ColumnInfo("id", "Id", ColumnKind.Hex, 2),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 3, TimeKind.None, 10_000),
        ColumnInfo("mode", "Mode", ColumnKind.Enum, 4, TimeKind.None, 0, ["off", "on"]),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];

    private string textOf(const Cell cell)
    {
        return cell.match!((string s) => s, (NoValue _) => "-", _ => "?");
    }

    private long numberOf(const Cell cell)
    {
        return cell.match!((long n) => n, _ => long.min);
    }
}

@("columnFields: col.<id> a column, of a type by its kind")
unittest
{
    assert(columnFields(testColumns) == [Field("col.time", CellType.time), Field("col.level", CellType.text),
        Field("col.tag", CellType.text), Field("col.pid", CellType.integer), Field("col.id", CellType.text),
        Field("col.ts", CellType.duration), Field("col.mode", CellType.text), Field("col.payload", CellType.text)]);
}

@("columnCells: the value of each column as its kind reads it, the time on the common axis by the clock")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.timeNs = 1_500_000;
    msg.timeKind = TimeKind.Absolute;
    msg.level = LogLevel.Warn;
    msg.setText(0, "TAG");
    msg.setNumber(1, 42);
    msg.setNumber(2, -1);
    msg.setNumber(3, 15); // 1.5 ms in units of 0.1 ms
    msg.setNumber(4, 1);
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8("hello");
    }
    const cells = columnCells(msg, testColumns, LogClock(TimeKind.None, 1000, true));
    assert(numberOf(cells[0]) == 1_501_000, "on the axis: the offset of the clock added");
    assert(textOf(cells[1]) == "warn" && textOf(cells[2]) == "TAG" && numberOf(cells[3]) == 42);
    assert(textOf(cells[4]) == "FFFFFFFFFFFFFFFF");
    assert(numberOf(cells[5]) == 1_500_000, "a duration in nanoseconds");
    assert(textOf(cells[6]) == "on" && textOf(cells[7]) == "hello");
}

@("columnCells: the fields a record hasn't and a missing time no value; an enum out of its labels a number")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.level = LogLevel.Info;
    msg.setNumber(4, 7);
    const cells = columnCells(msg, testColumns, LogClock.init);
    assert(textOf(cells[0]) == "-" && textOf(cells[2]) == "-" && textOf(cells[5]) == "-");
    assert(textOf(cells[6]) == "7", "no label of its own");
}

@("columnCells: a duration of a great count of units saturated, not wrapped")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.setNumber(3, long.max);
    assert(numberOf(columnCells(msg, testColumns, LogClock.init)[5]) == long.max);
}

@("columnCells: a text of broken UTF-16 (a lone surrogate) is written with U+FFFD, not refused")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8("a\xED\xA0\x80b"); // U+D800 encoded in UTF-8: a lone surrogate once decoded
    }
    const wchar[] broken = ['a', cast(wchar) 0xD800, 'b'];
    assert(msg.payloadText == broken, "the case of the test");
    assert(textOf(columnCells(msg, testColumns, LogClock.init)[7]) == "a�b");
}

@("utf8Of: a pair of surrogates one character; a lone one U+FFFD, the unit after it kept")
unittest
{
    const wchar[] pair = ['x', cast(wchar) 0xD83D, cast(wchar) 0xDE00, 'y'];
    assert(utf8Of(pair) == "x\U0001F600y");
    const wchar[] lowAlone = [cast(wchar) 0xDE00, 'z'];
    assert(utf8Of(lowAlone) == "�z");
    const wchar[] highAtEnd = ['z', cast(wchar) 0xD83D];
    assert(utf8Of(highAtEnd) == "z�");
}

@("keyCells: the cells of the bytes of a key of columns are the cells of those columns")
unittest
{
    import log_core.column_key : KeyBytes, writeColumnsKey;

    LogMessage!wchar msg;
    msg.beginRecord();
    msg.timeNs = 1_500_000;
    msg.timeKind = TimeKind.Absolute;
    msg.level = LogLevel.Warn;
    msg.setText(0, "TAG");
    msg.setNumber(1, 42);
    msg.setNumber(2, -1);
    msg.setNumber(3, 15);
    msg.setNumber(4, 7); // no label: its number as a text
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8("hello");
    }
    const clock = LogClock(TimeKind.None, 1000, true);
    KeyBytes key;
    writeColumnsKey(key, msg, testColumns, clock.offset);
    assert(keyCells(key.bytes) == columnCells(msg, testColumns, clock));
    msg.beginRecord(); // the fields a record hasn't: no value
    writeColumnsKey(key, msg, testColumns, clock.offset);
    assert(keyCells(key.bytes) == columnCells(msg, testColumns, clock));
}
