//! The values of the columns of a record as cells of a table of the record sets: a field
//! `col.<id>` per column, of a type by its kind. The cells are read back from the bytes of a key
//! (log_core/column_key: the values as they are shown, the one writer of them): times of the log
//! on the common axis by its clock (the Time column is the time of the record: the axis), a
//! duration in nanoseconds, a level, a text, the hex digits and the label of an enum as texts.
//! So the cells of a key are the cells of its columns. What materialize writes, and the cells
//! of the keys of groups and spans.
module log_algebra.cells;

import log_algebra.clock : LogClock;
import log_algebra.table : Cell, CellType, Field;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;

//! @returns the fields of the values of `columns`: `col.<id>` each, of the type of its kind (a
//!   time since boot a duration)
immutable(Field)[] columnFields(const(ColumnInfo)[] columns) pure nothrow
{
    import log_core.log_format : ColumnKind;
    import log_core.log_message : TimeKind;
    import std.exception : assumeUnique;

    auto fields = new Field[columns.length];
    foreach (i, ref column; columns)
    {
        CellType type;
        final switch (column.kind)
        {
        case ColumnKind.Time:
            // A time since boot is the length since the boot: no time of the axis of UTC
            type = column.timeKind == TimeKind.SinceBoot ? CellType.duration : CellType.time;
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
    import log_core.column_key : KeyBytes, writeColumnsKey;

    KeyBytes key;
    writeColumnsKey(key, msg, columns, clock.offset);
    return keyCells(key.bytes);
}

//! @returns a rough weight of what keyCells makes of a key of `fields` columns (none: a template, one cell) and
//!   `keyBytes` bytes, to weigh it before it is made: its array of cells, appended to one by one (room for two a
//!   field at most, in a block of the GC: a power of two), and its texts (no more bytes than the key has)
size_t keyCellsWeight(size_t fields, size_t keyBytes) pure nothrow @nogc
{
    import core.bitop : bsr;

    const room = 2 * (fields > 0 ? fields : 1) * Cell.sizeof;
    return (size_t(1) << (bsr(room - 1) + 1)) + keyBytes;
}

//! @returns the cells of the bytes of a key (log_core/column_key): a key is the values as they
//!   are shown, so its cells are read back from it, its record not decoded again. Its memory:
//!   keyCellsWeight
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
            // The units read in place, not copied (unaligned loads are fine on the machines we build for)
            assert(at + 2 * units <= bytes.length, "a text past the bytes of its key");
            cells ~= Cell(utf8Of((cast(const(wchar)*)(bytes.ptr + at))[0 .. units]));
            at += 2 * units;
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

@("columnFields: a time since boot is a duration: no time of the axis of UTC")
unittest
{
    import log_core.log_format : ColumnKind;

    const boot = ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.SinceBoot);
    assert(columnFields([boot]) == [Field("col.time", CellType.duration)]);
    const local = ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.LocalNoYear);
    assert(columnFields([local]) == [Field("col.time", CellType.time)], "a local time is a time, as UTC as it can be");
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

@("keyCellsWeight: no less than the cells of a key and the room of their array")
unittest
{
    import core.memory : GC;
    import log_core.column_key : KeyBytes, writeColumnsKey;

    LogMessage!wchar msg;
    msg.beginRecord();
    msg.setText(0, "TAG");
    {
        auto builder = msg.payloadBuilder();
        builder.appendUtf8("a payload of some length");
    }
    KeyBytes key;
    writeColumnsKey(key, msg, testColumns, 0);
    const cells = keyCells(key.bytes);
    assert(cells.length == testColumns.length);
    assert(keyCellsWeight(testColumns.length, key.bytes.length) >= GC.sizeOf(cells.ptr) + key.bytes.length / 2,
        "the array as the GC holds it, and texts of at most the bytes of the key");
}
