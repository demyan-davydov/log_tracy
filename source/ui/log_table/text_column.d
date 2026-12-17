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
import ui.log_table.log_look : LogFont, LogLook, defaultLogLook, pick;
import ui.log_table.sort_mark : SortMark;

import std.algorithm.comparison : max, min;
import std.math : round;

version (unittest)
{
    import ptable.column : TableColumn, Unit;
    import ptable.memory : Arena;
    import ptable_text.measurer : FontMetrics;

    // a measurer that wraps by itself: two lines for any text
    final class Paragraphs : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * 10.0; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return 2; }
    }
}

// The circle of a sort mark: its radius, and how far above the bottom edge of the title its center stands
private enum double sortMarkRadius = 3, sortMarkLift = 1;

/// How far a sort mark reaches under the header, in whole dips: the circle with its outline (half of its 1 dip outside the radius); what
/// the table paints again under the header when a mark changes (`Table.updateHeader`)
enum double sortMarkReach = sortMarkRadius - sortMarkLift + 1;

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

    /// The sort mark (`sortMarkOf`) over the title: a circle in the middle of the bottom edge of the part of the title seen (`view`; its
    /// center `sortMarkLift` above the edge), its lower part over the rows, no further than `sortMarkReach`; while the sort goes on an
    /// ellipsis there instead, three squares above the edge
    override void drawOverTitle(Canvas canvas, Rect area, Rect view)
    {
        enum double dot = 2, gap = 2;
        const mark = sortMarkOf !is null ? sortMarkOf(def.id) : SortMark.none;
        if (mark == SortMark.none)
            return;
        const color = look.palette.headerSortMark;
        const x = round(view.x + view.w / 2);
        if (mark == SortMark.sorting)
        {
            const left = x - (3 * dot + 2 * gap) / 2;
            foreach (i; 0 .. 3)
                canvas.fillRect(Rect(left + i * (dot + gap), area.bottom - 1 - dot, dot, dot), color);
        }
        else
            canvas.fillCircle(x, area.bottom - sortMarkLift, sortMarkRadius, color, color);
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
        const text = cell.data.text;
        const lines = linesOf(cell, state.area.w);
        const spot = spotOf(cell, state.area, state.clip, lines.length);
        double width(const(wchar)[] piece) { return measurer.width(spot.font, piece); }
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
                size_t lineEnd = lines.length ? lines[j].end : text.length;
                while (lineEnd > lineStart && text[lineEnd - 1] == ' ')
                    lineEnd--;
                const start = max(lineStart, fragment.start), end = min(lineEnd, fragment.end);
                if (end <= start)
                    continue;
                // word by word, as the line is drawn (ptable_text/runs): a layout of the start of the line, up to a whole Payload, for each
                // match of each frame cost more than the frame (measured 2026-11-20)
                // from the last marks of the memo of the cell before the ends: a frame at the right end of a long line doesn't sum it all
                // a match right of the part seen is not walked up to
                const line = text[lineStart .. lineEnd];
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
        TableColumn[] columns = [new TextColumn(ColumnDef("n", "N"), null, new FakeMeasurer), text];
        foreach (column; columns)
            column.lookChanged();
        RowSpec spec;
        spec.columns = columns;
        spec.flexDef = 1;
        spec.flexWidth = 47; // four glyphs of 10 in a line, a dip for the rounding of their run (ptable_text/wrap)
        TableGeometry geometry;
        spec.geometry = geometry;
        auto rows = new RowWrap(&spec);
        auto arena = Arena(mallocAllocator());
        Entry made;
        made.data.kind = ItemKind.real_;
        made.data.cells = [CellData("1"w), CellData("aaaabbbb cc\nd"w)];
        rows.wrap(made, arena);
        assert(made.height == (wrap ? 4 : 1) * 14 + 2, "the lines it wraps into or one line, the room around them");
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
    const full = "2026/11/18 12:34"w;
    foreach (inFull; [false, true])
    {
        assert(column.copyCell(full, 11, inFull) == plain.copyCell(full, 11, inFull));
        foreach (range; [[0, 5], [0, 4], [1, 3], [2, 2]])
            assert(column.copyPart(full, 11, range[0], range[1], inFull) == plain.copyPart(full, 11, range[0], range[1], inFull));
    }
    assert(column.copyPart(full, 11, 0, 5, true) == full && column.copyPart(full, 11, 0, 5, false) == "12:34"w, "a cell selected whole is full");
}


@("TextColumn.measure: a cell is a line of its font and the room above and under it high, as wide as its text and paddings: what the table measured itself")
unittest
{
    import ptable_text.columnstyle : Halign;
    import ptable.model : CellData;
    import ptable.painter : CellContext;
    import ptable.ports : FontId;
    import ptable_text.measurer : FontMetrics;
    import ui.log_table.log_look : LogFont, defaultLogLook;
    import ui.log_table.painter : LogPainter;

    static final class Ruler : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, font == LogFont.aux ? 12 : 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * (font == LogFont.aux ? 5.0 : 6.0); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    auto measurer = new Ruler;
    auto painter = new LogPainter;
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
            assert(measured.maxWidth == 5 + 5 * (font == LogFont.aux ? 5.0 : 6.0) + 3, "the text and the paddings: what the table measured");
            assert(measured.minWidth == measured.maxWidth, "one line: it does not break");
            assert(measured.height == (font == LogFont.aux ? 12 : 14) + 2, "a line and the room of 1 above and under it");
        }
    auto column = new TextColumn(ColumnDef("n", "N"), defaultLogLook(), measurer);
    column.style.cell.padTop = 4;
    column.lookChanged();
    const cell = CellInput(0, 0, &data);
    assert(column.measure(cell, 100, true).height == 14 + 4 + 1, "the room above is the style's");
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
    assert(column.measure(shortCell, 100, true).maxWidth == 5 + 60 + 3, "a short text: the least width and the paddings");
    assert(column.measure(longCell, 100, true).maxWidth == 5 + 15 * 6.0 + 3, "a longer text than the least width: the text");
    assert(column.measureHeader().maxWidth == 5 + 60 + 3, "a short title: the least width and the paddings of the header");
}

@("TextColumn.leastWidth: the least width of the content and the wider paddings of a cell and of the title")
unittest
{
    import ui.log_table.log_look : defaultLogLook;

    auto column = new TextColumn(ColumnDef("time", "Time", 60), defaultLogLook(), null);
    column.style.cell.padLeft = 5;
    column.style.header.padLeft = 8;
    column.lookChanged();
    assert(column.leastWidth == 8 + 60 + 3, "the paddings of the title are wider: 8 left and the 3 of the table right");
}

@("TextColumn: a title stands where the painter and the table placed it, by the header style of the column, and measures what they measured")
unittest
{
    import ptable.column : HeaderState;
    import ptable_text.columnstyle : Halign, alignedX;
    import ptable.model : CellData;
    import ptable.painter : CellContext;
    import ptable.ports : Color, FontId;
    import ptable_text.measurer : FontMetrics;
    import ui.log_table.log_look : LogColor, LogFont, defaultLogLook;
    import ui.log_table.painter : LogPainter;
    import std.format : format;

    static final class Ruler : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return font == LogFont.header ? FontMetrics(9, 3, 12) : FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * (font == LogFont.header ? 7.0 : 6.0); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Noted : Canvas
    {
        string[] calls;
        void fillRect(Rect area, Color color) { calls ~= format("fill %s", color); }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color)
        {
            calls ~= format("%s f%s %s,%s %s", text, font, x, baseline, color);
        }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto measurer = new Ruler;
    auto look = defaultLogLook();
    const palette = look.palette;
    Color ink = palette.ink, found = palette.found, error = palette.error; // mutable copies: they format without "const"
    const area = Rect(40, 0, 90, 24);
    HeaderState none;
    foreach (halign; [Halign.inherit, Halign.center, Halign.right])
    {
        auto def = ColumnDef("time", "Time");
        auto column = new TextColumn(def, look, measurer);
        column.style.header.halign = halign;
        column.style.header.padLeft = 5;
        column.lookChanged();
        auto canvas = new Noted;
        column.drawHeader(canvas, area, none);
        const x = alignedX(halign, area.x, area.w, 4 * 7.0, 5, 3); // the painter's `textX` in the header font
        const baseline = round((area.h - 12) / 2.0 + 9); // centered by the font of the title
        assert(canvas.calls == [format("Time f%s %s,%s %s", cast(FontId) LogFont.header, x, baseline, ink)], canvas.calls[0]);
        const measured = column.measureHeader();
        assert(measured.maxWidth == 5 + 4 * 7.0 + 3, "the title in the header font and its paddings: what the table measured");
        assert(measured.height == 12 + 2 * (1 + 2), "the line of the title and the room of the header: what the table made of the fonts");
    }
    auto def = ColumnDef("time", "Time");
    auto column = new TextColumn(def, look, measurer);
    column.style.header.back = LogColor.found;
    column.style.header.ink = LogColor.error;
    column.lookChanged();
    auto canvas = new Noted;
    column.drawHeader(canvas, area, none);
    assert(canvas.calls.length == 2 && canvas.calls[0] == format("fill %s", found) && canvas.calls[1][$ - format("%s", error).length .. $]
        == format("%s", error), "the back and the ink of the style");
}

@("TextColumn.drawOverTitle: the sort mark is a circle on the middle of the bottom edge of the title's part seen, reaching no further than sortMarkReach; an ellipsis while sorting; none unmarked")
unittest
{
    static final class Marks : Canvas
    {
        Color mark;
        Rect[] squares;
        double[3][] circles; /// the center and the radius
        bool foreign; /// something drawn not in the color of the marks
        void fillRect(Rect area, Color color) { squares ~= area; foreign |= color != mark; }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { foreign = true; }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) { foreign = true; }
        void fillCircle(double cx, double cy, double radius, Color fill, Color line)
        {
            circles ~= [cx, cy, radius];
            foreign |= fill != mark || line != mark;
        }
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { foreign = true; }
    }

    auto look = defaultLogLook();
    auto column = new TextColumn(ColumnDef("index", "Index"), look);
    const area = Rect(40, 10, 90, 21);
    const middle = area.x + area.w / 2;
    Marks draw(SortMark mark, Rect view = area)
    {
        auto canvas = new Marks;
        canvas.mark = look.palette.headerSortMark;
        column.sortMarkOf = (string id) => id == "index" ? mark : SortMark.none;
        column.drawOverTitle(canvas, area, view);
        return canvas;
    }

    auto none = draw(SortMark.none);
    assert(none.squares.length == 0 && none.circles.length == 0, "an unmarked title: nothing");

    auto sorted = draw(SortMark.sorted);
    assert(sorted.squares.length == 0 && sorted.circles.length == 1 && !sorted.foreign, "one circle in the color of the marks");
    const c = sorted.circles[0];
    assert(c[0] == middle && c[1] <= area.bottom && c[1] > area.bottom - c[2], "in the middle, on the bottom edge: part of it over the rows");
    assert(c[1] + c[2] + 0.5 <= area.bottom + sortMarkReach, "no further under the header than it says");

    auto sorting = draw(SortMark.sorting);
    assert(sorting.circles.length == 0 && sorting.squares.length == 3 && !sorting.foreign, "an ellipsis of three squares");
    foreach (square; sorting.squares)
        assert(square.y > area.y + area.h / 2 && square.bottom <= area.bottom, "in the lower part of the title");
    assert(sorting.squares[0].x + sorting.squares[2].right == 2 * middle, "in the middle");

    const seen = Rect(100, area.y, 30, area.h); // the title scrolled sideways: its right part seen
    assert(draw(SortMark.sorted, seen).circles[0][0] == seen.x + seen.w / 2, "in the middle of the part seen");

    column.sortMarkOf = null;
    auto nobody = new Marks;
    column.drawOverTitle(nobody, area, area);
    assert(nobody.squares.length == 0 && nobody.circles.length == 0, "no marks given: nothing");
}

@("TextColumn: the head of a group stands where the table placed it, by the group style of the column, in the ink of the groups, and measures what the table measured")
unittest
{
    import ptable.column : GroupInput;
    import ptable_text.columnstyle : Halign, alignedX;
    import ptable.ports : Color, FontId;
    import ptable_text.measurer : FontMetrics;
    import ui.log_table.log_look : LogColor, LogFont, defaultLogLook;
    import std.format : format;

    static final class Ruler : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return font == LogFont.header ? FontMetrics(9, 3, 12) : FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * (font == LogFont.header ? 7.0 : 6.0); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Noted : Canvas
    {
        string[] calls;
        void fillRect(Rect area, Color color) { calls ~= format("fill %s", color); }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color)
        {
            calls ~= format("%s f%s %s,%s %s", text, font, x, baseline, color);
        }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto measurer = new Ruler;
    auto look = defaultLogLook();
    Color ink = look.palette.groupInk, error = look.palette.error, found = look.palette.found; // mutable: they format without "const"
    const plate = Rect(40, 60, 90, 24);
    const head = GroupInput("2026/11/18"w);
    foreach (halign; [Halign.inherit, Halign.center, Halign.right])
    {
        auto def = ColumnDef("time", "Time");
        auto column = new TextColumn(def, look, measurer);
        column.style.group.halign = halign;
        column.lookChanged();
        auto canvas = new Noted;
        column.drawGroup(canvas, head, plate);
        const x = alignedX(halign, plate.x, plate.w, 10 * 7.0, 3, 3); // the table's `groupTextX`, in the header font
        const baseline = plate.y + round((plate.h - 12) / 2.0 + 9); // centered by the font of the head
        assert(canvas.calls == [format("2026/11/18 f%s %s,%s %s", cast(FontId) LogFont.header, x, baseline, ink)], canvas.calls[0]);
        const measured = column.measureGroup(head);
        assert(measured.maxWidth == 10 * 7.0 + 2 * 3, "the head in the header font and the paddings of the table: what a head grew its column to");
        assert(measured.height == 12 + 2 * (1 + 2), "as high as a title of its font");
    }
    auto def = ColumnDef("time", "Time");
    auto column = new TextColumn(def, look, measurer);
    column.style.group.back = LogColor.found;
    column.style.group.ink = LogColor.error;
    column.lookChanged();
    auto canvas = new Noted;
    column.drawGroup(canvas, head, plate);
    assert(canvas.calls.length == 2 && canvas.calls[0] == format("fill %s", found) && canvas.calls[1][$ - format("%s", error).length .. $]
        == format("%s", error), "the back and the ink of the style");
}
