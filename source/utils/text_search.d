//! Looks for a substring in UTF-16 texts, in its case or in any case, by code
//! units: the text searched is not decoded.
module utils.text_search;

//! @brief A substring to look for, prepared once for many texts.
//! In any case, a pattern in the BMP is lowered code unit by code unit and
//! compared with the lowered code units of the text: exact, since a surrogate
//! is never a code unit of the pattern and no letter beyond the BMP is a
//! letter of the BMP in another case. A pattern with letters beyond the BMP
//! is compared by decoding, which is slower.
struct TextPattern
{
    private immutable(wchar)[] _pattern; // lowered if compared in any case in the BMP
    private Compare _compare;
    //! ByLowered: the code units the first unit of the pattern is the lower
    //! case of, itself among them; the free places repeat it. Checked first at
    //! every place of a text, without lowering it
    private wchar[maxFirstCases] _firstCases;

    private enum Compare : ubyte
    {
        Exact, // in its case
        ByLowered, // in any case, a pattern in the BMP
        ByDecoding, // in any case, a pattern with letters beyond the BMP
    }

    //! @param text - the substring, as the user wrote it
    this(const(wchar)[] text, bool ignoreCase) pure
    {
        import std.algorithm.searching : any;
        import std.string : representation;
        import utils.utf : isSurrogate;

        if (!ignoreCase)
        {
            _pattern = text.idup;
            _compare = Compare.Exact;
        }
        else if (text.representation.any!(c => isSurrogate(c))) // a pair: beyond the BMP
        {
            _pattern = text.idup;
            _compare = Compare.ByDecoding;
        }
        else
        {
            auto lower = new wchar[text.length];
            foreach (i, c; text)
                lower[i] = lowerOf(c);
            _pattern = cast(immutable) lower;
            _compare = Compare.ByLowered;
            if (lower.length)
                _firstCases = casesOf(lower[0]);
        }
    }

    //! @brief The first occurrence in `value` at or after `from`.
    //! @param end - set to the end of the occurrence: in any case a letter of
    //!   the text may take other code units than in the pattern
    //! @return its position, or -1 if there is none
    ptrdiff_t find(const(wchar)[] value, size_t from, out size_t end) const
    {
        if (from > value.length)
            return -1;
        final switch (_compare)
        {
        case Compare.Exact:
        case Compare.ByLowered:
            const at = _compare == Compare.Exact ? findExact(value, from) : findLowered(value, from);
            if (at >= 0)
                end = at + _pattern.length;
            return at;
        case Compare.ByDecoding:
            return findDecoding(value, from, end);
        }
    }

    // Most places differ at the first code unit, so it is checked alone first

    private ptrdiff_t findExact(const(wchar)[] value, size_t from) const pure nothrow @nogc
    {
        if (_pattern.length == 0)
            return from;
        if (value.length - from < _pattern.length)
            return -1;
        const first = _pattern[0];
        foreach (i; from .. value.length - _pattern.length + 1)
            if (value[i] == first && value[i + 1 .. i + _pattern.length] == _pattern[1 .. $])
                return i;
        return -1;
    }

    private ptrdiff_t findLowered(const(wchar)[] value, size_t from) const pure nothrow @nogc
    {
        if (_pattern.length == 0)
            return from;
        if (value.length - from < _pattern.length)
            return -1;
        static assert(maxFirstCases == 4);
        const a = _firstCases[0], b = _firstCases[1], c2 = _firstCases[2], d = _firstCases[3];
        const more = c2 != a; // most letters have two cases: two compares then
        outer: foreach (i; from .. value.length - _pattern.length + 1)
        {
            const c = value[i];
            if (c != a && c != b && (!more || (c != c2 && c != d)))
                continue;
            foreach (j; 1 .. _pattern.length)
                if (lowerOf(value[i + j]) != _pattern[j])
                    continue outer;
            return i;
        }
        return -1;
    }

    private ptrdiff_t findDecoding(const(wchar)[] value, size_t from, out size_t end) const
    {
        import std.uni : toLower;
        import utils.utf : decodeUtf16, isPairAt;

        // A character at a time: a pair one, a lone surrogate U+FFFD of one unit (utils/utf)
        for (size_t at = from; at <= value.length; at += at < value.length && isPairAt(value, at) ? 2 : 1)
        {
            size_t v = at, p = 0;
            bool same = true;
            while (same && p < _pattern.length && v < value.length)
                same = toLower(decodeUtf16(value, v)) == toLower(decodeUtf16(_pattern, p));
            if (same && p == _pattern.length)
            {
                end = v;
                return at;
            }
        }
        return -1;
    }

    //! @return true for an empty substring: it is found anywhere
    bool isEmpty() const pure nothrow @nogc
    {
        return _pattern.length == 0;
    }

    //! @return true if the substring is in `value`
    bool foundIn(const(wchar)[] value) const
    {
        size_t end;
        return find(value, 0, end) >= 0;
    }
}

version (unittest)
{
    // [start, end) of every occurrence, as a highlight walks them
    private size_t[2][] occurrences(string pattern, bool ignoreCase, wstring value)
    {
        import utils.utf : utf16Of;

        const p = TextPattern(utf16Of(pattern), ignoreCase);
        size_t[2][] all;
        size_t end;
        for (ptrdiff_t at = p.find(value, 0, end); at >= 0; at = p.find(value, end, end))
            all ~= [cast(size_t) at, end];
        return all;
    }
}

@("TextPattern: in its case, every occurrence after the previous one")
unittest
{
    assert(occurrences("ab", false, "xabyab"w) == [[1, 3], [4, 6]]);
    assert(occurrences("ab", false, "xAbyaB"w) == []);
    assert(occurrences("aa", false, "aaaa"w) == [[0, 2], [2, 4]], "occurrences don't overlap");
    assert(occurrences("abc", false, "ab"w) == [], "longer than the text");
    assert(TextPattern("x"w, false).foundIn("abx"w), "at the very end");
    assert(TextPattern(""w, false).foundIn("abc"w) && TextPattern(""w, true).foundIn(""w),
        "an empty pattern is in any text");

    size_t end;
    assert(TextPattern("ab"w, false).find("abab"w, 1, end) == 2 && end == 4, "from a position");
    assert(TextPattern("ab"w, false).find("abab"w, 4, end) == -1, "from the end");
    assert(TextPattern("ab"w, false).find("abab"w, 9, end) == -1, "from beyond the end");
}

@("TextPattern: in any case, ASCII and beyond")
unittest
{
    assert(occurrences("Error", true, "an ERROR, an error"w) == [[3, 8], [13, 18]]);
    assert(occurrences("ошибка", true, "Ошибка и ОШИБКА"w) == [[0, 6], [9, 15]]);
    assert(occurrences("straße", true, "STRASSE Straße"w) == [[8, 14]], "ß is one code unit, not SS");
    assert(occurrences("a1-", true, "A1-a1-"w) == [[0, 3], [3, 6]], "not letters compare as they are");
    assert(!TextPattern("[a]"w, true).foundIn("[b]"w));
}

@("TextPattern: in any case, the first letter is compared as the others")
unittest
{
    // the Kelvin sign is a K of another case: lowered to k
    assert(TextPattern("kelvin"w, true).foundIn("Kelvin"w));
    assert(TextPattern("Kelvin"w, true).foundIn("Kelvin"w));
    // the dotless ı is upper-cased to I, which is lowered to i, not to ı
    assert(!TextPattern("ıx"w, true).foundIn("Ix"w));
    assert(TextPattern("ix"w, true).foundIn("Ix"w));
    assert(TextPattern("x"w, true).foundIn("aX"w) && TextPattern("X"w, true).foundIn("ax"w));
}

@("TextPattern: in any case, a text unit is found by its lower case, whatever unit it is")
unittest
{
    // A guard of the cases of the first unit counted beforehand: every unit of
    // the BMP is found by the unit it is lowered to
    foreach (wchar c; 0 .. 0xD800)
    {
        const wchar[1] pattern = [lowerOf(c)];
        const wchar[1] text = [c];
        assert(TextPattern(pattern[], true).foundIn(text[]));
    }
    foreach (wchar c; 0xE000 .. 0x10000)
    {
        const wchar[1] pattern = [lowerOf(c)];
        const wchar[1] text = [c];
        assert(TextPattern(pattern[], true).foundIn(text[]));
    }
}

@("TextPattern: in any case, beyond the BMP, an occurrence right after a lone high surrogate is found")
unittest
{
    const wchar[] value = [cast(wchar) 0xD800, 'A', cast(wchar) 0xD83D, cast(wchar) 0xDE00];
    assert(occurrences("a😀", true, value.idup) == [[1, 4]]);
}

@("TextPattern: beyond the BMP")
unittest
{
    // Deseret: 𐐀 (U+10400) is the upper case of 𐐨 (U+10428)
    assert(occurrences("𐐨x", true, "a𐐀X b𐐨x"w) == [[1, 4], [6, 9]]);
    assert(occurrences("😀", true, "a😀"w) == [[1, 3]]);
    assert(occurrences("😀", false, "a😀😀"w) == [[1, 3], [3, 5]]);
    assert(!TextPattern("😀"w, true).foundIn("a\U0001F601"w), "the pairs differ in the second unit");
}

//! The most code units with the same lower case, in the BMP (θ: Θ, ϑ, ϴ)
private enum maxFirstCases = 4;

//! The code units of the BMP not in lower case, by their lower case: each
//! is `lower << 16 | unit`, sorted. Built at compile time: nothing at start,
//! and a TextPattern made at compile time sees it too
private static immutable uint[] g_byLower = buildByLower();

private immutable(uint)[] buildByLower() pure
{
    import std.algorithm.sorting : sort;

    uint[] pairs; // packed: CTFE can't sort static arrays (they are moved by casts)
    foreach (uint unit; 0 .. 0x10000)
    {
        const c = cast(wchar) unit;
        if ((c < 0xD800 || c > 0xDFFF) && lowerOf(c) != c)
            pairs ~= (uint(lowerOf(c)) << 16) | c;
    }
    sort(pairs);
    return pairs.idup;
}

//! @return the code units of the BMP whose lower case is `lower`, `lower`
//!   first; the free places repeat it
private wchar[maxFirstCases] casesOf(wchar lower) pure nothrow @nogc
{
    import std.range : assumeSorted;

    wchar[maxFirstCases] cases = lower;
    size_t count = 1;
    foreach (pair; g_byLower.assumeSorted!((a, b) => a >> 16 < b >> 16).equalRange(uint(lower) << 16))
    {
        // A guard: the unittest that walks the BMP fails first
        assert(count < maxFirstCases, "more cases of a letter than room");
        if (count < maxFirstCases)
            cases[count++] = cast(wchar) pair;
    }
    return cases;
}

//! @returns `c` in lower case: a code unit of the BMP, a surrogate as it is
private wchar lowerOf(wchar c) pure nothrow @nogc
{
    import std.uni : toLower;

    if (c < 0x80)
        return c >= 'A' && c <= 'Z' ? cast(wchar)(c + ('a' - 'A')) : c;
    return cast(wchar) toLower(cast(dchar) c);
}
