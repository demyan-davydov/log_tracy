//! UTF-16 a character at a time for the text columns: a pair of surrogates is one character, a lone surrogate U+FFFD of one
//! unit. The rule of utils/utf, a copy of its own under the same names: ptable_text imports only ptable and std (AGENTS.md).
module ptable_text.utf16;

/// true for the first unit of a pair of surrogates
bool isHighSurrogate(wchar c) pure nothrow @nogc @safe
{
    return c >= 0xD800 && c < 0xDC00;
}

/// true for the second unit of a pair of surrogates
bool isLowSurrogate(wchar c) pure nothrow @nogc @safe
{
    return c >= 0xDC00 && c < 0xE000;
}

/// true for a unit of a pair of surrogates, either one
bool isSurrogate(dchar c) pure nothrow @nogc @safe
{
    return c >= 0xD800 && c < 0xE000;
}

/// true for a high surrogate at unit `i` of `text` with a low one after it: one character
bool isPairAt(const(wchar)[] text, size_t i) pure nothrow @nogc @safe
{
    return isHighSurrogate(text[i]) && i + 1 < text.length && isLowSurrogate(text[i + 1]);
}

/// The character at unit `at` of `text`, `at` moved past it: a pair is one, a lone surrogate U+FFFD of one unit (std.utf's
/// replacement takes the unit after it too)
dchar decodeUtf16(const(wchar)[] text, ref size_t at) pure nothrow @nogc @safe
{
    if (isPairAt(text, at))
    {
        at += 2;
        return 0x10000 + ((text[at - 2] - 0xD800) << 10) + (text[at - 1] - 0xDC00);
    }
    const c = text[at++];
    return isSurrogate(c) ? 0xFFFD : c;
}

/// `c` as UTF-16 into `units`: the count of units, 2 for a code point beyond the BMP
size_t unitsOf(dchar c, ref wchar[2] units) pure nothrow @nogc @safe
{
    if (c < 0x10000)
    {
        units[0] = cast(wchar) c;
        return 1;
    }
    units[0] = cast(wchar)(0xD800 + ((c - 0x10000) >> 10));
    units[1] = cast(wchar)(0xDC00 + ((c - 0x10000) & 0x3FF));
    return 2;
}

@("decodeUtf16: a pair one character, a lone surrogate U+FFFD of one unit, the unit after it read on its own")
unittest
{
    const wchar[] text = ['a', cast(wchar) 0xD83D, cast(wchar) 0xDE00, cast(wchar) 0xD83D, 'b', cast(wchar) 0xDC00];
    size_t at = 0;
    dchar[] read;
    while (at < text.length)
        read ~= decodeUtf16(text, at);
    assert(read == "a\U0001F600�b�"d);
}

@("unitsOf: a code point of the BMP one unit, one beyond it a pair")
unittest
{
    wchar[2] units;
    assert(unitsOf('я', units) == 1 && units[0] == 'я');
    assert(unitsOf('\U0001F600', units) == 2 && units == "\U0001F600"w);
}
