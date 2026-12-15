//! LogMessage: one decoded record (its fields, time, level and payload) in one reused
//! buffer, and the limits of a record. The kinds of time (TimeKind) and which time is unset
//! (timeSet), the rule of every reading by time. A payload that does not fit the buffer ends with `…`.
//! A format joining a record of parts may lay their bytes out in a second buffer (scratch).
module log_core.log_message;

import std.traits;
import core.stdc.stdlib : malloc, free;
import std.ascii : isPrintable, isASCII;
import std.algorithm : copy, min;
import log_core.log_level : LogLevel;

//! The longest record a format produces, in bytes: a longer text line is cut
//! into records of this size. The buffer of a LogMessage holds the text of
//! such a record whole, so raising this raises both.
enum size_t maxRecordLength = 64 * 1024;

//! What the time of a record means.
enum TimeKind : ubyte
{
    None, // the record has no time
    Absolute, // a moment: nanoseconds since the Unix epoch (UTC); shown in the user's zone
    Local, // wall-clock time of the source without a zone, stored as if it were UTC; shown as is
    LocalNoYear, // Local without a year (logcat, syslog): stored in the year 2000
    SinceBoot, // nanoseconds since the device started (dmesg)
}

//! @returns the name of a kind of time as a tool or a program writes it: lower case ("localnoyear")
string timeKindName(TimeKind kind) pure @safe
{
    import std.conv : to;
    import std.uni : toLower;

    return kind.to!string.toLower;
}

//! @returns true if `ns` of the kind `kind` is a time: a moment under a microsecond from the epoch is
//!   unset (a format writes 0 for no time), shown as "-" and left out
//!   of every reading by time; a time since the boot may be 0 (the first line of dmesg)
bool timeSet(long ns, TimeKind kind) pure nothrow @nogc @safe
{
    return kind == TimeKind.SinceBoot || (kind != TimeKind.None && ns / 1000 != 0);
}

@("timeSet: a moment under a microsecond from the epoch is unset, 0 since the boot is a time")
unittest
{
    assert(!timeSet(0, TimeKind.Absolute) && !timeSet(999, TimeKind.Local) && !timeSet(-999, TimeKind.LocalNoYear));
    assert(timeSet(1000, TimeKind.Absolute) && timeSet(-1000, TimeKind.Absolute));
    assert(timeSet(0, TimeKind.SinceBoot));
    assert(!timeSet(5_000_000_000, TimeKind.None));
}

@("timeKindName: the name of a kind of time, lower case")
unittest
{
    assert(timeKindName(TimeKind.LocalNoYear) == "localnoyear" && timeKindName(TimeKind.SinceBoot) == "sinceboot");
    assert(timeKindName(TimeKind.None) == "none");
}

//! A log record of any format, decoded for display and filtering.
//!
//! The core (time, level, payload) is common to all formats. Everything else
//! is a format field: its meaning, title and kind come from the column schema
//! of the format, the message only stores values by field index. A field holds
//! a text or a number, the schema says which one is used.
//!
//! Texts live in one buffer reused by every decode, so decoding allocates
//! nothing once the buffer exists. They stay valid until the next decode.
//! A decode is: beginRecord(), setText()/setNumber() for the fields, then
//! payloadBuilder() last: the payload takes the rest of the buffer.
struct LogMessage(Char) if (isSomeChar!Char)
{
    @disable this(ref LogMessage);
    @disable void opAssign(ref LogMessage);

    //! Most fields a format can have
    enum maxFields = 8;

    //! Characters for the fields and the payload of one record: a record of
    //! maxRecordLength bytes (at most as many characters) and room for the fields
    enum capacity = maxRecordLength + 1024;

    private LinearAllocator!Char _allocator;
    private ByteScratch _scratch;

    //! The most bytes scratch() gives: a datagram of IP and room for its headers
    enum size_t maxScratch = 0x1_0000 + 64;

    long timeNs; // see timeKind
    TimeKind timeKind;
    LogLevel level;

    private Char[][maxFields] _texts;
    private long[maxFields] _numbers;
    private ubyte _fieldsSet; // bit per field: set by setText()/setNumber()
    static assert(maxFields <= 8 * _fieldsSet.sizeof);
    private Char[] _payloadText;
    debug private bool _payloadStarted;

    //! @returns `size` bytes (maxScratch at most) a format may build a record in before it
    //! decodes it, valid until the next call; no field or payload points into them. Allocated
    //! once, at the first call; empty if it can't be.
    ubyte[] scratch(size_t size) nothrow @nogc
    {
        return _scratch.get(size < maxScratch ? size : maxScratch, maxScratch);
    }

    const(Char)[] payloadText() const pure nothrow @nogc @property
    {
        return _payloadText;
    }

    const(Char)[] text(size_t field) const pure nothrow @nogc
    {
        return _texts[field];
    }

    long number(size_t field) const pure nothrow @nogc
    {
        return _numbers[field];
    }

    //! @returns true if the record has the field (its value may be empty or 0)
    bool hasField(size_t field) const pure nothrow @nogc
    {
        return (_fieldsSet & (1 << field)) != 0;
    }

    void setNumber(size_t field, long value) pure nothrow @nogc
    {
        _numbers[field] = value;
        _fieldsSet |= 1 << field;
    }

    //! Starts decoding a new record: clears the previous one
    void beginRecord() nothrow @nogc
    {
        clear();
        _allocator.reset(capacity);
    }

    //! Copies a UTF-8 text into the field, non-printable characters become '?'.
    //! Must be called before payloadBuilder().
    void setText(size_t field, const(char)[] utf8) pure nothrow @nogc
    {
        debug assert(!_payloadStarted, "fields must be set before the payload");

        Char[] allocatorTail = _allocator.tail;
        const auto newBuf = copyUtf8to(utf8, allocatorTail); // a field is cut without a mark
        const auto len = allocatorTail.length - newBuf.length;
        _allocator.spend(len);

        Char[] result = allocatorTail[0 .. len];
        replaceNonPrintable(result);
        _texts[field] = result;
        _fieldsSet |= 1 << field;
    }

    //! The payload takes the rest of the buffer: no setText() after this. A second call,
    //! once the builder before is gone, starts the payload over; the fields stay
    PayloadBuilder!Char payloadBuilder() nothrow @nogc
    {
        debug _payloadStarted = true;

        _allocator.allocAligned(0);
        if (_allocator.tail.length == 0)
            return PayloadBuilder!Char(_allocator.tail, &_payloadText);

        _allocator.tail[$ - 1] = 0; // set emergency null terminator
        // reserve last symbol for emergency null terminator
        auto buffer = _allocator.tail[0 .. $ - 1];
        return PayloadBuilder!Char(buffer, &_payloadText);
    }

    void clear() pure nothrow @nogc
    {
        _allocator.clear();
        timeNs = 0;
        timeKind = TimeKind.None;
        level = LogLevel.None;
        _texts[] = null;
        _numbers[] = 0;
        _fieldsSet = 0;
        _payloadText = null;
        debug _payloadStarted = false;
    }
}

//! The bytes of LogMessage.scratch
private struct ByteScratch
{
    private ubyte[] _buffer;

    @disable this(this);

    ~this()
    {
        if (_buffer.ptr)
            free(_buffer.ptr);
    }

    ubyte[] get(size_t size, size_t capacity) nothrow @nogc
    {
        if (!_buffer.ptr)
        {
            auto ptr = cast(ubyte*) malloc(capacity);
            if (ptr is null)
                return null;
            _buffer = ptr[0 .. capacity];
        }
        return _buffer[0 .. size];
    }
}

//! Primitive allocator for decoded messages
private struct LinearAllocator(Char) if (isSomeChar!Char)
{
    enum alignment = 16;

    private Char[] _buffer;
    private Char* _ptr;

    this(size_t capacity)
    {
        allocateNew(capacity);
    }

    ~this()
    {
        if (_buffer.ptr)
            free(_buffer.ptr);
    }

    private void allocateNew(size_t capacity) nothrow @nogc
    {
        Char* ptr = cast(Char*) malloc(capacity * Char.sizeof);

        if (ptr)
        {
            _buffer = ptr[0 .. capacity];
            _ptr = ptr;
        }
        else
        {
            _buffer = null;
            _ptr = null;
        }
    }

    //! @returns remaining capacity in bytes
    size_t rest() const pure @nogc nothrow @property
    {
        return _buffer.ptr + _buffer.length - _ptr;
    }

    void reset(size_t capacity)
    {
        if (capacity <= _buffer.length)
        {
            clear();
            return;
        }
        else
        {
            if (_buffer.ptr)
                free(_buffer.ptr);
            allocateNew(capacity);
        }
    }

    void clear() pure @nogc nothrow
    {
        _ptr = _buffer.ptr;
    }

    Char* allocAligned(size_t count = 1) pure @nogc nothrow
    {
        void* bytePtr = cast(void*) _ptr;

        Char* alignedPtr = cast(Char*)((cast(size_t) bytePtr + alignment - 1) / alignment * alignment);

        if (alignedPtr + count > _buffer.ptr + _buffer.length)
            return null;

        _ptr = alignedPtr + count;

        return alignedPtr;
    }

    Char* alloc(size_t count = 1) pure @nogc nothrow
    {
        if (_ptr + count > _buffer.ptr + _buffer.length)
            return null;

        Char* result = _ptr;
        _ptr += count;

        return result;
    }

    Char[] tail() pure @nogc nothrow @property
    {
        const size_t itemsLeft = (_buffer.ptr + _buffer.length) - _ptr;
        return (cast(Char*) _ptr)[0 .. itemsLeft];
    }

    size_t spend(size_t count) pure @nogc nothrow @property
    {
        if (_ptr + count > _buffer.ptr + _buffer.length)
            count = _buffer.ptr + _buffer.length - _ptr;

        _ptr += count;
        return count;
    }
}

//! Writes the payload of a LogMessage into the rest of its buffer. What does not fit is lost,
//! and the payload then ends with cutMark: the room for it is kept at the end of the buffer
//! from the start, so the mark always fits. Filters see the mark as part of the payload.
private struct PayloadBuilder(Char) if (isSomeChar!Char)
{
    //! Ends a payload that lost what did not fit
    enum immutable(Char)[] cutMark = "…";

    private Char[]* _payloadText; // to save result
    private Char* _bufferBegin;
    private Char[] _tail; // the room left, without the room of the mark
    private size_t _markRoom; // after _tail
    private bool _cut; // something appended was lost
    private bool _isFirstArg = true;
    private enum separator = " ";

    this(Char[] bufferTail, Char[]* payloadText) pure nothrow @nogc
    {
        _bufferBegin = bufferTail.ptr;
        _markRoom = min(cutMark.length, bufferTail.length);
        _tail = bufferTail[0 .. $ - _markRoom];
        _payloadText = payloadText;
    }

    ~this() pure nothrow @nogc
    {
        storePayload();
    }

    //! Whether the buffer is full: what is appended now is lost, so a decoder may stop. The
    //! room of the mark counts as taken
    bool full() const pure nothrow @nogc
    {
        return _tail.length == 0;
    }

    //! Saves the payload into the message, with the mark if something was lost. May be called
    //! again (the destructor does): the mark is written once, nothing is appended after it
    void storePayload() pure nothrow @nogc
    {
        if (_cut && _markRoom == cutMark.length)
        {
            // The mark right after the text: the room of the mark follows the room left
            Char* at = _tail.ptr;
            const rest = _tail.length; // room after the mark
            at[0 .. cutMark.length] = cutMark[];
            if (rest != 0)
                at[cutMark.length] = '\0';
            _tail = at[cutMark.length .. cutMark.length]; // nothing appended after the mark
            _markRoom = 0;
        }

        // append null terminator if possible
        if (_tail.length != 0)
        {
            _tail[0] = '\0';
        }

        *_payloadText = sliceToStore();
    }

    //! Copies `text` into the room left, marking a loss
    private void put(Source)(const(Source)[] text) pure nothrow @nogc
    {
        if (text.length > _tail.length)
            _cut = true;
        _tail = copyAsMuchAsPossible(text, _tail);
    }

    //! @returns current slice to be saved in _payloadText
    private Char[] sliceToStore() pure nothrow @nogc
    {
        const auto length = _tail.ptr - _bufferBegin;
        return _bufferBegin[0 .. length];
    }

    private void appendSeparatorIfNeeded() pure nothrow @nogc
    {
        if (_isFirstArg)
        {
            _isFirstArg = false;
        }
        else
        {
            // A lost separator alone is no loss: the text after it marks one, if it has any
            _tail = copyAsMuchAsPossible(separator, _tail);
        }
    }

    //! `separated`: false joins the text to the previous argument
    void appendAscii(const(char)[] text, bool separated = true) pure nothrow @nogc
    {
        if (separated)
            appendSeparatorIfNeeded();
        else
            _isFirstArg = false;
        put(text);
    }

    //! `separated`: false joins the text to the previous argument
    void appendUtf8(const(char)[] utf8, bool separated = true) pure nothrow @nogc
    {
        if (separated)
            appendSeparatorIfNeeded();
        else
            _isFirstArg = false;
        _tail = copyUtf8to(utf8, _tail, _cut);
    }

    void appendBool(bool value) pure nothrow @nogc
    {
        appendSeparatorIfNeeded();
        put(value ? "true" : "false");
    }

    /*
    void appendInt(long value) pure nothrow @nogc
    {
        appendSeparatorIfNeeded();

        auto buf = _message._allocator.tail;
        if (buf.length == 0)
            return;

        // Convert integer to string in buffer
        bool negative = value < 0;
        ulong uval = negative ? cast(ulong)(-value) : cast(ulong) value;

        // Write digits in reverse, then flip
        Char[20] tmp;
        size_t digits = 0;

        if (uval == 0)
        {
            tmp[0] = cast(Char) '0';
            digits = 1;
        }
        else
        {
            while (uval > 0 && digits < tmp.length)
            {
                tmp[digits++] = cast(Char)('0' + (uval % 10));
                uval /= 10;
            }
        }

        size_t totalLen = digits + (negative ? 1 : 0);
        if (totalLen > buf.length)
            return;

        size_t pos = 0;
        if (negative)
            buf[pos++] = cast(Char) '-';

        // Write reversed digits
        for (size_t i = digits; i > 0; --i)
            buf[pos++] = tmp[i - 1];

        spend(totalLen);
    }

    void appendUint(ulong value) pure nothrow @nogc
    {
        appendSeparatorIfNeeded();

        auto buf = _message._allocator.tail;
        if (buf.length == 0)
            return;

        Char[20] tmp;
        size_t digits = 0;

        if (value == 0)
        {
            tmp[0] = cast(Char) '0';
            digits = 1;
        }
        else
        {
            while (value > 0 && digits < tmp.length)
            {
                tmp[digits++] = cast(Char)('0' + (value % 10));
                value /= 10;
            }
        }

        if (digits > buf.length)
            return;

        for (size_t i = digits; i > 0; --i)
            buf[digits - i] = tmp[i - 1];

        spend(digits);
    }
*/
    void append(T)(T value) pure nothrow @nogc if (isIntegral!T)
    {
        import std.conv : toChars;

        appendSeparatorIfNeeded();
        char[24] digits;
        size_t length = 0;
        foreach (c; toChars(value))
            digits[length++] = c;
        put(digits[0 .. length]);
    }

    void append(T)(T value) nothrow @nogc if (isFloatingPoint!T)
    {
        import core.stdc.stdio : snprintf;

        appendSeparatorIfNeeded();
        char[512] numBuf; // -double.max has 309 digits before the point
        int written = snprintf(numBuf.ptr, numBuf.length, "%.8f", cast(double) value);
        if (written > 0 && written < numBuf.length)
        {
            put(numBuf[0 .. written]);
        }
    }

    //! Appends '|' and the bytes as ASCII: a byte that is not printable ASCII
    //! becomes '.' (the text column of a hex dump)
    void appendAsciiDump(const(char)[] bytes) pure nothrow @nogc
    {
        appendSeparatorIfNeeded();
        if (_tail.length == 0)
        {
            _cut = true;
            return;
        }
        _tail[0] = '|';
        _tail = _tail[1 .. $];

        foreach (c; bytes)
        {
            if (_tail.length == 0)
            {
                _cut = true;
                break;
            }
            _tail[0] = c >= 0x20 && c < 0x7F ? c : '.';
            _tail = _tail[1 .. $];
        }
    }

    void appendHex(const(char)[] hex) pure nothrow @nogc
    {
        appendSeparatorIfNeeded();

        enum Char delimiter = ' ';
        enum groupSize = 4; // bytes per group

        static Char toHexChar(uint nibble) pure nothrow @nogc
        {
            return cast(Char)(nibble < 10 ? '0' + nibble : 'A' + nibble - 10);
        }

        // Groups of groupSize bytes with a delimiter between them, none after the last
        foreach (i, c; hex)
        {
            if (i != 0 && i % groupSize == 0)
            {
                if (_tail.length == 0)
                {
                    _cut = true;
                    break;
                }
                _tail[0] = delimiter;
                _tail = _tail[1 .. $];
            }

            // Need at least 2 chars for the two hex digits
            if (_tail.length < 2)
            {
                _cut = true;
                break;
            }

            const uint b = cast(ubyte) c;
            _tail[0] = toHexChar(b >> 4); // high nibble first
            _tail[1] = toHexChar(b & 0x0F); // low nibble second
            _tail = _tail[2 .. $];
        }
    }
}

//! @brief copy as mach symbols as possible from Source range to Target range
//! @returns least size of Target range
private Target[] copyAsMuchAsPossible(Source, Target)(const(Source)[] src, Target[] dst) pure nothrow @nogc
{
    const auto length = min(src.length, dst.length);

    static if (is(Source == Target))
    {
        import core.stdc.string : memmove;

        memmove(dst.ptr, src.ptr, length * Source.sizeof);
    }
    else
    {
        foreach (i; 0 .. length)
            dst[i] = src[i];
    }

    return dst[length .. $];
}

// @todo: it is naive implementation, we can do it better for Utf
private void replaceNonPrintable(Char)(Char[] str, Char replacement = '?') pure nothrow @nogc
in
{
    debug assert(replacement.isASCII);
    debug assert(replacement.isPrintable);
}
body
{
    static if (is(Char == char))
    {
        foreach (ref c; str)
        {
            if (!isPrintable(c))
                c = replacement;
        }
    }
    else
    {
        import std.utf : byCodeUnit;

        foreach (ref c; str.byCodeUnit)
        {
            if (isASCII(c) && !isPrintable(c))
                c = replacement;
        }
    }
}

//! copyUtf8to, whatever did not fit
private Char[] copyUtf8to(Char)(const(char)[] utf8, Char[] dst) pure nothrow @nogc
{
    bool cut;
    return copyUtf8to(utf8, dst, cut);
}

//! @brief copy as mach symbols as possible from Source range to Target range
//! @param cut - set if some of `utf8` did not fit
//! @returns least size of Target range
private Char[] copyUtf8to(Char)(const(char)[] utf8, Char[] dst, ref bool cut) pure nothrow @nogc
{
    static if (is(Char == char))
    {
        if (utf8.length > dst.length)
            cut = true;
        return copyAsMuchAsPossible(utf8, dst);
    }
    else
    {
        // Decode UTF-8 into dchar codepoints, then write as Char (wchar/dchar)
        size_t i = 0;
        while (i < utf8.length && dst.length > 0)
        {
            dchar cp;
            ubyte b0 = cast(ubyte) utf8[i];

            if (b0 < 0x80)
            {
                cp = b0;
                i += 1;
            }
            else if ((b0 & 0xE0) == 0xC0 && i + 1 < utf8.length)
            {
                cp = ((b0 & 0x1F) << 6) | (cast(ubyte) utf8[i + 1] & 0x3F);
                i += 2;
            }
            else if ((b0 & 0xF0) == 0xE0 && i + 2 < utf8.length)
            {
                cp = ((b0 & 0x0F) << 12) |
                    ((cast(ubyte) utf8[i + 1] & 0x3F) << 6) |
                    (
                        cast(ubyte) utf8[i + 2] & 0x3F);
                i += 3;
            }
            else if ((b0 & 0xF8) == 0xF0 && i + 3 < utf8.length)
            {
                cp = ((b0 & 0x07) << 18) |
                    (
                        (cast(ubyte) utf8[i + 1] & 0x3F) << 12) |
                    (
                        (cast(ubyte) utf8[i + 2] & 0x3F) << 6) |
                    (cast(ubyte) utf8[i + 3] & 0x3F);
                i += 4;
            }
            else
            {
                // Invalid UTF-8 byte — replace with '?' and skip
                cp = '?';
                i += 1;
            }

            static if (is(Char == wchar))
            {
                if (cp <= 0xFFFF)
                {
                    dst[0] = cast(wchar) cp;
                    dst = dst[1 .. $];
                }
                else if (cp <= 0x10FFFF)
                {
                    // Surrogate pair
                    if (dst.length < 2)
                    {
                        cut = true;
                        break;
                    }
                    dst[0] = cast(wchar)(((cp - 0x10000) >> 10) + 0xD800);
                    dst[1] = cast(wchar)(((cp - 0x10000) & 0x3FF) + 0xDC00);
                    dst = dst[2 .. $];
                }
            }
            else static if (is(Char == dchar))
            {
                dst[0] = cast(dchar) cp;
                dst = dst[1 .. $];
            }
        }
        if (i < utf8.length)
            cut = true;

        return dst;
    }
}

private bool isASCII(const(char)[] source) pure nothrow @nogc
{
    foreach (c; source)
    {
        if (!c.isASCII)
            return false;
    }
    return true;
}

// ─── LinearAllocator Tests ──────────────────────────────────────────────────────

@("LinearAllocator: construction and rest()")
unittest
{
    auto buf = LinearAllocator!char(1024);
    assert(buf.rest() == 1024);
}

@("LinearAllocator: allocBytes reduces rest()")
unittest
{
    auto buf = LinearAllocator!char(1024);
    auto p = buf.alloc(100);
    assert(p !is null);
    assert(buf.rest() == 924);
}

@("LinearAllocator: allocBytes returns null when full")
unittest
{
    auto buf = LinearAllocator!char(64);
    auto p1 = buf.alloc(64);
    assert(p1 !is null);
    assert(buf.rest() == 0);
    auto p2 = buf.alloc(1);
    assert(p2 is null);
}

@("LinearAllocator: clear resets pointer")
unittest
{
    auto buf = LinearAllocator!char(256);
    buf.alloc(128);
    assert(buf.rest() == 128);
    buf.clear();
    assert(buf.rest() == 256);
}

@("LinearAllocator: reset reallocates")
unittest
{
    auto buf = LinearAllocator!char(100);
    assert(buf.rest() == 100);
    buf.reset(200);
    assert(buf.rest() == 200);
}

@("LinearAllocator: tail returns remaining space as typed array")
unittest
{
    auto buf = LinearAllocator!char(128);
    auto t = buf.tail;
    assert(t.length == 128);

    buf.alloc(10);
    auto t2 = buf.tail;
    assert(t2.length == 118);
}

@("LinearAllocator: allocBytesAligned aligns pointer")
unittest
{
    auto buf = LinearAllocator!char(1024);
    buf.alloc(1);

    auto aligned = buf.allocAligned(16);
    assert(aligned !is null);
    assert(cast(size_t) aligned % LinearAllocator!char.alignment == 0);
}

@("LinearAllocator: multiple alloc/clear cycles")
unittest
{
    auto buf = LinearAllocator!char(128);

    // First cycle
    buf.alloc(64);
    assert(buf.rest() == 64);
    buf.clear();
    assert(buf.rest() == 128);

    // Second cycle
    buf.alloc(32);
    assert(buf.rest() == 96);
    buf.clear();
    assert(buf.rest() == 128);
}

// ─── LogMessage Tests ──────────────────────────────────────────────────────

@("LogMessage: setText copies a field")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    msg.setText(0, "HELLO");
    msg.setText(3, "WORLD");
    assert(msg.text(0) == "HELLO");
    assert(msg.text(3) == "WORLD");
    assert(msg.text(1) is null, "unset fields are empty");
    assert(msg.hasField(0) && msg.hasField(3) && !msg.hasField(1));
}

@("LogMessage: setText replaces non-printable")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    char[4] input = ['A', 1, 'B', 2]; // 1 and 2 are non-printable
    msg.setText(0, input[]);
    assert(msg.text(0) == "A?B?"w);
}

@("LogMessage: setText decodes UTF-8")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.setText(0, "Grüße");
    assert(msg.text(0) == "Grüße"w);
}

@("LogMessage: fields and payload share the buffer without overlap")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    msg.setText(0, "ECU1");
    msg.setText(1, "APP1");
    msg.setNumber(2, -42);
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("payload");
    }
    assert(msg.text(0) == "ECU1");
    assert(msg.text(1) == "APP1");
    assert(msg.number(2) == -42);
    assert(msg.payloadText == "payload");
}

@("LogMessage: clear resets all fields")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    msg.timeNs = 100;
    msg.timeKind = TimeKind.Absolute;
    msg.level = LogLevel.Fatal;
    msg.setText(0, "ECU");
    msg.setNumber(1, 42);
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("x");
    }

    msg.clear();

    assert(msg.timeNs == 0);
    assert(msg.timeKind == TimeKind.None);
    assert(msg.level == LogLevel.None);
    assert(msg.text(0) is null);
    assert(msg.number(1) == 0);
    assert(!msg.hasField(0) && !msg.hasField(1));
    assert(msg.payloadText is null);
}

// ─── PayloadBuilder Tests ──────────────────────────────────────────────────────

@("PayloadBuilder: appendAscii single string")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendAscii("hello");
    builder.storePayload();

    assert(msg.payloadText == "hello");
}

@("PayloadBuilder: a guard of the contract (it passed before the fix): the payload keeps a NUL and a vertical tab, only the edge of a text engine cleans them")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendUtf8("a\0b\vc\nd");
    builder.storePayload();

    assert(msg.payloadText == "a\0b\vc\nd"w);
}

@("PayloadBuilder: appendAscii multiple strings with separators")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendAscii("foo");
    builder.appendAscii("bar");
    builder.appendAscii("baz");
    builder.storePayload();

    assert(msg.payloadText == "foo bar baz");
}

@("PayloadBuilder: appendBool true and false")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendBool(true);
    builder.appendBool(false);
    builder.storePayload();

    assert(msg.payloadText == "true false");
}

@("PayloadBuilder: appendUtf8 ASCII text")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendUtf8("hello utf8");
    builder.appendUtf8("привет");
    builder.storePayload();

    assert(msg.payloadText == "hello utf8 привет");
}

@("PayloadBuilder: appendUtf8 wide string")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendUtf8("привет Андрей");
    builder.storePayload();

    assert(msg.payloadText == "привет Андрей"w);
}

@("PayloadBuilder: appendUtf8 dchar string")
unittest
{
    LogMessage!dchar msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendUtf8("привет Андрей");
    builder.storePayload();

    assert(msg.payloadText == "привет Андрей"d);
}

@("PayloadBuilder: appendInt positive")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(12_345);
    builder.storePayload();

    assert(msg.payloadText == "12345");
}

@("PayloadBuilder: appendInt negative")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(-42);
    builder.storePayload();

    assert(msg.payloadText == "-42");
}

@("PayloadBuilder: appendInt zero")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(cast(int) 0);
    builder.storePayload();

    assert(msg.payloadText == "0");
}

@("PayloadBuilder: appendUint")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(99_999);
    builder.storePayload();

    assert(msg.payloadText == "99999");
}

@("PayloadBuilder: appendUint zero")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(cast(uint) 0);
    builder.storePayload();

    assert(msg.payloadText == "0");
}

@("PayloadBuilder: append float")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(cast(float) 0.1f);
    builder.storePayload();

    assert(msg.payloadText == "0.10000000");
}

@("PayloadBuilder: append double")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(cast(double) 0.1);
    builder.storePayload();

    assert(msg.payloadText == "0.10000000");
}

@("PayloadBuilder: append float for wchar")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.append(cast(float) 0.1f);
    builder.storePayload();

    assert(msg.payloadText == "0.10000000"w);
}

@("PayloadBuilder: mixed types with separators")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendAscii("count:");
    builder.append(42);
    builder.appendBool(true);
    builder.storePayload();

    assert(msg.payloadText == "count: 42 true");
}

@("PayloadBuilder: empty payload")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.storePayload();

    assert(msg.payloadText.length == 0);
}

@("PayloadBuilder: appendAscii empty string")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendAscii("");
    builder.storePayload();

    // Empty string still counts as first arg (separator not added)
    assert(msg.payloadText.length == 0);
}

// ─── Integration Tests ─────────────────────────────────────────────────────────

@("LogMessage: beginRecord clears the previous record and reuses the buffer")
unittest
{
    LogMessage!char msg;

    msg.beginRecord();
    msg.level = LogLevel.Error;
    msg.setText(0, "first");
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("first message");
    }
    assert(msg.payloadText == "first message");

    msg.beginRecord();
    assert(msg.level == LogLevel.None);
    assert(msg.text(0) is null);
    msg.setText(0, "second");
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("second message");
    }
    assert(msg.text(0) == "second");
    assert(msg.payloadText == "second message");
}

@("LogMessage: setText preserves printable ASCII range")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();

    // All printable ASCII chars (space to tilde)
    string printables;
    foreach (c; 32 .. 127)
        printables ~= cast(char) c;

    msg.setText(0, printables);
    assert(msg.text(0) == printables);
}

@("PayloadBuilder: large payload")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();

    // Append many items
    foreach (i; 0 .. 100)
    {
        builder.append(i);
    }
    builder.storePayload();

    // Just verify it didn't crash and has content
    assert(msg.payloadText.length > 0);
}

@("LinearAllocator: reset reuses buffer when capacity fits")
unittest
{
    // reset(<=current size) → clear only, no realloc
    auto buf = LinearAllocator!char(200);
    buf.alloc(50);
    assert(buf.rest() == 150);
    buf.reset(100); // 100 <= 200 → clear, full 200 available
    assert(buf.rest() == 200);
}

@("LinearAllocator: reset with same capacity clears")
unittest
{
    auto buf = LinearAllocator!char(128);
    buf.alloc(64);
    buf.reset(128);
    assert(buf.rest() == 128);
}

@("LinearAllocator: spend advances pointer and returns count")
unittest
{
    auto buf = LinearAllocator!char(100);
    auto spent = buf.spend(10);
    assert(spent == 10);
    assert(buf.rest() == 90);
}

@("LinearAllocator: spend clamps to remaining capacity")
unittest
{
    auto buf = LinearAllocator!char(32);
    auto spent = buf.spend(100); // more than available
    assert(spent == 32);
    assert(buf.rest() == 0);
}

@("LogMessage: setText dchar")
unittest
{
    LogMessage!dchar msg;
    msg.beginRecord();
    msg.setText(0, "HELLO");
    assert(msg.text(0) == "HELLO"d);
}

@("LogMessage: setText replaces embedded nulls")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    char[6] input = ['A', 'B', '\0', 'C', 'D', '\0'];
    msg.setText(0, input[]);
    assert(msg.text(0) == "AB?CD?");
}

// PayloadBuilder additional tests
@("PayloadBuilder: appendHex single full group")
unittest
{
    // 4 bytes = one group → "DEADBEEF", no delimiter after the last group
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    char[4] data = [
        cast(char) 0xDE, cast(char) 0xAD, cast(char) 0xBE, cast(char) 0xEF
    ];
    builder.appendHex(data[]);
    builder.storePayload();

    assert(msg.payloadText == "DEADBEEF");
}

@("PayloadBuilder: appendHex two groups")
unittest
{
    // 8 bytes = two groups → "DEADBEEF 01020304"
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    char[8] data = [
        cast(char) 0xDE, cast(char) 0xAD, cast(char) 0xBE, cast(char) 0xEF,
        1, 2, 3, 4
    ];
    builder.appendHex(data[]);
    builder.storePayload();

    assert(msg.payloadText == "DEADBEEF 01020304");
}

@("PayloadBuilder: appendHex partial group")
unittest
{
    // 3 bytes = partial group → "010203"
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    char[3] data = [1, 2, 3];
    builder.appendHex(data[]);
    builder.storePayload();

    assert(msg.payloadText == "010203");
}

@("PayloadBuilder: appendHex empty")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendHex([]);
    builder.storePayload();

    assert(msg.payloadText == "");
}

@("PayloadBuilder: appendHex after another argument has one separator")
unittest
{
    LogMessage!char msg;
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    char[2] data = [0x0A, 0x0B];
    builder.appendHex(data[]);
    builder.appendAscii("end");
    builder.storePayload();

    assert(msg.payloadText == "0A0B end");
}

@("PayloadBuilder: appendAsciiDump shows printable ASCII after a bar, the rest as dots")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("[1]");
        char[6] bytes = ['A', ' ', 0x01, 0x7F, cast(char) 0xC3, '~'];
        builder.appendAsciiDump(bytes[]);
    }
    assert(msg.payloadText == "[1] |A ...~"w);
}

@("PayloadBuilder: text can be joined to the previous argument without a separator")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("APP", false); // the first one has no separator anyway
        builder.appendAscii("(");
        builder.appendUtf8("описание", false);
        builder.appendAscii("):", false);
        builder.appendAscii("CTX");
    }
    assert(msg.payloadText == "APP (описание): CTX"w);
}

@("PayloadBuilder: a full buffer keeps what fits and drops the rest")
unittest
{
    import std.array : replicate;
    import std.algorithm : all;

    static void fill(Char)()
    {
        LogMessage!Char msg;
        msg.beginRecord();
        size_t room;
        {
            auto builder = msg.payloadBuilder();
            room = builder._tail.length;
            builder.appendAscii("x".replicate(room + 100));
            builder.append(123_456_789); // no room left
            builder.append(1.5);
            builder.appendBool(true);
            char[3] bytes = [1, 2, 3];
            builder.appendHex(bytes[]);
            builder.appendUtf8("tail");
            builder.appendAsciiDump("dump");
        }
        assert(msg.payloadText.length == room + "…"d.length * (Char.sizeof == 1 ? 3 : 1),
            "the payload fills its buffer and the mark, no more");
        assert(msg.payloadText[0 .. room].all!(c => c == 'x') && msg.payloadText[room .. $] == "…");
    }

    fill!char();
    fill!wchar();
    fill!dchar();
}

@("PayloadBuilder: a float of any size is written whole")
unittest
{
    import std.algorithm : canFind, startsWith, endsWith;

    LogMessage!char msg;
    msg.beginRecord();
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("a");
        builder.append(1e60);
        builder.append(-double.max);
    }
    const text = msg.payloadText;
    assert(text.startsWith("a 99999999999999994938"), text); // 1e60 as a double
    assert(text.endsWith(".00000000"));
    assert(text.canFind(".00000000 -17976931348623157"), "both values are whole");
}

@("PayloadBuilder: a number that does not fit whole is cut")
unittest
{
    import std.array : replicate;

    LogMessage!wchar msg;
    msg.beginRecord();
    size_t room;
    {
        auto builder = msg.payloadBuilder();
        room = builder._tail.length;
        builder.appendAscii("x".replicate(room - 4)); // separator + 3 digits fit
        builder.append(123_456);
    }
    assert(msg.payloadText.length == room + 1);
    assert(msg.payloadText[$ - 5 .. $] == " 123…"w);
}

@("PayloadBuilder: destructor auto-store")
unittest
{
    LogMessage!char msg;
    msg._allocator = LinearAllocator!char(1024);

    {
        msg.beginRecord();
        auto builder = msg.payloadBuilder();
        builder.appendAscii("auto stored");
        // No explicit storePayload() call
    } // builder goes out of scope, destructor should call storePayload

    assert(msg.payloadText == "auto stored");
}

@("PayloadBuilder: appendUtf8 surrogate pairs in wchar")
unittest
{
    LogMessage!wchar msg;
    // U+1F600 😀 UTF-8: F0 9F 98 80  →  UTF-16 surrogate pair: D83D DE00
    msg.beginRecord();
    auto builder = msg.payloadBuilder();
    builder.appendUtf8("\U0001F600");
    builder.storePayload();

    assert(msg.payloadText == "\U0001F600"w);
}

// Helper function tests
@("replaceNonPrintable: char array")
unittest
{
    char[] testStr = ['A', 1, 'B', 2, '\n', 'C'];
    replaceNonPrintable(testStr);
    assert(testStr == ['A', '?', 'B', '?', '?', 'C']);

    char[] allPrintable = ['a', 'b', 'c'];
    replaceNonPrintable(allPrintable);
    assert(allPrintable == ['a', 'b', 'c']);
}

@("replaceNonPrintable: wchar array")
unittest
{
    wchar[] testStr = ['A', 1, 'B', 2, '\n', 'C'];
    replaceNonPrintable(testStr);
    assert(testStr == "A?B??"w ~ "C"w);

    wchar[] utf16NonPrintable = [cast(wchar) 0x0001, cast(wchar) 0x0002];
    replaceNonPrintable(utf16NonPrintable);
    assert(utf16NonPrintable == "??"w);
}

@("copyUtf8to: char target")
unittest
{
    char[10] buffer;
    auto remaining = copyUtf8to("hello", buffer[]);
    assert(buffer[0 .. 5] == "hello");
    assert(remaining.length == 5);

    char[5] smallBuffer;
    remaining = copyUtf8to("long string", smallBuffer[]);
    assert(smallBuffer[] == "long ");
    assert(remaining.length == 0);
}

@("copyUtf8to: wchar target")
unittest
{
    wchar[10] buffer;
    auto remaining = copyUtf8to("привет", buffer[]);
    assert(buffer[0 .. 6] == "привет"w);
    assert(remaining.length == 4);

    wchar[3] smallBuffer; // "при" is 3 wchar
    remaining = copyUtf8to("привет", smallBuffer[]);
    assert(smallBuffer[] == "при"w);
    assert(remaining.length == 0); // Buffer full
}

@("copyUtf8to: dchar target")
unittest
{
    dchar[10] buffer;
    auto remaining = copyUtf8to("привет", buffer[]);
    assert(buffer[0 .. 6] == "привет"d);
    assert(remaining.length == 4);

    dchar[3] smallBuffer; // "при" is 3 dchar
    remaining = copyUtf8to("привет", smallBuffer[]);
    assert(smallBuffer[] == "при"d);
    assert(remaining.length == 0); // Buffer full
}

/*@("copyUtf8to: invalid utf8 — char target")
unittest
{
    char[10] buffer;
    auto remaining = copyUtf8to("abc\x80def", buffer[]);
    assert(buffer[0 .. 7] == "abc?def");
    assert(remaining.length == 3);
}*/

@("copyUtf8to: invalid utf8 — wchar target")
unittest
{
    wchar[10] bufferW;
    auto remaining = copyUtf8to("abc\x80def", bufferW[]);
    assert(bufferW[0 .. 7] == "abc?def"w);
    assert(remaining.length == 3);
}

@("copyUtf8to: surrogate pairs to wchar")
unittest
{
    wchar[5] buffer; // Need 2 wchar for the emoji
    auto remaining = copyUtf8to("\U0001F600", buffer[]);
    assert(buffer[0 .. 2] == "\U0001F600"w);
    assert(remaining.length == 3);

    wchar[1] smallBuffer; // Not enough space for surrogate pair
    remaining = copyUtf8to("\U0001F600", smallBuffer[]);
    assert(remaining.length == 1); // The buffer is still 1, but nothing was written
}

@("LogMessage: a second payloadBuilder starts the payload over, the fields stay")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.setText(0, "field");
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("first, longer");
    }
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("second");
    }
    assert(msg.payloadText == "second"w && msg.text(0) == "field"w);
}

@("PayloadBuilder: a payload cut short ends with …, once, in each kind of character")
unittest
{
    import std.array : replicate;
    import std.algorithm : all;

    static void check(Char)()
    {
        LogMessage!Char msg;
        msg.beginRecord();
        size_t room;
        {
            auto builder = msg.payloadBuilder();
            room = builder._tail.length;
            builder.appendAscii("x".replicate(room + 1));
            assert(builder.full);
            builder.storePayload();
            builder.storePayload(); // and once more by the destructor
        }
        const text = msg.payloadText;
        assert(text[0 .. room].all!(c => c == 'x') && text[room .. $] == "…", Char.stringof);
    }

    check!char();
    check!wchar();
    check!dchar();
}

@("PayloadBuilder: a payload that fills its buffer whole has no mark; full() counts the room of the mark as taken")
unittest
{
    import std.array : replicate;

    LogMessage!char msg;
    msg.beginRecord();
    size_t room;
    {
        auto builder = msg.payloadBuilder();
        room = builder._tail.length;
        builder.appendAscii("x".replicate(room));
        assert(builder.full, "nothing more can be appended");
    }
    assert(msg.payloadText == "x".replicate(room), "nothing lost, no mark");
}

@("PayloadBuilder: every way of appending marks what it loses")
unittest
{
    import std.array : replicate;
    import std.algorithm : endsWith;

    // `left` characters of room after the filler, then `append`
    static void check(Char)(size_t left, void delegate(ref PayloadBuilder!Char) append, string what)
    {
        LogMessage!Char msg;
        msg.beginRecord();
        {
            auto builder = msg.payloadBuilder();
            builder.appendAscii("x".replicate(builder._tail.length - left));
            append(builder);
        }
        assert(msg.payloadText.endsWith("…"), what);
    }

    char[3] bytes = [1, 2, 3];
    check!char(4, (ref b) => b.appendHex(bytes[]), "hex: separator and one byte fit");
    check!wchar(2, (ref b) => b.appendHex(bytes[]), "hex: no room for a byte after the separator");
    check!char(3, (ref b) => b.appendAsciiDump("dump"), "ascii dump");
    check!char(0, (ref b) => b.appendAsciiDump(""), "ascii dump: not even its bar");
    check!wchar(3, (ref b) => b.appendUtf8("Grüße"), "UTF-8 to wchar");
    check!wchar(2, (ref b) => b.appendUtf8("a😀", false), "a surrogate pair without room for both halves");
    check!char(3, (ref b) => b.appendUtf8("Grüße"), "UTF-8 to char");
    check!char(3, (ref b) => b.append(123_456), "an integer");
    check!char(0, (ref b) => b.appendBool(true), "a bool, not even its separator");
    check!dchar(4, (ref b) => b.append(1.5), "a float");
}

@("LogMessage.scratch: the same bytes again, cut to the most it holds")
unittest
{
    LogMessage!wchar msg;
    auto a = msg.scratch(100);
    assert(a.length == 100);
    a[0] = 7;
    assert(msg.scratch(10).ptr is a.ptr && msg.scratch(10)[0] == 7);
    assert(msg.scratch(msg.maxScratch + 5).length == msg.maxScratch);
}

@("PayloadBuilder: a new payloadBuilder starts without the mark of the one before")
unittest
{
    import std.array : replicate;

    LogMessage!char msg;
    msg.beginRecord();
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("x".replicate(builder._tail.length + 1));
    }
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("second");
    }
    assert(msg.payloadText == "second");
}

@("PayloadBuilder: an empty append to a full buffer loses nothing, so no mark")
unittest
{
    import std.array : replicate;

    LogMessage!char msg;
    msg.beginRecord();
    size_t room;
    {
        auto builder = msg.payloadBuilder();
        room = builder._tail.length;
        builder.appendAscii("x".replicate(room));
        builder.appendAscii("");
        builder.appendUtf8("");
    }
    assert(msg.payloadText == "x".replicate(room), "only a separator did not fit");
}

@("PayloadBuilder: the mark is followed by a NUL when room is left after it")
unittest
{
    import std.array : replicate;
    import std.algorithm : endsWith;

    LogMessage!wchar msg;
    msg.beginRecord();
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("x".replicate(builder._tail.length + 1)); // the buffer not zero any more
    }
    {
        auto builder = msg.payloadBuilder();
        builder.appendAscii("x".replicate(builder._tail.length - 2));
        char[3] bytes = [1, 2, 3];
        builder.appendHex(bytes[]); // the separator fits, a byte does not: one unit left
    }
    const text = msg.payloadText;
    assert(text.endsWith("…"w) && text.ptr[text.length] == '\0');
}
