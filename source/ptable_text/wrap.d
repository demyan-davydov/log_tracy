//! Wrapping a text into lines by the widths its runs are drawn with (ptable_text/runs), and the widths a text column asks of its measurer.
//! Pure: no Sciter; the width of a piece of text and the advance of a glyph come in as delegates. The lines are the business of a text column (the table keeps none).
//! Its glyphs are read by ptable_text/utf16 (a lone surrogate U+FFFD, the rule of utils/utf).
module ptable_text.wrap;

import ptable_text.utf16 : decodeUtf16, unitsOf;
import ptable.ports : FontId;
import ptable_text.measurer : TextMeasurer;
import ptable_text.graphemes : graphemeCut, graphemeEnd;
import ptable_text.runs : PieceWidth, lineWidth, runEnd, drawnGlyph;
import ptable_text.textstyle : StyledText, TextStyle;

import std.algorithm.comparison : max;
import std.math : ceil;

/// A line of a wrapped text: [start, end) in UTF-16 units
struct LineSpan
{
    size_t start, end;
}

/// The width of a glyph of a text in the style `style`: no less than it is drawn
alias GlyphAdvance = double delegate(dchar glyph, TextStyle style) nothrow;

/// The lines of `text` in a width of `width` px, as a line of it is drawn (ptable_text/runs): a word is as wide as `piece` says of its runs,
/// a gap of spaces or tabs too. A line breaks after a gap (the gap may stick out of the width). A word is measured by `piece` only when it
/// ends within the line by `advance`, the width of a code point in its style, which must be no less than the glyph as drawn (`glyphWidth`
/// reads it off a run of it, rounded up). A style begins or ends no line: a word of many styles is one word. A word longer than a line is
/// cut, at the end of a grapheme, where its part as drawn still fits: the `advance`s of each of its runs, rounded up to a whole dip as the
/// host does with a layout (`exactAscii`, `FontMetrics.exactAscii` of the font and its faces: a run of printable ASCII is not rounded); the
/// part is not measured by `piece`, it would be a new text on each line. A hard "\n" breaks too, but one at the very end of the text ends
/// its line and starts no empty one; the CR before a break, or at the very end, is in no line. A line has a grapheme at least, so a width
/// smaller than one still moves on. An empty text is one empty line. `lines` is filled (its old content is dropped).
void wrapLines(ref LineSpan[] lines, const StyledText text, double width, scope PieceWidth piece, scope GlyphAdvance advance,
    bool exactAscii = false)
{
    lines.length = 0;
    assumeSafeAppend(lines);
    size_t start = 0;
    while (true)
    {
        size_t end = start;
        while (end < text.length && text.text[end] != '\n')
            ++end;
        wrapLine(lines, text, start, drawnEnd(text.text, start, end), width, piece, advance, exactAscii);
        if (end >= text.length || end + 1 == text.length) // a break at the very end starts no empty line
            return;
        start = end + 1;
    }
}

/// Where what is drawn of a line of `text`, [`start`, `end`) up to a hard break or the end of the text, ends: a CR there is the line break's
/// own and is not drawn (a CR within a line is: ptable_text/safetext)
size_t drawnEnd(const(wchar)[] text, size_t start, size_t end) pure nothrow @nogc @safe
{
    return end > start && text[end - 1] == '\r' ? end - 1 : end;
}

// The lines of `text[start .. end]`, a line with no hard break, appended to `lines`
private void wrapLine(ref LineSpan[] lines, const StyledText styled, size_t start, size_t end, double width, scope PieceWidth piece,
    scope GlyphAdvance advance, bool exactAscii)
{
    const text = styled.text;
    size_t span = styled.spanAt(start); // of the unit at `i`, or one before it
    size_t i = start;
    double x = 0;
    while (i < end)
    {
        while (styled.spanEnd(span) <= i)
            ++span;
        if (isGap(text[i]))
        {
            size_t j = i;
            while (j < end && isGap(text[j]))
                ++j;
            x += lineWidth(styled[i .. j], span, piece); // by its runs, as drawn
            i = j;
            continue;
        }
        // The word by the advances of its glyphs, only as far as the line goes: a word of many lines is walked neither to its end nor whole
        // on each of them. Drawn it is no narrower (its runs are rounded up), so only a word that ends within the line by them is measured
        size_t reach = i;
        double estimate = 0;
        size_t reachSpan = span, styleEnd = styled.spanEnd(span);
        auto style = styled.styleOf(span);
        while (reach < end && !isGap(text[reach]))
        {
            if (reach >= styleEnd)
            {
                while (styled.spanEnd(reachSpan) <= reach)
                    ++reachSpan;
                styleEnd = styled.spanEnd(reachSpan);
                style = styled.styleOf(reachSpan);
            }
            size_t next = reach;
            const step = advance(decodeUtf16(text, next), style);
            if (x + estimate + step > width)
                break;
            estimate += step;
            reach = next;
        }
        if (wordEnds(text, reach, end))
        {
            const w = lineWidth(styled[i .. reach], span, piece);
            if (x + w <= width)
            {
                x += w;
                i = reach;
                continue;
            }
        }
        if (i > start) // the word goes to the next line
        {
            lines ~= LineSpan(start, i);
            start = i;
            x = 0;
            continue;
        }
        // A word longer than the line: cut where its part as drawn still fits (a glyph at least). The part is not measured by the host: it
        // is a new text on each line (a layout each)
        size_t cut = i;
        decodeUtf16(text, cut);
        if (reach > cut)
            cut = max(cut, i + drawnWithin(styled[i .. reach], span, width, advance, exactAscii));
        cut = graphemeCut(text, i, cut); // back to the end of a grapheme: only further in if the first one alone is wider than the line
        if (wordEnds(text, cut, end)) // a glyph wider than the line: it stays on its line with what follows it
        {
            x = lineWidth(styled[i .. cut], span, piece);
            i = cut;
            continue;
        }
        lines ~= LineSpan(start, cut);
        start = i = cut;
        x = 0;
    }
    lines ~= LineSpan(start, end);
}

// How much of the start of `word`, drawn by its runs (ptable_text/runs), surely takes no more than `width`: a run is no wider than its
// glyphs rounded up, or than its glyphs if it is of printable ASCII and `exactAscii`. One pass, a run after another. `span`: the span of
// its start, or one before it
private size_t drawnWithin(const StyledText word, size_t span, double width, scope GlyphAdvance advance, bool exactAscii)
{
    double before = 0; // the runs before the one at `at`
    for (size_t at = 0; at < word.length;)
    {
        const runStop = runEnd(word, at, span);
        const style = word.styleOf(span);
        double glyphs = 0, drawn = 0;
        bool exact = exactAscii;
        while (at < runStop)
        {
            size_t next = at;
            const glyph = decodeUtf16(word.text, next);
            exact = exact && isPlainGlyph(glyph);
            glyphs += advance(glyph, style);
            drawn = exact ? glyphs : ceil(glyphs);
            if (before + drawn > width)
                return at;
            at = next;
        }
        before += drawn;
    }
    return word.length;
}

// Printable ASCII, what `FontMetrics.exactAscii` is about
private bool isPlainGlyph(dchar glyph) pure nothrow @nogc @safe
{
    return glyph >= 0x20 && glyph <= 0x7E;
}

// Whether a word ends at `at` of a line that ends at `end`
private bool wordEnds(const(wchar)[] text, size_t at, size_t end) pure nothrow @nogc @safe
{
    return at == end || isGap(text[at]);
}

private bool isGap(wchar c) pure nothrow @nogc @safe
{
    return c == ' ' || c == '\t';
}

/// How many copies of a glyph its width is read off: a host may round the width of a text up to a whole dip (Sciter does), and the rounding
/// of one glyph, summed over a line, would wrap it early
enum size_t glyphRun = 32;

/// The width of one glyph in `font` by `measurer`, read off a run of `glyphRun` of it (a code point beyond the BMP is two units; a tab is a
/// space); 6 if the measurer fails
double glyphWidth(TextMeasurer measurer, FontId font, dchar glyph) nothrow
{
    glyph = drawnGlyph(glyph); // a tab as a space
    wchar[2] units;
    const length = unitsOf(glyph, units);
    wchar[2 * glyphRun] run;
    foreach (i; 0 .. glyphRun)
        run[i * length .. (i + 1) * length] = units[0 .. length];
    try
        return measurer.width(font, run[0 .. glyphRun * length]) / glyphRun;
    catch (Exception)
        return 6;
}

/// The widths of the glyphs of one font in its faces (`TextStyle.face`), each measured once (metrics of the fonts, not content: kept until
/// `forget`). They are kept by the face, not by the font: a text set in another font needs widths of its own
struct GlyphWidths
{
    private static struct Face
    {
        double[256] low = -1; // the first 256 glyphs, -1 not measured yet: most of a log
        double[dchar] others;
    }

    private Face[TextStyle.faces] _faces;

    /// The fonts have changed
    void forget() nothrow
    {
        _faces[] = Face.init;
    }

    /// The width of `glyph` in `font`: the one font as the face of `style` makes it, always the same for the same face
    double of(TextMeasurer measurer, FontId font, dchar glyph, TextStyle style) nothrow
    {
        auto face = &_faces[style.face];
        if (glyph < face.low.length)
        {
            if (face.low[glyph] < 0)
                face.low[glyph] = glyphWidth(measurer, font, glyph);
            return face.low[glyph];
        }
        if (auto known = glyph in face.others)
            return *known;
        const width = glyphWidth(measurer, font, glyph);
        try
            face.others[glyph] = width;
        catch (Exception)
        {
        }
        return width;
    }
}

/// Where the first line of `text` ends, up to a hard break and less its CR
size_t firstLineEnd(const(wchar)[] text) pure nothrow @nogc @safe
{
    size_t end = 0;
    while (end < text.length && text[end] != '\n') // nothing else here: it goes over all of a long line in each frame (`firstLineWidth`)
        ++end;
    return drawnEnd(text, 0, end);
}

/// Where the part of the first line of `text` that surely covers a width ends: after no fewer than `enough` characters, as they are seen,
/// that take room (`takesRoom`), or where the line ends (`firstLineEnd`)
size_t coveringEnd(const(wchar)[] text, size_t enough) pure nothrow @safe
{
    if (text.length <= enough)
        return firstLineEnd(text); // it has no more characters than units
    size_t count;
    for (size_t at = 0; at < text.length;)
    {
        const c = text[at];
        if (c == '\n' || (c == '\r' && at + 1 < text.length && text[at + 1] == '\n'))
            return at;
        if (count >= enough)
            return at;
        count += takesRoom(c);
        // most texts are of letters alone: no calls for them, a long line is gone along in each frame
        at = isLoneLetter(c) && at + 1 < text.length && isLoneLetter(text[at + 1]) ? at + 1 : graphemeEnd(text, at);
    }
    return drawnEnd(text, 0, text.length);
}

// Whether a unit is a character of its own next to another such one: Latin, Greek, Cyrillic
private bool isLoneLetter(wchar c) pure nothrow @nogc @safe
{
    return c < 0x300 ? c != '\r' : c >= 0x370 && c < 0x483;
}

// Whether a unit that begins a character is surely drawn with a width: not a soft hyphen, not one of the spaces and the marks of the
// direction and the joining of a text (U+2000...), some of no width
private bool takesRoom(wchar c) pure nothrow @nogc @safe
{
    return c != 0xAD && !(c >= 0x2000 && c < 0x2070) && c != 0xFEFF;
}

/// How many characters of a line its width is measured by: the rest is estimated
enum size_t maxMeasuredChars = 2000;

/// The width of the first line of `text` (up to a hard break) by `width` (of the start of the text): a very long line is measured by its first
/// `maxMeasuredChars` characters and the rest is estimated by them (the host keeps what it measures)
double firstLineWidth(const(wchar)[] text, scope double delegate(const(wchar)[] part) width)
{
    const end = firstLineEnd(text);
    const measured = end < maxMeasuredChars ? end : maxMeasuredChars;
    const part = width(text[0 .. measured]);
    return measured < end ? part * end / measured : part;
}

version (unittest)
{
    import std.utf : count;

    private auto tenPerGlyph = delegate double(dchar glyph, TextStyle style) nothrow => 10.0;
    private auto tenPerGlyphPiece = delegate double(const(wchar)[] piece, TextStyle style) => 10.0 * count(piece); // a pair is one glyph

    private string[] cut(const(wchar)[] text, const LineSpan[] lines)
    {
        import std.conv : to;

        string[] result;
        foreach (l; lines)
            result ~= text[l.start .. l.end].to!string;
        return result;
    }

    private string[] wrapped(const(wchar)[] text, double width)
    {
        LineSpan[] lines;
        wrapLines(lines, StyledText(text), width, tenPerGlyphPiece, tenPerGlyph);
        return cut(text, lines);
    }
}

@("wrapLines: a line is as wide as it is drawn, by the widths of its runs: a host rounding each run up to a whole dip wraps no line past the width")
unittest
{
    import ptable_text.runs : lineWidth;
    import std.math : ceil;

    // as Sciter: a glyph is 3.25, the layout of a piece is rounded up; the advance of a glyph is read off a run of it (`glyphWidth`)
    double piece(const(wchar)[] t, TextStyle) { return ceil(count(t) * 3.25); }
    auto glyph = delegate double(dchar glyph, TextStyle style) nothrow => 3.25;
    const text = "ab cd ef gh ij kl mn op qr st uv wx yz ab cd ef gh ij kl mn op qr st uv wx yz"w;
    LineSpan[] lines;
    wrapLines(lines, StyledText(text), 100, &piece, glyph);
    assert(lines.length > 1);
    foreach (l; lines)
    {
        auto drawn = text[l.start .. l.end];
        while (drawn.length && drawn[$ - 1] == ' ')
            drawn = drawn[0 .. $ - 1]; // the space ending a line may stick out
        assert(lineWidth(StyledText(drawn), &piece) <= 100, "a line drawn past the width of the cell");
    }
    // a word is 7 drawn (6.5 by the glyphs), a space 4 (3.25): 9 words and their spaces fit as drawn, 10 by the glyphs
    assert(cut(text, lines[0 .. 1]) == ["ab cd ef gh ij kl mn op qr "], "as many runs as fit as drawn");
}

@("wrapLines: a word longer than the line is cut where the glyphs of each run of the part, rounded up, fit: drawn it fits")
unittest
{
    import ptable_text.runs : lineWidth;
    import std.math : ceil;

    double piece(const(wchar)[] t, TextStyle) { return ceil(count(t) * 3.25); }
    auto glyph = delegate double(dchar glyph, TextStyle style) nothrow => 3.25;
    LineSpan[] lines;
    const text = "abcdefghijklmnopqrstuvwxyz"w;
    wrapLines(lines, StyledText(text), 33, &piece, glyph); // 10 glyphs are 32.5, drawn 33
    assert(cut(text, lines) == ["abcdefghij", "klmnopqrst", "uvwxyz"]);
    wrapLines(lines, StyledText(text), 32.9, &piece, glyph); // 9
    assert(cut(text, lines)[0] == "abcdefghi");
    foreach (width; [10.0, 20.5, 33, 50.2, 81])
    {
        wrapLines(lines, StyledText(text), width, &piece, glyph);
        foreach (l; lines)
            assert(lineWidth(StyledText(text[l.start .. l.end]), &piece) <= width, "a part drawn past the width");
    }
}

@("wrapLines: a part cut off a word of many lines is placed by its glyphs, only the end of the word is measured (a dump of hex or base64)")
unittest
{
    size_t measured;
    double piece(const(wchar)[] t, TextStyle) { measured += t.length; return 10.0 * t.length; }
    auto text = new wchar[10_000];
    text[] = 'x';
    LineSpan[] lines;
    wrapLines(lines, StyledText(text), 301, &piece, tenPerGlyph); // 30 glyphs a line: 334 lines
    assert(lines.length == 334);
    assert(measured <= 30, "a part cut off the word is measured by its glyphs, not by the host (a layout a line); only the last one, ending the word");
}

@("wrapLines: a cut that steps back steps over a surrogate pair whole")
unittest
{
    import std.math : ceil;

    double piece(const(wchar)[] t, TextStyle) { return ceil(count(t) * 3.25); }
    auto glyph = delegate double(dchar glyph, TextStyle style) nothrow => 3.25;
    wchar[] text;
    foreach (_; 0 .. 20)
        text ~= "😀"w;
    LineSpan[] lines;
    wrapLines(lines, StyledText(text), 32.9, &piece, glyph); // 10 are 32.5 by the glyphs, drawn 33: back by a pair, 9
    assert(lines[0] == LineSpan(0, 18) && lines[1].start == 18, "9 pairs, none cut");
}

@("wrapLines: a long word is cut between graphemes, not inside one: a letter keeps its mark, a flag is whole")
unittest
{
    wchar[] accents, flags;
    foreach (_; 0 .. 20)
    {
        accents ~= "é"w; // e and a combining acute
        flags ~= "🇩🇪"w; // two regional indicators, two units each
    }
    LineSpan[] lines;
    wrapLines(lines, StyledText(accents), 31, tenPerGlyphPiece, tenPerGlyph); // 3 code points fit: the third is an e without its mark
    foreach (l; lines)
        assert(accents[l.start] == 'e' && (l.end - l.start) % 2 == 0, "a mark torn from its letter");
    wrapLines(lines, StyledText(flags), 31, tenPerGlyphPiece, tenPerGlyph); // 3 code points: half a flag
    foreach (l; lines)
        assert(l.start % 4 == 0 && (l.end - l.start) % 4 == 0, "a flag cut in two");
    wrapLines(lines, StyledText(flags), 15, tenPerGlyphPiece, tenPerGlyph); // not even a flag fits: a whole one a line
    assert(lines.length == 20 && lines[0] == LineSpan(0, 4));
}

@("wrapLines: a lone surrogate is a glyph, not an error")
unittest
{
    double piece(const(wchar)[] t, TextStyle) { return 10.0 * t.length; }
    const text = "abc"w ~ cast(wchar) 0xD800 ~ "defgh"w;
    LineSpan[] lines;
    wrapLines(lines, StyledText(text), 41, &piece, tenPerGlyph); // 4 glyphs
    assert(lines.length > 1 && lines[0].start == 0 && lines[$ - 1].end == text.length, "the whole text in lines");
    foreach (k, l; lines)
        assert((k == 0 || l.start == lines[k - 1].end) && 10.0 * (l.end - l.start) <= 41, "one after another, each in the width");
}

@("wrapLines: a text that fits is one line, an empty one is one empty line")
unittest
{
    assert(wrapped("hello", 100) == ["hello"]);
    assert(wrapped("", 100) == [""]);
}

@("wrapLines: a line breaks after a space when the word does not fit")
unittest
{
    assert(wrapped("aaa bbb ccc", 70) == ["aaa bbb ", "ccc"]);
    assert(wrapped("aaa bbb ccc", 40) == ["aaa ", "bbb ", "ccc"]);
}

@("wrapLines: the space ending a line may stick out of the width")
unittest
{
    assert(wrapped("aaaa bb", 40) == ["aaaa ", "bb"]);
}

@("wrapLines: a word longer than the line breaks at the width")
unittest
{
    assert(wrapped("abcdefghij", 41) == ["abcd", "efgh", "ij"]);
    assert(wrapped("abcdefghij", 40) == ["abcd", "efgh", "ij"], "4 glyphs are 40, a whole number of dips: nothing to round");
    assert(wrapped("abcdefghij", 39) == ["abc", "def", "ghi", "j"]);
    assert(wrapped("xabcdefghij", 41) == ["xabc", "defg", "hij"]);
    assert(wrapped("ab cdefghijkl", 51) == ["ab ", "cdefg", "hijkl"]);
}

@("wrapLines: a hard line break is kept")
unittest
{
    assert(wrapped("ab\ncd", 100) == ["ab", "cd"]);
    assert(wrapped("ab\n", 100) == ["ab"], "a line break at the very end ends the line, it starts no empty one (as in a browser)");
    assert(wrapped("ab\n\n", 100) == ["ab", ""], "only the last one: another is an empty line");
    assert(wrapped("\n", 100) == [""] && wrapped("a\n\nb", 100) == ["a", "", "b"], "in the middle every break is a line");
}

@("wrapLines: the CR of a line break, or at the very end, is no part of the line; a CR within a line is")
unittest
{
    assert(wrapped("ab\r\ncd\r\n", 100) == ["ab", "cd"]);
    assert(wrapped("ab\r", 100) == ["ab"]);
    assert(wrapped("a\rb\ncd", 100) == ["a\rb", "cd"]);
    assert(wrapped("ab\r\n\r\ncd", 100) == ["ab", "", "cd"]);
}

@("firstLineWidth: the CR of a line break takes no width")
unittest
{
    double width(const(wchar)[] text) { return text.length * 10.0; }
    assert(firstLineWidth("abc\r\ndefgh"w, &width) == 30);
    assert(firstLineWidth("abc\r"w, &width) == 30);
}

@("wrapLines: a width smaller than a glyph still takes a glyph a line")
unittest
{
    assert(wrapped("abc", 3) == ["a", "b", "c"]);
}

@("wrapLines: a surrogate pair is one glyph")
unittest
{
    LineSpan[] lines;
    const text = "a😀b"w; // 😀 is two units
    wrapLines(lines, StyledText(text), 21, tenPerGlyphPiece, tenPerGlyph); // 2 glyphs
    assert(cut(text, lines) == ["a😀", "b"], "the pair is not cut");
}

@("firstLineWidth: the line up to a hard break, a very long one estimated by its first part")
unittest
{
    size_t longest;
    double width(const(wchar)[] text) { longest = text.length > longest ? text.length : longest; return text.length * 10.0; }
    assert(firstLineWidth("abc\ndefgh"w, &width) == 30);
    auto many = new wchar[maxMeasuredChars * 3];
    many[] = 'x';
    assert(firstLineWidth(many, &width) == maxMeasuredChars * 3 * 10.0 && longest == maxMeasuredChars, "measured by the part, the rest estimated");
}

@("firstLineEnd: the first line without its line break; coveringEnd: a longer one ends where enough characters that take room are before the end")
unittest
{
    import std.array : replicate;

    assert(firstLineEnd("abc\ndef"w) == 3 && firstLineEnd("abc\r\ndef"w) == 3 && firstLineEnd("abc"w) == 3 && firstLineEnd(""w) == 0);
    assert(coveringEnd("abcdef"w, 4) == 4 && coveringEnd("abcdef"w, 6) == 6 && coveringEnd("abcdef"w, 100) == 6);
    assert(coveringEnd("ab\ncdef"w, 4) == 2 && coveringEnd("abc\r\ndef"w, 4) == 3, "the line ends before");
    assert(coveringEnd("e\u0301"w.replicate(5), 3) >= 6, "a mark takes no room: at least three letters with theirs");
    assert(coveringEnd("a\u200B"w.replicate(5), 3) >= 5, "nor does a space of no width");
    const flags = "\U0001F1E9\U0001F1EA"w.replicate(5);
    assert(coveringEnd(flags, 2) == 8, "two flags, none cut in two");
    assert(coveringEnd("\U0001F600"w.replicate(5), 3) == 6, "a row of emoji ends too");
    assert(coveringEnd("абвгд"w, 3) == 3 && coveringEnd("аб\u0301вгд"w, 3) == 4);
    assert(coveringEnd("ab\r"w, 2) == 2 && coveringEnd("ab\ncd"w, 3) == 2);
    assert(coveringEnd([wchar(0xD83D), 'a', 'b', 'c'], 2) == 2, "a broken unit is one");
}

@("glyphWidth: a tab is as wide as a space, as a line draws it (ptable_text/runs)")
unittest
{
    import ptable_text.measurer : FontMetrics;

    static final class Tabs : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text == "\t"w ? 80 : text.length * 10.0; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    assert(glyphWidth(new Tabs, 0, '\t') == 10);
}

@("glyphWidth: read off a run of the glyph, a measurer rounding a text up to a whole dip does not round the glyph")
unittest
{
    import ptable_text.measurer : FontMetrics;
    import std.math : ceil, isClose;
    import std.utf : count;

    static final class RoundsUp : TextMeasurer // as Sciter's layouts: the width of a text rounded up
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return ceil(count(text) * 3.3); } // by glyphs, a pair is one
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    assert(isClose(glyphWidth(new RoundsUp, 0, 'i'), 3.3, 0, 0.1), "not 4: a narrow glyph would wrap a line a quarter too early");
    assert(isClose(glyphWidth(new RoundsUp, 0, 0x1F600), 3.3, 0, 0.1), "a glyph beyond the BMP too");
}

@("wrapLines: a line breaks after a tab as after a space, and the tab may stick out of the width")
unittest
{
    assert(wrapped("aaa\tbbb\tccc", 70) == ["aaa\tbbb\t", "ccc"]);
    assert(wrapped("aaaa\tbb", 40) == ["aaaa\t", "bb"]);
}

@("wrapLines: a text of many styles is cut in the same places as a usual one of the same widths: a style is no place to break at")
unittest
{
    import ptable_text.textstyle : StyleSpan;

    enum one = TextStyle(1), two = TextStyle(2);
    const text = "aa bbbb(cccc) dd"w; // the spans end inside the words
    const spans = [StyleSpan(1, one), StyleSpan(5, TextStyle.init), StyleSpan(8, two), StyleSpan(9, one), StyleSpan(16, two)];
    LineSpan[] usual, styled;
    foreach (width; [30, 60, 100, 105, 130, 160, 200])
    {
        wrapLines(usual, StyledText(text), width, tenPerGlyphPiece, tenPerGlyph);
        wrapLines(styled, StyledText(text, spans), width, tenPerGlyphPiece, tenPerGlyph);
        if (width >= 100) // the words fit: no word is cut, where the rounding of the runs of its part counts
            assert(styled == usual);
        foreach (l; styled)
            assert(l.start == 0 || text[l.start - 1] == ' ' || width < 100, "a line begins inside a word that fits");
    }
}

@("wrapLines: no line of many styles is drawn past the width, a wider face and the rounding of each run counted")
unittest
{
    import ptable_text.textstyle : Emphasis, StyleSpan;
    import std.math : ceil;

    static double glyphOf(TextStyle style) nothrow { return style.has(Emphasis.bold) ? 8.3 : 6.25; }
    double piece(const(wchar)[] t, TextStyle style) { return ceil(count(t) * glyphOf(style)); }
    auto advance = delegate double(dchar glyph, TextStyle style) nothrow => glyphOf(style);
    wchar[] text;
    StyleSpan[] spans;
    foreach (i; 0 .. 60) // JSON with no space in it, then words
    {
        const gap = i < 30 ? ","w : " "w;
        text ~= `"key":12345`w ~ gap;
        const end = cast(uint) text.length;
        spans ~= [StyleSpan(end - 7, TextStyle(1, Emphasis.bold)), StyleSpan(end - 6, TextStyle.init), StyleSpan(end - 1, TextStyle(2)),
            StyleSpan(end, TextStyle.init)];
    }
    const styled = StyledText(text, spans);
    LineSpan[] lines;
    foreach (width; [20.0, 47.5, 90, 133, 200, 411])
    {
        wrapLines(lines, styled, width, &piece, advance);
        assert(lines[0].start == 0 && lines[$ - 1].end == text.length);
        foreach (k, l; lines)
        {
            assert(k == 0 || l.start == lines[k - 1].end, "one after another");
            auto end = l.end;
            while (end > l.start && text[end - 1] == ' ')
                --end; // the space ending a line may stick out
            assert(lineWidth(styled[l.start .. end], &piece) <= width, "a line drawn past the width of the cell");
        }
    }
}

version (unittest)
{
    // JSON with no space in it, each of its parts in a style of its own: some fifteen runs in a hundred units
    private StyledText denseText()
    {
        import ptable_text.textstyle : StyleSpan;

        wchar[] text;
        StyleSpan[] spans;
        foreach (i; 0 .. 200)
        {
            text ~= `"key":12345,`w;
            const end = cast(uint) text.length;
            spans ~= [StyleSpan(end - 7, TextStyle(1)), StyleSpan(end - 6, TextStyle.init), StyleSpan(end - 1, TextStyle(2)), StyleSpan(end, TextStyle.init)];
        }
        return StyledText(text, spans);
    }
}

@("wrapLines: a long word of many styles fills its lines: with a glyph more a line would be drawn past the width")
unittest
{
    import std.math : ceil;

    double rounded(const(wchar)[] t, TextStyle) { return ceil(t.length * 6.25); }
    double exact(const(wchar)[] t, TextStyle) { return t.length * 7.5; }
    auto roundedGlyph = delegate double(dchar glyph, TextStyle style) nothrow => 6.25;
    auto exactGlyph = delegate double(dchar glyph, TextStyle style) nothrow => 7.5;
    const text = denseText();
    LineSpan[] lines;
    foreach (exactAscii; [false, true])
        foreach (width; [20.0, 90, 333, 1500])
        {
            double drawn(size_t from, size_t to) { return exactAscii ? lineWidth(text[from .. to], &exact) : lineWidth(text[from .. to], &rounded); }
            if (exactAscii)
                wrapLines(lines, text, width, &exact, exactGlyph, true);
            else
                wrapLines(lines, text, width, &rounded, roundedGlyph);
            assert(lines.length > 1 && lines[$ - 1].end == text.length);
            foreach (l; lines[0 .. $ - 1])
                assert(drawn(l.start, l.end) <= width && drawn(l.start, l.end + 1) > width, "a line cut short of its cell, or drawn past it");
        }
}

@("wrapLines: in a font whose ASCII is exact a run with another glyph is rounded up all the same")
unittest
{
    import std.algorithm.searching : any;
    import std.array : replicate;
    import std.math : ceil;

    double piece(const(wchar)[] t, TextStyle) { return t.any!(c => c > 0x7E) ? ceil(t.length * 7.2) : t.length * 7.2; } // as Sciter's measurer in a monospace font
    auto glyph = delegate double(dchar glyph, TextStyle style) nothrow => 7.2;
    const text = StyledText("\u0436\u0436\u0436"w.replicate(50));
    LineSpan[] lines;
    wrapLines(lines, text, 7.2 * 9 + 0.1, &piece, glyph, true); // 9 glyphs are 64.8, drawn 65
    foreach (l; lines)
        assert(lineWidth(text[l.start .. l.end], &piece) <= 7.2 * 9 + 0.1, "a line drawn past the width");
}

@("GlyphWidths: a glyph is measured once in each face; a color is no face; forgotten, it is measured again")
unittest
{
    import ptable_text.measurer : FontMetrics;
    import ptable_text.textstyle : Emphasis;

    static final class Counting : TextMeasurer // the number of the font is the width of a glyph
    {
        size_t asked;
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { ++asked; return count(text) * cast(double) font; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    auto measurer = new Counting;
    GlyphWidths widths;
    enum usual = TextStyle.init, colored = TextStyle(3), bold = TextStyle(3, Emphasis.bold);
    foreach (glyph; ['a', '\u0416', '\U0001F600'])
    {
        measurer.asked = 0;
        foreach (_; 0 .. 2)
            assert(widths.of(measurer, 7, glyph, usual) == 7 && widths.of(measurer, 7, glyph, colored) == 7 && widths.of(measurer, 9, glyph, bold) == 9);
        assert(measurer.asked == 2);
        widths.forget();
        assert(widths.of(measurer, 8, glyph, usual) == 8);
    }
}
