//! How the parts of a text of a cell look: a style (`TextStyle`: bold, italic, underlined, the number of a color), the spans of a text a
//! parser gives (`StyleSpan`, `StyleParser`) and a text with its spans (`StyledText`), which a line is cut from with the styles it had. A
//! span knows no width and no place: the runs of a line are cut by it (ptable_text/runs). Pure.
module ptable_text.textstyle;

import ptable.memory : Buffer;
import ptable_text.columnstyle : ColorId, noColor;

import std.algorithm.comparison : min;

/// What a style does to a text besides its color; they add up
enum Emphasis : ubyte
{
    none = 0,
    bold = 1,
    italic = 2,
    underlined = 4,
}

/// The look of a part of a text: its emphasis and its color, an id the column resolves by its look (`ColorId`); `init` is the usual text
/// of the cell in its own ink
struct TextStyle
{
    private ushort _bits; // the color in the low bits, the emphasis over it
    private enum uint colorBits = 13;

    /// The greatest id of a color a style holds
    enum ColorId maxColor = (1 << colorBits) - 1;

    /// `emphasis`: `Emphasis` added up
    this(ColorId color, int emphasis = Emphasis.none) pure nothrow @nogc @safe
    in (color <= maxColor)
    {
        _bits = cast(ushort)(color | emphasis << colorBits);
    }

    /// `noColor`: the ink of the cell
    ColorId color() const pure nothrow @nogc @safe
    {
        return _bits & maxColor;
    }

    bool has(Emphasis one) const pure nothrow @nogc @safe
    {
        return (_bits >> colorBits & one) != 0;
    }

    /// How many faces of a font there are: usual, bold, italic, both
    enum size_t faces = 4;

    /// The number of its face, below `faces`: what the width of a text depends on (a color and a line under it do not change it)
    size_t face() const pure nothrow @nogc @safe
    {
        return _bits >> colorBits & (Emphasis.bold | Emphasis.italic);
    }
}

/// A part of a text in one style: from the end of the one before it (the start of the text) to `end`, in UTF-16 units
struct StyleSpan
{
    uint end;
    TextStyle style;
}

static assert(StyleSpan.sizeof == 8);

/// Says how the parts of a text look. Knows no table, no font and no color, only the ids of colors
interface StyleParser
{
    /// Appends the spans of `text[0 .. upTo]` to `spans` (empty when given): one after another over all of that part, the usual parts too.
    /// Only that part is seen, but its styles are those it has in the whole text: the end of a string may be past `upTo`, its span is cut
    /// there. What is inside of what is the parser's to settle. A span may go over line breaks, but ends never inside a character as it is
    /// seen (ptable_text/graphemes), but for the last one, which ends at `upTo`. False if `spans` has no memory: the spans are not complete
    /// then, and are not to be used
    bool parse(const(wchar)[] text, size_t upTo, ref Buffer!StyleSpan spans) const nothrow;
}

/// A text and the styles of its parts; a part of it (`text[a .. b]`) keeps its styles. The spans are walked by their numbers: `spanAt`
/// finds the first one, the next ones follow
struct StyledText
{
    const(wchar)[] text;
    private const(StyleSpan)[] _spans; // of the text this is a part of: one after another over all of it; none: the usual style
    private size_t _from; // where in that text this part starts

    /// `spans`: over all of `text` (`StyleParser.parse`); none: all of it is in the usual style
    this(const(wchar)[] text, const(StyleSpan)[] spans = null) pure nothrow @nogc @safe
    in (spans.length == 0 || spans[$ - 1].end == text.length)
    {
        this.text = text;
        _spans = spans;
    }

    size_t length() const pure nothrow @nogc @safe
    {
        return text.length;
    }

    alias opDollar = length;

    StyledText opSlice(size_t from, size_t to) const pure nothrow @nogc @safe
    {
        StyledText part;
        part.text = text[from .. to];
        part._spans = _spans;
        part._from = _from + from;
        return part;
    }

    /// The number of the span the unit `at` is in; for the end of the whole text one past the last span, which has no end and no style
    size_t spanAt(size_t at) const pure nothrow @nogc @safe
    {
        // the first one that ends past it: a binary search
        size_t low = 0, high = _spans.length;
        while (low < high)
        {
            const middle = (low + high) / 2;
            if (_spans[middle].end > _from + at)
                high = middle;
            else
                low = middle + 1;
        }
        return low;
    }

    /// Where the span `span` ends in this text, its own end at most; 0 for one before this part
    size_t spanEnd(size_t span) const pure nothrow @nogc @safe
    {
        if (_spans.length == 0)
            return text.length;
        const end = _spans[span].end;
        return end <= _from ? 0 : min(end - _from, text.length);
    }

    /// The style of the span `span`
    TextStyle styleOf(size_t span) const pure nothrow @nogc @safe
    {
        return _spans.length == 0 ? TextStyle.init : _spans[span].style;
    }
}

@("TextStyle: the color and each emphasis come back apart; the face is what a width depends on")
unittest
{
    const usual = TextStyle.init;
    assert(usual.color == noColor && usual.face == 0 && !usual.has(Emphasis.bold) && !usual.has(Emphasis.underlined));
    const all = TextStyle(TextStyle.maxColor, Emphasis.bold | Emphasis.italic | Emphasis.underlined);
    assert(all.color == TextStyle.maxColor && all.has(Emphasis.bold) && all.has(Emphasis.italic) && all.has(Emphasis.underlined));
    const line = TextStyle(7, Emphasis.underlined);
    assert(line.color == 7 && line.has(Emphasis.underlined) && !line.has(Emphasis.bold) && line.face == usual.face);
    const bold = TextStyle(7, Emphasis.bold), italic = TextStyle(7, Emphasis.italic);
    assert(bold.face != usual.face && italic.face != usual.face && bold.face != italic.face && all.face != bold.face && all.face != italic.face);
    assert(all.face < TextStyle.faces);
}

version (unittest)
{
    // the styles of the units of `text`, by walking its spans from the one of its start
    private TextStyle[] stylesOf(StyledText text)
    {
        TextStyle[] styles;
        size_t span = text.spanAt(0);
        foreach (at; 0 .. text.length)
        {
            while (text.spanEnd(span) <= at)
                ++span;
            styles ~= text.styleOf(span);
        }
        return styles;
    }
}

@("StyledText: a part of a text keeps the styles its units had, a part of a part too; the span of a unit is found from anywhere")
unittest
{
    enum a = TextStyle(1), b = TextStyle(2), none = TextStyle.init;
    const text = StyledText("abcdefgh"w, [StyleSpan(2, a), StyleSpan(5, none), StyleSpan(8, b)]);
    const whole = [a, a, none, none, none, b, b, b];
    assert(stylesOf(text) == whole);
    foreach (from; 0 .. text.length + 1)
        foreach (to; from .. text.length + 1)
        {
            const part = text[from .. to];
            assert(part.text == text.text[from .. to] && stylesOf(part) == whole[from .. to]);
            foreach (at; 0 .. part.length)
            {
                const span = part.spanAt(at);
                assert(part.styleOf(span) == whole[from + at] && part.spanEnd(span) > at);
            }
        }
    assert(stylesOf(text[1 .. 7][2 .. $]) == whole[3 .. 7]);
}

@("StyledText: a text with no spans is one span of the usual style")
unittest
{
    const text = StyledText("abc"w);
    assert(text.spanAt(2) == 0 && text.spanEnd(0) == 3 && text.styleOf(0) == TextStyle.init);
    assert(text[1 .. 3].text == "bc"w && text[1 .. 3].spanEnd(0) == 2);
}
