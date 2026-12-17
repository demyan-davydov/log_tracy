//! Draws one frame of the table: the background and the padding, the rows on the screen (each by the painter, with
//! the text selected and the pinned columns over the scrolling ones), the header over them, the margins of the groups
//! with the heads that changed in the cells of their columns (over the header only in those cells: a margin going up
//! covers their titles, the heads of the rows on top stay there), what the columns draw over their titles (over the heads and the rows
//! under the header), the shadows of the pinned strips and the footer. It
//! draws what the table gives it (the slots, the places of the columns, what is picked) and changes nothing but the
//! rows the cache keeps (a row is read when it is first painted, the row above the screen for its head). See
//! docs/stories/painted-table.md.
module ptable.framepainter;

version (unittest) import ptable.testing : portsOf;
import ptable.column : DrawState, HeaderState;
import ptable.edgemargins : MarginsInView;
import ptable.layout : Pin, Placement, Placements;
import ptable.model : ItemKind;
import ptable.painter : CellContext, EmptyZone, GroupContext, Painter, RowContext;
import ptable.ports : Canvas, Color, LineStyle, Rect, Span;
import ptable.regions : Panes, cellIn, columnLineOf, panesOf, seenOf;
import ptable.rowcache : Entry;
import ptable.rowlayout : RowSlot;
import ptable.rowstore : RowStore;
import ptable.rowview : RowView;
import ptable.rowranges : RowRanges;
import ptable.selection : Part, Position, TextRange, cellPart;
import ptable.tablespace : TableSpace;

import std.algorithm.comparison : max, min;

/// What is picked in the frame: the rows selected and the text selected, if any
struct Picked
{
    const(RowRanges) rows;
    long current = -1; /// the row the keys move from (it need not be picked): `RowState.focused`
    bool hasText;
    TextRange text;
    long hoverRow = -1; /// the row under the mouse: `RowState.hover`
    size_t hoverColumn; /// the column of the model under it: with the row, `CellContext.hover`
    long pressedRow = -1; /// the row of the cell a button is down on (a clickable column): `CellContext.pressed`
    size_t pressedColumn;
    bool tableHasFocus = true; /// the table has the focus (the host says it): told to the painter with every hook that may draw by it
}

final class FramePainter
{
    private Painter _painter;
    private RowStore _store;
    private RowView _rows;
    private const(TableSpace)* _space;
    private size_t _frames;

    this(Painter painter, RowStore store, RowView rows, const(TableSpace)* space)
    {
        _painter = painter;
        _store = store;
        _rows = rows;
        _space = space;
    }

    /// The frames drawn so far
    size_t frames() const
    {
        return _frames;
    }

    /// Draws the background of the table only (a table detached from its host shows none of its rows)
    void paintBlank(Canvas canvas)
    {
        ++_frames;
        _painter.paintBackground(canvas, Rect(0, 0, _space.width, _space.height));
    }

    /// Draws the table: the whole of it is (0, 0, width, height) of `canvas`; `margins`: the parts of the margins above the first row and under
    /// the last one in the window on the rows (`RowViewport.marginsInView`)
    void paint(Canvas canvas, const(RowSlot)[] slots, ref const Placements p, ref const Picked picked, MarginsInView margins = MarginsInView.init)
    {
        ++_frames;
        const regions = _space.regions;
        _painter.beginFrame(canvas, slots.length ? slots[0].index : 0, slots.length);
        _painter.paintBackground(canvas, Rect(0, 0, _space.width, _space.height));
        paintMargins(canvas, margins);
        if (regions.marginLeft.w > 0)
            _painter.paintEmpty(canvas, regions.marginLeft, EmptyZone.marginLeft);
        if (regions.marginRight.w > 0)
            _painter.paintEmpty(canvas, regions.marginRight, EmptyZone.marginRight);
        const panes = panesOf(p, regions.rows); // where the cells of each area are seen, once a frame
        canvas.pushClip(Rect(regions.rows.x, regions.rows.y, regions.rows.w, regions.rows.h));
        foreach (ref slot; slots)
            paintRow(canvas, slot, p, panes, picked);
        foreach (ref slot; slots)
            paintRowOver(canvas, slot, picked);
        canvas.popClip();
        _painter.endFrame(canvas); // the rows were given top down: what the painter learned of them is complete
        paintHeader(canvas, p, panes, picked.tableHasFocus);
        paintGroups(canvas, slots, p, panes, picked.tableHasFocus);
        if (_store.headerNote.shown)
            paintHeaderNote(canvas, slots, p, panes); // over a head stuck over the title of its column too, past it
        paintOverTitles(canvas, p, panes); // under the shadows of the pinned strips, as the titles are
        paintPinnedShadows(canvas, p, panes);
        if (regions.footer.h > 0)
            _painter.paintFooter(canvas, regions.footer);
    }

    // The margins above the first row and under the last one, the parts of them in view: they are scrolled with the rows
    private void paintMargins(Canvas canvas, MarginsInView margins)
    {
        const y = _space.regions.rows.y, width = _space.width;
        if (margins.top.length > 0)
            _painter.paintEmpty(canvas, Rect(0, y + margins.top.start, width, margins.top.length), EmptyZone.marginTop);
        if (margins.bottom.length > 0)
            _painter.paintEmpty(canvas, Rect(0, y + margins.bottom.start, width, margins.bottom.length), EmptyZone.marginBottom);
    }

    // The groups: the margins across the rows, with the heads that changed in the cells of their columns; then, over the
    // title of each column that groups, only in its cell, the head of the rows on top and the margins going up over it
    private void paintGroups(Canvas canvas, const(RowSlot)[] slots, ref const Placements p, ref const Panes panes, bool tableHasFocus)
    {
        import std.math : round;

        const height = _space.fonts.geometry.groupHeight;
        const groups = _store.cache.groups.columns;
        if (height <= 0 || slots.length == 0 || groups.length == 0)
            return;
        const rows = _space.regions.rows, header = _space.regions.header;
        const pad = _space.fonts.geometry.groupPadTop; // the plate of the heads is the lower part of a margin
        // the place of the column that groups `k`th over the header, cut by its area as the titles are (the middle, or its pinned strip: a
        // column scrolled under a pinned one never covers it); empty if it is not shown or scrolled out of its area
        Rect placeOf(size_t k)
        {
            import std.algorithm.comparison : max, min;

            foreach (c; p.columns)
                if (c.defIndex == groups[k])
                {
                    const area = panes[c.area];
                    const left = max(c.x, area.x), right = min(c.x + c.width, area.x + area.w); // in the cell, not on the line beside it
                    return right > left ? Rect(left, header.y, right - left, header.h) : Rect.init;
                }
            return Rect.init;
        }

        void paintHead(size_t k, const(wchar)[] head, Rect column, double top, double h, bool sticky)
        {
            auto group = GroupContext(head, Rect(column.x, top, column.w, h), sticky, _store.columns.column(groups[k]));
            _painter.paintGroup(canvas, group, tableHasFocus);
        }

        canvas.pushClip(rows);
        foreach (ref slot; slots)
        {
            auto e = _store.entry(slot.index);
            const top = round(rows.y + slot.top);
            if (e.margin <= 0 || top + e.margin <= rows.y)
                continue;
            _painter.paintGroupBand(canvas, Rect(rows.x, top, rows.w, e.margin));
            const outline = min(_space.fonts.geometry.groupOutline, e.margin / 2); // in the room of the margin: it takes none of its own
            if (outline > 0)
            {
                _painter.paintGroupOutline(canvas, Rect(rows.x, top, rows.w, outline), true);
                _painter.paintGroupOutline(canvas, Rect(rows.x, top + e.margin - outline, rows.w, outline), false);
            }
            foreach (k; 0 .. groups.length)
            {
                const column = placeOf(k);
                // a row that reads as none (gone, the table not told yet) has no heads, while its margin says they changed
                if (column.w > 0 && (e.changed >> k & 1) && k < e.heads.length && e.heads[k].length)
                {
                    canvas.pushClip(Rect(column.x, rows.y, column.w, rows.h)); // the head in its column's area only
                    paintHead(k, e.heads[k], column, top + pad, height, false);
                    canvas.popClip();
                }
            }
        }
        canvas.popClip();

        foreach (k; 0 .. groups.length)
        {
            const column = placeOf(k);
            if (column.w <= 0)
                continue;
            canvas.pushClip(column);
            const head = stuckHead(slots, k);
            if (head.length)
                paintHead(k, head, column, header.y, height, true);
            foreach (i, ref slot; slots)
            {
                auto e = _store.entry(slot.index);
                const top = round(rows.y + slot.top) + pad; // of its plate
                if (e.margin > 0 && top < rows.y && (i > 0 || top > header.y) && (e.changed >> k & 1) && k < e.heads.length)
                    paintHead(k, e.heads[k], column, top, height, false); // a plate going up over the title
            }
            canvas.popClip();
        }
    }

    /// The head stuck over the title of the column that groups `k`th, for the rows `slots` on the screen (not empty); empty if none
    const(wchar)[] stuckHead(const(RowSlot)[] slots, size_t k)
    {
        import std.math : round;

        const header = _space.regions.header;
        auto first = _store.entry(slots[0].index);
        const firstTop = round(_space.regions.rows.y + slots[0].top) + _space.fonts.geometry.groupPadTop; // of its plate
        // while the first margin is not up yet, the head of its column that changed there is the one above it
        const(wchar)[] head = first.heads.length > k ? first.heads[k] : null;
        if (first.margin > 0 && firstTop > header.y && (first.changed >> k & 1))
        {
            const above = slots[0].index > 0 ? _store.cache.headsOf(slots[0].index - 1) : null;
            head = above.length > k ? above[k] : null;
        }
        return head;
    }

    private void paintHeader(Canvas canvas, ref const Placements p, ref const Panes panes, bool tableHasFocus)
    {
        const header = _space.regions.header;
        _painter.paintHeader(canvas, header);
        eachTitle(canvas, p, panes, header.down, (ref CellContext ctx, ref const Placement c) {
            ctx.column.drawHeader(canvas, ctx.area, HeaderState(ctx.hover, ctx.pressed));
            _painter.paintCell(canvas, ctx, tableHasFocus);
            if (c.lineAfter > 0 || c.lineBefore > 0)
                _painter.paintColumnLine(canvas, columnLineOf(c, header), ctx.column, true);
        });
    }

    // What the columns draw over their titles, over the heads and the note, the rows under the header too (down to their bottom), with
    // the part of each title seen in its strip; only the shadows of the pinned strips go over it
    private void paintOverTitles(Canvas canvas, ref const Placements p, ref const Panes panes)
    {
        const header = _space.regions.header;
        const down = Span(header.y, _space.regions.rows.bottom);
        eachTitle(canvas, p, panes, down, (ref CellContext ctx, ref const Placement c) {
            const strip = panes[c.area];
            const view = seenOf(ctx.area, Rect(strip.x, header.y, strip.w, header.h));
            if (view.w > 0)
                ctx.column.drawOverTitle(canvas, ctx.area, view);
        });
    }

    // The titles stand as the cells do: the middle ones in the middle (scrolled out of it they are not drawn over the margins nor under a
    // pinned strip), the pinned ones over them on their strips, with the edge of the strip; `draw` is given each in the clip of its strip
    // across and `down` down
    private void eachTitle(Canvas canvas, ref const Placements p, ref const Panes panes, Span down,
        scope void delegate(ref CellContext ctx, ref const Placement c) draw)
    {
        const header = _space.regions.header;
        RowContext row;
        row.area = header;
        foreach (area; [Pin.none, Pin.left, Pin.right])
        {
            const strip = panes[area];
            if (strip.w <= 0)
                continue;
            canvas.pushClip(Rect(strip.x, down.start, strip.w, down.length));
            foreach (ref c; p.columns)
                if (c.area == area)
                {
                    auto ctx = _rows.headerCellAt(row, c);
                    draw(ctx, c);
                }
            canvas.popClip();
        }
    }

    // The note of the header, beside the title of the column whose seen part ends rightmost on the screen (a column scrolled out of its
    // area is not seen; a wide one scrolled sideways may begin far left of the others), in that part, past the head stuck over the title
    private void paintHeaderNote(Canvas canvas, const(RowSlot)[] slots, ref const Placements p, ref const Panes panes)
    {
        import ptable.column : GroupInput;

        const header = _space.regions.header;
        const(Placement)* chosen;
        Rect seen;
        foreach (ref c; p.columns)
        {
            const strip = panes[c.area];
            const left = max(c.x, strip.x), right = min(c.x + c.width, strip.right);
            if (right > left && (chosen is null || right > seen.right))
            {
                chosen = &c;
                seen = Rect(left, header.y, right - left, header.h);
            }
        }
        if (chosen is null)
            return;
        RowContext row;
        row.area = header;
        auto ctx = _rows.headerCellAt(row, *chosen);
        double covered = 0; // where the head stuck over the title ends: drawn from the left of the part seen (`paintGroups`)
        const groups = _store.cache.groups.columns;
        if (_space.fonts.geometry.groupHeight > 0 && slots.length)
            foreach (k, defIndex; groups)
                if (defIndex == chosen.defIndex)
                {
                    const head = stuckHead(slots, k);
                    if (head.length)
                        covered = seen.x + ctx.column.measureGroup(GroupInput(head)).maxWidth;
                }
        Rect at;
        if (!ctx.column.placeHeaderNote(ctx.area, seen, covered, _store.headerNote.size, at))
            return;
        canvas.pushClip(header); // a header of a fixed height may be lower than the note
        _painter.paintHeaderNote(canvas, at, _store.headerNote.text);
        canvas.popClip();
    }

    // A pinned strip casts a shadow over the columns that went under it, from the header down: none while nothing is under it (the line
    // between the columns alone), wider and darker the more is, at its full past `shadowFull`. The table's own look, not the painter's.
    private void paintPinnedShadows(Canvas canvas, ref const Placements p, ref const Panes panes)
    {
        const rows = _space.regions.rows, header = _space.regions.header;
        const top = header.y, height = rows.bottom - header.y;
        if (p.leftWidth > 0)
            paintShadow(canvas, panes.left.right, top, height, p.scrollX, true);
        if (p.rightWidth > 0)
            paintShadow(canvas, panes.right.x, top, height, p.maxScrollX - p.scrollX, false);
    }

    private enum double shadowWidth = 4, shadowFull = 15; // dips: the widest shadow, the scroll that makes it so
    private enum double shadowAlpha = 64; // of the darkest band, at the strip

    // The shadow at `edge` of a strip, over the side away from it (`rightward`: the strip is left of the edge), for `hidden` dips under it
    private static void paintShadow(Canvas canvas, double edge, double top, double height, double hidden, bool rightward)
    {
        import std.math : round;

        const strength = min(max(0.0, hidden), shadowFull) / shadowFull;
        if (strength <= 0)
            return;
        const bands = max(1, cast(int) round(shadowWidth * strength));
        foreach (i; 0 .. bands)
        {
            const alpha = cast(ubyte) round(shadowAlpha * strength * (bands - i) / bands);
            const x = rightward ? edge + i : edge - i - 1;
            canvas.fillRect(Rect(x, top, 1, height), Color(0, 0, 0, alpha));
        }
    }

    private void paintRow(Canvas canvas, ref const RowSlot slot, ref const Placements p, ref const Panes panes, ref const Picked picked)
    {
        auto e = _store.entry(slot.index);
        auto row = _rows.rowContextAt(e, slot.index, slot, picked.rows);
        row.state.focused = cast(long) slot.index == picked.current;
        row.state.hover = cast(long) slot.index == picked.hoverRow;
        _painter.paintRow(canvas, row, picked.tableHasFocus);
        if (!e.valid)
            return;
        // the line between this row and the one above, in its own room above the row (none above the first row, nor above a group's first)
        if (e.separator > 0)
            _painter.paintRowLine(canvas, Rect(row.area.x, row.area.y - e.separator, row.area.w, e.separator), row);
        if (e.data.kind == ItemKind.virtual_)
        {
            if (_store.columns.length)
                paintCellAt(canvas, e, row, 0, row.area, _space.regions.rows, false, false, picked.tableHasFocus); // one cell across the row
            return;
        }
        paintRowCells(canvas, e, row, p, panes, picked);
    }

    // What goes over a row of data (not a virtual one), once all the rows are drawn: over what the rows under it drew too, the line
    // between it and the next one
    private void paintRowOver(Canvas canvas, ref const RowSlot slot, ref const Picked picked)
    {
        auto e = _store.entry(slot.index);
        if (!e.valid || e.data.kind == ItemKind.virtual_)
            return;
        auto row = _rows.rowContextAt(e, slot.index, slot, picked.rows);
        row.state.focused = cast(long) slot.index == picked.current;
        row.state.hover = cast(long) slot.index == picked.hoverRow;
        _painter.paintRowOver(canvas, row, picked.tableHasFocus);
    }

    // The cells of a row of data: the middle, then the pinned strips over it; each area its backs, its text selected, its cells (the opaque
    // row of a strip covers what the middle drew under it)
    private void paintRowCells(Canvas canvas, Entry* e, ref const RowContext row, ref const Placements p, ref const Panes panes,
        ref const Picked picked)
    {
        const pinned = p.leftWidth > 0 || p.rightWidth > 0;
        const clipped = Rect(panes.middle.x, row.area.y, panes.middle.w, row.area.h);
        if (pinned)
            canvas.pushClip(clipped);
        paintCellBacks(canvas, e, row, p, panes, Pin.none);
        if (picked.hasText)
            paintSelectedText(canvas, e, row, p, panes, picked.text, Pin.none, picked.tableHasFocus);
        foreach (c; p.columns)
            if (c.area == Pin.none)
                paintCellOf(canvas, e, row, c, p, panes, picked);
        if (!pinned)
            return;
        canvas.popClip();
        foreach (side; 0 .. 2)
        {
            const area = side == 0 ? Pin.left : Pin.right;
            const pane = panes[area];
            if (pane.w <= 0)
                continue;
            RowContext strip = row;
            strip.area = Rect(pane.x, row.area.y, pane.w, row.area.h);
            _painter.paintRow(canvas, strip, picked.tableHasFocus); // opaque: the middle goes under it
            paintCellBacks(canvas, e, row, p, panes, area);
            if (picked.hasText)
                paintSelectedText(canvas, e, row, p, panes, picked.text, area, picked.tableHasFocus);
            foreach (c; p.columns)
                if (c.area == area)
                    paintCellOf(canvas, e, row, c, p, panes, picked);
        }
    }

    // The backs of the cells in `area` that have fragments or whose column has a back of its own, the others are not even given a context
    private void paintCellBacks(Canvas canvas, Entry* e, ref const RowContext row, ref const Placements p, ref const Panes panes, Pin area)
    {
        foreach (c; p.columns)
        {
            if (c.area != area)
                continue;
            auto column = _store.columns.column(c.defIndex);
            const marked = c.defIndex < e.data.fragments.length && e.data.fragments[c.defIndex].length;
            if (!marked && !column.alwaysBack)
                continue;
            const cell = _rows.cellInputAt(e, row, c.defIndex);
            const place = cellIn(c, row.area);
            const state = DrawState(place, seenOf(place, panes[area]), row.state);
            column.drawBack(canvas, cell, state);
        }
    }

    private void paintCellOf(Canvas canvas, Entry* e, ref const RowContext row, ref const Placement c, ref const Placements p,
        ref const Panes panes, ref const Picked picked)
    {
        paintCellAt(canvas, e, row, c.defIndex, cellIn(c, row.area), panes[c.area],
            row.state.hover && c.defIndex == picked.hoverColumn, cast(long) row.index == picked.pressedRow && c.defIndex == picked.pressedColumn,
            picked.tableHasFocus, selectedPartOf(e, row, c, p, picked));
        if (c.lineAfter > 0 || c.lineBefore > 0)
            _painter.paintColumnLine(canvas, columnLineOf(c, row.area), _store.columns.column(c.defIndex), false);
    }

    // The cell `defIndex` of the row in `area`, seen in `pane`: its column draws it, the painter adds its border
    private void paintCellAt(Canvas canvas, Entry* e, ref const RowContext row, size_t defIndex, Rect area, Rect pane, bool hover, bool pressed,
        bool tableHasFocus, Part selected = Part.init)
    {
        auto ctx = _rows.cellContextAt(e, row, defIndex, area, pane);
        ctx.hover = hover;
        ctx.pressed = pressed;
        if (ctx.data !is null)
        {
            const cell = _rows.cellInputAt(e, row, defIndex);
            const state = DrawState(area, ctx.clip, row.state, hover, pressed, selected.any, cast(uint) selected.from, cast(uint) selected.to);
            ctx.column.draw(canvas, cell, state);
        }
        _painter.paintCell(canvas, ctx, tableHasFocus);
    }

    // The part of the text of the cell placed at `c` the text selected takes: a position counts the selectable cells as they stand (`Position.col`).
    // Only a row the selection touches looks for it
    private Part selectedPartOf(Entry* e, ref const RowContext row, ref const Placement c, ref const Placements p, ref const Picked picked)
    {
        if (!picked.hasText || row.index < picked.text.start.row || row.index > picked.text.end.row)
            return Part.init;
        foreach (col, ref s; _store.columns.selectable(p))
            if (s.defIndex == c.defIndex)
                return cellPart(picked.text, row.index, col, c.defIndex < e.data.cells.length ? e.data.cells[c.defIndex].text.length : 0);
        return Part.init;
    }

    // The text selected in the cells of the row that stand in `area`
    private void paintSelectedText(Canvas canvas, Entry* e, ref const RowContext row, ref const Placements p, ref const Panes panes, TextRange text,
        Pin area, bool tableHasFocus)
    {
        if (row.index < text.start.row || row.index > text.end.row)
            return; // the cells are not even looked at for a row the selection does not touch
        auto focused = _rows.focused(e, row, _store.columns.selectable(p), panes);
        _rows.selectionRects(focused, text, row.index, area, (Rect r) { _painter.paintTextSelection(canvas, r, tableHasFocus); });
    }
}

version (unittest)
{
    import ptable.layout : ColumnLayout;
    import ptable.columnhost : ColumnHost;
    import ptable.model : NumbersModel, TableModel;
    import ptable.painter : CellContext, RecordingCanvas, RowContext, TableGeometry;
    import ptable.ports : Color, FontId;
    import ptable.rowview : RowEnv;
    import ptable.tableports : TablePorts;
    import std.conv : to;

    // writes down what the painter is asked, in order
    private final class Noting : Painter
    {
        string[] calls;

        override void beginFrame(Canvas canvas, size_t firstRow, size_t rowCount) { calls ~= "begin " ~ firstRow.to!string ~ " " ~ rowCount.to!string; }
        override void endFrame(Canvas canvas) { calls ~= "end"; }
        override void paintBackground(Canvas canvas, Rect area) { calls ~= "background"; }
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus) { calls ~= "row"; }
        override void paintRowOver(Canvas canvas, ref const RowContext row, bool tableHasFocus) { calls ~= "over"; }
        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus) { calls ~= cell.isHeader ? "title" : "cell"; }
        override void paintHeader(Canvas canvas, Rect area) { calls ~= "header"; }
        override void paintTextSelection(Canvas canvas, Rect area, bool tableHasFocus) { calls ~= "selected"; }
    }

    private struct Frame
    {
        Noting painter;
        RowStore store;
        FramePainter painterOfFrame;
        ColumnLayout layout;
    }

    private Frame frameOf(size_t rows)
    {
        Frame f;
        f.painter = new Noting;
        f.layout = new ColumnLayout;
        f.store = new RowStore(new NumbersModel(rows), new ColumnHost(f.layout), portsOf(f.painter));
        bool widthChanged;
        f.store.resize(400, 200, widthChanged);
        f.store.ensure();
        auto view = new RowView(RowEnv(f.store.columns, f.store.space));
        f.painterOfFrame = new FramePainter(f.painter, f.store, view, f.store.space);
        return f;
    }
}

@("FramePainter: a frame is the background, the rows with their cells, then the header over them")
unittest
{
    auto f = frameOf(10);
    const slots = [RowSlot(0, 0, 16), RowSlot(1, 16, 16)];
    const p = f.store.places();
    const picked = Picked.init;
    f.painterOfFrame.paint(new RecordingCanvas, slots, p, picked);
    assert(f.painter.calls == ["begin 0 2", "background", "row", "cell", "cell", "row", "cell", "cell", "over", "over", "end", "header", "title", "title"],
        "the rows come top down between the begin and the end of the frame, what goes over them after all of them (over the line under a row "
        ~ "too, which the row under it draws), the header after them");
    assert(f.painterOfFrame.frames == 1);
}

@("FramePainter: a row that is not there is only its background, a pinned column is drawn over the others")
unittest
{
    auto f = frameOf(10);
    const none = Picked.init;
    const gone = [RowSlot(5000, 0, 16)]; // the model has no such row
    const p = f.store.places();
    f.painterOfFrame.paint(new RecordingCanvas, gone, p, none);
    assert(f.painter.calls[0 .. 3] == ["begin 5000 1", "background", "row"] && f.painter.calls[3] == "end", "no cells for a lost row");

    f.painter.calls = null;
    f.layout.setPin("n", Pin.left);
    const slots = [RowSlot(0, 0, 16)];
    f.store.ensure();
    const pinned = f.store.places();
    f.painterOfFrame.paint(new RecordingCanvas, slots, pinned, none);
    // the scrolling cells, then the strip of the pinned area (opaque row) and its cell
    assert(f.painter.calls[1 .. 8] == ["background", "row", "cell", "row", "cell", "over", "end"]);
}

@("FramePainter: the row under the mouse and the cell under it are told to the painter, the others are not")
unittest
{
    static final class Hovering : Painter
    {
        string[] seen;
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus) { if (row.state.hover) seen ~= "row " ~ row.index.to!string; }
        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus)
        {
            if (!cell.isHeader && cell.hover)
                seen ~= "cell " ~ cell.row.index.to!string ~ "," ~ cell.columnIndex.to!string;
            if (!cell.isHeader && cell.pressed)
                seen ~= "pressed " ~ cell.row.index.to!string ~ "," ~ cell.columnIndex.to!string;
        }
    }

    auto painter = new Hovering;
    auto store = new RowStore(new NumbersModel(10), new ColumnHost, portsOf(painter));
    bool widthChanged;
    store.resize(400, 200, widthChanged);
    store.ensure();
    auto view = new RowView(RowEnv(store.columns, store.space));
    auto frame = new FramePainter(painter, store, view, store.space);
    const slots = [RowSlot(0, 0, 16), RowSlot(1, 16, 16)];
    const p = store.places();
    Picked picked;
    picked.hoverRow = 1;
    picked.hoverColumn = 1;
    frame.paint(new RecordingCanvas, slots, p, picked);
    assert(painter.seen == ["row 1", "cell 1,1"], "one row, one cell of it");
    painter.seen = null;
    picked.pressedRow = 0;
    picked.pressedColumn = 0;
    frame.paint(new RecordingCanvas, slots, p, picked);
    assert(painter.seen == ["pressed 0,0", "row 1", "cell 1,1"], "the cell a button is down on, apart from the one the mouse is over");
    painter.seen = null;
    const nothing = Picked.init;
    frame.paint(new RecordingCanvas, slots, p, nothing);
    assert(painter.seen.length == 0, "no mouse over the table");
}

@("FramePainter: the back of a cell with fragments is painted after the row and before the text selected and the cells; the others have none")
unittest
{
    import ptable.model : Fragment, RowData;

    import ptable.column : CellInput, DrawState, TableColumn;
    import ptable.layout : ColumnDef;
    import ptable.testing : BoxColumn;

    // a column that writes down that the table asked it for the back of a cell, among the calls of the painter
    final class Backs : BoxColumn
    {
        string[]* calls;
        this(ColumnDef def, string[]* calls) { super(def); this.calls = calls; }
        override void drawBack(Canvas canvas, ref const CellInput cell, ref const DrawState state) { *calls ~= "back"; }
    }

    // the second cell of the rows with an even index has a fragment
    final class Marked : NumbersModel
    {
        TableColumn[] fixed;
        this(size_t count, string[]* calls)
        {
            super(count);
            fixed = [new Backs(ColumnDef("n", "N"), calls), new Backs(ColumnDef("text", "Text", 24, true), calls)];
        }

        override TableColumn[] columns() { return fixed; }

        override bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            const found = super.item(index, row, wanted);
            row.fragments = found && index % 2 == 0 ? [null, [Fragment(0, 1)]] : null; // the row is reused: say it every time
            return found;
        }
    }

    auto f = frameOf(10);
    f.store = new RowStore(new Marked(10, &f.painter.calls), new ColumnHost(f.layout), portsOf(f.painter));
    bool widthChanged;
    f.store.resize(400, 200, widthChanged);
    f.store.ensure();
    auto view = new RowView(RowEnv(f.store.columns, f.store.space));
    f.painterOfFrame = new FramePainter(f.painter, f.store, view, f.store.space);
    const slots = [RowSlot(0, 0, 16), RowSlot(1, 16, 16)];
    const p = f.store.places();
    Picked picked;
    picked.hasText = true;
    picked.text = TextRange(Position(0, 0, 0), Position(0, 1, 2));
    f.painterOfFrame.paint(new RecordingCanvas, slots, p, picked);
    const calls = f.painter.calls;
    assert(calls[0 .. 3] == ["begin 0 2", "background", "row"]);
    assert(calls[3] == "back", "right after the row's background");
    assert(calls[4] == "selected");
    size_t backs;
    foreach (call; calls)
        backs += call == "back";
    assert(backs == 1, "row 1 has no fragments: " ~ calls.to!string);
}

@("FramePainter: the text selected in a pinned column is drawn over the opaque row of its strip, that of the middle under the strip")
unittest
{
    auto f = frameOf(10);
    f.layout.setPin("n", Pin.left);
    f.store.ensure();
    const slots = [RowSlot(0, 0, 16)];
    const p = f.store.places();
    Picked picked;
    picked.hasText = true;
    picked.text = TextRange(Position(0, 0, 0), Position(0, 1, 2)); // the pinned cell stands first, then the text
    f.painterOfFrame.paint(new RecordingCanvas, slots, p, picked);
    assert(f.painter.calls[1 .. 10] == ["background", "row", "selected", "cell", "row", "selected", "cell", "over", "end"],
        "each area: its back, its text selected, its cells: " ~ f.painter.calls.to!string);
}

@("FramePainter: the text selected is drawn on the rows it touches only")
unittest
{
    auto f = frameOf(10);
    const slots = [RowSlot(0, 0, 16), RowSlot(1, 16, 16), RowSlot(2, 32, 16)];
    const p = f.store.places();
    Picked picked;
    picked.hasText = true;
    picked.text = TextRange(Position(1, 0, 0), Position(1, 1, 2));
    f.painterOfFrame.paint(new RecordingCanvas, slots, p, picked);
    size_t selected;
    foreach (call; f.painter.calls)
        selected += call == "selected";
    assert(selected >= 1 && selected <= 2, "only row 1: its two cells at most");
}

@("FramePainter: a cell is told the part of its text the selection takes, a cell it does not take is told none")
unittest
{
    import ptable.column : CellInput, DrawState, TableColumn;
    import ptable.layout : ColumnDef;
    import ptable.testing : BoxColumn;
    import std.format : format;

    // a column that writes down what it is told of the selection of a cell it draws
    final class Told : BoxColumn
    {
        string[]* seen;
        this(ColumnDef def, string[]* seen) { super(def); this.seen = seen; }
        override void draw(Canvas canvas, ref const CellInput cell, ref const DrawState state)
        {
            *seen ~= format("%s,%s:%s", cell.row, cell.col, state.hasSelection ? format("%s-%s", state.selectionFrom, state.selectionTo) : "none");
        }
    }

    final class Own : NumbersModel
    {
        TableColumn[] fixed;
        this(size_t count, string[]* seen)
        {
            super(count);
            fixed = [new Told(ColumnDef("n", "N"), seen), new Told(ColumnDef("text", "Text", 24, true), seen)];
        }

        override TableColumn[] columns() { return fixed; }
    }

    string[] seen;
    auto f = frameOf(10);
    f.store = new RowStore(new Own(10, &seen), new ColumnHost(f.layout), portsOf(f.painter));
    bool widthChanged;
    f.store.resize(400, 200, widthChanged);
    f.store.ensure();
    auto view = new RowView(RowEnv(f.store.columns, f.store.space));
    f.painterOfFrame = new FramePainter(f.painter, f.store, view, f.store.space);
    const slots = [RowSlot(0, 0, 16), RowSlot(1, 16, 16), RowSlot(2, 32, 16)];
    const p = f.store.places();
    Picked picked;
    picked.hasText = true;
    picked.text = TextRange(Position(0, 1, 1), Position(1, 0, 1)); // "row 0" from its second character, then "1" whole
    f.painterOfFrame.paint(new RecordingCanvas, slots, p, picked);
    assert(seen == ["0,0:none", "0,1:1-5", "1,0:0-1", "1,1:none", "2,0:none", "2,1:none"], seen.to!string);
    seen = null;
    const nothing = Picked.init;
    f.painterOfFrame.paint(new RecordingCanvas, slots, p, nothing);
    assert(seen == ["0,0:none", "0,1:none", "1,0:none", "1,1:none", "2,0:none", "2,1:none"], "no selection: " ~ seen.to!string);
}

version (unittest)
{
    import ptable.ports : Color, FontId;

    // a canvas that knows the clip it draws in
    private final class ClipCanvas : Canvas
    {
        Rect[] stack;

        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) { stack ~= area; }
        void popClip() { stack = stack[0 .. $ - 1]; }
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }
}

@("FramePainter: a cell is drawn in its area, the lines between the columns and between the rows apart in their own room; none right of the last column, none above the first row")
unittest
{
    import ptable.column : TableColumn;
    import ptable.painter : TableGeometry;

    static final class Lined : Painter
    {
        Rect[] cells, titles, columnLines, titleLines, rowLines;

        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.columnBorder = 2;
            g.rowBorder = 3;
            return g;
        }

        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus)
        {
            if (cell.isHeader)
                titles ~= cell.area;
            else
                cells ~= cell.area;
        }

        override void paintColumnLine(Canvas canvas, Rect area, TableColumn column, bool header)
        {
            if (header)
                titleLines ~= area;
            else
                columnLines ~= area;
        }

        override void paintRowLine(Canvas canvas, Rect area, ref const RowContext row) { rowLines ~= area; }
    }

    auto painter = new Lined;
    auto layout = new ColumnLayout;
    auto store = new RowStore(new NumbersModel(10), new ColumnHost(layout), portsOf(painter));
    bool widthChanged;
    store.resize(400, 121, widthChanged);
    layout.setWidth("n", 60);
    store.ensure();
    auto view = new RowView(RowEnv(store.columns, store.space));
    auto frame = new FramePainter(painter, store, view, store.space);
    const slots = [RowSlot(0, 0, 16), RowSlot(1, 16, 19)];
    const none = Picked.init;
    frame.paint(new ClipCanvas, slots, store.places(), none);
    const rows = store.space.regions.rows, header = store.space.regions.header;
    assert(painter.cells == [Rect(0, rows.y, 60, 16), Rect(62, rows.y, 338, 16), Rect(0, rows.y + 19, 60, 16), Rect(62, rows.y + 19, 338, 16)],
        "the cells of the rows, the line between them; the second row under the line above it");
    assert(painter.columnLines == [Rect(60, rows.y, 2, 16), Rect(60, rows.y + 19, 2, 16)], "the line between the cells, as high as they; none right of the last");
    assert(painter.rowLines == [Rect(rows.x, rows.y + 16, rows.w, 3)], "only between the rows: above the second, across the block of the columns");
    assert(painter.titles == [Rect(0, header.y, 60, header.h), Rect(62, header.y, 338, header.h)], "the titles and the line between them");
    assert(painter.titleLines == [Rect(60, header.y, 2, header.h)], "the line of the header");
}

@("FramePainter: with margins and a scroll the titles are drawn as the cells are: the middle ones in the middle, the pinned ones over them on their strip")
unittest
{
    import ptable.regions : SideMargins;

    class Margined : Painter
    {
        Rect[] titleClips, cellAreas;
        string[] zones;

        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus)
        {
            auto clips = cast(ClipCanvas) canvas;
            if (cell.isHeader)
                titleClips ~= clips.stack[$ - 1];
            else
                cellAreas ~= cell.area;
        }

        override void paintEmpty(Canvas canvas, Rect area, EmptyZone zone) { zones ~= zone == EmptyZone.marginLeft ? "left" : zone == EmptyZone.marginRight ? "right" : "other"; }
    }

    auto painter = new Margined;
    auto layout = new ColumnLayout;
    auto host = new ColumnHost(layout);
    host.setMargins(SideMargins(20, 10));
    auto store = new RowStore(new NumbersModel(10), host, portsOf(painter));
    bool widthChanged;
    store.resize(400, 121, widthChanged);
    layout.setWidth("n", 60);
    layout.setWidth("text", 500);
    layout.setPin("n", Pin.left);
    layout.setScrollX(100); // the middle column scrolled left under the pinned one
    store.ensure();
    auto view = new RowView(RowEnv(store.columns, store.space));
    auto frame = new FramePainter(painter, store, view, store.space);
    const slots = [RowSlot(0, 0, 16)];
    const p = store.places();
    const none = Picked.init;
    frame.paint(new ClipCanvas, slots, p, none);
    assert(painter.zones == ["left", "right"], "the margins are their own zones");
    assert(painter.titleClips == [Rect(20 + 60, 0, 370 - 60, 21), Rect(20, 0, 60, 21)],
        "the scrolled title in the middle, not over the pinned one; the pinned title after it on its strip");
    assert(p.columns[0].x == 20 && p.columns[1].x == 20 + 60 - 100, "pinned at the origin, the middle one scrolled");
}

version (unittest)
{
    // keeps the clip a head is painted in
    private final class Clips : Canvas
    {
        Rect[] stack;
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) { fillRect(area, color); }
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) { stack ~= area; }
        void popClip() { stack = stack[0 .. $ - 1]; }
        void fillLine(Rect area, Color color, LineStyle style) { fillRect(area, color); }
    }

    // writes down the bands and the heads, their tops from the top of the rows, and the clips
    private final class Groups : Painter
    {
        string[] seen;
        Rect[] clips, places;
        double rowsTop;
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
        override void paintGroupBand(Canvas canvas, Rect area)
        {
            seen ~= "band " ~ (area.y - rowsTop).to!string;
            clips ~= (cast(Clips) canvas).stack[$ - 1];
            places ~= area;
        }
        override void paintGroup(Canvas canvas, ref GroupContext group, bool tableHasFocus)
        {
            seen ~= (group.sticky ? "sticky " : "") ~ group.head.to!string ~ " " ~ (group.cell.y - rowsTop).to!string;
            clips ~= (cast(Clips) canvas).stack[$ - 1];
            places ~= group.cell;
        }
    }

    private struct GroupFrame
    {
        Groups painter;
        RowStore store;
        FramePainter frame;
        const(Placements)* p;

        // paints the rows from `first` on, the first one `top` from the top of the rows
        void paint(size_t first, double top)
        {
            painter.seen = null;
            painter.clips = painter.places = null;
            RowSlot[] slots;
            foreach (i; first .. first + 6)
            {
                const h = store.heightOf(i);
                slots ~= RowSlot(i, top, h);
                top += h;
            }
            const none = Picked.init;
            frame.paint(new Clips, slots, *p, none);
        }
    }

    private GroupFrame groupFrameOf(TableModel model, ColumnLayout layout = null, double width = 400)
    {
        GroupFrame f;
        f.painter = new Groups;
        f.store = new RowStore(model, new ColumnHost(layout !is null ? layout : new ColumnLayout), portsOf(f.painter));
        bool widthChanged;
        f.store.resize(width, 300, widthChanged);
        f.store.ensure();
        f.painter.rowsTop = f.store.space.regions.rows.y;
        f.frame = new FramePainter(f.painter, f.store, new RowView(RowEnv(f.store.columns, f.store.space)), f.store.space);
        f.p = &f.store.places();
        return f;
    }
}

@("FramePainter: a margin is a band across the rows with its head in its column's cell; over the header only that cell, where the head of the rows on top stands")
unittest
{
    import ptable.testing : DatedModel;

    auto f = groupFrameOf(new DatedModel(100, 3));
    const rows = f.store.space.regions.rows, header = f.store.space.regions.header;
    assert(header.y == 0 && rows.y == 21, "a header of 21 over the rows");
    const time = f.p.columns[0]; // the column whose heads group the rows

    // rows of 16, the first of a later day (3, 6) 20 more; the header is 21 over the rows (-21 from their top)
    f.paint(0, 0);
    assert(f.painter.seen == ["band 48", "d1 48", "sticky d0 -21"], "the first row has no margin: from the start its head is over the title");
    assert(f.painter.places[0] == Rect(rows.x, rows.y + 48, rows.w, 20) && f.painter.places[1] == Rect(time.x, rows.y + 48, time.width, 20),
        "the band across the rows, the head in the cell of its column");
    assert(f.painter.clips[0] == rows && f.painter.clips[1] == Rect(time.x, rows.y, time.width, rows.h), "in the rows, the head in its column");
    assert(f.painter.clips[2] == Rect(time.x, header.y, time.width, header.h), "only over the column's title, not over the line right of it");

    f.paint(1, -5);
    assert(f.painter.seen == ["band 27", "d1 27", "band 95", "d2 95", "sticky d0 -21"]);

    f.paint(3, -8);
    assert(f.painter.seen == ["band -8", "d1 -8", "band 60", "d2 60", "sticky d0 -21", "d1 -8"], "the next margin goes up over the title");

    f.paint(3, -30);
    assert(f.painter.seen == ["band 38", "d2 38", "sticky d1 -21"], "at the top it stays over the title");
}

@("FramePainter: what a column draws over its title comes after the head stuck over it, given the title's cell, clipped to the rows' bottom")
unittest
{
    import ptable.layout : ColumnDef;
    import ptable.testing : BoxColumn, DatedModel;

    static final class OverTitle : BoxColumn
    {
        Groups painter;
        this(ColumnDef def) { super(def); }
        override void drawOverTitle(Canvas canvas, Rect area, Rect view)
        {
            painter.seen ~= "over " ~ def.id;
            painter.places ~= area;
            painter.places ~= view;
            painter.clips ~= (cast(Clips) canvas).stack[$ - 1];
        }
    }

    auto model = new DatedModel(100, 3);
    auto time = new OverTitle(model.columns[0].def);
    time.parts = model.columns[0].parts;
    model.columns[0] = time;
    auto f = groupFrameOf(model);
    time.painter = f.painter;
    const header = f.store.space.regions.header, rows = f.store.space.regions.rows, placed = f.p.columns[0];
    f.paint(0, 0);
    assert(f.painter.seen == ["band 48", "d1 48", "sticky d0 -21", "over time"], "over the head of the rows on top, after it");
    assert(f.painter.places[$ - 2] == Rect(placed.x, header.y, placed.width, header.h), "in the cell of the title");
    assert(f.painter.places[$ - 1] == f.painter.places[$ - 2], "seen whole");
    assert(f.painter.clips[$ - 1] == Rect(rows.x, header.y, rows.w, rows.bottom - header.y), "the rows under the header too");
}

@("FramePainter: rows grouped by two columns: a margin has the heads of the columns that changed, the header the head of each over its title")
unittest
{
    import ptable.testing : TwoHeadsModel;

    auto f = groupFrameOf(new TwoHeadsModel(100));
    const header = f.store.space.regions.header;

    // the day changes every 5 rows, the shift every 3; rows of 16, a margin of 20
    f.paint(0, 0);
    assert(f.painter.seen == ["band 48", "S1 48", "band 100", "D1 100", "sticky D0 -21", "sticky S0 -21"],
        "the shift alone at row 3, the day alone at row 5; each title its own head");
    assert(f.painter.clips[4] == Rect(f.p.columns[0].x, header.y, f.p.columns[0].width, header.h)
        && f.painter.clips[5] == Rect(f.p.columns[1].x, header.y, f.p.columns[1].width, header.h));

    f.paint(15, 0);
    assert(f.painter.seen == ["band 0", "D3 0", "S5 0", "band 68", "S6 68", "band 120", "D4 120", "sticky D2 -21", "sticky S4 -21"],
        "both at row 15, under the heads of the rows above it, still on the titles");

    f.paint(15, -8);
    assert(f.painter.seen == ["band -8", "D3 -8", "S5 -8", "band 60", "S6 60", "band 112", "D4 112",
        "sticky D2 -21", "D3 -8", "sticky S4 -21", "S5 -8"], "the margin goes up over both titles");
}

@("FramePainter: with room above the plate, the band is the whole margin and the head's plate its lower part, as high as the header")
unittest
{
    import ptable.testing : DatedModel;

    static final class Padded : Painter
    {
        Rect[] bands, plates;
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; g.groupPadTop = 6; return g; }
        override void paintGroupBand(Canvas canvas, Rect area) { bands ~= area; }
        override void paintGroup(Canvas canvas, ref GroupContext group, bool tableHasFocus) { if (!group.sticky) plates ~= group.cell; }
    }

    auto painter = new Padded;
    auto store = new RowStore(new DatedModel(100, 3), new ColumnHost, portsOf(painter));
    bool widthChanged;
    store.resize(400, 300, widthChanged);
    store.ensure();
    auto frame = new FramePainter(painter, store, new RowView(RowEnv(store.columns, store.space)), store.space);
    const p = store.places();
    RowSlot[] slots;
    double top = 0;
    foreach (i; 0 .. 6)
    {
        slots ~= RowSlot(i, top, store.heightOf(i));
        top += store.heightOf(i);
    }
    const none = Picked.init;
    frame.paint(new RecordingCanvas, slots, p, none);
    const rows = store.space.regions.rows;
    assert(painter.bands == [Rect(rows.x, rows.y + 48, rows.w, 26)], "the margin of row 3: the room and the plate");
    assert(painter.plates == [Rect(p.columns[0].x, rows.y + 48 + 6, p.columns[0].width, 20)], "the plate at its bottom, in the cell");
}

@("FramePainter: the lines of a margin are at its top and its bottom, in its room: after the band, before the plates, the margin as high as without them")
unittest
{
    import ptable.testing : DatedModel;

    static final class Outlined : Painter
    {
        string[] calls;
        Rect[] lines;
        Rect band;
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; g.groupPadTop = 6; g.groupOutline = 2; return g; }
        override void paintGroupBand(Canvas canvas, Rect area) { calls ~= "band"; band = area; }
        override void paintGroupOutline(Canvas canvas, Rect area, bool top) { calls ~= top ? "top" : "bottom"; lines ~= area; }
        override void paintGroup(Canvas canvas, ref GroupContext group, bool tableHasFocus) { if (!group.sticky) calls ~= "plate"; }
    }

    auto painter = new Outlined;
    auto store = new RowStore(new DatedModel(100, 3), new ColumnHost, portsOf(painter));
    bool widthChanged;
    store.resize(400, 300, widthChanged);
    store.ensure();
    auto frame = new FramePainter(painter, store, new RowView(RowEnv(store.columns, store.space)), store.space);
    RowSlot[] slots;
    double top = 0;
    foreach (i; 0 .. 6)
    {
        slots ~= RowSlot(i, top, store.heightOf(i));
        top += store.heightOf(i);
    }
    const none = Picked.init;
    frame.paint(new RecordingCanvas, slots, store.places(), none);
    const rows = store.space.regions.rows;
    assert(painter.band == Rect(rows.x, rows.y + 48, rows.w, 26), "the margin of row 3 as high as without the lines: they take no room");
    assert(painter.lines == [Rect(rows.x, rows.y + 48, rows.w, 2), Rect(rows.x, rows.y + 48 + 26 - 2, rows.w, 2)], "at its top and its bottom");
    assert(painter.calls == ["band", "top", "bottom", "plate"], "over the band, under the plate");
}

@("FramePainter: the head of a group of a column scrolled under a pinned one is cut by the middle: it never covers the pinned column")
unittest
{
    import ptable.column : TableColumn;
    import ptable.layout : ColumnDef;
    import ptable.model : CellData, ModelListener, RowData;
    import ptable.testing : DatedModel, withBoxes;

    // the rows of a `DatedModel` with a column of numbers before them
    static final class Numbered : TableModel
    {
        DatedModel dated;
        TableColumn[] all;
        this()
        {
            dated = new DatedModel(100, 3);
            all = withBoxes([ColumnDef("n", "N")]) ~ dated.columns();
        }
        size_t itemCount() { return dated.itemCount; }
        TableColumn[] columns() { return all; }
        bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            if (!dated.item(index, row, wanted.length > 1 ? wanted[1 .. $] : null))
                return false;
            row.cells = [CellData("1"w)] ~ row.cells;
            row.fragments = null;
            return true;
        }
        bool indexOf(ulong rowId, out size_t index) { return dated.indexOf(rowId, index); }
        size_t subscribe(ModelListener listener) { return 0; }
        void unsubscribe(size_t handle) {}
    }

    auto layout = new ColumnLayout;
    auto painter = new Groups;
    auto store = new RowStore(new Numbered, new ColumnHost(layout), portsOf(painter));
    bool widthChanged;
    store.resize(400, 300, widthChanged);
    layout.setWidth("n", 40);
    layout.setWidth("time", 100);
    layout.setPin("n", Pin.left);
    layout.setScrollX(50); // the time column starts 10 under the pinned one
    store.ensure();
    painter.rowsTop = store.space.regions.rows.y;
    auto frame = new FramePainter(painter, store, new RowView(RowEnv(store.columns, store.space)), store.space);
    RowSlot[] slots;
    double top = 0;
    foreach (i; 0 .. 6)
    {
        slots ~= RowSlot(i, top, store.heightOf(i));
        top += store.heightOf(i);
    }
    const none = Picked.init;
    frame.paint(new Clips, slots, store.places(), none);
    const rows = store.space.regions.rows;
    assert(painter.places.length > 1, "heads were drawn");
    foreach (i, place; painter.places)
        if (painter.seen[i].length < 4 || painter.seen[i][0 .. 4] != "band")
        {
            assert(place.x >= rows.x + 40, "a head is in the middle, right of the pinned column: " ~ painter.seen[i]);
            assert(painter.clips[i].x >= rows.x + 40, "and cut there: " ~ painter.seen[i]);
        }
}

@("FramePainter: a head scrolled sideways out of the block of the columns is cut by it, over the header as its title")
unittest
{
    import ptable.testing : DatedModel;

    auto layout = new ColumnLayout;
    auto f = groupFrameOf(new DatedModel(100, 3), layout, 60); // narrower than the columns: they scroll
    f.paint(0, 0);
    f.store.host.settle(f.store.host.least); // the titles widen the columns (no table here settles them)
    layout.setScrollX(15);
    f.store.ensure();
    f.p = &f.store.places();
    const rows = f.store.space.regions.rows, header = f.store.space.regions.header;
    const time = f.p.columns[0];
    assert(time.x < rows.x, "the time column scrolled out of the block on the left");
    f.paint(1, -5);
    const sticky = f.painter.clips[$ - 1];
    assert(sticky == Rect(rows.x, header.y, time.x + time.width - rows.x, header.h), "the head over the title is cut at the block's edge");
}

@("FramePainter: a hidden column that groups gives no margins: its cells have no text, so no heads")
unittest
{
    import ptable.testing : TwoHeadsModel;

    auto layout = new ColumnLayout;
    layout.setVisible("shift", false);
    auto f = groupFrameOf(new TwoHeadsModel(100), layout);
    f.paint(0, 0);
    assert(f.painter.seen == ["band 80", "D1 80", "sticky D0 -21"], "the day's margins alone");
}

@("FramePainter: under a margin the strip of a pinned column stands where its row does, no higher, no taller")
unittest
{
    import ptable.testing : DatedModel;

    static final class Rows : Painter
    {
        Rect[] areas;
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus) { areas ~= row.area; }
    }

    auto painter = new Rows;
    auto layout = new ColumnLayout;
    auto store = new RowStore(new DatedModel(100, 3), new ColumnHost(layout), portsOf(painter));
    bool widthChanged;
    store.resize(400, 300, widthChanged);
    layout.setPin("time", Pin.left);
    store.ensure();
    auto frame = new FramePainter(painter, store, new RowView(RowEnv(store.columns, store.space)), store.space);
    const p = store.places();
    const slots = [RowSlot(3, 0, store.heightOf(3))]; // the first row of day 1: a margin of 20 over its 16
    const none = Picked.init;
    frame.paint(new RecordingCanvas, slots, p, none);
    const rowsTop = store.space.regions.rows.y;
    assert(painter.areas.length == 2, "the row and the strip of the pinned column");
    foreach (area; painter.areas)
        assert(area.y == rowsTop + 20 && area.h == 16, "under the margin, as high as the row");
}

@("FramePainter: a header note is drawn after the head stuck over its column's title, past it")
unittest
{
    import ptable.column : Measured;
    import ptable.testing : DatedModel;

    final class Notes : Painter
    {
        string[] calls;
        Rect at;
        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.groupHeight = 21;
            return g;
        }
        override Measured headerNoteSize(const(wchar)[] note) { return Measured(note.length * 10, note.length * 10, 16); }
        override void paintHeaderNote(Canvas canvas, Rect area, const(wchar)[] note) { calls ~= "note"; at = area; }
        override void paintGroup(Canvas canvas, ref const GroupContext group, bool tableHasFocus) { if (group.sticky) calls ~= "head"; }
    }

    auto painter = new Notes;
    auto layout = new ColumnLayout;
    layout.setVisible("text", false); // the time column, which groups, is the last one
    layout.setWidth("time", 300); // room past its title and its head
    auto model = new DatedModel(100, 3);
    model.dayPrefix = "alongday-"; // the head is longer than the title
    auto store = new RowStore(model, new ColumnHost(layout), portsOf(painter));
    bool widthChanged;
    store.resize(400, 200, widthChanged);
    store.ensure();
    store.setHeaderNote("n"w);
    auto frame = new FramePainter(painter, store, new RowView(RowEnv(store.columns, store.space)), store.space);
    const slots = [RowSlot(0, 0, 16), RowSlot(1, 16, 16)];
    Picked picked;
    frame.paint(new RecordingCanvas, slots, store.places(), picked);
    assert(painter.calls == ["head", "note"], "the note over the plate of the head");

    // room past the title (46) and not past the head ("alongday-0": 3 + 100 + 3): none
    layout.setWidth("time", 110);
    store.ensure();
    painter.calls = null;
    frame.paint(new RecordingCanvas, slots, store.places(), picked);
    assert(painter.calls == ["head"], "the note does not go over the head");
}
