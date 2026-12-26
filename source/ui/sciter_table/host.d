//! The host of the log table (ptable) in Sciter: its canvas and text measurer over the
//! graphics API of Sciter (sciter/graphics). The fonts come as a `TextLook` (ui/look), the ink most texts are drawn in as a delegate
//! that reads the theme: this layer knows nothing of the log. The text layouts are kept in two generations (a layout of Sciter is what
//! the memory of a log table is), and a word is measured by the very layout that draws it (`SciterTextCache.measure`). See
//! docs/experiments/2026-11-19-painted-rows-d.md, docs/experiments/2026-12-27-one-layout.md.
module ui.sciter_table.host;

import ptable.lines : eachDash;
import ptable.memory : Buffer, mallocAllocator;
import ptable.ports;
import ptable_text.measurer : FontMetrics, TextMeasurer;
import ptable_text.safetext : safeText;
import std.experimental.allocator : RCIAllocator;
import sciter.types : HELEMENT;
import sciter.graphics : GfxCanvas = Canvas, TextLayout, TextMetrics, rgba;
import ui.look : FontSpec, TextLook;
import ui.sciter_table.generations : Generations;

import std.algorithm.comparison : max;
import std.math : ceil, round;

private struct TextKey
{
    uint font;
    uint rgba;
    int width; // of a paragraph, -1 for a line
    const(wchar)[] text;
}

/// What a layout is made for: each has a style of its own (`SciterTextCache.makeStyle`)
enum TextKind : ubyte
{
    line, /// a piece of a line as it is drawn
    piece, /// a piece only to be measured, the spaces at its ends counted
    paragraph, /// a text Sciter wraps in a width
}

/// What makes, reads and lets go of the layouts: Sciter; a test gives its own
struct LayoutEngine
{
    TextLayout function(HELEMENT he, const(wchar)[] text, const(wchar)[] style) nothrow make = &TextLayout.create;
    TextMetrics function(TextLayout layout) nothrow metrics = (TextLayout layout) nothrow => layout.metrics();
    void function(TextLayout layout) nothrow release = (TextLayout layout) nothrow { layout.release(); };
}

/// The text layouts of a table: made on demand for a font, a color and a text, kept in two generations (ui/sciter_table/generations),
/// released when they go. The keys and the maps are in memory of the allocator given, the garbage collector is not asked for a lookup.
final class SciterTextCache
{
    private HELEMENT _he;
    private Generations!(TextKey, TextLayout) _layouts;
    private immutable(wchar)[][ulong] _styles; // by font, color, kind and width (`styleKey`): made once, the misses after it allocate nothing for it
    /// Layouts made so far, each one, those made only to measure too. Until 2026-12-27 it counted those made to draw alone, so a word laid
    /// out twice was one: `textsMade` of the journals before docs/experiments/2026-12-27-one-layout.md is that smaller number
    size_t made;
    private TextLook _look;
    private double[] _ascent, _advance;
    private double[] _lineHeights;
    private bool _read;
    private LayoutEngine _engine;
    private Color delegate() _expectedInk;
    private Buffer!wchar _clean; // the scratch of `safeText` (memory of the allocator, as the buffers of the table): a NUL (it made Sciter fault) or a CR within a line (words drawn over each other) is laid out cleaned

    /// `expectedInk`: the ink most texts are drawn in now (the theme's): a text is measured before its color is known, and the layout made for
    /// it is the one drawn if it is this color. Another color costs a layout more, never a wrong picture: the color is in the key
    this(HELEMENT he, TextLook look, Color delegate() expectedInk, RCIAllocator allocator = mallocAllocator())
    {
        _he = he;
        _look = look;
        _expectedInk = expectedInk;
        _clean = Buffer!wchar(allocator);
        _ascent = new double[look.fonts.length];
        _advance = new double[look.fonts.length];
        _lineHeights = new double[look.fonts.length];
        _layouts = new Generations!(TextKey, TextLayout)(6000, delegate(ref TextLayout layout) nothrow { _engine.release(layout); }, allocator);
    }

    /// Another engine than Sciter's, before the first layout: for a test
    void engine(LayoutEngine engine)
    {
        _engine = engine;
    }

    /// The ink a text is measured in: the one most texts are drawn in now
    Color expectedInk()
    {
        return _expectedInk();
    }

    /// The text this cache makes layouts of
    ref const(TextLook) look() const
    {
        return _look;
    }

    /// The layouts kept
    size_t count()
    {
        return _layouts.length;
    }

    /// How many layouts are kept at most (both generations: a layout is ~20 KB of memory, .ai/knowledge/sciter.md)
    void limit(size_t layouts)
    {
        _layouts.limit = layouts;
    }

    // The style of a layout, made once for its font, color, kind and width
    private immutable(wchar)[] styleOf(uint font, Color color, TextKind kind, int width)
    {
        const key = styleKey(font, color, kind, width);
        if (auto found = key in _styles)
            return *found;
        auto style = makeStyle(font, color, kind, width);
        _styles[key] = style;
        return style;
    }

    // `white-space: nowrap` drops the trailing spaces of a text from its width: a piece to measure is `pre`
    private immutable(wchar)[] makeStyle(uint font, Color color, TextKind kind, int width)
    {
        import std.format : format;

        const spec = _look.fonts[font];
        static immutable wstring[TextKind.max + 1] spaces = [
            TextKind.line: "nowrap"w, TextKind.piece: "pre"w, TextKind.paragraph: "pre-wrap; word-break: break-all"w
        ];
        auto style = format!"white-space: %s; font-size: %gpt;%s font-family: %s; color: #%02x%02x%02x"w(spaces[kind], spec.sizePt,
            spec.bold ? " font-weight: bold;"w : ""w, spec.family, color.r, color.g, color.b);
        if (kind == TextKind.paragraph)
            style ~= format!"; width: %dpx"w(width);
        return style;
    }

    /// The layout of a line of `text`; the same for the same arguments while it is kept
    TextLayout line(uint font, Color color, const(wchar)[] text)
    {
        return get(TextKey(font, pack(color), -1, text), color, TextKind.line, 0);
    }

    /// The layout of a text wrapped in `width` (a width in the style wraps; `setBox` alone does not, 6.0.5.5)
    TextLayout paragraph(uint font, Color color, const(wchar)[] text, double width)
    {
        if (text.length && text[$ - 1] == '\r') // the CR of a line break whose LF was cut off, not one to be seen
            text = text[0 .. $ - 1];
        const w = cast(int) width;
        return get(TextKey(font, pack(color), w, text), color, TextKind.paragraph, w);
    }

    private static uint pack(Color c) pure nothrow @nogc @safe
    {
        return (cast(uint) c.r << 24) | (cast(uint) c.g << 16) | (cast(uint) c.b << 8) | c.a;
    }

    private TextLayout get(TextKey key, Color color, TextKind kind, int width)
    {
        if (auto found = _layouts.find(key))
            return *found;
        const clean = safeText(key.text, _clean);
        if (clean is null && key.text.length)
            return TextLayout.init; // no memory for the cleaned copy: nothing drawn now (a layout of no text would be kept under this key), asked again
        auto layout = make(clean, styleOf(key.font, color, kind, width));
        _layouts.keep(key, layout);
        return layout;
    }

    // Every layout is made here, and counted
    private TextLayout make(const(wchar)[] clean, const(wchar)[] style)
    {
        made++;
        return _engine.make(_he, clean, style);
    }

    private double widthOf(TextLayout layout)
    {
        return layout ? _engine.metrics(layout).maxWidth : 0;
    }

    /// The width of a piece of text, spaces at the end counted. A word is measured by the layout `line` draws it by in the expected ink, kept
    /// for it; another text (`measuredAsDrawn`) by a layout of its own, not kept
    double measure(uint font, const(wchar)[] text)
    {
        if (measuredAsDrawn(text))
            return widthOf(line(font, expectedInk, text));
        auto layout = make(safeText(text, _clean), styleOf(font, expectedInk, TextKind.piece, 0));
        const width = widthOf(layout);
        _engine.release(layout);
        return width;
    }

    private void read()
    {
        if (_read)
            return;
        _read = true;
        // The advance of a glyph of a monospace font is read off a run of them: Sciter rounds the width of a layout, and the rounding of one
        // glyph, times the length of a text, would move a text aligned to the right of its cell (a time: some pixels) off its edge
        enum run = "0000000000000000000000000000000000000000000000000000000000000000"w;
        foreach (font; 0 .. _look.fonts.length)
        {
            auto layout = make(run, styleOf(cast(uint) font, Color.init, TextKind.line, 0)); // a constant of zeros: clean; any color is as wide
            const m = _engine.metrics(layout);
            _ascent[font] = round(m.ascent);
            _advance[font] = m.maxWidth / run.length;
            _lineHeights[font] = ceil(m.height);
            _engine.release(layout);
        }
    }

    double ascent(uint font)
    {
        read();
        return _ascent[font];
    }

    double advance(uint font)
    {
        read();
        return _advance[font];
    }

    /// The line height of a font
    double lineHeight(uint font)
    {
        read();
        return _lineHeights[font];
    }

    /// The line height of the rows: the one of the font of `TextLook.lineFont`
    double lineHeight()
    {
        return lineHeight(_look.lineFont);
    }

    void release()
    {
        _layouts.clear();
    }

    /// The text changed (the fonts, their sizes): what was made and read with the old fonts goes
    void setLook(TextLook look)
    {
        _look = look;
        _ascent = new double[look.fonts.length];
        _advance = new double[look.fonts.length];
        _lineHeights = new double[look.fonts.length];
        _read = false;
        _styles = null;
        release();
    }
}

/// The key of a style of `SciterTextCache`: the font, the color (its alpha is not in a style), the kind and the width of a paragraph,
/// one number
ulong styleKey(uint font, Color color, TextKind kind, int width) pure nothrow @nogc @safe
{
    const rgb = (cast(ulong) color.r << 16) | (cast(ulong) color.g << 8) | color.b;
    return (cast(ulong) (font & 0xFF) << 56) | (cast(ulong) (kind & 3) << 54) | (rgb << 22) | (cast(ulong) width & 0x3F_FFFF);
}

@("styleKey: another font, color, kind or width is another key, the alpha of the color is not in it")
unittest
{
    const base = styleKey(1, Color(10, 20, 30, 255), TextKind.paragraph, 640);
    assert(styleKey(1, Color(10, 20, 30, 128), TextKind.paragraph, 640) == base);
    assert(styleKey(2, Color(10, 20, 30, 255), TextKind.paragraph, 640) != base);
    assert(styleKey(1, Color(10, 20, 31, 255), TextKind.paragraph, 640) != base);
    assert(styleKey(1, Color(10, 20, 30, 255), TextKind.line, 640) != base);
    assert(styleKey(1, Color(10, 20, 30, 255), TextKind.paragraph, 641) != base);
    assert(styleKey(255, Color(255, 255, 255, 255), TextKind.max, 0x3F_FFFF) != styleKey(255, Color(255, 255, 255, 255), TextKind.max, 0x3F_FFFE));
}

// Printable ASCII: one unit, one glyph of the same width in a monospace font. Other text (a surrogate pair, a
// combining mark, a glyph of a fallback font) is measured as a layout.
private bool isPlain(const(wchar)[] text) pure nothrow @nogc @safe
{
    foreach (c; text)
        if (c < 0x20 || c > 0x7E)
            return false;
    return true;
}

/// Whether a text is as wide in the style it is drawn in (`nowrap`) as in the one that counts its spaces (`pre`): one with no space, tab
/// or line break, which `nowrap` drops at the ends or joins. Checked on macOS for each unit of the BMP (.ai/knowledge/sciter.md)
private bool measuredAsDrawn(const(wchar)[] text) pure nothrow @nogc @safe
{
    foreach (c; text)
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r')
            return false;
    return true;
}

private struct WidthKey
{
    uint font;
    const(wchar)[] text;
}

/// Measures text with the layouts of Sciter; what it measured is kept by font and text in two generations (ui/sciter_table/generations)
final class SciterMeasurer : TextMeasurer
{
    /// Widths kept, of both generations: a frame needs the runs it draws and at most `markEvery` before each place it looks for on a long
    /// line (ptable_text/runs keeps marks of them); the first walk of a long line goes through all of its runs once, the words repeated
    enum size_t maxWidths = 100_000;

    private SciterTextCache _cache;
    private Generations!(WidthKey, double) _widths;
    /// Wrap the Payload by the text engine of Sciter (it knows scripts our wrap does not), not by the glyphs
    bool sciterWrap;

    this(SciterTextCache cache)
    {
        _cache = cache;
        _widths = new Generations!(WidthKey, double)(maxWidths);
    }

    FontMetrics metrics(FontId font)
    {
        const line = _cache.lineHeight(font);
        return FontMetrics(_cache.ascent(font), line - _cache.ascent(font), line, _cache.look.fonts[font].monospace); // as `width` measures them
    }

    double width(FontId font, const(wchar)[] text)
    {
        if (text.length == 0)
            return 0;
        if (_cache.look.fonts[font].monospace && isPlain(text))
            return text.length * _cache.advance(font);
        const key = WidthKey(font, text);
        if (auto known = _widths.find(key))
            return *known;
        const result = _cache.measure(font, text);
        _widths.keep(key, result);
        return result;
    }

    int wrappedLines(FontId font, const(wchar)[] text, double width)
    {
        if (!sciterWrap)
            return -1;
        auto layout = _cache.paragraph(font, _cache.expectedInk, text, width);
        return layout ? cast(int) max(1u, layout.metrics().lines) : -1; // none (Sciter refused, or no memory): by the glyphs
    }

    /// What was measured is dropped (the fonts changed)
    void forget()
    {
        _widths.clear();
    }
}

/// The canvas of a DRAW event of Sciter
final class SciterCanvas : Canvas
{
    private GfxCanvas _gfx;
    private float _ox = 0, _oy = 0;
    private SciterTextCache _cache;

    this(SciterTextCache cache)
    {
        _cache = cache;
    }

    /// Draws on `gfx` with (0, 0) of the table at (`ox`, `oy`) of it
    void begin(GfxCanvas gfx, float ox, float oy)
    {
        _gfx = gfx;
        _ox = ox;
        _oy = oy;
    }

    void fillRect(Rect area, Color color)
    {
        _gfx.fillRect(_ox + cast(float) area.x, _oy + cast(float) area.y, cast(float) area.w, cast(float) area.h,
            rgba(color.r, color.g, color.b, color.a));
    }

    void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color)
    {
        if (text.length == 0)
            return;
        auto layout = _cache.line(font, color, text);
        if (layout)
            _gfx.drawText(layout, _ox + cast(float) x, _oy + cast(float)(baseline - _cache.ascent(font)));
    }

    void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color)
    {
        auto layout = _cache.paragraph(font, color, text, width);
        if (layout)
            _gfx.drawText(layout, _ox + cast(float) x, _oy + cast(float) top);
    }

    void fillPolygon(const(double)[] xy, Color color)
    {
        float[16] points = void; // the 8 points of Canvas.fillPolygon at most, moved to the table's place
        assert(xy.length <= points.length && xy.length % 2 == 0);
        foreach (i, v; xy)
            points[i] = cast(float)(v + (i % 2 ? _oy : _ox));
        _gfx.fillPolygon(points[0 .. xy.length], rgba(color.r, color.g, color.b, color.a));
    }

    void fillCircle(double cx, double cy, double radius, Color fill, Color line)
    {
        _gfx.circle(_ox + cast(float) cx, _oy + cast(float) cy, cast(float) radius, rgba(fill.r, fill.g, fill.b, fill.a),
            rgba(line.r, line.g, line.b, line.a));
    }

    void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color)
    {
        _gfx.strokeEllipse(_ox + cast(float) cx, _oy + cast(float) cy, cast(float) rx, cast(float) ry, cast(float) width,
            rgba(color.r, color.g, color.b, color.a));
    }

    void fillRoundRect(Rect area, double radius, Color color)
    {
        _gfx.fillRoundRect(_ox + cast(float) area.x, _oy + cast(float) area.y, cast(float) area.w, cast(float) area.h, cast(float) radius,
            rgba(color.r, color.g, color.b, color.a));
    }

    void pushClip(Rect area)
    {
        _gfx.pushClip(_ox + cast(float) area.x, _oy + cast(float) area.y, cast(float) area.w, cast(float) area.h);
    }

    void popClip()
    {
        _gfx.popClip();
    }

    /// Sciter's graphics have no dashed lines (sciter-x-graphics.h: a width, a color, caps and joins, no dash): a dashed one is its dashes
    /// filled one by one (`eachDash`), its color set once for them all: a call of Sciter a dash
    void fillLine(Rect area, Color color, LineStyle style)
    {
        if (style == LineStyle.solid)
        {
            fillRect(area, color);
            return;
        }
        _gfx.beginFill(rgba(color.r, color.g, color.b, color.a));
        eachDash(area, (Rect dash) @trusted {
            _gfx.rect(_ox + cast(float) dash.x, _oy + cast(float) dash.y, cast(float) dash.w, cast(float) dash.h);
        });
    }
}

version (unittest)
{
    // The engine of the tests, without Sciter: a layout is the number of its making, 7 wide for each unit of its text. It keeps what was
    // made and fails a layout released twice, or read after it was released
    private struct FakeEngine
    {
        static struct Made
        {
            wstring text, style;
            bool released;
        }

        static Made[] all;

        static LayoutEngine start() nothrow
        {
            all = null;
            return LayoutEngine(&make, &metrics, &release);
        }

        static wstring[] texts()
        {
            import std.algorithm.iteration : map;
            import std.array : array;

            return all.map!(m => m.text).array;
        }

        /// The layouts made and not released yet
        static size_t alive()
        {
            import std.algorithm.searching : count;

            return all.count!(m => !m.released);
        }

    private:
        static TextLayout make(HELEMENT, const(wchar)[] text, const(wchar)[] style) nothrow
        {
            all ~= Made(text.idup, style.idup);
            TextLayout layout;
            layout.handle = cast(typeof(layout.handle)) all.length;
            return layout;
        }

        static ref Made of(TextLayout layout) nothrow
        {
            auto made = &all[cast(size_t) layout.handle - 1];
            assert(!made.released, "a layout used after its release, or released twice");
            return *made;
        }

        static TextMetrics metrics(TextLayout layout) nothrow
        {
            TextMetrics m;
            m.maxWidth = 7 * of(layout).text.length;
            return m;
        }

        static void release(TextLayout layout) nothrow
        {
            of(layout).released = true;
        }
    }

    private enum Color testInk = Color(0x21, 0x21, 0x21), darkInk = Color(0xe5, 0xe5, 0xe5), testRed = Color(0xdc, 0x1f, 0x2e);

    // A cache on the fake engine with one font, its expected ink `ink` (null: `testInk`)
    private SciterTextCache testCache(RCIAllocator allocator = mallocAllocator(), Color delegate() ink = null)
    {
        if (ink is null)
            ink = () => testInk;
        auto cache = new SciterTextCache(null, TextLook([FontSpec("sans-serif"w, 10, false, false)], 0), ink, allocator);
        cache.engine = FakeEngine.start();
        return cache;
    }
}

@("SciterTextCache: a layout is made of the text cleaned by safeText (measured and kept alike), the key stays the raw text")
unittest
{
    auto cache = testCache();
    scope (exit)
        cache.release();
    cache.line(0, Color(0, 0, 0, 255), "a\0b\n"w);
    cache.line(0, Color(0, 0, 0, 255), "a\0b\n"w); // kept: not made again
    cache.paragraph(0, Color(0, 0, 0, 255), "x\vy"w, 100);
    cache.measure(0, "\u0085z"w);
    assert(FakeEngine.texts == ["a\u2400b\n"w, "x\u240By"w, "\uFFFDz"w]);
}

@("SciterTextCache: a paragraph is laid out without a CR at its very end, a CR within it is seen")
unittest
{
    auto cache = testCache();
    scope (exit)
        cache.release();
    cache.paragraph(0, Color(0, 0, 0, 255), "a\rb\r\nc\r"w, 100);
    assert(FakeEngine.texts == ["a\u240Db\r\nc"w]);
}

@("SciterTextCache: no memory for the cleaned copy of a text: no layout is made or kept, the next ask makes it")
unittest
{
    import std.experimental.allocator : allocatorObject;
    import std.experimental.allocator.mallocator : Mallocator;

    static struct Failing // gives memory until told not to
    {
        bool fail;
        enum uint alignment = Mallocator.alignment;
        void[] allocate(size_t n) pure nothrow @nogc @trusted { return fail ? null : Mallocator.instance.allocate(n); }
        bool deallocate(void[] b) pure nothrow @nogc @trusted { return Mallocator.instance.deallocate(b); }
    }

    Failing failing;
    auto cache = testCache(allocatorObject(&failing));
    scope (exit)
        cache.release();
    failing.fail = true;
    cache.line(0, Color(0, 0, 0, 255), "a\0b"w);
    assert(cache.made == 0, "no text to make a layout of: none made");
    assert(cache.count == 0, "none kept");
    failing.fail = false;
    cache.line(0, Color(0, 0, 0, 255), "a\0b"w);
    assert(cache.made == 1 && cache.count == 1, "asked again, made and kept");
}

@("SciterTextCache: a word measured and then drawn is laid out once, in the style it is drawn in")
unittest
{
    import std.algorithm.searching : canFind;

    auto cache = testCache();
    scope (exit)
        cache.release();
    assert(cache.measure(0, "word"w) == 28);
    cache.line(0, testInk, "word"w);
    assert(cache.made == 1 && FakeEngine.texts == ["word"w], "laid out again to be drawn");
    assert(FakeEngine.all[0].style.canFind("white-space: nowrap"w) && FakeEngine.all[0].style.canFind("color: #212121"w));
}

@("SciterTextCache: a word drawn before it is measured is measured by the layout it was drawn by")
unittest
{
    auto cache = testCache();
    scope (exit)
        cache.release();
    cache.line(0, testInk, "word"w);
    assert(cache.measure(0, "word"w) == 28);
    assert(cache.made == 1);
}

@("SciterTextCache: a word is measured in the ink of the theme of the moment; a change of it drops nothing")
unittest
{
    Color ink = darkInk;
    auto cache = testCache(mallocAllocator(), () => ink);
    scope (exit)
        cache.release();
    cache.measure(0, "word"w);
    cache.line(0, darkInk, "word"w);
    assert(cache.made == 1, "measured in the ink of another theme");
    ink = testInk;
    cache.measure(0, "other"w);
    cache.line(0, testInk, "other"w);
    assert(cache.made == 2);
    cache.line(0, darkInk, "word"w);
    assert(cache.made == 2, "the layouts of the theme before went");
}

@("SciterTextCache: a word drawn in another color than the expected is laid out twice, not more")
unittest
{
    auto cache = testCache();
    scope (exit)
        cache.release();
    foreach (frame; 0 .. 3)
    {
        cache.measure(0, "word"w);
        cache.line(0, testRed, "word"w);
    }
    assert(cache.made == 2);
}

@("SciterTextCache: a text with a space, a tab or a line break is measured with its spaces and not kept")
unittest
{
    import std.algorithm.searching : canFind;

    foreach (text; [" "w, "a b"w, "a "w, "\t"w, "a\nb"w, "a\r"w])
    {
        auto cache = testCache();
        cache.measure(0, text);
        assert(FakeEngine.all.length == 1 && FakeEngine.all[0].style.canFind("white-space: pre;"w), "in the style that drops the spaces");
        assert(cache.made == 1 && cache.count == 0 && FakeEngine.alive == 0, "counted, not kept");
        cache.line(0, testInk, text);
        assert(cache.made == 2);
        cache.release();
    }
}

@("SciterTextCache: the words drawn every frame stay through a stream of words only measured, the kept stay within the limit")
unittest
{
    import std.conv : to;

    enum limit = 100, onScreen = 30;
    auto cache = testCache();
    scope (exit)
        cache.release();
    cache.limit = limit;
    size_t next;
    foreach (frame; 0 .. 40)
    {
        const before = cache.made;
        foreach (i; 0 .. onScreen)
            cache.line(0, testInk, "seen"w ~ i.to!wstring);
        assert(frame == 0 || cache.made == before, "a word of every frame laid out again");
        foreach (i; 0 .. 20)
            cache.measure(0, "passing"w ~ (next++).to!wstring);
        assert(cache.count <= limit);
    }
}

@("SciterTextCache: every layout is released once, those measured, drawn and let go for the limit, by setLook and by release")
unittest
{
    import std.conv : to;

    auto cache = testCache();
    cache.limit = 10;
    void use(size_t from)
    {
        foreach (i; from .. from + 35)
        {
            const word = i.to!wstring;
            cache.measure(0, word);
            cache.line(0, i % 3 ? testInk : testRed, word);
            cache.measure(0, word ~ " "w);
        }
        cache.lineHeight(); // the layouts the metrics are read off
    }

    use(0);
    cache.setLook(TextLook([FontSpec("serif"w, 12, false, false)], 0));
    assert(FakeEngine.alive == 0 && cache.count == 0, "kept past a change of the fonts");
    use(100);
    assert(FakeEngine.alive > 0);
    cache.release();
    assert(FakeEngine.alive == 0, "never released");
    assert(cache.made == FakeEngine.all.length, "every layout is counted");
}
