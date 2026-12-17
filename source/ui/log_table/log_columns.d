//! The columns of the log table that draw more than text: the anchors (a bar of the color of the filter rule at the left edge of the row,
//! the anchor on a disc of the theme's colors, the faint one over a cell with none, the sign of a refusal), the level (bold by the row's level, a
//! rounded badge for a Fatal one, the color of the level, a selected row too, the main ink where its text is selected) and a column of
//! the format colored by the level of its record (`ColumnInfo.byLevel`). The log table makes them with the look; the table asks them (docs/stories/painted-table.md).
module ui.log_table.log_columns;

import ptable.column : CellInput, DrawState, TableColumn;
import ptable_text.columnstyle : alignedX, Halign;
import ptable.layout : ColumnDef;
import ptable.ports : Canvas, Color, FontId, Rect;
import ptable_text.measurer : TextMeasurer;
import log_core.log_level : LogLevel;
import log_core.rule_filter : RuleId;
import ui.log_table.marks : marksOf;
import ui.log_table.log_look : currentRowFrame, LogFont, LogLook, levelFontOf, levelInkOf;
import ui.log_table.text_column : TextColumn;

import std.algorithm.comparison : max;
import std.math : round;

/// The ids of the columns every log table has before those of the format (`logColumns`), also the keys of their least widths
/// (ui/log_table/column_widths); the script knows the anchor's by the same text (resources/log-table-view.js)
enum string anchorColumnId = "anchor", indexColumnId = "index";

/// The column of the anchor marks: it has no text, a click on it sets or clears the anchor of the message
final class AnchorColumn : TextColumn
{
    private bool delegate() _anchorsFull;
    private bool delegate(RuleId, out Color) _ruleColor;

    /// `anchorsFull` says whether no room is left for another anchor, asked of the document only when it matters (a cell with none in the row under
    /// the mouse, or pressed), so what it answers is the truth; null: there is always room. `ruleColor` gives the color of a filter rule; null: none
    this(ColumnDef def, LogLook look, bool delegate() anchorsFull, bool delegate(RuleId, out Color) ruleColor = null, TextMeasurer measurer = null)
    {
        super(def, look, measurer);
        _anchorsFull = anchorsFull;
        _ruleColor = ruleColor;
    }

    // The marks in runs: the width of one is that of the run over its length, rounded no more than to a pixel over all of it
    private enum size_t markRun = 8;
    private enum wstring anchorRun = "⚓⚓⚓⚓⚓⚓⚓⚓"w, refusedRun = "⊘⊘⊘⊘⊘⊘⊘⊘"w;
    static assert(anchorRun.length == markRun && refusedRun.length == markRun);

    // A bar of the color of the filter rule the record matches is at the left edge of the cell; an anchor is a glyph on a disc (both in
    // the colors of the theme, --anchor-ink on --bg-anchor) in the middle; the mouse over a row with none shows a faint one with no disc; when none can be set, the row
    // shows nothing and the mouse over the cell itself a big sign of a refusal, a bigger one while the button is down on it
    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        fillBack(canvas, state);
        const palette = look.palette;
        const style = this.style.cell;
        const area = state.area;
        const spot = spotOf(cell, area, state.clip);
        auto measurer = this.measurer;
        const marks = marksOf(cell);
        const anchored = marks.anchored;
        const full = !anchored && (state.row.hover || state.pressed) && _anchorsFull !is null && _anchorsFull();
        double widthOf(FontId font, const(wchar)[] text) { return measurer !is null ? measurer.width(font, text) : 0; }
        const radius = 7.5 * unit; // of the disc of an anchor
        const metrics = cellMetrics;
        const centerY = spot.baseline + (metrics.descent - metrics.ascent) / 2;
        double middleOf(double width) // where the middle of a mark `width` wide stands
        {
            return area.x + area.w / 2 + alignedAcross(width, area, state.clip)
                - alignedX(style.halign, area.x, area.w, width, style.left(sidePad), style.right(sidePad));
        }
        // the disc stands about it; asked only when one is drawn: most cells of the column draw nothing
        double anchorMiddle() { return middleOf(widthOf(LogFont.mark, anchorRun) / markRun); }
        Color rule;
        if (marks.rule.isValid() && _ruleColor !is null && _ruleColor(marks.rule, rule))
            canvas.fillRect(ruleBarOf(area, state.row.focused), rule); // on a selected row too; inside the frame of the current row
        if (!anchored && !(full ? state.hover || state.pressed : state.row.hover))
            return;
        // The width of the glyph is read off a run of it: the host rounds the width of a text up to a whole pixel (Sciter), which put the
        // glyph up to a pixel left of the middle. The mark stands with its middle in the middle of the cell (of its circle), moved as the mark
        // is when it is kept in view, not where the rounded alignment would start it
        const mark = full ? "⊘"w : "⚓"w;
        const markWidth = widthOf(LogFont.mark, full ? refusedRun : anchorRun) / markRun;
        const middle = full ? middleOf(markWidth) : anchorMiddle();
        if (full)
        {
            // the glyph of the cell grown about its center, more while pressed on: the same family, so the middles of the lines are one
            const font = state.pressed ? LogFont.sign : LogFont.signHover;
            const body = measurer !is null ? measurer.metrics(LogFont.mark) : cellMetrics, sign = measurer !is null ? measurer.metrics(font) : body;
            const line = spot.baseline + (body.descent - body.ascent) / 2; // the middle of the line of the cell
            canvas.drawText(font, mark, middle - widthOf(font, refusedRun) / markRun / 2,
                line + (sign.ascent - sign.descent) / 2, palette.anchorRefused);
            return;
        }
        if (anchored)
            canvas.fillCircle(middle, centerY, radius, palette.anchorFill, palette.anchorLine);
        // the anchor of DejaVu stands low on its baseline: raised to the middle of its disc
        canvas.drawText(LogFont.mark, mark, middle - markWidth / 2, spot.baseline - unit, anchored ? palette.anchorInk : palette.anchorFaint);
    }

    // The bar of a filter rule in the cell `area` as high as its row: at its left edge, 3 dips of the font of the cells wide (2 at least), a
    // pixel free under it; in the row the keys move from (`current`) inside its frame of currentRowFrame (LogPainter.paintRowOver)
    private Rect ruleBarOf(Rect area, bool current) const
    {
        const width = max(2.0, round(3 * unit));
        enum f = currentRowFrame;
        return current ? Rect(area.x + f, area.y + f, width, area.h - 1 - 2 * f) : Rect(area.x, area.y, width, area.h - 1);
    }
}

/// The level column: the louder levels are bold and in the color of the level, a Fatal one is a rounded badge; a selected row keeps
/// both (ux.md 27). The badge is the back of the cell: the text selected is seen over it
final class LevelColumn : TextColumn
{
    this(ColumnDef def, LogLook look, TextMeasurer measurer = null)
    {
        super(def, look, measurer);
        alwaysBack = true;
    }

    /// The bold font must have the metrics of the column's (the same size): the row's height does not depend on its data
    protected override FontId fontOf(ref const CellInput cell) const
    {
        return levelFontOf(marksOf(cell).level);
    }

    // The color of the style, the badge of a Fatal, then what the fragments mark
    override void drawBack(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        fillBack(canvas, state);
        if (cell.data !is null && cell.data.text.length != 0 && marksOf(cell).level == LogLevel.Fatal)
        {
            // the badge grows with the font: its paddings and its corners are fractions of the line
            const spot = spotOf(cell, state.area, state.clip);
            const side = round(4 * unit), inset = max(1.0, round(unit));
            const width = measurer !is null ? measurer.width(spot.font, cell.data.text) : 0;
            const plate = Rect(spot.x - side, spot.top + inset, round(width) + 2 * side, spot.line - 2 * inset);
            canvas.fillRoundRect(plate, plate.h / 4, look.palette.fatalBg);
        }
        super.drawBack(canvas, cell, state);
    }

    // the main ink where its text is selected: the color of a level is pale on the selection (ux.md 29); a Fatal keeps the ink of its
    // badge, on which the main ink can't be read
    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        if (cell.data is null || cell.data.text.length == 0)
            return;
        const level = marksOf(cell).level;
        drawText(canvas, cell, state, state.hasSelection && level != LogLevel.Fatal ? inkOf(state) : levelInkOf(look.palette, level));
    }
}

/// A column of the format colored by the level of its record (`ColumnInfo.byLevel`: an HTTP status shown as it is): its text in
/// the color of the level, kept on a selected row as the level column keeps it; the font and the place are the column's (a number
/// as the others: no bold, the small font has none). A record of no level, or a Fatal (whose color is for its plate), has the ink of
/// its style; its text selected, the main ink.
final class LevelInkColumn : TextColumn
{
    this(ColumnDef def, LogLook look, TextMeasurer measurer = null)
    {
        super(def, look, measurer);
    }

    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        fillBack(canvas, state);
        const level = marksOf(cell).level;
        const plain = level == LogLevel.None || level == LogLevel.Fatal;
        drawText(canvas, cell, state, plain || state.hasSelection ? inkOf(state) : levelInkOf(look.palette, level));
    }
}

@("AnchorColumn: the big sign of a refusal pressed on is the small one grown about its own center")
unittest
{
    import ptable.model : CellData;
    import ptable.ports : LineStyle;
    import ptable_text.measurer : FontMetrics;
    import ui.log_table.log_look : defaultLogLook, logFonts;
    import std.math : ceil, isClose;

    assert(logFonts[LogFont.sign].family == logFonts[LogFont.mark].family, "one glyph in two sizes: it stands in its line the same");

    // as Sciter: the width of a text is rounded up to a whole pixel
    static final class Rounding : TextMeasurer
    {
        static double advance(FontId font) { return font == LogFont.sign ? 11.4 : 4.8; }
        FontMetrics metrics(FontId font) { return font == LogFont.sign ? FontMetrics(24, 7, 31) : FontMetrics(10, 3, 13); }
        double width(FontId font, const(wchar)[] text) { return ceil(text.length * advance(font)); }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Drawn : Canvas
    {
        FontId font;
        double x = 0, baseline = 0;
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color)
        {
            this.font = font;
            this.x = x;
            this.baseline = baseline;
        }
        void fillRect(Rect area, Color color) {}
        void fillLine(Rect area, Color color, LineStyle style) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
    }

    auto ruler = new Rounding;
    auto column = new AnchorColumn(ColumnDef("anchor", "⚓", 24, false, false), defaultLogLook(), () => true, null, ruler);
    column.style.cell.halign = Halign.center;
    column.style.cell.font = LogFont.aux;
    column.lookChanged();
    const data = CellData(""w);
    CellInput cell;
    cell.data = &data;
    DrawState state;
    state.area = state.clip = Rect(0, 0, 24, 16);
    state.hover = state.row.hover = true;

    // the middle of the glyph across, and of its line down
    static void centerOf(Drawn drawn, Rounding ruler, out double x, out double y)
    {
        const metrics = ruler.metrics(drawn.font);
        x = drawn.x + Rounding.advance(drawn.font) / 2;
        y = drawn.baseline + (metrics.descent - metrics.ascent) / 2;
    }

    auto small = new Drawn;
    column.draw(small, cell, state);
    state.pressed = true;
    auto big = new Drawn;
    column.draw(big, cell, state);
    assert(small.font == LogFont.signHover && big.font == LogFont.sign);

    double smallX, smallY, bigX, bigY;
    centerOf(small, ruler, smallX, smallY);
    centerOf(big, ruler, bigX, bigY);
    // across, within what is left of the rounding of a run of eight
    assert(isClose(bigX, smallX, 0.0, 0.1) && isClose(bigY, smallY, 0.0, 0.1), "one center");
}
