//! The key of a record by the values of some of its columns, as 64 bits: what records are
//! grouped by (a count by a column, the groups of the record sets). Each value is hashed
//! after a tag of its kind, so that values of different kinds, or texts split otherwise
//! between columns, don't hash alike. Read from any thread; allocates nothing.
module log_core.column_key;

import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;

//! @returns the key of the values of `columns` of the record `msg`
ulong columnsKey(ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns)
{
    import log_core.column_values : writeColumnValues;

    KeyWriter writer;
    writeColumnValues(writer, msg, columns);
    return writer.hash.value;
}

//! @returns the key of the values of `columns` and the template of the text of the record
//!   `msg` (utils/text_template): the same message with other numbers has the same key
ulong messageKey(ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns)
{
    import log_core.column_values : writeColumnValues;
    import utils.text_template : hashTemplate;

    KeyWriter writer;
    writeColumnValues(writer, msg, columns);
    hashTemplate(writer.hash, msg.payloadText);
    return writer.hash.value;
}

// Hashes the values of columns: each value after a tag of its kind
private struct KeyWriter
{
    import log_core.log_level : LogLevel;
    import log_core.log_message : TimeKind;
    import utils.hash64 : Hash64;

    Hash64 hash;

    void nothing(size_t column) pure nothrow @nogc @safe
    {
        hash.put(ulong(1));
    }

    void time(size_t column, long nanoseconds, TimeKind kind) pure nothrow @nogc @safe
    {
        hash.put(ulong(10 + kind));
        hash.put(cast(ulong) nanoseconds);
    }

    void level(size_t column, LogLevel level) pure nothrow @nogc @safe
    {
        hash.put(ulong(2));
        hash.put(ulong(level));
    }

    void text(size_t column, const(wchar)[] value) pure nothrow @nogc @safe
    {
        hash.put(ulong(3));
        hash.put(value);
    }

    void hex(size_t column, const(wchar)[] digits) pure nothrow @nogc @safe
    {
        hash.put(ulong(4));
        hash.put(digits);
    }

    void number(size_t column, long value) pure nothrow @nogc @safe
    {
        hash.put(ulong(5));
        hash.put(cast(ulong) value);
    }
}

version (unittest)
{
    import log_core.log_format : ColumnKind;
    import log_core.log_level : LogLevel;

    private const ColumnInfo[] testColumns = [
        ColumnInfo("a", "A", ColumnKind.Text, 0),
        ColumnInfo("b", "B", ColumnKind.Text, 1),
        ColumnInfo("pid", "PID", ColumnKind.Integer, 2),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Message", ColumnKind.Payload),
    ];

    private void make(ref LogMessage!wchar msg, string a, string b, long pid, LogLevel level, string text)
    {
        msg.beginRecord();
        msg.setText(0, a);
        msg.setText(1, b);
        msg.setNumber(2, pid);
        msg.level = level;
        auto builder = msg.payloadBuilder();
        builder.appendUtf8(text);
        builder.storePayload();
    }

    private ulong keyOf(string a, string b, long pid, LogLevel level, const(ColumnInfo)[] columns)
    {
        LogMessage!wchar msg;
        make(msg, a, b, pid, level, "text");
        return columnsKey(msg, columns);
    }
}

@("columnsKey: the same values the same key, other values another")
unittest
{
    const ab = testColumns[0 .. 2];
    assert(keyOf("x", "y", 1, LogLevel.Info, ab) == keyOf("x", "y", 2, LogLevel.Warn, ab), "other columns don't count");
    assert(keyOf("x", "y", 1, LogLevel.Info, ab) != keyOf("x", "z", 1, LogLevel.Info, ab));
    assert(keyOf("ab", "c", 1, LogLevel.Info, ab) != keyOf("a", "bc", 1, LogLevel.Info, ab), "texts split otherwise");
    assert(keyOf("x", "y", 7, LogLevel.Info, testColumns[2 .. 3]) != keyOf("x", "y", 8, LogLevel.Info, testColumns[2 .. 3]));
}

@("columnsKey: values of different kinds hash apart")
unittest
{
    const pid = testColumns[2 .. 3], level = testColumns[3 .. 4];
    assert(keyOf("x", "y", LogLevel.Warn, LogLevel.Warn, pid) != keyOf("x", "y", LogLevel.Warn, LogLevel.Warn, level));
}

@("messageKey: the same message with other numbers, by the same columns, has the same key")
unittest
{
    LogMessage!wchar msg;
    const a = testColumns[0 .. 1];
    make(msg, "x", "y", 1, LogLevel.Info, "Retry 3 of 5 for id=48716");
    const first = messageKey(msg, a);
    make(msg, "x", "z", 2, LogLevel.Info, "Retry 4 of 5 for id=1");
    assert(messageKey(msg, a) == first);
    make(msg, "q", "y", 1, LogLevel.Info, "Retry 3 of 5 for id=48716");
    assert(messageKey(msg, a) != first, "another value of the column");
    make(msg, "x", "y", 1, LogLevel.Info, "Gave up after 5");
    assert(messageKey(msg, a) != first, "another message");
    assert(messageKey(msg, null) != 0);
}
