//! Where a point or a click falls in a text: the caret nearest to a point, the word a double click selects, the whole
//! text of a triple click. Pure: the widths come in as delegates. Reads characters by ptable_text/utf16 (a broken one is
//! U+FFFD, the rule of utils/utf).
module ptable_text.wordpick;

import ptable_text.graphemes : graphemeAt;
import ptable_text.utf16 : decodeUtf16, isLowSurrogate, isPairAt;
import ptable.selection : Part;
import std.algorithm.comparison : max, min;

/// The caret (a place between two units, 0 .. `length`) nearest to `dx` dips from the start of a text of `length` units: right
/// of the middle of a character is after it. `width(k)` is the width of the first k units (growing)
size_t caretAt(double dx, size_t length, scope double delegate(size_t) width)
{
    if (length == 0 || dx <= 0)
        return 0;
    size_t low = 0, high = length;
    while (low < high)
    {
        const middle = (low + high) / 2;
        if (dx < (width(middle) + width(middle + 1)) / 2)
            high = middle;
        else
            low = middle + 1;
    }
    return low;
}

private bool isWordChar(dchar c) pure nothrow @safe
{
    import std.uni : isAlpha, isNumber;

    return c == '_' || isAlpha(c) || isNumber(c);
}

// [start, end) of the character with the unit `i`: two units for one outside the BMP
private size_t[2] charSpan(const(wchar)[] text, size_t i) pure nothrow @nogc @safe
{
    if (isLowSurrogate(text[i]) && i > 0 && isPairAt(text, i - 1))
        return [i - 1, i + 1];
    if (isPairAt(text, i))
        return [i, i + 2];
    return [i, i + 1];
}

private dchar charOf(const(wchar)[] text, size_t[2] span) pure nothrow @nogc @safe
{
    size_t at = span[0];
    return decodeUtf16(text, at);
}

// Whether the character is of the one before it, whatever that is: a mark over a letter, a vowel sign, a variation selector, a joiner
private bool isContinuation(dchar c) pure nothrow @safe
{
    import std.uni : isMark;

    return isMark(c) || c == 0x200C || c == 0x200D;
}

// [start, end) of the character with the unit `i` or, if that is a continuation, of the one it is of (itself at the start of the text)
private size_t[2] baseSpan(const(wchar)[] text, size_t i) pure nothrow @safe
{
    auto span = charSpan(text, i);
    while (span[0] > 0 && isContinuation(charOf(text, span)))
        span = charSpan(text, span[0] - 1);
    return span;
}

/// The word at `offset` a double click selects ([from, to)): its letters with their marks; if the character there is not part of a word, that
/// character alone, as it is seen (`graphemeAt`: an emoji of several parts whole); none for an empty text
Part wordAt(const(wchar)[] text, long offset) pure nothrow @safe
{
    if (text.length == 0)
        return Part.init;
    const unit = cast(size_t) max(0L, min(offset, cast(long) text.length - 1));
    const here = baseSpan(text, unit);
    if (!isWordChar(charOf(text, here)))
    {
        const alone = graphemeAt(text, unit);
        return Part(true, alone[0], alone[1]);
    }
    size_t from = here[0], to = here[1];
    while (from > 0)
    {
        const before = baseSpan(text, from - 1);
        if (!isWordChar(charOf(text, before)))
            break;
        from = before[0];
    }
    while (to < text.length)
    {
        const after = charSpan(text, to);
        const c = charOf(text, after);
        if (!isContinuation(c) && !isWordChar(c))
            break;
        to = after[1];
    }
    return Part(true, from, to);
}

/// The whole text a triple click selects
Part wholeText(const(wchar)[] text) pure nothrow @nogc @safe
{
    return text.length ? Part(true, 0, text.length) : Part.init;
}


@("caretAt: the place between two characters nearest to the point, the ends of the text past them")
unittest
{
    double delegate(size_t) ten = delegate double(size_t k) => k * 10.0;
    assert(caretAt(4, 5, ten) == 0, "left half of the first character: before it");
    assert(caretAt(6, 5, ten) == 1, "right half: after it");
    assert(caretAt(34, 5, ten) == 3);
    assert(caretAt(36, 5, ten) == 4);
    assert(caretAt(500, 5, ten) == 5, "right of the text: its end");
    assert(caretAt(-5, 5, ten) == 0);
    assert(caretAt(5, 0, ten) == 0);
}

@("wordAt: the word under the character, a lone character for a non-word, none for no text")
unittest
{
    assert(wordAt("foo bar_1 baz"w, 5) == Part(true, 4, 9));
    assert(wordAt("foo bar"w, 3) == Part(true, 3, 4), "a space alone");
    assert(wordAt("запрос ok"w, 2) == Part(true, 0, 6), "letters of any script");
    assert(wordAt("a😀b"w, 2) == Part(true, 1, 3), "a surrogate pair is not cut");
    assert(!wordAt(""w, 0).any);
    assert(wordAt("abc"w, 99) == Part(true, 0, 3), "past the end is the last character");
}

@("wordAt: the marks over the letters and the joiners between them are of the word, whichever unit is asked; a lone character comes with its marks")
unittest
{
    foreach (at; 0 .. 6)
        assert(wordAt("cafe\u0301s ok"w, at) == Part(true, 0, 6), "an accent of its own");
    foreach (at; 0 .. 6)
        assert(wordAt("\u0939\u093F\u0928\u094D\u0926\u0940 ok"w, at) == Part(true, 0, 6), "the vowel signs of Hindi");
    assert(wordAt("\u0645\u06CC\u200C\u062E a"w, 0) == Part(true, 0, 4), "a joiner in a Persian word");
    assert(wordAt("a\u2764\uFE0Fb"w, 1) == Part(true, 1, 3) && wordAt("a\u2764\uFE0Fb"w, 2) == Part(true, 1, 3), "a heart and its selector");
    assert(wordAt("a\u2764\uFE0Fb"w, 3) == Part(true, 3, 4), "the selector is of the heart, not of the word after it");
    foreach (character; ["\U0001F468\u200D\U0001F469"w, "\U0001F44D\U0001F3FD"w, "\U0001F1F7\U0001F1FA"w])
        foreach (i; 0 .. character.length)
            assert(wordAt("ok "w ~ character ~ "ok"w, 3 + i) == Part(true, 3, 3 + character.length), "an emoji of several parts, whole");
    assert(wordAt("\u0301a"w, 0) == Part(true, 0, 1) && wordAt("\u0301a"w, 1) == Part(true, 1, 2), "a mark over nothing");
}

@("wholeText")
unittest
{
    assert(wholeText("abc"w) == Part(true, 0, 3));
    assert(!wholeText(""w).any);
}
