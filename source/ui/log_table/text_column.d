//! The column of the log table that shows text: a `TextCell` that knows the colors of the log (its palette, the ink of a selected row, the chips
//! behind the matches of a search) and draws its title, the sort mark over it (`SortMark`) and the heads of its groups by them. The measuring,
//! the lines and the hit tests are the text column's of `ptable_text`.
module ui.log_table.text_column;

import ptable.column : CellInput, DrawState, GroupInput, HeaderState;
import ptable.layout : ColumnDef;
import ptable.ports : Canvas, Color, FontId, LineStyle, Rect;
import ptable_text.columnstyle : Halign, alignedX, noColor;
import ptable_text.measurer : TextMeasurer;
import ptable_text.runs : lineMemo, xAt;
import ptable_text.textcell : TextCell;
import ptable_text.textstyle : TextStyle;
import ui.log_table.log_look : LogFont, LogLook, defaultLogLook, pick;
import ui.log_table.sort_mark : SortMark;

import std.algorithm.comparison : max, min;
import std.math : round;

version (unittest)
{
    import ptable.column : CellTexts, TableColumn, Unit;
    import ptable.memory : Arena;
    import ptable_text.measurer : FontMetrics;

    // a measurer that wraps by itself: two lines for any text
    final class Paragraphs : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * 10.0; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return 2; }
    }

    // glyphs of 7 and a line of 12 (ascent 9) in the font of the titles, of 6 and 14 in the others
    final class TitleMeasurer : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return font == LogFont.header ? FontMetrics(9, 3, 12) : FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * (font == LogFont.header ? 7.0 : 6.0); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    // a canvas that keeps what is filled and the texts drawn, with the place, the font and the color of the last one
    final class Placed : Canvas
    {
        Color[] fills;
        wstring[] texts;
        FontId font;
        double x = 0, baseline = 0;
        Color ink;

        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color)
        {
            texts ~= text.idup;
            this.font = font;
            this.x = x;
            this.baseline = baseline;
            ink = color;
        }

        void fillRect(Rect area, Color color) { fills ~= color; }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }
}

// The legs of the corner of a sort mark, in dips
private enum double sortCorner = 7;

/// A column of text in the colors of a look: its cells are broken into lines by the advances of the glyphs, or the measurer of the host wraps them
class TextColumn : TextCell
{
    protected LogLook look; /// the colors its style names and the fonts it is set in
    /// How the table is sorted by a column, by the id of the column, drawn over its title (`drawOverTitle`): whoever owns the marks answers,
    /// so a column made anew shows them too; null: none
    SortMark delegate(string columnId) sortMarkOf;

    /// `look` null: the default one; `measurer` null: a column of a test that measures nothing
    this(ColumnDef def, LogLook look = null, TextMeasurer measurer = null)
    {
        super(def, measurer);
        this.look = look !is null ? look : defaultLogLook();
    }

    protected override FontId defaultCellFont() const nothrow { return LogFont.payload; }

    protected override FontId defaultHeaderFont() const nothrow { return LogFont.header; }

    protected override FontId defaultGroupFont() const nothrow { return LogFont.header; }

    /// The title: the color behind it if the style gives one, then its text aligned by the style and centered in the height of the header,
    /// in the ink of the style
    override void drawHeader(Canvas canvas, Rect area, in HeaderState state)
    {
        const style = this.style.header;
        const palette = look.palette;
        if (style.back != noColor)
            canvas.fillRect(area, pick(palette, style.back, palette.header));
        const baseline = area.y + round((area.h - headerMetrics.lineHeight) / 2 + headerMetrics.ascent);
        canvas.drawText(headerFont, title, titleX(area), baseline, pick(palette, style.ink, palette.ink));
    }

    /// The sort mark (`sortMarkOf`) over the title: a corner, a right triangle of legs `sortCorner` in the top right corner of the part of
    /// the title seen (`view`), inside the header: it adds no width to the title. Nothing while the sort goes on (user, 2026-12-17)
    override void drawOverTitle(Canvas canvas, Rect area, Rect view)
    {
        const mark = sortMarkOf !is null ? sortMarkOf(def.id) : SortMark.none;
        if (mark != SortMark.sorted)
            return;
        const right = view.right, top = area.y;
        const double[6] corner = [right - sortCorner, top, right, top, right, top + sortCorner];
        canvas.fillPolygon(corner[], look.palette.headerSortMark);
    }

    /// The head of a group on the plate the painter drew: the color behind it if the style gives one, its text aligned by the style and centered
    /// in the plate, in the ink of the style or of the groups
    override void drawGroup(Canvas canvas, in GroupInput group, Rect area)
    {
        const style = this.style.group;
        const palette = look.palette;
        if (style.back != noColor)
            canvas.fillRect(area, pick(palette, style.back, palette.groupPlate));
        const font = groupFont;
        const width = style.halign == Halign.left || style.halign == Halign.inherit || measurer is null ? 0.0 : measurer.width(font, group.head);
        const x = alignedX(style.halign, area.x, area.w, width, style.left(sidePad), style.right(sidePad));
        const baseline = area.y + round((area.h - groupMetrics.lineHeight) / 2 + groupMetrics.ascent);
        canvas.drawText(font, group.head, x, baseline, pick(palette, style.ink, palette.groupInk));
    }

    /// The color behind the cell its style gives, none in a selected row (the row's own color shows)
    protected final void fillBack(Canvas canvas, ref const DrawState state)
    {
        const back = style.cell.back;
        if (back != noColor && !state.row.selected)
            canvas.fillRect(state.area, pick(look.palette, back, look.palette.row));
    }

    /// The ink of the text of a cell: the theme's where its text is selected (ux.md 29), else the style's (a selected row keeps it: the
    /// muted ink of an auxiliary cell stays muted), else the selected row's or the theme's
    protected final Color inkOf(ref const DrawState state) const
    {
        const palette = look.palette;
        if (state.hasSelection)
            return palette.ink;
        return pick(palette, style.cell.ink, state.row.selected ? palette.selectedInk : palette.ink);
    }

    /// The color of the look the style of a part of a text names; in a cell whose text is selected all of it is in the ink of the cell: the
    /// colors are pale on the selection (ux.md 29)
    protected override Color styleInk(TextStyle style, Color ink, ref const DrawState state) const
    {
        return state.hasSelection ? ink : pick(look.palette, style.color, ink);
    }

    /// The cell: the color behind it its style gives, then its text
    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        fillBack(canvas, state);
        drawText(canvas, cell, state, inkOf(state));
    }

    /// The text of the cell in `ink` (a paragraph in the theme's ink)
    protected final void drawText(Canvas canvas, ref const CellInput cell, ref const DrawState state, Color ink)
    {
        TextCell.drawText(canvas, cell, state, ink, look.palette.ink);
    }

    /// The back of the text the fragments mark (a search's matches): a rectangle in the color of the chip behind each part of each line it
    /// takes; the color of the chip (its number in `LogPalette.match`) is the fragment's `extra`. A paragraph the host wraps has no rectangles to give: none there.
    override void drawBack(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        if (paragraph || cell.fragments.length == 0 || cell.data is null || measurer is null)
            return;
        const chips = look.palette.match[];
        const lines = linesOf(cell, state.area, state.clip.right);
        const spot = spotOf(cell, state.area, state.clip, lines.length);
        const text = styledText(cell, lines);
        double width(const(wchar)[] piece, TextStyle style) { return pieceWidth(spot.font, piece, style); }
        foreach (fragment; cell.fragments)
        {
            const color = chips[fragment.extra.bits % chips.length];
            foreach (j; 0 .. max(1, lines.length)) // a cell that has no lines is one
            {
                const lineTop = spot.top + j * spot.line;
                if (lineTop + spot.line < state.clip.y)
                    continue;
                if (lineTop > state.clip.bottom)
                    break;
                const lineStart = lines.length ? lines[j].start : 0;
                const line = text[lineStart .. lines.length ? lines[j].end : text.length]; // all of it: the marks of the memo are of it
                size_t lineEnd = lineStart + line.length;
                while (lineEnd > lineStart && text.text[lineEnd - 1] == ' ')
                    lineEnd--;
                const start = max(lineStart, fragment.start), end = min(lineEnd, fragment.end);
                if (end <= start)
                    continue;
                // word by word, as the line is drawn (ptable_text/runs): a layout of the start of the line, up to a whole Payload, for each
                // match of each frame cost more than the frame (measured 2026-11-20)
                // from the last marks of the memo of the cell before the ends: a frame at the right end of a long line doesn't sum it all
                // a match right of the part seen is not walked up to
                auto memo = lineMemo(cell.memo, lineStart, line.length, spot.font);
                const bound = state.clip.right - spot.x;
                const x1 = spot.x + xAt(line, start - lineStart, &width, memo, bound);
                if (x1 > state.clip.right)
                    continue;
                const x2 = spot.x + xAt(line, end - lineStart, &width, memo, bound);
                canvas.fillRect(Rect(x1, lineTop, max(1.0, x2 - x1), spot.line), color);
            }
        }
    }
}

@("TextColumn: a flex cell is laid out in the lines of its width, or is one line cut at a hard break; the row is as high as its lines")
unittest
{
    import ptable.memory : mallocAllocator;
    import ptable.model : CellData, ItemKind;
    import ptable.painter : TableGeometry;
    import ptable.rowentry : Entry;
    import ptable.rowspec : RowSpec;
    import ptable.rowwrap : RowWrap;
    import ptable_text.testing : FakeMeasurer;

    foreach (wrap; [true, false])
    {
        auto text = new TextColumn(ColumnDef("t", "T", 24, true), null, new FakeMeasurer);
        text.style.wrap = wrap;
        auto number = new TextColumn(ColumnDef("n", "N"), null, new FakeMeasurer);
        foreach (column; [number, text])
        {
            column.style.cell.padLeft = column.style.cell.padRight = 3;
            column.style.cell.padTop = 2;
            column.style.cell.padBottom = 3;
            column.lookChanged();
        }
        TableColumn[] columns = [number, text];
        RowSpec spec;
        spec.columns = columns;
        spec.flexDef = 1;
        spec.flexWidth = 46; // four glyphs of 10 in a line
        TableGeometry geometry;
        spec.geometry = geometry;
        auto rows = new RowWrap(&spec);
        auto arena = Arena(mallocAllocator());
        Entry made;
        made.data.kind = ItemKind.real_;
        made.data.cells = [CellData("1"w), CellData("aaaabbbb cc\nd"w)];
        rows.wrap(made, arena);
        assert(made.height == (wrap ? 4 : 1) * 14 + 2 + 3, "the lines it wraps into or one line, the room of the style around them");
        arena.release();
    }
}

@("TextColumn: a payload that ends with a line break is as high as one that does not: the break ends its last line")
unittest
{
    import ptable.model : CellData;
    import ptable_text.testing : FakeMeasurer;

    auto column = new TextColumn(ColumnDef("t", "T", 24, true), null, new FakeMeasurer);
    column.lookChanged();
    Arena arena;
    const plain = CellData("aaaabbbb cc\nd"w), ended = CellData("aaaabbbb cc\nd\n"w), twice = CellData("aaaabbbb cc\nd\n\n"w);
    double heightOf(ref const CellData data)
    {
        const input = CellInput(0, 0, &data);
        return column.layout(input, 46, arena).height;
    }

    assert(heightOf(plain) == heightOf(ended), "the same lines");
    assert(heightOf(twice) == heightOf(plain) + 14, "a second break is an empty line");
}

@("TextColumn.draw: a line of text by its words and gaps, the lines of a wrapped cell only those on the screen, a paragraph")
unittest
{
    import ptable.model : CellData;
    import ptable.painter : CellContext;
    import ptable.ports : Color, FontId, Rect;

    // the colors by their roles, not their values: the theme may change them
    static string roleOf(Color color)
    {
        import std.conv : to;
        import ui.log_table.log_look : LogPalette;

        return color == LogPalette.init.error ? "error" : color == LogPalette.init.ink ? "ink" : color.r.to!string;
    }

    final class Noted : Canvas
    {
        string[] calls;

        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color)
        {
            import std.conv : to;
            import std.format : format;

            calls ~= format("%s@%s,%s:%s", text.to!string, x, baseline, roleOf(color));
        }

        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color)
        {
            import std.conv : to;
            import std.format : format;

            calls ~= format("paragraph %s@%s,%s w%s:%s", text.to!string, x, top, width, roleOf(color));
        }

        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }

        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    import ptable_text.columnstyle : Valign;
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : LogColor;

    auto def = ColumnDef("t", "T", 24, true);
    auto column = new TextColumn(def, null, new FakeMeasurer);
    column.style.cell.padLeft = 5;
    column.style.cell.padRight = 3;
    column.style.cell.padTop = 2;
    column.style.cell.valign = Valign.top; // the first line at 2, its baseline 11 under it (`FakeMeasurer`: a line of 14)
    column.style.cell.ink = LogColor.error; // the text in red, a paragraph in the theme's ink
    column.lookChanged();
    const data = CellData("ab cd ef "w);
    auto input = CellInput(0, 0, &data);
    DrawState state;
    state.area = Rect(0, 0, 100, 60);
    state.clip = state.area;
    auto canvas = new Noted;
    column.draw(canvas, input, state);
    assert(canvas.calls == ["ab@5,13:error", " @25,13:error", "cd@35,13:error", " @55,13:error", "ef@65,13:error", " @85,13:error"],
        "it fits: one line, a word and a gap after another at the widths of those before");
    canvas.calls = null;
    state.area = Rect(0, 0, 68, 60); // 68 - 5 - 3 = 60: six glyphs of 10 in a line
    state.clip = state.area;
    column.draw(canvas, input, state);
    assert(canvas.calls == ["ab@5,13:error", " @25,13:error", "cd@35,13:error", " @55,13:error", "ef@5,27:error", " @25,27:error"],
        "the second line starts again at the left");
    canvas.calls = null;
    state.clip = Rect(0, 0, 100, 10); // only the first line is on the screen: the second starts at 16
    column.draw(canvas, input, state);
    assert(canvas.calls == ["ab@5,13:error", " @25,13:error", "cd@35,13:error", " @55,13:error"]);
    canvas.calls = null;
    state.clip = Rect(40, 0, 20, 60); // only the second word of each line is seen
    column.draw(canvas, input, state);
    assert(canvas.calls == ["cd@35,13:error", " @55,13:error"], "a run out of the part seen is not drawn");
    canvas.calls = null;
    auto host = new Paragraphs;
    column = new TextColumn(def, null, host); // the host wraps: the column asks it when it lays a cell out
    column.style.cell.padLeft = 5;
    column.style.cell.padRight = 3;
    column.style.cell.padTop = 2;
    column.style.cell.valign = Valign.top;
    column.lookChanged();
    Arena arena;
    column.layout(input, 68, arena);
    column.draw(canvas, input, state);
    assert(canvas.calls.length == 1 && canvas.calls[0][0 .. 9] == "paragraph" && canvas.calls[0][$ - 4 .. $] == ":ink", "a paragraph is the host's");
}

@("TextColumn.drawBack: a rectangle in the chip's color behind each part of each line a fragment takes, none for a paragraph")
unittest
{
    import ptable.model : CellData, Extra, Fragment;
    import ptable.painter : CellContext;
    import ptable.ports : Color, FontId;
    import ptable_text.testing : FakeMeasurer;

    static final class Fills : Canvas
    {
        Rect[] areas;
        Color[] colors;
        void fillRect(Rect area, Color color) { areas ~= area; colors ~= color; }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    import ptable_text.columnstyle : Valign;
    import ui.log_table.log_look : LogLook, LogPalette, defaultLogLook;

    LogPalette palette;
    palette.match[1] = Color(20, 0, 0);
    palette.match[2] = Color(30, 0, 0);
    auto def = ColumnDef("t", "T", 24, true);
    auto column = new TextColumn(def, new LogLook(defaultLogLook().text, palette), new FakeMeasurer);
    column.style.cell.padLeft = 5;
    column.style.cell.padRight = 3;
    column.style.cell.padTop = 2;
    column.style.cell.valign = Valign.top;
    column.lookChanged();
    const data = CellData("ab cd ef gh"w); // lines "ab cd " (6) and "ef gh" (5), ten per glyph
    auto input = CellInput(0, 0, &data);
    input.fragments = [Fragment(3, 8, Extra(1)), Fragment(0, 2, Extra(18))]; // "cd ef" over the break, "ab" with a chip past the colors
    DrawState state;
    state.area = Rect(0, 0, 68, 40); // 68 - 5 - 3 = 60: six glyphs of 10 in a line
    state.clip = state.area;
    auto canvas = new Fills;
    column.drawBack(canvas, input, state);
    // "cd" (the space that ends the line is not covered) in line 0, "ef" in line 1, then "ab" in the chip 18 % 16 = 2
    assert(canvas.areas == [Rect(35, 2, 20, 14), Rect(5, 16, 20, 14), Rect(5, 2, 20, 14)], "the parts by lines");
    assert(canvas.colors == [Color(20, 0, 0), Color(20, 0, 0), Color(30, 0, 0)]);
    canvas.areas = null;
    state.clip = Rect(0, 0, 68, 10); // only the first line shows
    column.drawBack(canvas, input, state);
    assert(canvas.areas.length == 2 && canvas.areas[0].y == 2 && canvas.areas[1].y == 2);
    state.clip = state.area;
    input.fragments = [Fragment(3, 5, Extra(1))];
    canvas.areas = null;
    column.drawBack(canvas, input, state);
    assert(canvas.areas == [Rect(35, 2, 20, 14)]);
    auto wrapping = new TextColumn(def, new LogLook(defaultLogLook().text, palette), new Paragraphs);
    Arena arena;
    wrapping.layout(input, 68, arena);
    canvas.areas = null;
    wrapping.drawBack(canvas, input, state);
    assert(canvas.areas.length == 0, "no rectangles of a range in a paragraph");
}

@("TextColumn.drawBack: a match far into a long line is placed by the widths of the words before it, the start of the line is never measured")
unittest
{
    import std.array : replicate;
    import ptable.model : CellData, Extra, Fragment;
    import ptable.ports : Color, FontId;
    import ptable_text.measurer : FontMetrics;
    import ptable_text.runs : maxRun;
    import ui.log_table.log_look : defaultLogLook;

    static final class Counting : TextMeasurer
    {
        size_t longest; // the longest text measured
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text)
        {
            if (text.length > longest)
                longest = text.length;
            return text.length * 10.0;
        }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Fills : Canvas
    {
        Rect[] areas;
        void fillRect(Rect area, Color color) { areas ~= area; }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto measurer = new Counting;
    auto column = new TextColumn(ColumnDef("t", "T", 24, true), defaultLogLook(), measurer);
    column.style.wrap = false; // one line of all of it, as in a log table that does not wrap the Payload
    column.lookChanged();
    const data = CellData("word "w.replicate(12_000));
    auto input = CellInput(0, 0, &data);
    input.fragments = [Fragment(59_000, 59_004, Extra(1)), Fragment(0, 1, Extra(1))];
    DrawState state;
    state.area = Rect(0, 0, 600_100, 20); // all of the line seen
    state.clip = state.area;
    auto canvas = new Fills;
    column.drawBack(canvas, input, state);
    assert(canvas.areas.length == 2 && canvas.areas[0].w == 40);
    assert(canvas.areas[0].x - canvas.areas[1].x == 590_000, "59 000 units of 10 after the start of the text");
    assert(measurer.longest <= maxRun, "words are measured, never the start of the line");
}

@("TextColumn: with the memo of its cell, a frame at the right end of a long line measures the runs seen and a few before each place")
unittest
{
    import std.array : replicate;
    import ptable.cellmemo : CellMemo, MemoRef;
    import ptable.memory : mallocAllocator;
    import ptable.model : CellData, Extra, Fragment;
    import ptable.ports : Color, FontId;
    import ptable_text.measurer : FontMetrics;
    import ptable_text.runs : markEvery;
    import ui.log_table.log_look : defaultLogLook;

    static final class Counting : TextMeasurer
    {
        size_t asked;
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { ++asked; return text.length * 10.0; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Nothing : Canvas
    {
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto measurer = new Counting;
    auto column = new TextColumn(ColumnDef("t", "T", 24, true), defaultLogLook(), measurer);
    column.style.wrap = false;
    column.lookChanged();
    const data = CellData("word "w.replicate(12_000)); // 60 000 units, 600 000 wide
    auto memo = CellMemo(mallocAllocator());
    auto input = CellInput(0, 0, &data);
    input.fragments = [Fragment(59_000, 59_004, Extra(1)), Fragment(59_500, 59_507, Extra(1))];
    input.memo = MemoRef(&memo);
    DrawState state;
    state.area = Rect(-599_000, 0, 600_100, 20); // scrolled to the right end
    state.clip = Rect(0, 0, 1000, 20);
    auto canvas = new Nothing;
    column.drawBack(canvas, input, state);
    column.draw(canvas, input, state);
    measurer.asked = 0;
    column.drawBack(canvas, input, state);
    column.draw(canvas, input, state);
    assert(measurer.asked <= 4 * (markEvery + 1) + markEvery + 25, "a frame summed the line from its start");
}

@("TextColumn.drawBack: a match right of the part seen draws nothing and doesn't walk the line up to it")
unittest
{
    import std.array : replicate;
    import ptable.model : CellData, Extra, Fragment;
    import ptable.ports : Color, FontId;
    import ptable_text.measurer : FontMetrics;
    import ui.log_table.log_look : defaultLogLook;

    static final class Counting : TextMeasurer
    {
        size_t asked;
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { ++asked; return text.length * 10.0; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Fills : Canvas
    {
        size_t fills;
        void fillRect(Rect area, Color color) { ++fills; }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto measurer = new Counting;
    auto column = new TextColumn(ColumnDef("t", "T", 24, true), defaultLogLook(), measurer);
    column.style.wrap = false;
    column.lookChanged();
    const data = CellData("word "w.replicate(12_000));
    auto input = CellInput(0, 0, &data);
    input.fragments = [Fragment(59_000, 59_004, Extra(1))];
    DrawState state;
    state.area = Rect(0, 0, 600_100, 20); // the start of the line seen
    state.clip = Rect(0, 0, 1000, 20);
    auto canvas = new Fills;
    column.drawBack(canvas, input, state);
    assert(canvas.fills == 0, "a match out of sight drawn");
    assert(measurer.asked <= 60, "the line walked up to a match out of sight");
}

@("TextColumn: a double click takes the word at the caret, a triple one the whole text; the text cut for the clipboard is what the table did itself")
unittest
{
    import ptable.model : CellData;

    auto column = new TextColumn(ColumnDef("t", "T"));
    auto plain = new TableColumn(ColumnDef("p", "P")); // the table's own rules of the clipboard
    const data = CellData("two words, here"w);
    const cell = CellInput(0, 0, &data);
    assert(column.expand(cell, 0, Unit.word) == [0, 3] && column.expand(cell, 2, Unit.word) == [0, 3]);
    assert(column.expand(cell, 4, Unit.word) == [4, 9], "the caret before a word: that word");
    assert(column.expand(cell, 3, Unit.word) == [3, 4], "before a space: the space");
    assert(column.expand(cell, 15, Unit.word) == [11, 15], "at the end: the last word");
    assert(column.expand(cell, 4, Unit.cell) == [0, 15]);
    const empty = CellInput.init;
    assert(column.expand(empty, 0, Unit.word) == [0, 0], "no text: nothing");
    const texts = CellTexts("2026/11/18 12:34"w, "12:34"w);
    foreach (inFull; [false, true])
    {
        assert(column.copyCell(texts, inFull) == plain.copyCell(texts, inFull));
        foreach (range; [[0, 5], [0, 4], [1, 3], [2, 2]])
            assert(column.copyPart(texts, range[0], range[1], inFull) == plain.copyPart(texts, range[0], range[1], inFull));
    }
    assert(column.copyPart(texts, 0, 5, true) == texts.full && column.copyPart(texts, 0, 5, false) == "12:34"w, "a cell selected whole is full");
}


@("TextColumn.measure: a cell is a line of its font and the room above and under it high, as wide as its text and paddings: what the table measured itself")
unittest
{
    import ptable_text.columnstyle : Halign;
    import ptable.model : CellData;
    import ptable.ports : FontId;
    import ptable_text.measurer : FontMetrics;
    import ui.log_table.log_look : LogFont, defaultLogLook;

    static final class Ruler : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, font == LogFont.aux ? 12 : 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * (font == LogFont.aux ? 5.0 : 6.0); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    auto measurer = new Ruler;
    const data = CellData("12345"w);
    foreach (halign; [Halign.left, Halign.right, Halign.center])
        foreach (font; [cast(FontId) LogFont.level, cast(FontId) LogFont.aux])
        {
            auto def = ColumnDef("n", "N");
            auto column = new TextColumn(def, defaultLogLook(), measurer);
            column.style.cell.halign = halign;
            column.style.cell.font = font;
            column.style.cell.padLeft = 5;
            column.lookChanged();
            const cell = CellInput(0, 0, &data);
            const measured = column.measure(cell, 100, true);
            assert(measured.maxWidth == 5 + 5 * (font == LogFont.aux ? 5.0 : 6.0) + TextCell.sidePad,
                "the text and the paddings: what the table measured");
            assert(measured.minWidth == measured.maxWidth, "one line: it does not break");
            assert(measured.height == (font == LogFont.aux ? 12 : 14) + 2 * TextCell.linePad, "a line and the room above and under it");
        }
    auto column = new TextColumn(ColumnDef("n", "N"), defaultLogLook(), measurer);
    column.style.cell.padTop = 4;
    column.lookChanged();
    const cell = CellInput(0, 0, &data);
    assert(column.measure(cell, 100, true).height == 14 + 4 + TextCell.linePad, "the room above is the style's");
    assert(column.measure(cell, 100, false).maxWidth == 0, "no widths asked: none measured");
}

@("TextColumn.measure: the least width of the column is that of its text, the paddings come on top, in a cell and in the title alike")
unittest
{
    import ptable.model : CellData;
    import ptable.ports : FontId;
    import ptable_text.measurer : FontMetrics;
    import ui.log_table.log_look : LogFont, defaultLogLook;

    static final class Ruler : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * (font == LogFont.header ? 7.0 : 6.0); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    auto column = new TextColumn(ColumnDef("time", "Time", 60), defaultLogLook(), new Ruler);
    column.style.cell.padLeft = column.style.header.padLeft = 5;
    column.lookChanged();
    const short_ = CellData("12345"w), long_ = CellData("123456789012345"w);
    const shortCell = CellInput(0, 0, &short_), longCell = CellInput(0, 0, &long_);
    assert(column.measure(shortCell, 100, true).maxWidth == 5 + 60 + TextCell.sidePad, "a short text: the least width and the paddings");
    assert(column.measure(longCell, 100, true).maxWidth == 5 + 15 * 6.0 + TextCell.sidePad, "a longer text than the least width: the text");
    assert(column.measureHeader().maxWidth == 5 + 60 + TextCell.sidePad, "a short title: the least width and the paddings of the header");
}

@("TextColumn.leastWidth: the least width of the content and the wider paddings of a cell and of the title")
unittest
{
    import ui.log_table.log_look : defaultLogLook;

    auto column = new TextColumn(ColumnDef("time", "Time", 60), defaultLogLook(), null);
    column.style.cell.padLeft = 5;
    column.style.header.padLeft = 8;
    column.lookChanged();
    assert(column.leastWidth == 8 + 60 + TextCell.sidePad, "the paddings of the title are wider: 8 left and the column's own right");
}

@("TextColumn: a title is placed by the header style of the column, centered in its height, and measures its text and paddings")
unittest
{
    import ptable_text.columnstyle : Halign;
    import ui.log_table.log_look : LogColor;
    import std.math : abs;

    auto measurer = new TitleMeasurer;
    auto look = defaultLogLook();
    const area = Rect(40, 0, 90, 24);
    const width = measurer.width(LogFont.header, "Time"w);
    const line = measurer.metrics(LogFont.header);
    HeaderState none;
    foreach (halign; [Halign.inherit, Halign.center, Halign.right])
    {
        auto column = new TextColumn(ColumnDef("time", "Time"), look, measurer);
        column.style.header.halign = halign;
        column.style.header.padLeft = 5;
        column.style.header.padRight = 7;
        column.lookChanged();
        auto canvas = new Placed;
        column.drawHeader(canvas, area, none);
        if (halign == Halign.inherit)
            assert(canvas.x == area.x + 5, "at the left, its padding in");
        else if (halign == Halign.center)
            assert(abs(canvas.x + width / 2 - (area.x + area.w / 2)) <= 1, "in the middle");
        else
            assert(canvas.x + width == area.right - 7, "at the right, its padding in");
        const middle = canvas.baseline - line.ascent + line.lineHeight / 2; // of the line of the title
        assert(abs(middle - (area.y + area.h / 2)) <= 1, "centered in the height of the header");
        assert(canvas.texts == ["Time"w] && canvas.font == LogFont.header && canvas.ink == look.palette.ink && canvas.fills.length == 0);
        const measured = column.measureHeader();
        assert(measured.maxWidth == 5 + width + 7, "the title in its font and its paddings");
        assert(measured.height == line.lineHeight + 2 * TextCell.titlePad, "the line of the title and the room of the header");
    }
    auto column = new TextColumn(ColumnDef("time", "Time"), look, measurer);
    column.style.header.back = LogColor.found;
    column.style.header.ink = LogColor.error;
    column.lookChanged();
    auto canvas = new Placed;
    column.drawHeader(canvas, area, none);
    assert(canvas.fills == [look.palette.found] && canvas.ink == look.palette.error, "the back and the ink of the style");
}

@("TextColumn.drawOverTitle: the sort mark is a corner at the top right of the title's part seen, inside it; nothing while sorting, nothing unmarked")
unittest
{
    static final class Marks : Canvas
    {
        Color mark;
        double[][] polygons;
        bool foreign; /// something drawn but a polygon in the color of the marks
        void fillRect(Rect area, Color color) { foreign = true; }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { foreign = true; }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) { foreign = true; }
        void fillPolygon(const(double)[] xy, Color color)
        {
            polygons ~= xy.dup;
            foreign |= color != mark;
        }
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) { foreign = true; }
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { foreign = true; }
    }

    auto look = defaultLogLook();
    auto column = new TextColumn(ColumnDef("index", "Index"), look);
    const area = Rect(40, 10, 90, 21);
    Marks draw(SortMark mark, Rect view = area)
    {
        auto canvas = new Marks;
        canvas.mark = look.palette.headerSortMark;
        column.sortMarkOf = (string id) => id == "index" ? mark : SortMark.none;
        column.drawOverTitle(canvas, area, view);
        return canvas;
    }

    auto none = draw(SortMark.none);
    assert(none.polygons.length == 0 && !none.foreign, "an unmarked title: nothing");

    auto sorted = draw(SortMark.sorted);
    assert(sorted.polygons.length == 1 && sorted.polygons[0].length == 6 && !sorted.foreign, "one triangle in the color of the marks");
    const t = sorted.polygons[0];
    assert(t[0] < area.right && t[1] == area.y, "its left corner on the top edge");
    assert(t[2] == area.right && t[3] == area.y, "the corner of the title its right angle");
    assert(t[4] == area.right && t[5] > area.y && t[5] < area.bottom, "its lower corner on the right edge, inside the header");
    assert(area.right - t[0] == t[5] - area.y, "its legs equal");

    auto sorting = draw(SortMark.sorting);
    assert(sorting.polygons.length == 0 && !sorting.foreign, "while sorting: nothing");

    const seen = Rect(60, area.y, 30, area.h); // the title scrolled sideways: its left part seen
    assert(draw(SortMark.sorted, seen).polygons[0][2] == seen.right, "at the right of the part seen");

    column.sortMarkOf = null;
    auto nobody = new Marks;
    column.drawOverTitle(nobody, area, area);
    assert(nobody.polygons.length == 0, "no marks given: nothing");
}

@("TextColumn: the head of a group is placed by the group style of the column, centered in its plate, in the ink of the groups, and measures its text and paddings")
unittest
{
    import ptable_text.columnstyle : Halign;
    import ui.log_table.log_look : LogColor;
    import std.math : abs;

    auto measurer = new TitleMeasurer;
    auto look = defaultLogLook();
    const plate = Rect(40, 60, 90, 24);
    const head = GroupInput("2026/11/18"w);
    const width = measurer.width(LogFont.header, head.head);
    const line = measurer.metrics(LogFont.header);
    foreach (halign; [Halign.inherit, Halign.center, Halign.right])
    {
        auto column = new TextColumn(ColumnDef("time", "Time"), look, measurer);
        column.style.group.halign = halign;
        column.style.group.padLeft = 5;
        column.style.group.padRight = 7;
        column.lookChanged();
        auto canvas = new Placed;
        column.drawGroup(canvas, head, plate);
        if (halign == Halign.inherit)
            assert(canvas.x == plate.x + 5, "at the left, its padding in");
        else if (halign == Halign.center)
            assert(abs(canvas.x + width / 2 - (plate.x + plate.w / 2)) <= 1, "in the middle");
        else
            assert(canvas.x + width == plate.right - 7, "at the right, its padding in");
        const middle = canvas.baseline - line.ascent + line.lineHeight / 2; // of the line of the head
        assert(abs(middle - (plate.y + plate.h / 2)) <= 1, "centered in the plate");
        assert(canvas.texts == ["2026/11/18"w] && canvas.font == LogFont.header && canvas.ink == look.palette.groupInk
            && canvas.fills.length == 0);
        const measured = column.measureGroup(head);
        assert(measured.maxWidth == 5 + width + 7, "the head in its font and its paddings: what a head grew its column to");
        assert(measured.height == line.lineHeight + 2 * TextCell.titlePad, "as high as a title of its font");
    }
    auto column = new TextColumn(ColumnDef("time", "Time"), look, measurer);
    column.style.group.back = LogColor.found;
    column.style.group.ink = LogColor.error;
    column.lookChanged();
    auto canvas = new Placed;
    column.drawGroup(canvas, head, plate);
    assert(canvas.fills == [look.palette.found] && canvas.ink == look.palette.error, "the back and the ink of the style");
}

@("TextColumn: in a text of many styles what is drawn, the ground of a match, a selection and a click stand in the same places, on every line, and no line goes past its cell")
unittest
{
    import ptable.memory : Buffer;
    import ptable.model : CellData, Extra, Fragment;
    import ptable_text.textstyle : Emphasis, StyleParser, StyleSpan;
    import std.math : ceil;

    static final class Digits : StyleParser // the digits are bold
    {
        bool parse(const(wchar)[] whole, size_t upTo, ref Buffer!StyleSpan spans) const nothrow
        {
            const text = whole[0 .. upTo];
            foreach (i, c; text)
            {
                const bold = c >= '0' && c <= '9';
                if (i + 1 < text.length && bold == (text[i + 1] >= '0' && text[i + 1] <= '9'))
                    continue;
                if (!spans.put(StyleSpan(cast(uint) i + 1, bold ? TextStyle(1, Emphasis.bold) : TextStyle.init)))
                    return false;
            }
            return true;
        }
    }

    enum FontId boldFont = 100;
    static final class Uneven : TextMeasurer // a bold glyph is wider; the width of a piece is rounded up, as Sciter does
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return ceil(text.length * (font == boldFont ? 8.3 : 6.25)); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Styled : TextColumn
    {
        private Digits _parser;
        this(TextMeasurer measurer)
        {
            super(ColumnDef("t", "T", 24, true), null, measurer);
            _parser = new Digits;
        }
        protected override const(StyleParser) parserOf(ref const CellInput cell) const { return _parser; }
        protected override FontId faceOf(FontId font, TextStyle style) const nothrow { return style.has(Emphasis.bold) ? boldFont : font; }
    }

    static struct Piece
    {
        size_t start, end;
        FontId font;
        double x, baseline;
    }

    static final class Pieces : Canvas
    {
        Piece[] pieces;
        Rect[] fills;
        size_t at;
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color)
        {
            pieces ~= Piece(at, at + text.length, font, x, baseline);
            at += text.length;
        }
        void fillRect(Rect area, Color color) { fills ~= area; }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) {}
    }

    auto measurer = new Uneven;
    const data = CellData(`id=42 {"size":1024,"list":[1,22,333],"x9":"7z"} took 15ms of 2000 a0b1c2`w);
    foreach (wrap; [true, false])
        foreach (width; [60.0, 97, 150, 333, 2000])
        {
            auto column = new Styled(measurer);
            column.style.wrap = wrap;
            column.lookChanged();
            auto cell = CellInput(0, 0, &data);
            Arena arena;
            DrawState state;
            state.area = state.clip = Rect(10, 20, width, 400);
            if (wrap)
                state.area.h = state.clip.h = column.layout(cell, width, arena).height;
            else
                state.area.w = state.clip.w = max(width, column.measure(cell, 0, true).maxWidth);
            auto canvas = new Pieces;
            column.draw(canvas, cell, state);
            assert(canvas.at == data.text.length, "all of the text is drawn");
            foreach (piece; canvas.pieces)
            {
                const text = data.text[piece.start .. piece.end];
                assert((piece.font == boldFont) == (text[0] >= '0' && text[0] <= '9'), "drawn in the font of its style");
                if (text[0] == ' ')
                    continue; // the one that ends a line may stick out, and has no ground
                const w = measurer.width(piece.font, text);
                assert(piece.x + w <= state.area.right - TextCell.sidePad, "a line past the cell");

                cell.fragments = [Fragment(cast(uint) piece.start, cast(uint) piece.end, Extra(1))];
                canvas.fills = null;
                column.drawBack(canvas, cell, state);
                assert(canvas.fills.length == 1 && canvas.fills[0].x == piece.x && canvas.fills[0].w == w, "the ground of a match");

                Rect[] selected;
                column.rects(cell, state.area, state.clip, piece.start, piece.end, (Rect r) { selected ~= r; });
                assert(selected.length == 1 && selected[0].x == round(piece.x) && selected[0].w == round(w), "the selection");
                assert(selected[0].y == canvas.fills[0].y);

                const y = piece.baseline - 1;
                assert(column.hitTest(cell, state.area, state.clip, piece.x + 0.5, y) == piece.start, "a click on its start");
                assert(column.hitTest(cell, state.area, state.clip, piece.x + w / 2 - 0.1, y) - piece.start == text.length / 2, "a click in its middle");
            }
        }
}
