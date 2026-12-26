//! The column of text: its cells are lines of a font in a style (`ColumnStyle`), broken by the advances of the glyphs or wrapped by the
//! host's text engine (a paragraph). It lays its cell out, measures it, draws its text, answers where a point is in it, which rectangles
//! a part of it takes and what a double click selects; its title and the heads of its groups are measured here, drawn by a column that
//! knows colors (a log's `TextColumn`). The table keeps no line of it: the column breaks the text again where it draws and hit-tests.
//! A subclass says how the parts of a text look (`parserOf`: their styles, `faceOf`: the font of a style, `styleInk`: its color) and what room is
//! left beside it (`textInsets`), and draws the title and the groups: no color is known here. See docs/stories/painted-table.md.
module ptable_text.textcell;

import ptable.cellmemo : CellMemo;
import ptable.column : CellInput, CellLayout, DrawState, GroupInput, Measured, TableColumn, Unit;
import ptable.layout : ColumnDef;
import ptable.memory : Arena, mallocAllocator;
import ptable.ports : Canvas, Color, FontId, LineStyle, Rect, Span;
import ptable_text.columnstyle : ColumnStyle, Halign, Valign, alignOffset, alignedTopInView, alignedX, alignedXInView, noFont;
import ptable_text.lasttext : LastText;
import ptable_text.measurer : FontMetrics, TextMeasurer;
import ptable_text.runs : eachRun, lineMemo, lineWidth, drawnRun, Run, xAt;
import ptable_text.texthit : TextSpot, caretInText, rectsInText, unitInText;
import ptable_text.textstyle : Emphasis, StyledText, StyleParser, TextStyle;
import ptable_text.wrap : coveringEnd, firstLineEnd, firstLineWidth, GlyphWidths, LineSpan, maxMeasuredChars;

import std.algorithm.comparison : max, min;
import std.conv : to;
import std.math : ceil, nextPow2, round;

/// How far in from the paddings of the style the text of a cell stands, left and right: the room a column draws a mark of its own in
/// (`TextCell.textInsets`). The same in a cell of any width
struct TextInsets
{
    double left = 0, right = 0;
}

/// A column of text. `measurer` null: a column that measures nothing (its widths are 0, its metrics too)
class TextCell : TableColumn
{
    /// The room left and right of a text, above and under the line of a cell, above and under a title, where the style leaves it
    enum double sidePad = 3, linePad = 1, titlePad = 3;
    /// The least room between a title and a note of the header
    enum double noteGap = 12;

    ColumnStyle style; /// how its cells, its title and the heads of its groups look
    private TextMeasurer _measurer;
    private Metrics _metrics; // of its fonts, measured at `lookChanged`
    private wstring _title;
    private GlyphWidths _glyphs; // the widths of the glyphs in the font of the cells and its faces, until the look changes
    private LineSpan[1] _one; // the one line of a cell that is not wrapped
    private LastText _last; // the styles and the lines of the text of the last cell asked about
    private bool _paragraph; // the host wraps the cells (what its measurer said when the last cell was laid out)

    private struct Metrics
    {
        FontMetrics cell, header, group;
        double titleWidth = 0; // of the title's text in its font
    }

    this(ColumnDef def, TextMeasurer measurer = null)
    {
        super(def);
        _measurer = measurer;
        _last = LastText(mallocAllocator());
        _title = def.title.to!wstring;
    }

    /// The fonts of the cells, of the title, of the heads of groups where the style names none
    protected FontId defaultCellFont() const nothrow { return 0; }

    /// ditto
    protected FontId defaultHeaderFont() const nothrow { return 0; }

    /// ditto
    protected FontId defaultGroupFont() const nothrow { return 0; }

    /// The font of its cells, of its title, of the heads of its groups: the style's, else the default one
    final FontId cellFont() const nothrow
    {
        return style.cell.font != noFont ? style.cell.font : defaultCellFont;
    }

    /// ditto
    final FontId headerFont() const nothrow
    {
        return style.header.font != noFont ? style.header.font : defaultHeaderFont;
    }

    /// ditto
    final FontId groupFont() const nothrow
    {
        return style.group.font != noFont ? style.group.font : defaultGroupFont;
    }

    /// The insets of the text of the cell (`TextInsets`): none by default. Answered from the data of the cell alone, cheap: every
    /// path of the text asks them (measure, layout, the lines, the drawing, the hit tests, the selection)
    protected TextInsets textInsets(ref const CellInput cell) const
    {
        return TextInsets.init;
    }

    /// What says how the parts of the text of the cell look (their colors: `styleInk`, their fonts: `faceOf`); null, the default: all of it is
    /// in the usual style. Asked by every path of the text, as `textInsets`: the same one for the same cell while the column is there (the
    /// height of a row and the marks of its memo are made with it). A paragraph the host wraps has no styles
    protected const(StyleParser) parserOf(ref const CellInput cell) const
    {
        return null;
    }

    /// The font of a part of a text in `style`, set in `font`: `font` itself, a column whose look has a bold or an italic one gives it. By the
    /// face of the style alone (`TextStyle.face`): the widths of the glyphs are kept by it. Monospace if `font` is: a wrap takes
    /// `FontMetrics.exactAscii` of `font` for all of its faces
    protected FontId faceOf(FontId font, TextStyle style) const nothrow
    {
        return font;
    }

    /// The ink of a part of a text in `style` in a cell drawn in `ink`: the same, a column that knows colors gives that of the style
    protected Color styleInk(TextStyle style, Color ink, ref const DrawState state) const
    {
        return ink;
    }

    /// The text of the cell its `lines` (`linesOf`) are of, with the styles of its parts (`parserOf`): all of it, or up to the end of the one
    /// line of the flex column that does not wrap. Valid until the column is asked of another cell, or of another part of this one
    protected final StyledText styledText(ref const CellInput cell, const(LineSpan)[] lines)
    {
        if (cell.data is null)
            return StyledText.init;
        return styledPart(cell, style.wrap || lines.length == 0 ? cell.data.text.length : lines[0].end);
    }

    // The start of the text of the cell up to `upTo`, or all of it, with the styles its parts have in the whole text
    private StyledText styledPart(ref const CellInput cell, size_t upTo)
    {
        return _last.styled(cell.data.text, upTo, _paragraph ? null : parserOf(cell));
    }

    /// The width of a piece of a text in `style`, set in `font`: what the runs of every line are placed by (`PieceWidth`)
    protected final double pieceWidth(FontId font, const(wchar)[] piece, TextStyle style)
    {
        return _measurer.width(faceOf(font, style), piece);
    }

    // The room left and right of the text of a cell: the paddings of the style and the insets of the column
    private struct Room
    {
        double left = 0, right = 0;

        double inner(double width) const pure nothrow @nogc @safe
        {
            return width - left - right;
        }
    }

    // The room of the text of the cell: the one place of it, every path of the text takes it from here
    private Room roomOf(ref const CellInput cell) const
    {
        const style = this.style.cell;
        const insets = textInsets(cell);
        return Room(style.left(sidePad) + insets.left, style.right(sidePad) + insets.right);
    }

    /// The fonts may have changed: their metrics are read again
    override void lookChanged()
    {
        _glyphs.forget();
        _last.forgetLines();
        if (_measurer is null)
            return;
        _metrics = Metrics(_measurer.metrics(cellFont), _measurer.metrics(headerFont), _measurer.metrics(groupFont),
            _measurer.width(headerFont, _title));
    }

    /// Where the text of the title starts in the title's cell `area`, by the style: where it is drawn, and where a note of the header
    /// may begin past it
    protected final double titleX(Rect area) const
    {
        const style = this.style.header;
        return alignedX(style.halign, area.x, area.w, _metrics.titleWidth, style.left(sidePad), style.right(sidePad));
    }

    /// What its cells are measured by (null: nothing)
    protected final TextMeasurer measurer() { return _measurer; }

    /// The metrics of the fonts of the cells, of the title, of the heads of groups, as they were at the last `lookChanged`
    protected final FontMetrics cellMetrics() const { return _metrics.cell; }

    /// ditto
    protected final FontMetrics headerMetrics() const { return _metrics.header; }

    /// ditto
    protected final FontMetrics groupMetrics() const { return _metrics.group; }

    /// The title of the column as text
    protected final wstring title() const { return _title; }

    /// What a pixel of the design is in the font now: the line of the font of the cells over the 14 px it was drawn for
    protected final double unit() const
    {
        return _metrics.cell.lineHeight > 0 ? ceil(_metrics.cell.lineHeight) / 14.0 : 1.0;
    }

    /// One line of the text of the cell in its font with the room around it the style gives, at least the least height of the column; the
    /// widths if asked: of the whole text, or of the first line for the flex column that does not wrap (the flex column that wraps is laid out
    /// by `layout`)
    override Measured measure(ref const CellInput cell, double width, bool widths)
    {
        Measured m;
        m.height = heightOf(1);
        if (widths && cell.data !is null && _measurer !is null)
        {
            const font = fontOf(cell);
            // as the line is drawn: by its runs (a whole layout would lay a tab out to its stop, and round once, not by the word)
            double runs(const(wchar)[] part)
            {
                return lineWidth(styledPart(cell, part.length), (const(wchar)[] piece, TextStyle style) => pieceWidth(font, piece, style));
            }
            const textWidth = def.flex ? firstLineWidth(cell.data.text, &runs) : runs(cell.data.text);
            const room = roomOf(cell);
            m.maxWidth = m.minWidth = room.left + max(textWidth, def.minWidth) + room.right; // the least width is of the text
        }
        return m;
    }

    /// The flex column breaks its cells into lines unless its style says it does not (the single-line view)
    /// The least width of the content and the paddings of a cell or of the title, the wider: the column holds both
    override double leastWidth() const
    {
        const cell = style.cell.left(sidePad) + style.cell.right(sidePad), title = style.header.left(sidePad) + style.header.right(sidePad);
        return max(cell, title) + def.minWidth;
    }

    override bool wraps() const
    {
        return def.flex && style.wrap;
    }

    // A cell of `lines` lines and the room the style gives above and under them, at least the least height of the column
    private double heightOf(size_t lines) const
    {
        const style = this.style.cell;
        return max(this.style.minHeight, lines * ceil(_metrics.cell.lineHeight)) + style.top(linePad) + style.bottom(linePad); // the least height is of the lines
    }

    /// The title: one line in the header font of the style, with the room of the header around it
    override Measured measureHeader()
    {
        const style = this.style.header;
        const textWidth = _metrics.titleWidth;
        Measured m;
        m.maxWidth = m.minWidth = style.left(sidePad) + max(textWidth, def.minWidth) + style.right(sidePad); // the least width of the column, as a cell
        m.height = ceil(_metrics.header.lineHeight) + style.top(titlePad) + style.bottom(titlePad);
        return m;
    }

    /// The note at the right of the part of the title's cell seen, the room of the style right of it (the same in a cell wider than the
    /// table, scrolled), `noteGap` past the title's text and the head stuck over it at the least, aligned down by the header style (in the
    /// middle if it says nothing); false if all of it does not fit
    override bool placeHeaderNote(Rect area, Rect view, double covered, in Measured size, out Rect at)
    {
        const style = this.style.header;
        const textEnd = max(titleX(area) + _metrics.titleWidth, covered);
        const left = max(textEnd + noteGap, view.x);
        const right = min(area.right, view.right) - style.right(sidePad);
        if (right - left < size.maxWidth)
            return false;
        const valign = style.valign == Valign.inherit ? Valign.middle : style.valign;
        at = Rect(right - size.maxWidth, area.y + round(alignOffset(valign, area.h, size.height)), size.maxWidth, size.height);
        return true;
    }

    /// The head of a group: one line in the group font of the style, with the room of a title around it
    override Measured measureGroup(in GroupInput group)
    {
        const style = this.style.group;
        const textWidth = _measurer !is null ? _measurer.width(groupFont, group.head) : 0;
        Measured m;
        m.maxWidth = m.minWidth = style.left(sidePad) + textWidth + style.right(sidePad);
        m.height = ceil(_metrics.group.lineHeight) + style.top(titlePad) + style.bottom(titlePad);
        return m;
    }

    /// Where the text of a cell stands in its area: the font, where its lines start, the top and the baseline of the first, the height of a line
    protected struct Spot
    {
        FontId font;
        double x = 0, top = 0, baseline = 0, line = 0;
    }

    /// The font the text of the cell is set in: the column's (a level is bold by the data of its cell)
    protected FontId fontOf(ref const CellInput cell) const
    {
        return cellFont;
    }

    /// The text of the cell in `area` with `lines` lines: aligned by the style between its paddings, its lines in the middle of the room above and
    /// under them unless the style puts them at the top or the bottom; aligned in the part `view` of the cell that is seen (`DrawState.clip`)
    /// on an axis the style keeps in view. A text that does not start at the left is measured, all of it: `styledText` is asked after this,
    /// not before
    protected final Spot spotOf(ref const CellInput cell, Rect area, Rect view, size_t lines = 1)
    {
        const style = this.style.cell;
        Spot spot;
        spot.font = fontOf(cell);
        spot.line = ceil(_metrics.cell.lineHeight);
        const text = cell.data !is null ? cell.data.text : ""w;
        const width = startsAtLeft || _measurer is null ? 0.0
            : lineWidth(styledPart(cell, text.length), (const(wchar)[] piece, TextStyle style) => pieceWidth(spot.font, piece, style)); // as drawn; kept in view: it stops at the far side
        spot.x = alignedAcross(cell, width, area, view);
        const above = style.top(linePad), under = style.bottom(linePad);
        // a paragraph's lines are the host's: asked only where they move it, so a column not kept in view stands as it did
        const paragraphLines = _paragraph && style.keepInViewY && _measurer !is null ? _measurer.wrappedLines(spot.font, text, roomOf(cell).inner(area.w)) : 0;
        const content = max(1, lines, paragraphLines) * spot.line;
        spot.top = style.keepInViewY ? alignedTopInView(style.valign, area.y, area.h, content, above, under, view.down)
            : area.y + above + alignOffset(style.valign, area.h - above - under, content);
        spot.baseline = spot.top + round(_metrics.cell.ascent);
        return spot;
    }

    // Whether the text of a cell starts at the left of its room whatever its width
    private bool startsAtLeft() const
    {
        const style = this.style.cell;
        return (style.halign == Halign.left || style.halign == Halign.inherit) && !style.keepInViewX;
    }

    /// Where a content `width` wide starts across the cell `area` seen in `view`: by the alignment of the style in the room of the text of
    /// `cell` (between its paddings and insets), in the part seen if the style keeps it in view across. The text of the cell stands so
    /// (`spotOf`); a column that draws marks of its own places them by it
    protected final double alignedAcross(ref const CellInput cell, double width, Rect area, Rect view) const
    {
        const style = this.style.cell;
        const room = roomOf(cell);
        return style.keepInViewX ? alignedXInView(style.halign, area.x, area.w, width, room.left, room.right, view.across)
            : alignedX(style.halign, area.x, area.w, width, room.left, room.right);
    }

    /// Whether the host wraps the cells (a paragraph, drawn by `Canvas.drawParagraph`): its lines are not the column's to know
    protected final bool paragraph() const { return _paragraph; }

    /// The lines of the text of the cell in `area`: the column's own wrap for the flex column that wraps, one line cut at a hard break for the one
    /// that does not, none for another column (all of its text is one line); none for a paragraph (the host wraps it). What is right of
    /// `seenRight` (the right side of the part of the cell seen) may be missing of the one line: styles are not asked for what nobody sees.
    /// They are in a scratch of the column, valid until its next call
    protected final const(LineSpan)[] linesOf(ref const CellInput cell, Rect area, double seenRight)
    {
        if (!def.flex || _measurer is null || cell.data is null || _paragraph)
            return null;
        const room = roomOf(cell);
        if (style.wrap)
            return wrappedLines(cell, room.inner(area.w));
        const text = cell.data.text;
        const part = startsAtLeft && parserOf(cell) !is null; // with no styles to ask for the line is not cut: its end is found sooner
        _one[0] = LineSpan(0, part ? coveringEnd(text, charactersWithin(seenRight - area.x - room.left)) : firstLineEnd(text));
        return _one[];
    }

    // No fewer characters than `width` of a line shows from its start: none is narrower than an eighth of the height of a line (an "i" is a
    // fifth). In steps of twice as many, so that a line scrolled along has the same end, and the marks of its memo, for long. The least is
    // past `maxMeasuredChars`: a line cut here is longer than what is measured (`drawCutLine` tells by its length)
    private size_t charactersWithin(double width) const
    {
        enum size_t least = 2048;
        static assert(least > maxMeasuredChars);
        const narrowest = _metrics.cell.lineHeight / 8;
        const most = width > 0 && narrowest > 0 ? min(width / narrowest, 1.0e9) : 0;
        return most < least ? least : nextPow2(cast(size_t) most);
    }

    // The lines of the text of the cell wrapped in `width`
    private const(LineSpan)[] wrappedLines(ref const CellInput cell, double width)
    {
        const font = cellFont; // the font the lines are drawn in (`drawLine`): their runs are measured as they are drawn
        return _last.lines(cell.data.text, parserOf(cell), width, (const(wchar)[] piece, TextStyle style) => pieceWidth(font, piece, style),
            (dchar glyph, TextStyle style) => _glyphs.of(_measurer, faceOf(font, style), glyph, style), _metrics.cell.exactAscii);
    }

    /// The text of the cell in `ink`, its parts with a style in that of the style (`styleInk`), an underlined one with a line under it; or a
    /// paragraph the host wraps, all in `paragraphInk`. Each line where the column broke it; a line that is not on the screen is not drawn
    /// (a record of hundreds of lines draws only those it shows)
    protected final void drawText(Canvas canvas, ref const CellInput cell, ref const DrawState state, Color ink, Color paragraphInk)
    {
        if (cell.data is null || cell.data.text.length == 0)
            return;
        const lines = linesOf(cell, state.area, state.clip.right);
        const spot = spotOf(cell, state.area, state.clip, lines.length);
        const text = styledText(cell, lines);
        if (_paragraph)
        {
            canvas.drawParagraph(spot.font, text.text, spot.x, spot.top, roomOf(cell).inner(state.area.w), paragraphInk);
            return;
        }
        Color inkOf(TextStyle style) { return styleInk(style, ink, state); }
        if (lines.length == 0)
        {
            drawLine(canvas, text, spot.font, spot.x, spot.baseline, state.clip, &inkOf, lineMemo(cell.memo, 0, text.length, spot.font));
            return;
        }
        if (!style.wrap && drawCutLine(canvas, text[lines[0].start .. lines[0].end], cell, state, spot, &inkOf))
            return;
        foreach (j, line; lines)
        {
            const lineTop = spot.top + j * spot.line;
            if (lineTop + spot.line < state.clip.y)
                continue;
            if (lineTop > state.clip.bottom)
                break;
            drawLine(canvas, text[line.start .. line.end], spot.font, spot.x, spot.baseline + j * spot.line, state.clip, &inkOf,
                lineMemo(cell.memo, line.start, line.end - line.start, spot.font));
        }
    }

    // The one line of the flex column that does not wrap, if the right side of its cell is seen and the line runs past it (wider than the
    // widest column, `maxFitWidth`, or wider than measured): cut before an ellipsis at the right padding. False: it is not cut there. `line`
    // may be only the start of the line, wider than the part seen (`linesOf`). Only
    // the end of the line is walked, from the last mark of the memo; a line measured whole (`measure`) is never: its column is as wide as it
    private bool drawCutLine(Canvas canvas, const StyledText line, ref const CellInput cell, ref const DrawState state, ref const Spot spot,
        scope InkOfStyle inkOf)
    {
        const limit = state.area.right - roomOf(cell).right;
        if (line.length <= maxMeasuredChars || state.clip.right < limit)
            return false;
        auto memo = lineMemo(cell.memo, 0, line.length, spot.font);
        const font = spot.font;
        if (xAt(line, line.length, (const(wchar)[] piece, TextStyle style) => pieceWidth(font, piece, style), memo, limit - spot.x) <= limit - spot.x)
            return false;
        enum wstring ellipsis = "…";
        const dots = _measurer.width(font, ellipsis);
        const room = Rect(state.clip.x, state.clip.y, max(0.0, limit - dots - state.clip.x), state.clip.h);
        canvas.pushClip(room);
        drawLine(canvas, line, font, spot.x, spot.baseline, room, inkOf, memo);
        canvas.popClip();
        canvas.drawText(font, ellipsis, limit - dots, spot.baseline, inkOf(TextStyle.init));
        return true;
    }

    // The ink of the parts of a text by their style
    private alias InkOfStyle = Color delegate(TextStyle style);

    // A line run by run (ptable_text/runs): each word and each gap, or the part of it in one style, by a layout of its own at the widths of
    // those before it, only those that cross the part seen, from the last mark of `memo` before it; a gap of tabs as as many spaces (a tab
    // is drawn as a space). The runs underlined one after another in one style have one line under them all: drawn by words, its pieces would
    // meet at the edges of pixels
    private void drawLine(Canvas canvas, const StyledText line, FontId font, double x, double baseline, Rect clip, scope InkOfStyle inkOf,
        CellMemo* memo)
    {
        if (_measurer is null)
        {
            canvas.drawText(font, line.text, x, baseline, inkOf(TextStyle.init));
            return;
        }
        Run under; // what is underlined and has no line yet, as one run
        void underline()
        {
            const thickness = max(1.0, round(unit));
            if (under.width > 0)
                canvas.fillRect(Rect(x + under.x, baseline + thickness, under.width, thickness), inkOf(under.style));
            under.width = 0;
        }

        eachRun(line, clip.x - x, clip.right - x, (const(wchar)[] piece, TextStyle style) => pieceWidth(font, piece, style), (ref const Run run) {
            canvas.drawText(faceOf(font, run.style), drawnRun(line.text[run.start .. run.end]), x + run.x, baseline, inkOf(run.style));
            if (under.width > 0 && run.style == under.style)
            {
                under.width += run.width;
                return;
            }
            underline();
            if (run.style.has(Emphasis.underlined))
                under = run;
        }, memo);
        underline();
    }

    /// The text of the cell in black (a column that knows colors draws it in its own ink)
    override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
    {
        drawText(canvas, cell, state, Color(0, 0, 0), Color(0, 0, 0));
    }

    /// Where the text of the cell lies in `area` seen in `view`, for the hit tests and the selection; its one line at least up to `right`
    private TextSpot textSpotOf(ref const CellInput cell, Rect area, Rect view, double right)
    {
        const lines = linesOf(cell, area, right);
        const spot = spotOf(cell, area, view, lines.length);
        return TextSpot(spot.font, spot.x, spot.top, spot.line, lines);
    }

    /// The caret nearest to the point in the text of the cell: in the line the height says, between the two characters nearest to it
    override size_t hitTest(ref const CellInput cell, Rect area, Rect view, double x, double y)
    {
        if (_measurer is null)
            return 0;
        const spot = textSpotOf(cell, area, view, max(view.right, x)); // a drag goes out of the part seen
        return caretInText(styledText(cell, spot.lines), spot, (const(wchar)[] piece, TextStyle style) => pieceWidth(spot.font, piece, style), x, y, cell.memo);
    }

    /// The rectangles of a part of the text: one for a cell of one line, one for each line a part of a wrapped cell touches; of the one line of
    /// the flex column that does not wrap, right of the part seen they may be missing (`linesOf`)
    override void rects(ref const CellInput cell, Rect area, Rect view, size_t from, size_t to, scope void delegate(Rect) emit)
    {
        if (_measurer is null || cell.data is null)
            return;
        const spot = textSpotOf(cell, area, view, view.right);
        rectsInText(styledText(cell, spot.lines), spot, (const(wchar)[] piece, TextStyle style) => pieceWidth(spot.font, piece, style), from, to, emit,
            cell.memo);
    }

    /// What a double click (the word at the caret) or a triple click (the whole text) selects
    override size_t[2] expand(ref const CellInput cell, size_t at, Unit unit)
    {
        return unitInText(cell.data !is null ? cell.data.text : ""w, at, unit);
    }

    /// The height of the cell in `width`: one line cut where the cell ends (and at a hard break: the rest is no part of the row) for a
    /// column that does not wrap, else its lines in `width`, or as many as the measurer says it wraps itself (a paragraph)
    override CellLayout layout(ref const CellInput cell, double width, ref Arena arena)
    {
        CellLayout done;
        _paragraph = false;
        if (!style.wrap || _measurer is null)
        {
            done.height = heightOf(1);
            return done;
        }
        const text = cell.data.text;
        const inner = roomOf(cell).inner(width);
        const own = _measurer.wrappedLines(cellFont, text, inner);
        if (own >= 0)
        {
            _paragraph = true;
            done.height = heightOf(max(1, own));
            return done;
        }
        done.height = heightOf(wrappedLines(cell, inner).length);
        return done;
    }
}

@("TextCell: a text kept in view aligns in the part of the cell seen, on each axis on its own; the hit test finds it where it is drawn")
unittest
{
    import ptable.model : CellData;
    import ptable_text.columnstyle : Valign;
    import ptable_text.testing : TestText;

    auto column = new TestText(ColumnDef("c", "C"));
    column.style.cell.halign = Halign.center;
    column.style.cell.valign = Valign.middle;
    const data = CellData("ab"w); // 20 wide, a line of 14, 1 above and under it
    const cell = CellInput(0, 0, &data);
    const area = Rect(100, 100, 60, 60), cut = Rect(120, 130, 40, 30); // the left and the top of the cell are not seen
    Rect where(Rect view)
    {
        Rect r;
        column.rects(cell, area, view, 0, 2, (Rect got) { r = got; });
        return r;
    }

    assert(where(area) == Rect(120, 123, 20, 14) && where(cut) == Rect(120, 123, 20, 14), "not kept in view: where it is");
    column.style.cell.keepInViewX = true;
    assert(where(area) == Rect(120, 123, 20, 14), "seen whole: where it is");
    assert(where(cut) == Rect(130, 123, 20, 14), "across only: the middle of the part seen, the same height");
    column.style.cell.keepInViewY = true;
    assert(where(cut) == Rect(130, 138, 20, 14), "both");
    assert(column.hitTest(cell, area, cut, 140, 140) == 1, "between the two glyphs where they are drawn");
    column.style.cell.halign = Halign.left;
    assert(where(cut) == Rect(120 + TextCell.sidePad, 138, 20, 14), "the left one stays at the left of the part seen");
}

@("TextCell: a paragraph the host wraps is kept in view by all of its lines, not as one")
unittest
{
    import ptable.memory : Arena;
    import ptable.model : CellData;
    import ptable_text.columnstyle : Valign;
    import ptable_text.measurer : FontMetrics;
    import ptable_text.testing : TestText;

    static final class Wraps : TextMeasurer // the host wraps every text into 3 lines of 14
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text) { return text.length * 10.0; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return 3; }
    }

    static final class Top : Canvas
    {
        double top = double.nan;
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) { this.top = top; }
        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto column = new TestText(ColumnDef("text", "Text", 24, true), new Wraps);
    column.style.cell.valign = Valign.middle;
    column.style.cell.keepInViewY = true;
    const data = CellData("a long text"w);
    const cell = CellInput(0, 0, &data);
    Arena arena;
    column.layout(cell, 60, arena); // 3 lines: a paragraph of the host
    auto canvas = new Top;
    DrawState state;
    state.area = Rect(100, 100, 60, 60); // the paragraph 42 high
    state.clip = Rect(100, 130, 60, 30); // the top of the cell is not seen
    column.draw(canvas, cell, state);
    assert(canvas.top == state.area.bottom - TextCell.linePad - 42, "it stops at the bottom padding with all of its lines in the cell");
}

@("TextCell: a line is drawn by its words and its gaps, each at the widths of those before it; a tab as a space")
unittest
{
    import ptable.model : CellData;
    import ptable_text.measurer : FontMetrics;
    import ptable_text.testing : TestText;

    static final class Tabs : TextMeasurer // a tab as a text engine lays it out: to its stop
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text)
        {
            double w = 0;
            foreach (c; text)
                w += c == '\t' ? 80 : 10;
            return w;
        }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Texts : Canvas
    {
        wstring[] texts;
        double[] xs;
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) { texts ~= text.idup; xs ~= x; }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto column = new TestText(ColumnDef("text", "Text"), new Tabs);
    const data = CellData("ab  c\td"w);
    const cell = CellInput(0, 0, &data);
    auto canvas = new Texts;
    DrawState state;
    state.area = Rect(0, 0, 500, 20);
    state.clip = state.area;
    column.draw(canvas, cell, state);
    assert(canvas.texts == ["ab"w, "  "w, "c"w, " "w, "d"w]);
    const x0 = canvas.xs[0];
    assert(canvas.xs == [x0, x0 + 20, x0 + 40, x0 + 50, x0 + 60]);
}

@("TextCell: a line of the flex column that does not wrap, cut by the right side of its cell, ends in an ellipsis where that side is seen")
unittest
{
    import ptable.model : CellData;
    import ptable_text.testing : TestText;

    static final class Texts : Canvas
    {
        wstring[] texts;
        double[] xs;
        Rect[] clips;
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) { texts ~= text.idup; xs ~= x; }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) { clips ~= area; }
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    Texts drawn(bool flex, wstring text, Rect clip)
    {
        auto column = new TestText(ColumnDef("text", "Text", 24, flex)); // a glyph 10 wide, the text `sidePad` from each side
        column.style.wrap = false;
        const data = CellData(text);
        const cell = CellInput(0, 0, &data);
        auto canvas = new Texts;
        DrawState state;
        state.area = Rect(0, 0, 60, 20);
        state.clip = clip;
        column.draw(canvas, cell, state);
        return canvas;
    }

    import std.array : replicate;
    import ptable_text.runs : maxRun;
    import ptable_text.wrap : maxMeasuredChars;

    const whole = Rect(0, 0, 60, 20);
    const long_ = "a"w.replicate(maxMeasuredChars + 1); // wider than measured: its column may be narrower than it
    auto cut = drawn(true, long_, whole);
    const ellipsisX = 60 - TextCell.sidePad - 10; // where the ellipsis begins: one glyph (10 wide) that ends at the right padding
    assert(cut.texts == [long_[0 .. maxRun], "…"w] && cut.xs == [TextCell.sidePad, ellipsisX], "the line, then the ellipsis at the right padding");
    assert(cut.clips == [Rect(0, 0, ellipsisX, 20)], "the line stops where the ellipsis begins");
    assert(drawn(true, long_, Rect(0, 0, 30, 20)).texts == [long_[0 .. maxRun]], "the right side not seen: no ellipsis");
    assert(drawn(true, "abcdefghij"w, whole).texts == ["abcdefghij"w],
        "a line measured whole: its column is as wide as it (here it is not), it is not walked to its end for the ellipsis");
    assert(drawn(false, long_, whole).texts.length == 1, "another column: none (it grows to its text)");
}

@("TextCell: the one line of the flex column that does not wrap is drawn without the CR of its line break")
unittest
{
    import ptable.model : CellData;
    import ptable_text.testing : TestText;

    static final class Texts : Canvas
    {
        wstring[] texts;
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) { texts ~= text.idup; }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    foreach (wstring text; ["abc\r\ndef"w, "abc\r"w])
    {
        auto column = new TestText(ColumnDef("text", "Text", 24, true));
        column.style.wrap = false;
        const data = CellData(text);
        const cell = CellInput(0, 0, &data);
        auto canvas = new Texts;
        DrawState state;
        state.area = Rect(0, 0, 500, 20);
        state.clip = state.area;
        column.draw(canvas, cell, state);
        assert(canvas.texts == ["abc"w]);
    }
}

@("TextCell.measure: the width of a cell is that of its runs as they are drawn: a tab as a space")
unittest
{
    import ptable.model : CellData;
    import ptable_text.measurer : FontMetrics;
    import ptable_text.testing : TestText;

    static final class Tabs : TextMeasurer // a tab as a text engine lays it out: to its stop
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14); }
        double width(FontId font, const(wchar)[] text)
        {
            double w = 0;
            foreach (c; text)
                w += c == '\t' ? 80 : 10;
            return w;
        }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    foreach (flex; [false, true])
    {
        auto column = new TestText(ColumnDef("text", "Text", 24, flex), new Tabs);
        column.style.wrap = false;
        const tabbed = CellData("ab\tcd"w), spaced = CellData("ab cd"w);
        const ca = CellInput(0, 0, &tabbed), cb = CellInput(0, 0, &spaced);
        const a = column.measure(ca, 0, true), b = column.measure(cb, 0, true);
        assert(a.maxWidth == b.maxWidth, "a tab measured to its stop, drawn as a space");
    }
}

@("TextCell: a short cell drawn takes no memo of its row; a long line does")
unittest
{
    import std.array : replicate;
    import ptable.cellmemo : CellMemos, MemoRef;
    import ptable.memory : mallocAllocator;
    import ptable.model : CellData;
    import ptable_text.testing : TestText;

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

    auto memos = new CellMemos(mallocAllocator());
    memos.fit(64);
    auto column = new TestText(ColumnDef("text", "Text"));
    const short_ = CellData("07:16:22.000000"w), long_ = CellData("word "w.replicate(2000));
    DrawState state;
    state.area = Rect(0, 0, 500, 20);
    state.clip = state.area;
    foreach (uint col; 0 .. 6) // five short cells drawn before the Payload, as a row of the log is
    {
        auto cell = CellInput(7, col, col < 5 ? &short_ : &long_);
        cell.memo = MemoRef(memos, 7, col);
        column.draw(new Nothing, cell, state);
    }
    assert(memos.count == 1, "the short cells took places of the row");
}

@("TextCell: of the one line of the flex column that does not wrap its styles are asked only as far as it is seen or measured; scrolled along it, it is drawn and hit as with all of them")
unittest
{
    import ptable.cellmemo : CellMemo, MemoRef;
    import ptable.memory : Buffer;
    import ptable.model : CellData;
    import ptable_text.testing : TestText;
    import ptable_text.textstyle : StyleSpan;
    import std.array : replicate;

    static final class Digits : StyleParser // the digits have a style, and the longest text it was asked of
    {
        static size_t longest;

        bool parse(const(wchar)[] whole, size_t upTo, ref Buffer!StyleSpan spans) const nothrow
        {
            const text = whole[0 .. upTo];
            longest = max(longest, upTo);
            static bool digit(wchar c) { return c >= '0' && c <= '9'; }
            foreach (i, c; text)
                if ((i + 1 == text.length || digit(c) != digit(text[i + 1]))
                    && !spans.put(StyleSpan(cast(uint) i + 1, digit(c) ? TextStyle(1) : TextStyle.init)))
                    return false;
            return true;
        }
    }

    static final class Styled : TestText
    {
        private Digits _parser;
        this(ColumnDef def)
        {
            super(def);
            _parser = new Digits;
        }
        protected override const(StyleParser) parserOf(ref const CellInput cell) const { return _parser; }
        protected override Color styleInk(TextStyle style, Color ink, ref const DrawState state) const { return style.color ? Color(9, 9, 9) : ink; }
    }

    static final class Texts : Canvas
    {
        wstring[] texts;
        double[] xs;
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) { texts ~= text.idup; xs ~= x; }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    auto column = new Styled(ColumnDef("text", "Text", 24, true)); // a glyph 10 wide
    column.style.wrap = false;
    enum record = "ab=12345 "w; // runs of 3, 5 and 1
    const data = CellData(record.replicate(20_000) ~ "\n" ~ record.replicate(20_000));
    auto memo = CellMemo(mallocAllocator());
    auto cell = CellInput(0, 0, &data);
    cell.memo = MemoRef(&memo);

    Digits.longest = 0;
    column.measure(cell, 0, true);
    assert(Digits.longest == maxMeasuredChars);

    const area = Rect(0, 0, 10 * 9 * 20_000 + 2 * TextCell.sidePad, 20);
    foreach (from; [0, 100_000, 30_000, 900_000, 1_799_000]) // along the line and back, over the same memo
    {
        Digits.longest = 0;
        DrawState state;
        state.area = area;
        state.clip = Rect(from, 0, 500, 20);
        auto canvas = new Texts;
        column.draw(canvas, cell, state);
        assert(canvas.texts.length > 10);
        foreach (i, text; canvas.texts)
        {
            const at = cast(size_t)((canvas.xs[i] - TextCell.sidePad) / 10);
            assert(at % 9 == 0 ? text == "ab=" : at % 9 == 3 ? text == "12345" : at % 9 == 8 && text == " ", "another run, or in another place");
        }
        if (from <= 30_000)
            assert(Digits.longest < 40_000, "asked far past the part seen");
        assert(Digits.longest <= 9 * 20_000, "asked past the line");
        assert(column.hitTest(cell, area, state.clip, from + 250 + TextCell.sidePad, 5) == from / 10 + 25);
        assert(column.hitTest(cell, area, state.clip, from + 50_000 + TextCell.sidePad, 5) == min(9 * 20_000, from / 10 + 5000), "a drag out of the part seen");
        Rect[] picked;
        column.rects(cell, area, state.clip, from / 10 + 10, data.text.length, (Rect r) { picked ~= r; });
        assert(picked.length == 1 && picked[0].x == from + 100 + TextCell.sidePad && picked[0].right >= min(state.clip.right, area.right - TextCell.sidePad),
            "selected to the end: at least to the right side of the part seen");
    }
}

@("TextCell: a header note stands at the right of the title's cell, past the title, in the middle unless the header style says")
unittest
{
    import ptable_text.columnstyle : Valign;
    import ptable_text.testing : TestText;

    auto column = new TestText(ColumnDef("a", "Title", 0)); // a title of 50 past the left padding
    enum pad = TextCell.sidePad, gap = TextCell.noteGap;
    column.measureHeader();
    const area = Rect(100, 0, 200, 40), note = Measured(60, 60, 20);
    Rect at;
    assert(column.placeHeaderNote(area, area, 0, note, at) && at == Rect(300 - pad - 60, 10, 60, 20));
    column.style.header.valign = Valign.top;
    assert(column.placeHeaderNote(area, area, 0, note, at) && at.y == 0);
    column.style.header.valign = Valign.bottom;
    assert(column.placeHeaderNote(area, area, 0, note, at) && at.y == 20);

    // the room is from the end of the title and the gap to the padding at the right
    const room = (300 - pad) - (100 + pad + 50 + gap);
    assert(column.placeHeaderNote(area, area, 0, Measured(room, room, 20), at));
    assert(!column.placeHeaderNote(area, area, 0, Measured(room + 1, room + 1, 20), at));
    // only the part of the cell that is seen counts
    assert(column.placeHeaderNote(area, Rect(100, 0, 150, 40), 0, note, at) && at.right == 250 - pad, "the room right of it kept");
    assert(!column.placeHeaderNote(area, Rect(250, 0, 50, 40), 0, note, at));
    // a head stuck over the title, longer than it, ends at 200: the note the gap past it
    const past = (300 - pad) - (200 + gap);
    assert(column.placeHeaderNote(area, area, 200, Measured(past, past, 20), at));
    assert(!column.placeHeaderNote(area, area, 200, Measured(past + 1, past + 1, 20), at));
}

@("TextCell.textInsets: the text of a cell stands inside its insets: measured, laid out, hit and selected in the room they leave")
unittest
{
    import ptable.memory : Arena, mallocAllocator;
    import ptable.model : CellData, Extra;
    import ptable_text.testing : TestText;

    static final class Inset : TestText // a band of 20 left and 5 right of the text of a cell marked 1
    {
        this(ColumnDef def) { super(def); }

        protected override TextInsets textInsets(ref const CellInput cell) const
        {
            return cell.data !is null && cell.data.extra.bits == 1 ? TextInsets(20, 5) : TextInsets.init;
        }
    }

    auto column = new Inset(ColumnDef("c", "C"));
    const plainData = CellData("ab"w), insetData = CellData("ab"w, Extra(1));
    const plain = CellInput(0, 0, &plainData), inset = CellInput(0, 0, &insetData);
    assert(column.measure(inset, 0, true).maxWidth == column.measure(plain, 0, true).maxWidth + 25, "the insets add to the width");
    const area = Rect(100, 0, 200, 16);
    Rect where(ref const CellInput cell)
    {
        Rect r;
        column.rects(cell, area, area, 0, 2, (Rect got) { r = got; });
        return r;
    }

    assert(where(inset).x == where(plain).x + 20 && where(inset).w == 20, "the text moved by the left inset");
    assert(column.hitTest(inset, area, area, 105, 8) == 0, "a click on the band: the start of the text");
    assert(column.hitTest(inset, area, area, 100 + 3 + 20 + 12, 8) == 1, "between the glyphs where they are drawn");

    auto flex = new Inset(ColumnDef("text", "Text", 24, true));
    const longPlain = CellData("ab cd ef gh"w), longInset = CellData("ab cd ef gh"w, Extra(1));
    auto arena = Arena(mallocAllocator());
    const cellPlain = CellInput(0, 0, &longPlain), cellInset = CellInput(0, 0, &longInset);
    const wide = flex.layout(cellPlain, 66, arena).height;
    const narrow = flex.layout(cellInset, 66, arena).height;
    assert(narrow > wide, "a wrapped cell breaks in the width the insets leave");
    arena.release();
}

@("TextCell: in a font whose ASCII is exact a long word fills the lines of its cell: no run of it is rounded up")
unittest
{
    import ptable.memory : Buffer;
    import ptable.model : CellData;
    import ptable_text.measurer : FontMetrics;
    import ptable_text.testing : TestText;
    import ptable_text.textstyle : StyleSpan;
    import std.array : replicate;

    static final class Monospace : TextMeasurer
    {
        FontMetrics metrics(FontId font) { return FontMetrics(11, 3, 14, true); }
        double width(FontId font, const(wchar)[] text) { return text.length * 7.25; }
        int wrappedLines(FontId font, const(wchar)[] text, double width) { return -1; }
    }

    static final class Units : StyleParser // each unit in a style of its own
    {
        bool parse(const(wchar)[] text, size_t upTo, ref Buffer!StyleSpan spans) const nothrow
        {
            foreach (i; 0 .. upTo)
                if (!spans.put(StyleSpan(cast(uint) i + 1, TextStyle(1 + i % 2))))
                    return false;
            return true;
        }
    }

    static final class Styled : TestText
    {
        private Units _parser;
        this(ColumnDef def)
        {
            super(def, new Monospace);
            _parser = new Units;
        }
        protected override const(StyleParser) parserOf(ref const CellInput cell) const { return _parser; }
        size_t linesIn(ref const CellInput cell, double width) { return linesOf(cell, Rect(0, 0, width, 100), width).length; }
    }

    auto column = new Styled(ColumnDef("text", "Text", 24, true));
    const data = CellData("x"w.replicate(100));
    const cell = CellInput(0, 0, &data);
    assert(column.linesIn(cell, 20 * 7.25 + 2 * TextCell.sidePad) == 5, "twenty in a line");
}

@("TextCell: an underlined part of a text has one line under all of its words, in its ink, inside the line of the text; on each line it goes over")
unittest
{
    import ptable.memory : Buffer;
    import ptable.model : CellData;
    import ptable_text.testing : TestText;
    import ptable_text.textstyle : Emphasis, StyleSpan;

    static final class Brackets : StyleParser // what is from "<" to ">" is underlined
    {
        bool parse(const(wchar)[] whole, size_t upTo, ref Buffer!StyleSpan spans) const nothrow
        {
            const text = whole[0 .. upTo];
            foreach (i, c; text)
                if (c == '>' && !spans.put(StyleSpan(cast(uint) i + 1, TextStyle(1, Emphasis.underlined))))
                    return false;
                else if (i + 1 < text.length && text[i + 1] == '<' && !spans.put(StyleSpan(cast(uint) i + 1)))
                    return false;
            return text[$ - 1] == '>' || spans.put(StyleSpan(cast(uint) text.length));
        }
    }

    static final class Styled : TestText
    {
        private Brackets _parser;
        this(ColumnDef def)
        {
            super(def);
            _parser = new Brackets;
        }
        protected override const(StyleParser) parserOf(ref const CellInput cell) const { return _parser; }
        protected override Color styleInk(TextStyle style, Color ink, ref const DrawState state) const { return style.color ? Color(9, 9, 9) : ink; }
    }

    static final class Lines : Canvas
    {
        Rect[] fills;
        double[] baselines;
        void fillRect(Rect area, Color color)
        {
            assert(color == Color(9, 9, 9), "in the ink of its text");
            fills ~= area;
        }
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) { baselines ~= baseline; }
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) {}
    }

    auto column = new Styled(ColumnDef("text", "Text", 24, true));
    column.style.cell.valign = Valign.top;
    const data = CellData("ab <cd ef gh> ij <kl>"w); // ten a glyph
    const cell = CellInput(0, 0, &data);
    DrawState state;
    Lines drawn(double width)
    {
        auto canvas = new Lines;
        state.area = state.clip = Rect(0, 0, width, 100);
        column.draw(canvas, cell, state);
        return canvas;
    }

    enum pad = TextCell.sidePad;
    const one = drawn(500);
    assert(one.fills.length == 2, "a line a part, not a word");
    assert(one.fills[0].x == pad + 30 && one.fills[0].w == 100 && one.fills[1].x == pad + 170 && one.fills[1].w == 40);
    foreach (line; one.fills)
        assert(line.h > 0 && line.y >= one.baselines[0] && line.bottom <= TextCell.linePad + 14, "under the text, inside its line of 14");

    const two = drawn(90 + 2 * pad); // "ab <cd ef " / "gh> ij " / "<kl>"
    assert(two.fills.length == 3 && two.fills[0].x == pad + 30 && two.fills[1].x == pad && two.fills[1].w == 30 && two.fills[2].x == pad);
    assert(two.fills[1].y == two.fills[0].y + 14 && two.fills[2].y == two.fills[1].y + 14);
}
