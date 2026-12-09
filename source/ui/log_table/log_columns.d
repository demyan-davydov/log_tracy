//! The columns of the log table that draw more than text: the anchors (the color of the filter rule filling the cell, a circle with the
//! anchor, the faint one over a cell with none, the sign of a refusal), the Index (the color of the filter rule behind the number) and the level (bold by the row's level, a rounded badge for
//! a Fatal one, the color of the level, a selected row too) and a column of the format colored by the level of its record (`ColumnInfo.byLevel`).
//! The log table makes them with the look; the table asks them (docs/stories/painted-table.md).
module ui.log_table.log_columns;

import ptable.column : CellInput, DrawState, TableColumn;
import ptable_text.columnstyle : alignedX, Halign;
import ptable.layout : ColumnDef;
import ptable.ports : Canvas, Color, FontId, Rect;
import ptable_text.measurer : TextMeasurer;
import log_core.log_level : LogLevel;
import log_core.rule_filter : RuleId;
import ui.log_table.marks : marksOf;
import ui.log_table.log_look : LogFont, LogLook, levelFontOf, levelInkOf;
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

    /// `anchorsFull` says whether no room is left for another anchor, asked of the document only when it matters (a cell with none under the
    /// mouse or pressed), so what it answers is the truth; null: there is always room. `ruleColor` gives the color of a filter rule; null: none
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

    // The color of the filter rule the record matches fills the cell; an anchor is in a grey circle (the colors of the theme) in the middle of
    // it; the mouse over a cell with none shows a faint one with no circle, or the sign of a refusal when none can be set, and a big sign while
    // the button is down on it
    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        fillBack(canvas, state);
        const palette = look.palette;
        const style = this.style.cell;
        const area = state.area;
        const spot = spotOf(cell, area, state.clip);
        auto measurer = this.measurer;
        const marks = marksOf(cell);
        Color rule;
        if (marks.rule.isValid() && _ruleColor !is null && _ruleColor(marks.rule, rule))
            canvas.fillRect(area, rule); // the color of the filter rule the record matches fills the cell, on a selected row too (ux.md 27)
        const anchored = marks.anchored;
        const full = !anchored && (state.hover || state.pressed) && _anchorsFull !is null && _anchorsFull();
        double widthOf(FontId font, const(wchar)[] text) { return measurer !is null ? measurer.width(font, text) : 0; }
        const big = full && state.pressed; // the sign of a refusal pressed on
        if (!anchored && !state.hover && !big)
            return;
        // The width of the glyph is read off a run of it: the host rounds the width of a text up to a whole pixel (Sciter), which put the
        // glyph up to a pixel left of the middle. The mark stands with its middle in the middle of the cell (of its circle), moved as the mark
        // is when it is kept in view, not where the rounded alignment would start it
        const mark = full ? "⊘"w : "⚓"w;
        const markWidth = widthOf(LogFont.mark, full ? refusedRun : anchorRun) / markRun;
        const moved = alignedAcross(markWidth, area, state.clip) - alignedX(style.halign, area.x, area.w, markWidth, style.left(sidePad),
            style.right(sidePad));
        const middle = area.x + area.w / 2 + moved;
        if (big)
        {
            // the small sign grown about its center: the same glyph of the same family, so the middles of the two lines are one
            const body = measurer !is null ? measurer.metrics(LogFont.mark) : cellMetrics, sign = measurer !is null ? measurer.metrics(LogFont.sign) : body;
            const line = spot.baseline + (body.descent - body.ascent) / 2; // the middle of the line of the cell
            canvas.drawText(LogFont.sign, mark, middle - widthOf(LogFont.sign, refusedRun) / markRun / 2,
                line + (sign.ascent - sign.descent) / 2, palette.anchorRefused);
            return;
        }
        if (anchored)
        {
            const metrics = cellMetrics;
            canvas.fillCircle(middle, spot.baseline + (metrics.descent - metrics.ascent) / 2, 7.5 * unit, palette.anchorFill, palette.anchorLine);
        }
        // the anchor of DejaVu stands lower on its baseline than the sign of a refusal: raised to the middle of its circle
        const baseline = full ? spot.baseline : spot.baseline - unit;
        canvas.drawText(LogFont.mark, mark, middle - markWidth / 2, baseline, anchored ? inkOf(false) : full ? palette.anchorRefused
            : palette.anchorFaint);
    }
}

/// The Index column: the number of the message, with the color of the filter rule it matches behind it, fading out from the left edge
final class IndexColumn : TextColumn
{
    private bool delegate(RuleId, out Color) _ruleColor;

    /// `ruleColor` gives the color of a filter rule a record matches; null: none is shown
    this(ColumnDef def, LogLook look = null, bool delegate(RuleId, out Color) ruleColor = null, TextMeasurer measurer = null)
    {
        super(def, look, measurer);
        _ruleColor = ruleColor;
    }

    // A gradient from the left edge fading out at about a third of the cell, the background of the row stays (ux.md 27); the bands of the steps
    // are drawn with a falling alpha
    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        fillBack(canvas, state);
        const rule = marksOf(cell).rule;
        Color color;
        if (rule.isValid() && _ruleColor !is null && _ruleColor(rule, color))
        {
            enum steps = 8;
            const area = state.area;
            const bandWidth = area.w / 3 / steps;
            foreach (i; 0 .. steps)
                canvas.fillRect(Rect(area.x + i * bandWidth, area.y, bandWidth + 0.5, area.h),
                    Color(color.r, color.g, color.b, cast(ubyte)(220 - i * 220 / steps)));
        }
        drawText(canvas, cell, state, inkOf(state.row.selected));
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

    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        if (cell.data !is null && cell.data.text.length != 0)
            drawText(canvas, cell, state, levelInkOf(look.palette, marksOf(cell).level));
    }
}

/// A column of the format colored by the level of its record (`ColumnInfo.byLevel`: an HTTP status shown as it is): its text in
/// the color of the level, kept on a selected row as the level column keeps it; the font and the place are the column's (a number
/// as the others: no bold, the small font has none). A record of no level, or a Fatal (whose color is for its plate), has the ink.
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
        drawText(canvas, cell, state, plain ? inkOf(state.row.selected) : levelInkOf(look.palette, level));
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
    state.hover = true;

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
    assert(small.font == LogFont.mark && big.font == LogFont.sign);

    double smallX, smallY, bigX, bigY;
    centerOf(small, ruler, smallX, smallY);
    centerOf(big, ruler, bigX, bigY);
    // across, within what is left of the rounding of a run of eight
    assert(isClose(bigX, smallX, 0.0, 0.1) && isClose(bigY, smallY, 0.0, 0.1), "one center");
}
