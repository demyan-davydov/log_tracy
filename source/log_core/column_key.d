//! The key of a record by the values of some of its columns, or by the template of its text and
//! the values of its sender: what records are grouped by (a count by a column, the groups and
//! the blocks of the record sets). The key is the values as they are shown, and this is the one
//! writer of them (the cells of the record sets are read back from these bytes): the time on the
//! common axis, the label of an enum, the name of a level, a duration in ns, hex digits, texts;
//! equal values shown are an equal key, in one log or two. Written as bytes (KeyBytes) into a
//! buffer of the caller, reused, nothing allocated once it has grown: a tag before each value, a
//! length before each text (no text can mimic a tag). Two keys are equal when their bytes are;
//! their hash (utils/hash64.hashOf) only picks a place for them.
module log_core.column_key;

import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;
import utils.hash64 : KeyHash;

//! The tags of the values of a key
enum KeyTag : ubyte
{
    nothing, //!< no value (a field the record hasn't, no time)
    time, //!< ns on the common axis: 8 bytes
    integer, //!< 8 bytes
    duration, //!< ns: 8 bytes
    text, //!< a length in UTF-16 units (4 bytes), then the units (2 bytes each)
}

//! @brief The bytes of a key, written value by value; a buffer its owner reuses for key after
//! key (cleared by the writers). Not thread-safe: one a thread
struct KeyBytes
{
    private ubyte[] _data;
    private size_t _length;
    private size_t _textAt; // where the length of the text being written is
    private bool _inText; // between beginText and endText: texts don't nest

    @disable this(this); // a copy would write into the same buffer: by ref only

    //! @returns the bytes written since the last clear; valid until the next write
    const(ubyte)[] bytes() const pure nothrow @nogc return
    {
        return _data[0 .. _length];
    }

    //! @brief Starts a key anew
    void clear() pure nothrow @nogc @safe
    {
        _length = 0;
        _inText = false;
    }

    void nothing() pure nothrow @safe
    {
        tag(KeyTag.nothing);
    }

    void time(long ns) pure nothrow @safe
    {
        tag(KeyTag.time);
        word(ns);
    }

    void integer(long value) pure nothrow @safe
    {
        tag(KeyTag.integer);
        word(value);
    }

    void duration(long ns) pure nothrow @safe
    {
        tag(KeyTag.duration);
        word(ns);
    }

    void text(scope const(wchar)[] units) pure nothrow @trusted
    {
        import core.stdc.string : memcpy;

        // At once: a tag, the length, the units (in the byte order of the machine: the bytes
        // are compared and hashed in this process only, never kept)
        assert(!_inText, "a text inside a text");
        room(1 + 4 + 2 * units.length);
        _data[_length++] = KeyTag.text;
        const count = cast(uint) units.length;
        memcpy(&_data[_length], &count, 4);
        _length += 4;
        if (units.length)
            memcpy(&_data[_length], units.ptr, 2 * units.length);
        _length += 2 * units.length;
    }

    //! @brief A text written unit by unit (unitOf), its length known at its end (endText)
    void beginText() pure nothrow @safe
    {
        assert(!_inText, "a text inside a text");
        _inText = true;
        tag(KeyTag.text);
        _textAt = _length;
        room(4);
        _length += 4;
    }

    void unitOf(wchar unit) pure nothrow @trusted
    {
        if (_length + 2 > _data.length)
            room(2);
        *cast(wchar*)&_data[_length] = unit; // unaligned stores are fine on the machines we build for
        _length += 2;
    }

    void endText() pure nothrow @trusted
    {
        assert(_inText, "no text begun");
        _inText = false;
        const units = cast(uint)((_length - _textAt - 4) / 2);
        *cast(uint*)&_data[_textAt] = units;
    }

    private void tag(KeyTag t) pure nothrow @safe
    {
        room(1);
        _data[_length++] = t;
    }

    private void word(long value) pure nothrow @trusted
    {
        room(8);
        *cast(long*)&_data[_length] = value;
        _length += 8;
    }

    private void room(size_t bytes) pure nothrow @safe
    {
        if (_length + bytes > _data.length)
            _data.length = (_length + bytes) * 2 + 64;
    }
}

//! @brief Writes the key of the values of `columns` of the record `msg` into `key` (cleared
//! first): as they are shown, times put on the common axis by `timeOffset`
void writeColumnsKey(ref KeyBytes key, ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns,
    long timeOffset = 0)
{
    key.clear();
    writeValues(key, msg, columns, timeOffset);
}

//! @brief Writes the key of the template of the text of `msg` (utils/text_template) and the
//!   values of `columns` of its sender into `key` (cleared first): the same message with other
//!   numbers has the same key
void writeMessageKey(ref KeyBytes key, ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns,
    long timeOffset = 0)
{
    import utils.text_template : templateUnits;

    key.clear();
    key.beginText();
    templateUnits!((wchar unit) { key.unitOf(unit); })(msg.payloadText);
    key.endText();
    writeValues(key, msg, columns, timeOffset);
}

//! @returns the hash of the key of the values of `columns` of the record `msg` (a buffer of the
//!   thread its own); any thread
KeyHash columnsKey(ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns)
{
    import utils.hash64 : hashOf;

    static KeyBytes scratch; // of each thread
    writeColumnsKey(scratch, msg, columns);
    return hashOf(scratch.bytes);
}

//! @returns the hash of the key of the template of the text of `msg` and of `columns`; ditto
KeyHash messageKey(ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns)
{
    import utils.hash64 : hashOf;

    static KeyBytes scratch;
    writeMessageKey(scratch, msg, columns);
    return hashOf(scratch.bytes);
}

// The values of `columns` of `msg`, appended to `key`
private void writeValues(ref KeyBytes key, ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns,
    long timeOffset)
{
    import log_core.column_values : writeColumnValues;

    auto writer = ValueWriter(&key, columns, timeOffset);
    writeColumnValues(writer, msg, columns);
}

// Writes the values of the columns as they are shown (log_core/column_values.isColumnValueWriter)
private struct ValueWriter
{
    import log_core.log_level : LogLevel;
    import log_core.log_message : TimeKind;

    KeyBytes* key;
    const(ColumnInfo)[] columns;
    long timeOffset;

    void nothing(size_t column)
    {
        key.nothing();
    }

    void time(size_t column, long ns, TimeKind kind)
    {
        import utils.saturated : saturatedAdd;

        key.time(saturatedAdd(ns, timeOffset)); // as log_algebra/clock puts a time on the axis
    }

    void level(size_t column, LogLevel level)
    {
        import log_core.rule_filter : levelNames;

        if (level < levelNames.length)
            ascii(levelNames[level]);
        else
            decimal(level);
    }

    void text(size_t column, const(wchar)[] value)
    {
        key.text(value);
    }

    void hex(size_t column, const(wchar)[] digits)
    {
        key.text(digits);
    }

    void number(size_t column, long value)
    {
        import log_core.column_values : durationNanoseconds;
        import log_core.log_format : ColumnKind;

        const info = columns[column];
        if (info.kind == ColumnKind.Duration)
            key.duration(durationNanoseconds(value, info.unitsPerSecond));
        else if (info.kind == ColumnKind.Enum)
        {
            if (value >= 0 && value < info.labels.length)
                utf8(info.labels[value]);
            else
                decimal(value);
        }
        else
            key.integer(value);
    }

    // A text of ASCII
    private void ascii(string text)
    {
        key.beginText();
        foreach (c; text)
            key.unitOf(c);
        key.endText();
    }

    // A text of UTF-8, as UTF-16 units (a label: ASCII mostly, written unit by unit as it is)
    private void utf8(string text)
    {
        import std.utf : byWchar;

        foreach (c; text)
            if (c >= 0x80)
            {
                key.beginText();
                foreach (unit; text.byWchar)
                    key.unitOf(unit);
                key.endText();
                return;
            }
        ascii(text);
    }

    // A number as its decimal text (as the cells show what has no label of its own); nothing
    // allocated: it may be every record of a log
    private void decimal(long value)
    {
        char[20] digits; // long.min has 19 digits and a sign
        size_t at = digits.length;
        ulong magnitude = value < 0 ? 0UL - cast(ulong) value : value;
        do
        {
            digits[--at] = cast(char)('0' + magnitude % 10);
            magnitude /= 10;
        }
        while (magnitude);
        if (value < 0)
            digits[--at] = '-';
        key.beginText();
        foreach (c; digits[at .. $])
            key.unitOf(c);
        key.endText();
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

    private KeyHash keyOf(string a, string b, long pid, LogLevel level, const(ColumnInfo)[] columns)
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

version (unittest)
{
    private const ColumnInfo[] shownColumns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, imported!"log_core.log_message".TimeKind.Absolute),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("mode", "Mode", ColumnKind.Enum, 2, imported!"log_core.log_message".TimeKind.None, 0, ["off", "on"]),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 3, imported!"log_core.log_message".TimeKind.None, 10_000),
        ColumnInfo("id", "Id", ColumnKind.Hex, 1),
    ];

    // The key bytes of `columns` of `msg`, copied out of the buffer
    private immutable(ubyte)[] bytesOf(ref const(LogMessage!wchar) msg, const(ColumnInfo)[] columns,
        long timeOffset = 0)
    {
        KeyBytes key;
        writeColumnsKey(key, msg, columns, timeOffset);
        return key.bytes.idup;
    }
}

@("writeColumnsKey: the values as they are shown are the key: equal values equal bytes, others other")
unittest
{
    LogMessage!wchar a, b;
    make(a, "x", "y", 1, LogLevel.Info, "text");
    make(b, "x", "y", 2, LogLevel.Warn, "other text");
    const ab = testColumns[0 .. 2];
    assert(bytesOf(a, ab) == bytesOf(b, ab), "other columns don't count");
    make(b, "x", "z", 1, LogLevel.Info, "text");
    assert(bytesOf(a, ab) != bytesOf(b, ab));
    make(b, "ab", "c", 1, LogLevel.Info, "text");
    LogMessage!wchar c;
    make(c, "a", "bc", 1, LogLevel.Info, "text");
    assert(bytesOf(b, ab) != bytesOf(c, ab), "texts split otherwise: a length before each text");
}

@("writeColumnsKey: a number and the same digits as a text are apart; a text can't mimic a tag")
unittest
{
    import std.conv : to;

    LogMessage!wchar a, b;
    make(a, "5", "y", 5, LogLevel.Info, "t");
    make(b, "5", "y", 5, LogLevel.Info, "t");
    assert(bytesOf(a, testColumns[2 .. 3]) != bytesOf(b, testColumns[0 .. 1]), "the integer 5 and the text 5");
    // A text holding what would be a tag and a length after it, against two texts
    make(a, "a\u0004\u0001", "", 1, LogLevel.Info, "t");
    make(b, "a", "", 1, LogLevel.Info, "t");
    assert(bytesOf(a, testColumns[0 .. 2]) != bytesOf(b, testColumns[0 .. 2]));
}

@("writeColumnsKey: the time on the axis by the offset; the label of an enum, a level, a duration, hex as shown")
unittest
{
    LogMessage!wchar msg, same;
    foreach (m; [&msg, &same])
    {
        m.beginRecord();
        m.timeNs = 1_000;
        m.timeKind = imported!"log_core.log_message".TimeKind.Absolute;
        m.level = LogLevel.Warn;
        m.setNumber(2, 1);
        m.setNumber(3, 15);
        m.setNumber(1, 255);
    }
    assert(bytesOf(msg, shownColumns, 500) == bytesOf(same, shownColumns, 500));
    assert(bytesOf(msg, shownColumns[0 .. 1], 500) != bytesOf(msg, shownColumns[0 .. 1], 0), "the axis");
    same.timeNs = 500;
    assert(bytesOf(msg, shownColumns[0 .. 1], 0) == bytesOf(same, shownColumns[0 .. 1], 500),
        "the same time on the axis: the same key");
    same.setNumber(3, 16);
    assert(bytesOf(msg, shownColumns[3 .. 4]) != bytesOf(same, shownColumns[3 .. 4]));
}

@("writeMessageKey: the template of the text and the values of the sender; the same message with other numbers alike")
unittest
{
    LogMessage!wchar a, b;
    make(a, "x", "y", 1, LogLevel.Info, "Retry 3 of 5 for id=48716");
    make(b, "x", "z", 2, LogLevel.Info, "Retry 4 of 5 for id=1");
    KeyBytes ka, kb;
    writeMessageKey(ka, a, testColumns[0 .. 1]);
    writeMessageKey(kb, b, testColumns[0 .. 1]);
    assert(ka.bytes == kb.bytes);
    make(b, "q", "y", 1, LogLevel.Info, "Retry 3 of 5 for id=48716");
    writeMessageKey(kb, b, testColumns[0 .. 1]);
    assert(ka.bytes != kb.bytes, "another sender");
    writeMessageKey(kb, a, null);
    assert(ka.bytes != kb.bytes, "no sender: another key");
}

@("KeyBytes: cleared, written again from the start; columnsKey, messageKey: the hash of the bytes")
unittest
{
    import utils.hash64 : hashOf;

    LogMessage!wchar msg;
    make(msg, "x", "y", 1, LogLevel.Info, "Retry 3");
    KeyBytes key;
    writeColumnsKey(key, msg, testColumns[0 .. 2]);
    const first = key.bytes.idup;
    writeColumnsKey(key, msg, testColumns[0 .. 2]);
    assert(key.bytes == first, "cleared before it writes");
    assert(columnsKey(msg, testColumns[0 .. 2]) == hashOf(first));
    writeMessageKey(key, msg, testColumns[0 .. 1]);
    assert(messageKey(msg, testColumns[0 .. 1]) == hashOf(key.bytes));
}

@("writeColumnsKey: a number of an enum without a label written without allocating, once the buffer has grown")
unittest
{
    import core.memory : GC;

    LogMessage!wchar msg;
    msg.beginRecord();
    msg.setNumber(2, 1_234_567);
    msg.level = cast(LogLevel) 200; // past the names of the levels: its number
    const columns = [shownColumns[1], shownColumns[2]];
    KeyBytes key;
    writeColumnsKey(key, msg, columns); // the buffer grows
    const before = GC.allocatedInCurrentThread;
    writeColumnsKey(key, msg, columns);
    assert(GC.allocatedInCurrentThread == before, "nothing allocated a record");
    LogMessage!wchar other;
    other.beginRecord();
    other.setNumber(2, 1_234_567);
    other.level = cast(LogLevel) 200;
    KeyBytes same;
    writeColumnsKey(same, other, columns);
    assert(same.bytes == key.bytes);
}

@("writeColumnsKey: a label of an enum past ASCII, as its UTF-16 units")
unittest
{
    import log_core.log_message : TimeKind;

    const columns = [ColumnInfo("mode", "Mode", ColumnKind.Enum, 2, TimeKind.None, 0, ["выкл", "вкл"])];
    LogMessage!wchar a, b;
    a.beginRecord();
    a.setNumber(2, 1);
    b.beginRecord();
    b.setNumber(2, 0);
    KeyBytes ka, kb, kt;
    writeColumnsKey(ka, a, columns);
    writeColumnsKey(kb, b, columns);
    assert(ka.bytes != kb.bytes);
    kt.clear();
    kt.text("вкл"w);
    assert(ka.bytes == kt.bytes, "the label as a text");
}

@("writeColumnsKey: a number without a label as its decimal text, the least long too")
unittest
{
    import log_core.log_message : TimeKind;

    const columns = [ColumnInfo("mode", "Mode", ColumnKind.Enum, 2, TimeKind.None, 0, ["off"])];
    foreach (value, shown; [-42L: "-42"w, 0L: "off"w, long.min: "-9223372036854775808"w, 7L: "7"w])
    {
        import std.conv : to;

        LogMessage!wchar msg;
        msg.beginRecord();
        msg.setNumber(2, value);
        KeyBytes key, expected;
        writeColumnsKey(key, msg, columns);
        expected.text(shown);
        assert(key.bytes == expected.bytes, shown.to!string);
    }
}

@("KeyBytes: a text inside a text is a fault")
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    KeyBytes key;
    key.beginText();
    assertThrown!AssertError(key.beginText());
    assertThrown!AssertError(key.text("x"w));
    key.endText();
    assertThrown!AssertError(key.endText(), "no text begun");
    static assert(!__traits(compiles, { KeyBytes a; KeyBytes b = a; }), "not copied");
}
