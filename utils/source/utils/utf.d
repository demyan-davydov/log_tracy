//! UTF-16 and UTF-8 converted into each other, the one rule of the code for it: whatever is broken
//! becomes U+FFFD and reading goes on, so a text is never refused (std.utf throws, or takes a good
//! unit along with a bad one).
//!
//! - UTF-16 to UTF-8: a pair of surrogates is one character; a lone surrogate is U+FFFD, the unit
//!   after it read on its own.
//! - UTF-8 to UTF-16: each byte that starts no well-formed character (The Unicode Standard, table
//!   3-7) is one U+FFFD, the byte after it read on its own: `C3 41` is "�A", `E5 A5` at the end
//!   "��", `C0 80` (longer than it needs) "��", `ED A0 80` (a surrogate) "���", `F4 90 80 80`
//!   (beyond U+10FFFF) "����". One U+FFFD a byte is debatable: Unicode recommends one for each
//!   maximal subpart of a broken character (`E5 A5` one). It is the choice for now: one UTF-16
//!   unit a byte keeps the offsets search and highlighting take, and the count of the '?' that
//!   stood for a bad byte before.
//!
//! Each direction: the length first (utf8Length, utf16Length); the writing into a buffer of the
//! caller of as many whole characters as fit, no memory taken, nothing thrown, and what was read
//! told back for a text cut (writeUtf8, writeUtf16); the same in pieces to a function of the caller,
//! whatever the length (putUtf16); a string of its own of the exact length (utf8Of, utf16Of). One
//! character in UTF-8: utf8Length(dchar), encodeUtf8 (the one encoding: writeUtf8 writes by it too).
//! UTF-16 read a character at a time: decodeUtf16, isPairAt, isHighSurrogate, isLowSurrogate, isSurrogate; of bytes in a byte
//! order (ByteOrder): Utf16Bytes, utf16UnitAt. UTF-8 as it is: whether it is UTF-8 (isUtf8, utf8StartLength: up to where), the
//! length of its start in ASCII (asciiLength), the bytes of a character cut at its end
//! (utf8CutTail), broken UTF-8 repaired by the same rule (repairedUtf8). It neither checks nor
//! refuses for a caller: a caller that refuses a text not UTF-8 asks isUtf8 (utf8StartLength to tell where).
//!
//! Not here: the cold code and what talks to Sciter (paths for Windows with a zero at the end,
//! texts of the window that are ours), and a module that only walks a text by characters with
//! std.utf, stay on std.utf; a module that uses this one uses no std.utf besides. ptable_text keeps
//! a copy of the rule of its own, ptable_text/utf16, by the rule of packages (AGENTS.md); ptable
//! has no UTF.
//! Measured: docs/experiments/2026-12-17-utf16-to-utf8.md, docs/experiments/2026-12-17-utf8-to-utf16.md.
module utils.utf;

//! What a writing into a buffer did
struct Transcoded
{
    size_t written; //! the units written into the buffer
    size_t read; //! the units of the text read: fewer than its length if the rest did not fit
}

//! The order of the two bytes of a UTF-16 unit
enum ByteOrder : ubyte
{
    little,
    big,
}

//! @returns the UTF-16 unit of `order` at byte `at` of `bytes` (2 bytes there at least)
wchar utf16UnitAt(ByteOrder order)(scope const(ubyte)[] bytes, size_t at) pure nothrow @nogc @safe
{
    static if (order == ByteOrder.big)
        return cast(wchar)(bytes[at] << 8 | bytes[at + 1]);
    else
        return cast(wchar)(bytes[at + 1] << 8 | bytes[at]);
}

//! The UTF-16 of bytes in one byte order, as units: an odd last byte is a unit of its own,
//! read as U+FFFD
struct Utf16Bytes(ByteOrder order)
{
    const(ubyte)[] bytes;

    //! @returns the units, an odd last byte one of them
    size_t length() const pure nothrow @nogc @safe
    {
        return (bytes.length + 1) / 2;
    }

    //! @returns the unit `i`
    wchar opIndex(size_t i) const pure nothrow @nogc @safe
    {
        const at = 2 * i;
        return at + 1 < bytes.length ? utf16UnitAt!order(bytes, at) : 0xFFFD; // 0xFFFD: the odd last byte
    }
}

// ─── UTF-16 to UTF-8 ────────────────────────────────────────────────────────

//! @returns the bytes of `c` in UTF-8, as encodeUtf8 writes it: 3 for a surrogate or past U+10FFFF (U+FFFD)
size_t utf8Length(dchar c) pure nothrow @nogc @safe
{
    pragma(inline, true);
    return c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 || c > 0x10FFFF ? 3 : 4;
}

//! @brief Writes `c` in UTF-8 at the start of `into`, utf8Length(c) bytes long at least: a surrogate or a
//! value past U+10FFFF as U+FFFD (no character). The one encoding of a character of the code: writeUtf8 too
//! @returns the bytes written
size_t encodeUtf8(dchar c, scope char[] into) pure nothrow @nogc @safe
{
    if (c >= 0x800 && (isSurrogate(c) || c > 0x10FFFF))
        c = 0xFFFD;
    const length = utf8Length(c);
    putUtf8(c, length, into);
    return length;
}

// `c`, a character, in UTF-8 of `length` (utf8Length(c)) bytes at the start of `into`
private void putUtf8(uint c, size_t length, scope char[] into) pure nothrow @nogc @safe
{
    pragma(inline, true);
    switch (length)
    {
    case 1:
        into[0] = cast(char) c;
        break;
    case 2:
        into[0] = cast(char)(0xC0 | (c >> 6));
        into[1] = cast(char)(0x80 | (c & 0x3F));
        break;
    case 3:
        into[0] = cast(char)(0xE0 | (c >> 12));
        into[1] = cast(char)(0x80 | ((c >> 6) & 0x3F));
        into[2] = cast(char)(0x80 | (c & 0x3F));
        break;
    default:
        into[0] = cast(char)(0xF0 | (c >> 18));
        into[1] = cast(char)(0x80 | ((c >> 12) & 0x3F));
        into[2] = cast(char)(0x80 | ((c >> 6) & 0x3F));
        into[3] = cast(char)(0x80 | (c & 0x3F));
        break;
    }
}

//! @returns the bytes of `text` in UTF-8, as writeUtf8 writes them
size_t utf8Length(scope const(wchar)[] text) pure nothrow @nogc @safe
{
    size_t bytes;
    for (size_t i = 0; i < text.length;)
    {
        const unit = text[i++];
        if (unit < 0x80)
            bytes += 1;
        else if (unit < 0x800)
            bytes += 2;
        else if (isPairAt(text, i - 1))
        {
            bytes += 4;
            ++i;
        }
        else
            bytes += 3; // U+FFFD for a lone surrogate is 3 too
    }
    return bytes;
}

//! @brief Writes `text` (wchar units or Utf16Bytes) in UTF-8 at the start of `into`: as many
//! whole characters as fit, all of them if `into` is utf8Length(text) long
//! @returns the bytes written and the units of `text` read
Transcoded writeUtf8(Units)(scope Units text, scope char[] into)
{
    Transcoded done;
    while (done.read < text.length)
    {
        if (text.length - done.read >= asciiBlock) // a short text pays for no call
        {
            const ascii = putAsciiBlocks(text, done.read, into[done.written .. $]);
            done.written += ascii;
            done.read += ascii;
        }
        // A stretch by characters: blocks are tried between the stretches only, or each word and number amid other
        // letters would cost a try
        const stop = done.read + stretch < text.length ? done.read + stretch : text.length;
        // With 3 bytes a unit no character can lack room (a pair: 4 bytes of 2 units), and 1 more for a pair that
        // the last unit before `stop` starts: writeUtf8Of need not check it
        if (into.length - done.written >= (stop - done.read) * 3 + 1)
            writeUtf8Of!false(text, stop, into, done);
        else if (!writeUtf8Of!true(text, stop, into, done))
            break;
    }
    return done;
}

// The units writeUtf8 takes at once where they are ASCII, nearly all of a log: a register of 128 bits written
private enum size_t asciiBlock = 16;
// The units it takes one by one before blocks are tried again
private enum size_t stretch = 64;

// The words below are read from memory with their first byte the lowest
version (LittleEndian) {} else
    static assert(false, "putAsciiBlocks: the words of a big-endian processor are not written");

// The characters of 8 units, all ASCII, 4 in each word read from memory, as a word to write to memory
private ulong narrowed(ByteOrder order)(ulong first, ulong second) pure nothrow @nogc @safe
{
    static ulong half(ulong units)
    {
        static if (order == ByteOrder.big)
            units >>= 8;
        units = (units | units >> 8) & 0x0000_FFFF_0000_FFFF;
        return (units | units >> 16) & 0xFFFF_FFFF;
    }

    return half(first) | half(second) << 32;
}

// Writes the units of `text` from `from` on at the start of `into`, a block of them at a time, while a block is all ASCII and
// both have the room of one. A function of its own: inlined into the loop of writeUtf8 it slows the other characters down
// @returns the units written, as many bytes: 0 if the first block is not ASCII, or `text` or `into` has no whole one
private size_t putAsciiBlocks(Units)(scope Units text, size_t from, scope char[] into) pure nothrow @nogc @trusted
{
    pragma(inline, false);
    static if (is(Units == Utf16Bytes!bytesOrder, ByteOrder bytesOrder))
    {
        alias order = bytesOrder;
        scope units = text.bytes[2 * from .. $];
    }
    else
    {
        enum order = ByteOrder.little; // of the processor
        scope units = cast(const(ubyte)[]) text[from .. $];
    }
    // The bits of 4 units that an ASCII character does not have
    enum ulong notAscii = order == ByteOrder.big ? 0x80FF_80FF_80FF_80FF : 0xFF80_FF80_FF80_FF80;
    size_t n;
    for (; units.length >= 2 * asciiBlock && into.length - n >= asciiBlock; n += asciiBlock)
    {
        ulong[2 * asciiBlock / 8] words = void;
        (cast(ubyte*) words.ptr)[0 .. 2 * asciiBlock] = units[0 .. 2 * asciiBlock];
        if ((words[0] | words[1] | words[2] | words[3]) & notAscii)
            break;
        ulong[asciiBlock / 8] ascii = [narrowed!order(words[0], words[1]), narrowed!order(words[2], words[3])];
        into[n .. n + asciiBlock] = (cast(const(char)*) ascii.ptr)[0 .. asciiBlock];
        units = units[2 * asciiBlock .. $];
    }
    return n;
}

// Writes the units of `text` from done.read up to `stop` (past it if a pair begins before it) into `into` from done.written on
// @param bounded - the room is checked before each character. False: `into` must have, from done.written on, 3 bytes for
//   each unit up to `stop` and 1 more, or it is written past its end
// @param done - moved past what was written
// @returns false if `into` has no room for the next character (bounded only)
private bool writeUtf8Of(bool bounded, Units)(scope ref Units text, size_t stop, scope char[] into, ref Transcoded done)
{
    size_t i = done.read, n = done.written;
    scope (exit)
        done = Transcoded(n, i);
    while (i < stop)
    {
        uint c = text[i];
        if (c < 0x80)
        {
            static if (bounded)
                if (n == into.length)
                    return false;
            into[n++] = cast(char) c;
            ++i;
            continue;
        }
        // Each length written by putUtf8 with it known: the switch of putUtf8 goes when it is inlined
        if (c < 0x800)
        {
            static if (bounded)
                if (n + 2 > into.length)
                    return false;
            putUtf8(c, 2, into[n .. $]);
            n += 2;
            ++i;
            continue;
        }
        if (isSurrogate(c))
        {
            if (isPairAt(text, i))
            {
                static if (bounded)
                    if (n + 4 > into.length)
                        return false;
                putUtf8(0x10000 + ((c - 0xD800) << 10) + (text[i + 1] - 0xDC00), 4, into[n .. $]);
                n += 4;
                i += 2;
                continue;
            }
            c = 0xFFFD; // lone: the unit after it is read on its own
        }
        static if (bounded)
            if (n + 3 > into.length)
                return false;
        putUtf8(c, 3, into[n .. $]);
        n += 3;
        ++i;
    }
    return true;
}

//! @returns `text` in UTF-8, in a string of its own of the exact length
string utf8Of(scope const(wchar)[] text) pure nothrow @safe
{
    auto utf8 = new char[utf8Length(text)];
    writeUtf8(text, utf8);
    return (() @trusted => cast(string) utf8)(); // no other reference to it
}

//! @returns true if `unit` is the first half of a surrogate pair
bool isHighSurrogate(wchar unit) pure nothrow @nogc @safe
{
    return unit >= 0xD800 && unit <= 0xDBFF;
}

//! @returns true if `unit` is the second half of a surrogate pair
bool isLowSurrogate(wchar unit) pure nothrow @nogc @safe
{
    return unit >= 0xDC00 && unit <= 0xDFFF;
}

//! @returns true for either half of a surrogate pair: alone, no character
bool isSurrogate(dchar unit) pure nothrow @nogc @safe
{
    return unit >= 0xD800 && unit <= 0xDFFF;
}

//! @returns true for a high surrogate at unit `i` of `text` with a low one after it: one character
bool isPairAt(Units)(scope const ref Units text, size_t i)
{
    return isHighSurrogate(text[i]) && i + 1 < text.length && isLowSurrogate(text[i + 1]);
}

//! @returns the character at unit `at` of `text`, `at` moved past it: a pair of surrogates is one, a lone
//! surrogate U+FFFD of one unit (std.utf.stride takes the unit after a lone high one too)
dchar decodeUtf16(scope const(wchar)[] text, ref size_t at) pure nothrow @nogc @safe
{
    const unit = text[at];
    if (isPairAt(text, at))
    {
        at += 2;
        return 0x10000 + ((unit - 0xD800) << 10) + (text[at - 1] - 0xDC00);
    }
    ++at;
    return isSurrogate(unit) ? 0xFFFD : unit;
}

// ─── UTF-8 to UTF-16 ────────────────────────────────────────────────────────

//! @returns the units of `utf8` in UTF-16, as writeUtf16 writes them
size_t utf16Length(scope const(char)[] utf8) pure nothrow @nogc @safe
{
    size_t i, units;
    while (i < utf8.length)
    {
        if (utf8[i] < 0x80)
        {
            ++i;
            ++units;
            continue;
        }
        const length = sequenceAt(utf8, i);
        i += length == 0 ? 1 : length; // a byte that starts no character: one U+FFFD
        units += length == 4 ? 2 : 1;
    }
    return units;
}

//! @brief Writes `utf8` in UTF-16 at the start of `into`: as many whole characters as fit (a
//! pair of surrogates whole or not at all), all of them if `into` is utf16Length(utf8) long
//! @returns the units written and the bytes of `utf8` read
Transcoded writeUtf16(scope const(char)[] utf8, scope wchar[] into) pure nothrow @nogc @safe
{
    size_t i, n;
    while (i < utf8.length)
    {
        const ubyte b = utf8[i];
        if (b < 0x80)
        {
            if (i + 8 <= utf8.length && n + 8 <= into.length && isAscii8(utf8, i))
            {
                foreach (k; 0 .. 8)
                    into[n + k] = utf8[i + k];
                i += 8;
                n += 8;
                continue;
            }
            if (n == into.length)
                break;
            into[n++] = b;
            ++i;
            continue;
        }
        // The common characters of 2 and 3 bytes first, any other by sequenceAt
        if (b >= 0xC2 && b <= 0xDF && i + 1 < utf8.length && (utf8[i + 1] & 0xC0) == 0x80)
        {
            if (n == into.length)
                break;
            into[n++] = cast(wchar)((b & 0x1F) << 6 | (utf8[i + 1] & 0x3F));
            i += 2;
            continue;
        }
        if (b >= 0xE1 && b <= 0xEF && b != 0xED && i + 2 < utf8.length && (utf8[i + 1] & 0xC0) == 0x80
            && (utf8[i + 2] & 0xC0) == 0x80)
        {
            if (n == into.length)
                break;
            into[n++] = cast(wchar)((b & 0x0F) << 12 | (utf8[i + 1] & 0x3F) << 6 | (utf8[i + 2] & 0x3F));
            i += 3;
            continue;
        }
        const length = sequenceAt(utf8, i);
        dchar c;
        switch (length)
        {
        case 0:
            c = 0xFFFD; // a byte that starts no character: the next one read on its own
            break;
        case 2:
            c = (b & 0x1F) << 6 | (utf8[i + 1] & 0x3F);
            break;
        case 3:
            c = (b & 0x0F) << 12 | (utf8[i + 1] & 0x3F) << 6 | (utf8[i + 2] & 0x3F);
            break;
        default: // 4
            c = (b & 0x07) << 18 | (utf8[i + 1] & 0x3F) << 12 | (utf8[i + 2] & 0x3F) << 6 | (utf8[i + 3] & 0x3F);
            break;
        }
        if (c < 0x10000)
        {
            if (n == into.length)
                break;
            into[n++] = cast(wchar) c;
        }
        else
        {
            if (n + 2 > into.length)
                break;
            into[n] = cast(wchar)(0xD800 + ((c - 0x10000) >> 10));
            into[n + 1] = cast(wchar)(0xDC00 + ((c - 0x10000) & 0x3FF));
            n += 2;
        }
        i += length == 0 ? 1 : length;
    }
    return Transcoded(n, i);
}

//! @returns `utf8` in UTF-16, in a string of its own of the exact length
wstring utf16Of(scope const(char)[] utf8) pure nothrow @safe
{
    auto utf16 = new wchar[utf16Length(utf8)];
    writeUtf16(utf8, utf16);
    return (() @trusted => cast(wstring) utf16)(); // no other reference to it
}

//! @brief Gives `utf8` in UTF-16, as writeUtf16 writes it, to `put` (a function of `const(wchar)[]`) a
//! piece at a time: no memory taken, whatever its length. A piece is valid only during its call of
//! `put` (a buffer on the stack, written again by the next piece): copy what is kept
void putUtf16(alias put)(scope const(char)[] utf8)
{
    wchar[128] units = void;
    while (utf8.length != 0)
    {
        const written = writeUtf16(utf8, units[]); // 2 units at least: never stuck
        put(units[0 .. written.written]);
        utf8 = utf8[written.read .. $];
    }
}

// ─── UTF-8 ──────────────────────────────────────────────────────────────────

//! @returns true if `text` is UTF-8: every character whole and of no more bytes than it
//! needs, no surrogate, nothing beyond U+10FFFF
bool isUtf8(scope const(char)[] text) pure nothrow @nogc @safe
{
    return utf8StartLength(text) == text.length;
}

//! @returns the bytes of the longest start of `text` that is UTF-8 (isUtf8): the offset of the first byte
//! where no whole character starts (a broken sequence, or one cut short at the end), or `text.length`
size_t utf8StartLength(scope const(char)[] text) pure nothrow @nogc @safe
{
    size_t i = 0;
    while (i < text.length)
    {
        if (text[i] < 0x80)
        {
            ++i;
            continue;
        }
        const length = sequenceAt(text, i);
        if (length == 0)
            break;
        i += length;
    }
    return i;
}

//! @returns `text` itself if it is UTF-8, else a copy of it with each byte that starts no
//! character as U+FFFD, as utf16Of reads it
string repairedUtf8(return scope string text) pure nothrow @safe
{
    if (isUtf8(text))
        return text;
    enum replacement = "�";
    size_t bytes;
    for (size_t i = 0; i < text.length;)
    {
        const length = text[i] < 0x80 ? 1 : sequenceAt(text, i);
        bytes += length == 0 ? replacement.length : length;
        i += length == 0 ? 1 : length;
    }
    auto repaired = new char[bytes];
    size_t n;
    for (size_t i = 0; i < text.length;)
    {
        const length = text[i] < 0x80 ? 1 : sequenceAt(text, i);
        const piece = length == 0 ? replacement : text[i .. i + length];
        repaired[n .. n + piece.length] = piece;
        n += piece.length;
        i += length == 0 ? 1 : length;
    }
    return (() @trusted => cast(string) repaired)(); // no other reference to it
}

//! @returns the length of the start of `text` in ASCII: up to its first byte beyond it
size_t asciiLength(scope const(char)[] text) pure nothrow @nogc @safe
{
    size_t i = 0;
    while (i + 8 <= text.length && isAscii8(text, i))
        i += 8;
    while (i < text.length && text[i] < 0x80)
        ++i;
    return i;
}

//! @returns how many bytes at the end of `text` are a UTF-8 character cut short
size_t utf8CutTail(scope const(char)[] text) pure nothrow @nogc @safe
{
    // The lead byte of the last character, at most 3 bytes back
    foreach (back; 1 .. 4)
    {
        if (back > text.length)
            return 0;
        const ubyte b = text[$ - back];
        if ((b & 0xC0) == 0x80)
            continue; // a continuation byte
        const size_t need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1;
        return need > back ? back : 0;
    }
    return 0;
}

// @returns the bytes of the well-formed character (table 3-7) that byte `i` of `text`, beyond
// ASCII, starts; 0 if it starts none
private size_t sequenceAt(scope const(char)[] text, size_t i) pure nothrow @nogc @safe
{
    const ubyte b = text[i];
    // The length of the character and the range of its second byte
    size_t length;
    ubyte low = 0x80, high = 0xBF;
    if (b >= 0xC2 && b <= 0xDF)
        length = 2;
    else if (b >= 0xE0 && b <= 0xEF)
    {
        length = 3;
        if (b == 0xE0)
            low = 0xA0; // shorter would do
        else if (b == 0xED)
            high = 0x9F; // a surrogate
    }
    else if (b >= 0xF0 && b <= 0xF4)
    {
        length = 4;
        if (b == 0xF0)
            low = 0x90; // shorter would do
        else if (b == 0xF4)
            high = 0x8F; // beyond U+10FFFF
    }
    else
        return 0;
    if (text.length - i < length)
        return 0;
    const ubyte second = text[i + 1];
    if (second < low || second > high)
        return 0;
    foreach (k; 2 .. length)
        if ((cast(ubyte) text[i + k] & 0xC0) != 0x80)
            return 0;
    return length;
}

// true if the 8 bytes of `text` at `i` are all ASCII: the texts of logs mostly are, a word at a time
private bool isAscii8(scope const(char)[] text, size_t i) pure nothrow @nogc @trusted
{
    enum ulong high = 0x8080_8080_8080_8080;
    ulong word = void;
    (cast(ubyte*)&word)[0 .. 8] = cast(const(ubyte)[]) text[i .. i + 8];
    return (word & high) == 0;
}

// ─── Tests ──────────────────────────────────────────────────────────────────

@("utf8Of: a pair of surrogates one character; a lone one U+FFFD, the unit after it kept")
unittest
{
    const wchar[] pair = ['x', cast(wchar) 0xD83D, cast(wchar) 0xDE00, 'y'];
    assert(utf8Of(pair) == "x\U0001F600y");
    const wchar[] lowAlone = [cast(wchar) 0xDE00, 'z'];
    assert(utf8Of(lowAlone) == "�z");
    const wchar[] highAtEnd = ['z', cast(wchar) 0xD83D];
    assert(utf8Of(highAtEnd) == "z�");
    const wchar[] highThenText = [cast(wchar) 0xD83D, ' ', '7'];
    assert(utf8Of(highThenText) == "� 7", "the unit after a lone high surrogate kept");
    const wchar[] twoHighs = [cast(wchar) 0xD83D, cast(wchar) 0xD83D, cast(wchar) 0xDE00];
    assert(utf8Of(twoHighs) == "�\U0001F600");
}

@("utf8Of: characters of 1, 2, 3 bytes at the edges of each, as std.utf writes them")
unittest
{
    import std.utf : toUTF8;

    const wstring text = "\u0000\u007F\u0080߿ࠀ퟿￿ A я 😀"w;
    assert(utf8Of(text) == text.toUTF8);
    assert(utf8Of(""w) == "" && utf8Length(""w) == 0);
    assert(utf8Length(text) == text.toUTF8.length && utf8Of(text).length == utf8Length(text));
}

@("utf8StartLength: up to the first byte where no whole character starts")
unittest
{
    assert(utf8StartLength("") == 0);
    assert(utf8StartLength("aж😀") == "aж😀".length, "a whole text");
    assert(utf8StartLength("aж\x80b") == 3, "a stray byte in the middle");
    assert(utf8StartLength("aж\xED\xA0\x80") == 3, "a surrogate");
    assert(utf8StartLength("aж" ~ "好"[0 .. 2]) == 3, "a character cut short at the end");
}

@("encodeUtf8: a character at the edges of each length, a surrogate and past U+10FFFF as U+FFFD")
unittest
{
    import std.utf : encode;

    foreach (dchar c; [dchar(0), 'a', 0x7F, 0x80, 'я', 0x7FF, 0x800, '好', 0xFFFF, 0x10000, '😀', 0x10FFFF])
    {
        char[4] expected;
        const length = encode(expected, c);
        char[4] into;
        assert(utf8Length(c) == length && encodeUtf8(c, into[0 .. length]) == length
            && into[0 .. length] == expected[0 .. length]);
    }
    char[4] into;
    foreach (c; [cast(dchar) 0xD800, cast(dchar) 0xDFFF, cast(dchar) 0x110000])
        assert(utf8Length(c) == 3 && encodeUtf8(c, into[]) == 3 && into[0 .. 3] == "\uFFFD");
}

@("writeUtf8: into a buffer of the caller, no memory taken; the length told ahead")
unittest
{
    const wstring text = "id=7 Ошибка 😀"w;
    char[64] buffer;
    const written = () @nogc nothrow { return writeUtf8(text, buffer[]); }();
    assert(written == Transcoded(utf8Length(text), text.length));
    assert(buffer[0 .. written.written] == "id=7 Ошибка 😀");
    const wchar[] lone = ['a', cast(wchar) 0xD800, 'b'];
    assert(buffer[0 .. writeUtf8(lone, buffer[]).written] == "a�b" && utf8Length(lone) == 5);
}

@("writeUtf8: only whole characters into a buffer too short, the units read told")
unittest
{
    const wstring text = "ab\U0001F600я"w;
    char[8] buffer;
    assert(writeUtf8(text, buffer[0 .. 5]) == Transcoded(2, 2), "the 4 bytes of 😀 don't fit in 3");
    assert(writeUtf8(text, buffer[0 .. 6]) == Transcoded(6, 4));
    assert(writeUtf8(text, buffer[0 .. 7]) == Transcoded(6, 4), "я takes 2");
    assert(writeUtf8(text, buffer[0 .. 0]) == Transcoded(0, 0));
}

@("writeUtf8: UTF-16 bytes of either order; an odd last byte U+FFFD, a lone surrogate too")
unittest
{
    char[32] buffer;
    const ubyte[] le = [0x41, 0x00, 0x4F, 0x04, 0x3D, 0xD8, 0x00, 0xDE]; // A я 😀
    assert(buffer[0 .. writeUtf8(Utf16Bytes!(ByteOrder.little)(le), buffer[]).written] == "Aя\U0001F600");
    const ubyte[] be = [0x00, 0x41, 0x04, 0x4F, 0xD8, 0x3D, 0xDE, 0x00];
    assert(buffer[0 .. writeUtf8(Utf16Bytes!(ByteOrder.big)(be), buffer[]).written] == "Aя\U0001F600");
    const ubyte[] odd = [0x41, 0x00, 0x42];
    assert(writeUtf8(Utf16Bytes!(ByteOrder.little)(odd), buffer[]) == Transcoded(4, 2));
    assert(buffer[0 .. 4] == "A�");
    const ubyte[] highThenOdd = [0x3D, 0xD8, 0x42]; // a high surrogate, then an odd byte
    assert(buffer[0 .. writeUtf8(Utf16Bytes!(ByteOrder.little)(highThenOdd), buffer[]).written] == "��");
}

@("writeUtf8: ASCII by blocks, whatever the place of the first other character, the room left and the order of the bytes")
unittest
{
    // `text` as the bytes of a file
    static const(ubyte)[] bytesOf(bool big)(const(wchar)[] text)
    {
        ubyte[] bytes;
        foreach (wchar c; text)
            bytes ~= big ? [cast(ubyte)(c >> 8), cast(ubyte) c] : [cast(ubyte) c, cast(ubyte)(c >> 8)];
        return bytes;
    }

    // Characters one of whose bytes, or both, look like ASCII, and half a pair
    const wchar[] others = ['\u0080', '\u4100', '\u0141', '\u4141', cast(wchar) 0xD800];
    foreach (other; others)
        foreach (at; 0 .. 40)
        {
            wchar[40] text;
            foreach (k, ref c; text)
                c = cast(wchar)('0' + k);
            text[at] = other;
            char[128] whole;
            const written = writeUtf8(text[], whole[]);
            const length = utf8Length(other);
            assert(written == Transcoded(39 + length, 40));
            foreach (k; 0 .. at)
                assert(whole[k] == '0' + k);
            foreach (k; at + 1 .. 40)
                assert(whole[k + length - 1] == '0' + k);
            foreach (room; 0 .. 45)
            {
                char[45] into = '?';
                const some = writeUtf8(text[], into[0 .. room]);
                const fits = room <= at ? room : room < at + length ? at : room < 39 + length ? room : 39 + length;
                assert(some.written == fits && into[0 .. fits] == whole[0 .. fits], "as many whole characters as fit");
                assert(into[room .. $] == "?????????????????????????????????????????????"[room .. $], "nothing past the room");
                char[45] ofBytes;
                assert(writeUtf8(Utf16Bytes!(ByteOrder.little)(bytesOf!false(text[])), ofBytes[0 .. room]) == some
                    && ofBytes[0 .. fits] == whole[0 .. fits]);
                assert(writeUtf8(Utf16Bytes!(ByteOrder.big)(bytesOf!true(text[])), ofBytes[0 .. room]) == some
                    && ofBytes[0 .. fits] == whole[0 .. fits]);
            }
        }

    const odd = bytesOf!false("0123456789abcde"w) ~ cast(ubyte) 'f'; // 16 units, the last one half
    char[64] buffer;
    assert(buffer[0 .. writeUtf8(Utf16Bytes!(ByteOrder.little)(odd), buffer[]).written] == "0123456789abcde\uFFFD");
}

@("writeUtf8: a long text of other characters, a pair at any place, into any room")
unittest
{
    import std.utf : toUTF8;

    // Past two of the stretches between the tries of a block; 3 bytes a unit, the most a unit takes
    foreach (at; 0 .. 140)
    {
        wchar[142] text = '\u63A5';
        text[at] = 0xD83D;
        text[at + 1] = 0xDE00;
        const whole = text[].toUTF8;
        foreach (room; [whole.length, whole.length + 1, whole.length + 2, 3 * text.length, 3 * at + 3, 3 * at + 4])
        {
            auto into = new char[room]; // of its own: a write past it is caught
            const written = writeUtf8(text[], into);
            const fits = room >= whole.length ? whole.length : 3 * at + (room == 3 * at + 4 ? 4 : 0);
            assert(written.written == fits && into[0 .. fits] == whole[0 .. fits]);
        }
    }
}

@("writeUtf8: a long ASCII after other characters, blocks taken again, in units and in bytes of either order")
unittest
{
    import std.utf : toUTF8;

    // The ASCII begins at any place of the first two stretches between the tries of a block, a pair just before it
    foreach (at; 2 .. 140)
    {
        wchar[300] text;
        foreach (k, ref c; text)
            c = k < at ? '\u044F' : cast(wchar)('0' + k % 64);
        text[at - 2] = 0xD83D;
        text[at - 1] = 0xDE00;
        const expected = text[].toUTF8;
        ubyte[] little, big;
        foreach (wchar c; text)
        {
            little ~= [cast(ubyte) c, cast(ubyte)(c >> 8)];
            big ~= [cast(ubyte)(c >> 8), cast(ubyte) c];
        }
        foreach (room; [expected.length, 3 * text.length + 1])
        {
            auto into = new char[room];
            assert(into[0 .. writeUtf8(text[], into).written] == expected);
            assert(into[0 .. writeUtf8(Utf16Bytes!(ByteOrder.little)(little), into).written] == expected);
            assert(into[0 .. writeUtf8(Utf16Bytes!(ByteOrder.big)(big), into).written] == expected);
        }
    }
}

@("decodeUtf16: a pair one character, a lone surrogate U+FFFD of one unit, the unit after it read on its own")
unittest
{
    const wchar[] text = ['a', cast(wchar) 0xD83D, cast(wchar) 0xDE00, cast(wchar) 0xD83D, 'b', cast(wchar) 0xDC00];
    size_t at = 0;
    dchar[] read;
    while (at < text.length)
        read ~= decodeUtf16(text, at);
    assert(read == "a\U0001F600\uFFFDb\uFFFD"d);
}

@("utf16Of: well-formed UTF-8 of every length at the edges of each, as std.utf reads it")
unittest
{
    import std.utf : toUTF16;

    const text = "\u0000\u007F\u0080߿ࠀ퟿￿\U00010000\U0010FFFF A я 好 😀";
    assert(utf16Of(text) == text.toUTF16);
    assert(utf16Length(text) == text.toUTF16.length);
    assert(utf16Of("") == ""w && utf16Length("") == 0);
}

@("utf16Of: each byte that starts no character is one U+FFFD, the next byte read on its own")
unittest
{
    assert(utf16Of("abc\x80def") == "abc�def"w);
    assert(utf16Of("\xC3\x41") == "�A"w, "A is no continuation byte");
    assert(utf16Of("x\xE5\xA5") == "x��"w, "a character cut at the end");
    assert(utf16Of("\xC0\x80") == "��"w, "longer than it needs");
    assert(utf16Of("\xE0\x80\x80z") == "���z"w, "longer than it needs");
    assert(utf16Of("\xED\xA0\x80") == "���"w, "a surrogate");
    assert(utf16Of("\xF4\x90\x80\x80") == "����"w, "beyond U+10FFFF");
    assert(utf16Of("\xFF\xFEя") == "��я"w);
    assert(utf16Length("\xC3\x41\xE5\xA5") == 4);
}

@("writeUtf16: a pair of surrogates whole or not at all, the bytes read told")
unittest
{
    wchar[4] buffer;
    const text = "ab\U0001F600я";
    assert(writeUtf16(text, buffer[0 .. 3]) == Transcoded(2, 2), "😀 takes 2 units");
    assert(writeUtf16(text, buffer[0 .. 4]) == Transcoded(4, 6));
    assert(buffer[0 .. 4] == "ab\U0001F600"w);
    assert(writeUtf16(text, buffer[0 .. 0]) == Transcoded(0, 0));
    wchar[16] all;
    const written = () @nogc nothrow { return writeUtf16(text, all[]); }();
    assert(written == Transcoded(5, text.length) && all[0 .. 5] == "ab\U0001F600я"w);
}

@("writeUtf16: ASCII by words, whatever the place of the first other byte and the room left")
unittest
{
    foreach (at; 0 .. 20)
    {
        char[24] text = 'a';
        text[at] = '\xD1';
        text[at + 1] = '\x8F'; // я
        wchar[24] buffer;
        assert(writeUtf16(text[], buffer[]) == Transcoded(23, 24));
        assert(buffer[at] == 'я' && buffer[0 .. at] == ("aaaaaaaaaaaaaaaaaaaa"w)[0 .. at]);
        assert(writeUtf16(text[], buffer[0 .. at]) == Transcoded(at, at), "no room beyond the ASCII");
    }
}

@("putUtf16: a text of any length in pieces, as utf16Of writes it, a pair never split")
unittest
{
    import std.array : replicate;

    foreach (text; ["", "ok", "a\U0001F600".replicate(50), "я\xC3\x41 ".replicate(40)])
    {
        wchar[] all;
        putUtf16!((piece) {
            assert(!isHighSurrogate(piece[$ - 1]), "a pair split between pieces");
            all ~= piece;
        })(text);
        assert(all == utf16Of(text), text);
    }
}

@("repairedUtf8: UTF-8 as it is, else each bad byte U+FFFD as utf16Of reads it")
unittest
{
    const good = "ok я 😀";
    assert(repairedUtf8(good) is good);
    assert(repairedUtf8("a\xC3\x41\xE5\xA5") == "a�A��");
    foreach (bad; ["\xC0\x80", "\xED\xA0\x80", "\xF4\x90\x80\x80", "x\xFF"])
        assert(repairedUtf8(bad) == utf8Of(utf16Of(bad)), "one rule both ways");
}

@("isUtf8: whole characters of UTF-8, not a byte of Latin-1 nor a character cut short")
unittest
{
    assert(isUtf8(""));
    assert(isUtf8("ok\t\0"));
    assert(isUtf8("好呀 даль 😀"));
    assert(!isUtf8("caf\xE9"));
    assert(!isUtf8("好"[0 .. 2]));
    assert(!isUtf8("\xC0\x80"), "a character of more bytes than it needs");
    assert(!isUtf8("\xE0\x80\x80") && !isUtf8("\xF0\x80\x80\x80"), "longer than it needs");
    assert(!isUtf8("\xED\xA0\x80"), "a surrogate");
    assert(!isUtf8("\xF4\x90\x80\x80"), "beyond U+10FFFF");
    assert(isUtf8("\xED\x9F\xBF\xF4\x8F\xBF\xBF\xE0\xA0\x80\xF0\x90\x80\x80"), "the edges allowed");
}

@("utf8CutTail: the bytes of a last character cut short, none of a whole one")
unittest
{
    assert(utf8CutTail("") == 0);
    assert(utf8CutTail("ok") == 0);
    assert(utf8CutTail("a好") == 0);
    assert(utf8CutTail(("a好")[0 .. 3]) == 2);
    assert(utf8CutTail("😀"[0 .. 3]) == 3);
}

@("asciiLength: the start in ASCII, whatever its length and place of the first other byte")
unittest
{
    assert(asciiLength("") == 0);
    assert(asciiLength("short") == 5);
    assert(asciiLength("a text of more than eight bytes") == 31);
    foreach (at; 0 .. 20)
    {
        char[24] text = 'a';
        text[at] = '\xD0';
        assert(asciiLength(text[]) == at);
    }
}
