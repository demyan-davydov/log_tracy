//! UTF-16 to UTF-8, the one rule of the code for it: a pair of surrogates is one character, a lone
//! surrogate (a text cut, a log that is not what it says) U+FFFD with the unit after it kept, so a
//! text is never refused. std.utf.toUTF8 takes the unit after a lone high surrogate with it, and
//! appends a character at a time. The length first and the writing into a buffer of the caller
//! (utf8Length, writeUtf8) take no memory and throw nothing; utf8Of takes one allocation of the
//! exact length (docs/experiments/2026-12-17-utf16-to-utf8.md).
module utils.utf16;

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

//! @brief Writes `text` in UTF-8 at the start of `into`, at least utf8Length(text) long
//! @returns the bytes written
size_t writeUtf8(scope const(wchar)[] text, scope char[] into) pure nothrow @nogc @safe
{
    size_t n;
    for (size_t i = 0; i < text.length;)
    {
        uint c = text[i++];
        if (c < 0x80)
        {
            into[n++] = cast(char) c;
            continue;
        }
        if (c < 0x800)
        {
            into[n++] = cast(char)(0xC0 | (c >> 6));
            into[n++] = cast(char)(0x80 | (c & 0x3F));
            continue;
        }
        if (c >= 0xD800 && c <= 0xDFFF)
        {
            if (isPairAt(text, i - 1))
            {
                c = 0x10000 + ((c - 0xD800) << 10) + (text[i++] - 0xDC00);
                into[n++] = cast(char)(0xF0 | (c >> 18));
                into[n++] = cast(char)(0x80 | ((c >> 12) & 0x3F));
                into[n++] = cast(char)(0x80 | ((c >> 6) & 0x3F));
                into[n++] = cast(char)(0x80 | (c & 0x3F));
                continue;
            }
            c = 0xFFFD; // lone: the unit after it is read on its own
        }
        into[n++] = cast(char)(0xE0 | (c >> 12));
        into[n++] = cast(char)(0x80 | ((c >> 6) & 0x3F));
        into[n++] = cast(char)(0x80 | (c & 0x3F));
    }
    return n;
}

//! @returns `text` in UTF-8, in a string of its own of the exact length
string utf8Of(scope const(wchar)[] text) pure nothrow @safe
{
    auto utf8 = new char[utf8Length(text)];
    writeUtf8(text, utf8);
    return (() @trusted => cast(string) utf8)(); // no other reference to it
}

// true for a high surrogate at `i` with a low one after it
private bool isPairAt(scope const(wchar)[] text, size_t i) pure nothrow @nogc @safe
{
    return text[i] >= 0xD800 && text[i] <= 0xDBFF && i + 1 < text.length && text[i + 1] >= 0xDC00
        && text[i + 1] <= 0xDFFF;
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
    const wchar[] highThenText = [cast(wchar) 0xD83D, ' ', '7'];
    assert(utf8Of(highThenText) == "� 7", "the unit after a lone high surrogate kept");
    const wchar[] twoHighs = [cast(wchar) 0xD83D, cast(wchar) 0xD83D, cast(wchar) 0xDE00];
    assert(utf8Of(twoHighs) == "�\U0001F600");
}

@("utf8Of: characters of 1, 2, 3 bytes at the edges of each, as std.utf writes them")
unittest
{
    import std.utf : toUTF8;

    const wstring text = "\u0000\u007F\u0080߿ࠀ퟿￿ A я 😀"w;
    assert(utf8Of(text) == text.toUTF8);
    assert(utf8Of(""w) == "" && utf8Length(""w) == 0);
    assert(utf8Length(text) == text.toUTF8.length && utf8Of(text).length == utf8Length(text));
}

@("writeUtf8: into a buffer of the caller, no memory taken; the length told ahead")
unittest
{
    const wstring text = "id=7 Ошибка 😀"w;
    char[64] buffer;
    const written = () @nogc nothrow { return writeUtf8(text, buffer[]); }();
    assert(buffer[0 .. written] == "id=7 Ошибка 😀" && written == utf8Length(text));
    const wchar[] lone = ['a', cast(wchar) 0xD800, 'b'];
    assert(buffer[0 .. writeUtf8(lone, buffer[])] == "a�b" && utf8Length(lone) == 5);
}
