//! Characters as they are seen in a text of UTF-16: a grapheme is a letter and its marks, an emoji sequence, a flag. Where a text may be cut,
//! what a place is inside of, what a unit is of. The rule is `std.uni.graphemeStride`; two plain neighbours are told apart without a walk
//! (`plainBoundary`). Pure; a text that is not valid UTF-16 is read by its pairs. What a long word is cut by (ptable_text/runs, wrap), the
//! caret stands between (`placeAt`) and a double click takes whole (ptable_text/wordpick).
module ptable_text.graphemes;

import ptable_text.utf16 : isLowSurrogate, isPairAt, isSurrogate;

/// Where a line of `text` that starts at `start` is cut at `at` or before it so that no grapheme (a letter and its marks, an emoji
/// sequence, a flag) is split: `at` itself between two plain neighbours (no walk), else the end of the last grapheme within it; the first
/// grapheme whole if it alone reaches past `at`; `at` if the text is not valid UTF-16
size_t graphemeCut(const(wchar)[] text, size_t start, size_t at) pure nothrow @safe
{
    import std.uni : graphemeStride;

    if (at <= start || at >= text.length || plainBoundary(text[at - 1], text[at]))
        return at;
    const cut = lastGraphemeEnd(text[start .. $], at - start);
    if (cut > 0)
        return start + cut;
    try
        return start + graphemeStride(text, start);
    catch (Exception)
        return at;
}

/// The grapheme the unit `i` of `text` is of, [start, end); of a text that is not valid UTF-16, the pair or the unit alone
size_t[2] graphemeAt(const(wchar)[] text, size_t i) pure nothrow @safe
{
    import std.uni : graphemeStride;

    // from a place where one surely begins (two flags are told apart from the first of a row of them only)
    size_t at = i;
    while (at > 0 && !plainBoundary(text[at - 1], text[at]))
        --at;
    try
    {
        for (;;)
        {
            const next = at + graphemeStride(text, at);
            if (next > i)
                return [at, next];
            at = next;
        }
    }
    catch (Exception) {}
    if (i > 0 && isPairAt(text, i - 1))
        return [i - 1, i + 1];
    return [i, isPairAt(text, i) ? i + 2 : i + 1];
}

/// The grapheme (a letter and its marks, an emoji sequence, a flag) of the run [`start`, `end`) of `line` the place `at` is inside of; [`at`, `at`)
/// if it is between two of them. Text that is not valid UTF-16: the pair it is inside of
size_t[2] graphemeAround(const(wchar)[] line, size_t start, size_t end, size_t at) pure nothrow @safe
{
    import std.algorithm.comparison : min;
    import std.uni : graphemeStride;

    if (at <= start || at >= end || plainBoundary(line[at - 1], line[at]))
        return [at, at];
    const from = start + lastGraphemeEnd(line[start .. end], at - start);
    if (from == at)
        return [at, at];
    try
    {
        const to = min(end, from + graphemeStride(line, from));
        if (to > at)
            return [from, to];
    }
    catch (Exception) {}
    return isPairAt(line, at - 1) ? [at - 1, at + 1] : [at, at];
}

/// Where the grapheme that begins at `at` of `text` ends; of a text that is not valid UTF-16, the pair or the unit
size_t graphemeEnd(const(wchar)[] text, size_t at) pure nothrow @safe
{
    import std.uni : graphemeStride;

    if (at + 1 >= text.length || plainBoundary(text[at], text[at + 1]))
        return at + 1;
    try
        return at + graphemeStride(text, at);
    catch (Exception)
        return isPairAt(text, at) ? at + 2 : at + 1;
}

/// Whether a grapheme surely ends between the units `before` and `after`: neither may join one (a surrogate: an emoji, a flag, a tone; a
/// mark, a joiner, a variation selector; a jamo; a spacing vowel of Thai or Lao; a prepended mark; CR LF). Not sure: false, and the
/// graphemes are walked
bool plainBoundary(wchar before, wchar after) pure nothrow @nogc @safe
{
    if (before < 0x300 && after < 0x300)
        return !(before == '\r' && after == '\n');
    return !joins(before) && !joins(after) && !(before >= 0x0600 && before <= 0x0605) && before != 0x06DD && before != 0x070F
        && before != 0x08E2 && before != 0x0D4E;
}

// Whether a unit may be part of a grapheme with its neighbour
private bool joins(wchar c) pure nothrow @nogc @safe
{
    import std.uni : isMark;

    return isSurrogate(c) || isMark(c) || c == 0x200C || c == 0x200D || (c >= 0x1100 && c < 0x1200)
        || (c >= 0xA960 && c < 0xA980) || (c >= 0xD7B0 && c < 0xD800) || c == 0x0E33 || c == 0x0EB3 || c == 0xFF9E || c == 0xFF9F;
}

/// The end of the last grapheme of `text` that ends within `limit` units; 0 if the first is longer, or the text is not valid UTF-16
size_t lastGraphemeEnd(const(wchar)[] text, size_t limit) pure nothrow @safe
{
    import std.uni : graphemeStride;

    size_t end;
    try
    {
        for (size_t at = 0; at < text.length;)
        {
            const next = at + graphemeStride(text, at);
            if (next > limit)
                break;
            end = at = next;
        }
    }
    catch (Exception)
    {
        return end;
    }
    return end;
}

@("graphemeAt: the character as it is seen, whichever of its units is asked: a family, a tone of the skin, a flag, a letter with marks")
unittest
{
    static void whole(wstring character)
    {
        const text = "a "w ~ character ~ character ~ " b"w;
        foreach (i; 0 .. character.length)
        {
            assert(graphemeAt(text, 2 + i) == [2, 2 + character.length]);
            assert(graphemeAt(text, 2 + character.length + i) == [2 + character.length, 2 + 2 * character.length], "the second one of them");
        }
        assert(graphemeAt(text, 0) == [0, 1] && graphemeAt(text, text.length - 1) == [text.length - 1, text.length]);
    }

    whole("\U0001F468\u200D\U0001F469"w);
    whole("\U0001F44D\U0001F3FD"w);
    whole("\U0001F1F7\U0001F1FA"w);
    whole("\u2764\uFE0F"w);
    whole("e\u0301"w);
    whole("\U0001F600"w);
    assert(graphemeEnd("e\u0301b"w, 0) == 2 && graphemeEnd("ab"w, 0) == 1 && graphemeEnd("ab"w, 1) == 2 && graphemeEnd([wchar(0xD83D), 'a'], 0) == 1);
    assert(graphemeAt([wchar(0xD83D), 'a'], 0) == [0, 1] && graphemeAt([wchar(0xD83D), 'a'], 1) == [1, 2], "a broken unit is alone");
}
