//! The text a column worked on last and what was made of it: the styles of its parts and the lines it was wrapped into. What lies behind the
//! text of a cell, the text itself and a point in it are asked one after another, and each would parse and wrap the same text again. From one
//! cell to the next nothing is kept: a row laid out with the others and drawn after all of them is parsed twice in a frame.
module ptable_text.lasttext;

import ptable.memory : Buffer;
import ptable_text.runs : PieceWidth;
import ptable_text.textstyle : StyledText, StyleParser, StyleSpan;
import ptable_text.wrap : GlyphAdvance, LineSpan, wrapLines;

import std.experimental.allocator : RCIAllocator;
import std.typecons : Rebindable;

/// The last text of a column. What it gives is valid until it is asked of another text, another part of it or with another parser, the
/// lines also until they are asked in another width
struct LastText
{
    private wchar[] _text; // a copy: the memory the cells are read into is used again
    private size_t _upTo; // the part from its start its spans are of
    private Rebindable!(const StyleParser) _parser; // what its spans are of; null: it has none
    private Buffer!StyleSpan _spans;
    private LineSpan[] _lines; // the scratch of the wrap and its answer
    private double _wrappedIn = -1; // the width they are the lines in, -1: not wrapped

    this(RCIAllocator allocator)
    {
        _spans = Buffer!StyleSpan(allocator);
    }

    @disable this(this);

    /// The fonts have changed: the lines are not its lines any more
    void forgetLines() nothrow @nogc
    {
        _wrappedIn = -1;
    }

    /// `text[0 .. upTo]` with the styles `parser` gives its parts in the whole `text`; null: none (nothing is kept of it then)
    StyledText styled(return scope const(wchar)[] text, size_t upTo, const StyleParser parser)
    {
        if (parser is null)
            return StyledText(text[0 .. upTo]);
        take(text, upTo, parser);
        return StyledText(text[0 .. upTo], _spans[]);
    }

    /// The lines of `text`, styled so, in `width` (`wrapLines`). What measures them is not compared: `forgetLines` first if it is another one
    const(LineSpan)[] lines(const(wchar)[] text, const StyleParser parser, double width, scope PieceWidth piece, scope GlyphAdvance advance,
        bool exactAscii)
    {
        take(text, text.length, parser);
        if (_wrappedIn != width)
        {
            wrapLines(_lines, StyledText(text, _spans[]), width, piece, advance, exactAscii);
            _wrappedIn = width;
        }
        return _lines;
    }

    // `text` is the last one from now on, the parts of its start up to `upTo` styled by `parser`
    private void take(const(wchar)[] text, size_t upTo, const StyleParser parser)
    {
        if (_parser is parser && _upTo == upTo && _text == text)
            return;
        _text.length = 0;
        assumeSafeAppend(_text);
        _text ~= text;
        _upTo = upTo;
        _parser = parser;
        _wrappedIn = -1;
        _spans.clear();
        if (parser !is null && !parser.parse(text, upTo, _spans))
            _spans.clear(); // no memory for all of them: the usual style, not a part of the styles
    }
}

version (unittest)
{
    import ptable.memory : mallocAllocator;
    import ptable_text.textstyle : Emphasis, TextStyle;

    // every "x" is bold, and how many times it was asked
    private final class Exes : StyleParser
    {
        static size_t asked;

        bool parse(const(wchar)[] text, size_t upTo, ref Buffer!StyleSpan spans) const nothrow
        {
            ++asked;
            foreach (i, c; text[0 .. upTo])
                if (!spans.put(StyleSpan(cast(uint) i + 1, c == 'x' ? TextStyle(1, Emphasis.bold) : TextStyle.init)))
                    return false;
            return true;
        }
    }
}

@("LastText: a text is parsed and wrapped once while it is the same one in the same width; another parser, another part of it, another width, other fonts are asked again")
unittest
{
    const parser = new Exes;
    auto last = LastText(mallocAllocator());
    size_t wraps;
    double piece(const(wchar)[] t, TextStyle style) { ++wraps; return t.length * (style.has(Emphasis.bold) ? 20.0 : 10.0); }
    auto advance = delegate double(dchar glyph, TextStyle style) nothrow => style.has(Emphasis.bold) ? 20.0 : 10.0;
    Exes.asked = 0;

    wchar[] text = "xa xa"w.dup;
    foreach (_; 0 .. 3)
    {
        const styled = last.styled(text, text.length, parser);
        assert(styled.text == text && styled.styleOf(styled.spanAt(0)).has(Emphasis.bold) && !styled.styleOf(styled.spanAt(1)).has(Emphasis.bold));
        assert(last.lines(text, parser, 45, &piece, advance, false) == [LineSpan(0, 3), LineSpan(3, 5)], "30 and a gap of 10, then 30 more");
    }
    assert(Exes.asked == 1);
    const once = wraps;
    last.lines(text, parser, 45, &piece, advance, false);
    assert(wraps == once, "wrapped again");

    assert(last.lines(text, parser, 100, &piece, advance, false) == [LineSpan(0, 5)] && Exes.asked == 1, "another width: the same spans");
    assert(last.lines(text, null, 45, &piece, advance, false) == [LineSpan(0, 3), LineSpan(3, 5)]);
    assert(last.lines(text, null, 55, &piece, advance, false) == [LineSpan(0, 5)], "with no styles 50 wide");
    assert(last.styled(text, text.length, null).styleOf(0) == TextStyle.init);

    last.lines(text, parser, 55, &piece, advance, false);
    const before = wraps;
    last.forgetLines();
    last.lines(text, parser, 55, &piece, advance, false);
    assert(wraps > before, "other fonts: wrapped again");

    const asked = Exes.asked;
    assert(last.styled(text, 2, parser).text == "xa" && last.styled(text, 2, parser).text == "xa" && Exes.asked == asked + 1, "a part of it");

    text[0] = 'b'; // the memory of the cell used for another text
    assert(!last.styled(text, text.length, parser).styleOf(0).has(Emphasis.bold));
    assert(last.lines(text, parser, 55, &piece, advance, false) == [LineSpan(0, 3), LineSpan(3, 5)], "20 and a gap, then 30");
}
