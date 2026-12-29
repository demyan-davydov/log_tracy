//! The table that draws its rows itself: the part that knows what is where and what an input does,
//! free of any host. It reads the rows from a `TableModel` through a `RowCache`, the columns from a
//! `ColumnLayout`, measures text through a `TextMeasurer`, draws every part through a `Painter` on a
//! `Canvas`, and tells the host what it needs by `TableEvents`. The host feeds it the size, the mouse
//! and the keys. It reads none of the data the model attaches to rows and cells (`Extra`): that goes to the
//! painter as it is. See docs/stories/painted-table.md.
module ptable.table;

version (unittest) import ptable.testing : portsOf, withBoxes;
import ptable.column : TableColumn;
import ptable.columnhost : ColumnHost;
import ptable.columnset;
import ptable.destination : Destination;
import ptable.endfollow : EndFollow, EndStep, Whereabouts;
import ptable.layout;
import ptable.lookchange : LookChange;
import ptable.navigation;
import ptable.pointer;
public import ptable.pointerdispatch : PointerAction, PointerMessage, PointerTarget, TargetKind;
public import ptable.tablepointer : OverKinds;
import ptable.tablepointer : Capture, TablePointer;
import ptable.hitregion : Area, areaAt;
import ptable.rowcopy;
import ptable.framepainter : FramePainter, Picked;
import ptable.rowview : RowEnv, RowView;
import ptable.dragscroll : DragScroll;
import ptable.scrollmotion : CoastPolicy, farShape, ScrollMotion, wheelShape;
import ptable.rowpicker : PickPorts, RowPicker;
import ptable.tableselection : TableSelection;
import ptable.tablehit : CopyTarget, HitKind, PointerKind, TableHit;
import ptable.rowhits : RowHits;
import ptable.rowpicks : Pick;
import ptable.rowranges : RowRange;
import ptable.rowstore : RowStore;
public import ptable.tableports : TablePorts;
import ptable.memory : mallocAllocator;
import std.experimental.allocator : RCIAllocator;
import ptable.model;
import ptable.painter;
import ptable.ports;
import ptable.regions;
import ptable.rowcache;
import ptable.rowlayout;
import ptable.selection;
import ptable.scrollplace : CellPosition;
import ptable.viewport;

import std.algorithm.comparison : max, min;
import std.conv : to;
import std.math : ceil, floor, round;

public import ptable.navigation : Key;

/// What the table counts, for the checks of a host
struct TableStats
{
    size_t fetches; /// items read from the model
    size_t cachedRows;
    size_t frames; /// paints
    size_t rowsOnScreen;
    size_t first; /// the first item on the screen
    size_t fitRounds; /// the rounds the last layout took to settle the widths and the heights of the rows
}

/// What the table tells its host; every one may be left null
struct TableEvents
{
    /// The table wants to be painted again (a state changed)
    void delegate() invalidate;
    /// Only this area of the table (its own coordinates) is to be painted again: a row or a cell changed how it looks (a hover, a press,
    /// a step of an animation). Null: the host does not tell areas, `invalidate` is called instead.
    void delegate(Rect area) invalidateArea;
    /// A row was selected (a click, the keys, a drag over rows): the item and its id. `delayed`: a drag or a step of the keys moved it and it may
    /// move on, whoever follows it waits for it to rest (a click and a selection asked for are not)
    void delegate(size_t item, ulong rowId, bool delayed) rowSelected;
    /// The mouse came over a thing of the table (a title, a cell), left it, or clicked it (a press and a release on it without a drag).
    /// A leave and an enter only when the mouse came to another thing (moved, or the rows moved under it: told after the paint). What it
    /// means (an anchor, a link, a tooltip) is the application's
    void delegate(in PointerMessage message) pointer;
    /// A drag or a press needs the mouse even outside the table: the host captures it
    void delegate(bool on) capture;
    /// What a scroll bar shows changed (a scroll, another count): the host's bar is told it after a paint
    void delegate(ScrollMetrics metrics) scrolled;
    /// What a horizontal scroll bar shows changed (the columns' widths, a scroll sideways): `shown` is the room the scrolling columns have
    /// of what they need, `fraction` how far they are scrolled of how far they can be. After a paint, like `scrolled`.
    void delegate(ScrollMetrics metrics) scrolledX;
    /// The table wants a frame to go on (a drag scrolls the rows): the host calls `tick` with the time of the next
    /// frame and again for as long as `tick` says it wants one. Null: the host gives no frames, and a drag past the
    /// rows does not scroll them.
    void delegate() needFrame;
    /// The table follows the end of its rows now (`on`) or no more: it reached the end, or it was moved away from it. Told once for each change,
    /// after a paint
    void delegate(bool on) followingEnd;
    /// A copy, of rows or of the text selected, took less than it was asked (`CopiedRows.cut`): the limit of the copy format stopped it (the
    /// user is to know)
    void delegate(CopiedRows copied) copyCut;
}

// What the host was last told of the scrolls, to tell it again only when it changes
private struct ReportedScroll
{
    ScrollMetrics rows, columns;
}

// A row of the table by the id the model gave it (`RowData.id`), or none
private struct RowKey
{
    bool known;
    ulong id;
}

final class Table
{
    /// Which place of the window is kept when the heights of the rows change (a font, the width of the window): null,
    /// the top edge of the first row. The host's policy: the selected row, the middle of the window.
    AnchorPolicy anchorPolicy;

    /// Where the coast after a pan ends: null, where its speed takes it. The host's policy: a row start (a setting).
    CoastPolicy coastPolicy;

    /// The table's events: set the ones the host listens to
    TableEvents events;


    private RowStore _store; // the rows kept, the model's columns and the layout, brought up to date
    private FramePainter _frame; // draws a frame from what the table gives it
    private RowHits _hits; // what a point of the table hits in the rows

    private RowViewport _viewport; // the window on the rows: what is on the screen and the scroll
    private ReportedScroll _reported; // what the host was told of the scrolls last
    /// The room, in pixels, a row that is brought into view is left from the edge it came from (a row picked by the keys, by a click on one cut by
    /// an edge, by a jump): 0, the row at the edge, by default
    double revealMargin = 0;
    /// Where a glide to a row begins (`RowViewport.jumpToGlide`): a row near and out of view peeks in by `peek` pixels, at most half
    /// of it, and glides the rest as a step of the wheel; a place more than `lead` windows off begins `lead` windows before it and
    /// glides quickly (`farShape`), so a jump across the document reads as a rush. Trial values, to be tuned by eye
    enum Approach approach = Approach(20, 2);
    static assert(approach.lead <= 2, "topOf knows no row farther: a far glide would begin farther than the row was");
    private enum landRounds = 8; // a safeguard of `land`: after the first of them the widths of the columns only widen

    private bool _tableHasFocus = true; // the host says it (`tableHasFocus`): told to the painter with the hooks that may draw by it
    private bool _followEndAble; // `followEnd`: the table may follow the end of its rows
    private EndFollow _follow; // whether it does now
    private Whereabouts _placed; // where the table last put the rows by itself, and whether somebody moved them up since
    private Destination _goal; // where the rows are told to come to stand and do not yet surely (none: nowhere): a glide on its way, or a jump to be painted
    private bool _newList = true; // the rows are other ones (or not yet any): the mode is read anew at the next paint
    private bool _toldFollowing; // what the host was told of the mode last

    private bool _detached; // `detach`: the table left its host for a while
    private size_t _fitRounds; // the rounds the settling of the widths of the last layout took, 0 if it settled none (a statistic)
    private RowPicker _picker; // the rows picked and how the input picks them, the text selected, the press and the copy
    private TablePointer _mouse; // where the mouse is, what it is over, the press and what the host is to hear of them
    private ScrollMotion _motion; // the scrolls on the host's frames: a drag past the rows, the wheel's step, the coast
    private bool _passOfTick; // the tick of this frame began the pass and read its rows: the paint that follows draws them
    // The current row by its id, read whenever it moves (`currentMoved`): what a reorder finds it by, the rows at its index being
    // others by then
    private RowKey _current;

    this(TableModel model, ColumnHost host, TablePorts ports)
    {
        _store = new RowStore(model, host, ports, &measureWindow);
        _picker = new RowPicker(new TableSelection(new RowCopier(model, _store.columns, ports.copyFormat)),
            PickPorts(&isVirtualItem, &rowAtHeight, &showRow, &toldRow, &invalidate, &currentMoved));
        _viewport = new RowViewport(&_store.heightOf, &_store.estimateOf);
        _motion = new ScrollMotion;
        auto rows = new RowView(RowEnv(_store.columns, _store.space, _store.cache.memos));
        _frame = new FramePainter(ports.painter, _store, rows, _store.space);
        _hits = new RowHits(_store, _viewport, rows);
        _mouse = new TablePointer;
        _store.listen((const ModelChange change) { modelChanged(change); }, (const LayoutChange change) { layoutChanged(change); });
    }

    /// Lets go of the model and the host (a table that is dropped must be disposed first)
    void dispose()
    {
        _store.dispose(); // the memory goes back to the source now, not when the collector gets to the table
    }

    /// The table leaves its host for a while (a status covers it): its rows set no width and its room no room of the columns, it draws
    /// its background only and touches nothing shared (the scroll of the columns); where its rows stand, the rows picked and the text
    /// selected stay as they are. The other tables of the host settle without it at once.
    void detach()
    {
        if (_detached)
            return;
        _detached = true;
        halt(); // a coast or a glide would move the rows nobody sees
        _store.detachHost();
        invalidate();
    }

    /// As `detach`, but nothing is asked of anybody: the other tables of the host don't settle, nothing is painted again. For a
    /// table about to be disposed together with the others of its host: in a view being torn down, asking one of them to lay
    /// out its rows may take it apart in the middle of that
    void detachSilently()
    {
        if (_detached)
            return;
        _detached = true;
        halt();
        _store.detachHostSilently();
    }

    /// The table is back with its host (`detach`): its room counts again, the widths are fit anew with its rows, and it shows them
    /// where they stood
    void attach()
    {
        if (!_detached)
            return;
        _detached = false;
        _store.attachHost();
        invalidate();
    }

    /// Whether the table is with its host (`detach`)
    bool attached() const
    {
        return !_detached;
    }

    TableStats stats()
    {
        return TableStats(_store.cache.fetches, _store.cache.count, _frame.frames, _viewport.slots.length, _viewport.state.first, _fitRounds);
    }

    /// The size of the table in dips
    void resize(double width, double height)
    {
        bool widthChanged;
        if (!_store.resize(width, height, widthChanged))
            return;
        if (widthChanged)
            _viewport.keepPlace(anchorPolicy); // the wrapped rows change their heights
        invalidate();
    }

    /// The look changed: a change of colors only repaints, one of the metrics reads the geometry, the fonts and
    /// every cell again (the host drops what it measured with the old fonts before)
    void restyle(LookChange change = LookChange.metrics)
    {
        if ((change & LookChange.metrics) == 0)
        {
            invalidate();
            return;
        }
        _viewport.keepPlace(anchorPolicy);
        _store.restyle();
        invalidate();
    }

    /// A line of text at the right of the header, beside the title of the rightmost column, shown only while all of it fits. It takes no
    /// room of a column and a change of it measures it alone and paints the header again: no row is read, nothing is laid out
    void setHeaderNote(const(wchar)[] note)
    {
        if (_store.setHeaderNote(note))
            updateHeader();
    }

    /// The titles look another way (a mark a column draws on its title), their sizes the same: only the header is painted again and
    /// `below` dips of the rows under it (what a column draws over its title may reach there, `TableColumn.drawOverTitle`), nothing is
    /// measured or read (before the table is laid out, all of it). Called after the columns changed what they draw
    void updateHeader(double below = 0)
    {
        const header = _store.space.regions.header;
        if (header.h > 0)
            invalidateArea(Rect(header.x, header.y, header.w, header.h + below));
        else
            invalidate(); // not laid out yet
    }

    /// The table is to be painted again, its rows read again (a flag of the host's painter, a color the model gives a row by the world
    /// outside it): the next paint begins a pass of its own
    void repaint()
    {
        _passOfTick = false;
        invalidate();
    }

    /// The row under the mouse looks another way (what the painter decides by the world outside the table): only its place is painted again
    void updateHover()
    {
        if (_mouse.overRow >= 0)
            updateRow(cast(size_t) _mouse.overRow);
    }

    /// The row `item` looks another way (its state, not its data: that is the model's `ModelChange.rows`): only its place is painted again.
    /// Nothing for a row that is not on the screen
    void updateRow(size_t item)
    {
        Rect area;
        if (rowArea(item, area))
            invalidateArea(area);
    }

    /// The cell of the column `defIndex` of the model in the row `item` looks another way: only its place is painted again
    void updateCell(size_t item, size_t defIndex)
    {
        Rect area;
        if (cellRect(item, defIndex, area))
            invalidateArea(area);
    }

    /// Where the cell of the column `defIndex` of the model in the row `item` is, in the table's coordinates (the scrolls counted in); false
    /// if the row is not on the screen or the column is not shown
    bool cellRect(size_t item, size_t defIndex, out Rect area)
    {
        Rect row;
        if (!rowArea(item, row))
            return false;
        // the cells stand under the margin of a group and the line between the rows (the slot holds them both)
        auto e = _store.entry(item);
        const above = e.margin + e.separator;
        row = Rect(row.x, row.y + above, row.w, row.h - above);
        foreach (c; places().columns)
            if (c.defIndex == defIndex)
            {
                area = cellIn(c, row);
                return true;
            }
        return false;
    }

    /// Where the thing `target` is seen (a title, a cell: the part not under a pinned column), in the table's coordinates; false for nothing,
    /// a row not on the screen, a column not shown
    bool targetRect(PointerTarget target, out Rect area)
    {
        if (target.kind == TargetKind.none)
            return false;
        layoutIfNeeded();
        const p = places();
        foreach (c; p.columns)
            if (c.defIndex == target.column)
            {
                const regions = _store.space.regions;
                if (target.kind == TargetKind.cell)
                {
                    if (!cellRect(target.row, target.column, area))
                        return false;
                    area = seenOf(area, panesOf(p, regions.rows)[c.area]);
                }
                else
                    area = seenOf(titleIn(c, regions), panesOf(p, regions.header)[c.area]); // as the painter places a title
                return true;
            }
        return false;
    }

    /// The head stuck over the title of the column `column` of the model (the date of the rows on top); false if there is none
    bool stuckHead(size_t column, out const(wchar)[] head)
    {
        layoutIfNeeded();
        _store.ensure(); // the model may have changed since the paint
        if (_store.space.fonts.geometry.groupHeight <= 0 || _viewport.slots.length == 0)
            return false;
        foreach (k, grouping; _store.cache.groups.columns)
            if (grouping == column)
                head = _frame.stuckHead(_viewport.slots, k);
        return head.length > 0;
    }

    // Where the row `item` is in the table's coordinates; false if it is not on the screen
    private bool rowArea(size_t item, out Rect area)
    {
        layoutIfNeeded();
        foreach (ref slot; _viewport.slots)
            if (slot.index == item)
            {
                const rows = _store.space.regions.rows;
                area = Rect(rows.x, rows.y + slot.top, rows.w, slot.height);
                return true;
            }
        return false;
    }

    private void invalidateArea(Rect area)
    {
        if (events.invalidateArea !is null)
            events.invalidateArea(area);
        else
            invalidate();
    }

    private void invalidate()
    {
        if (events.invalidate !is null)
            events.invalidate();
    }

    private void modelChanged(const ModelChange change)
    {
        if (change.kind == ModelChange.Kind.reordered)
        {
            reorder(change);
            invalidate();
            return;
        }
        if (change.kind == ModelChange.Kind.tailReplaced)
        {
            replaceTail(change);
            invalidate();
            return;
        }
        if (change.kind == ModelChange.Kind.rowCame || change.kind == ModelChange.Kind.rowLeft)
        {
            moveRow(change);
            invalidate();
            return;
        }
        if (change.kind == ModelChange.Kind.looks || change.kind == ModelChange.Kind.headGone)
            _passOfTick = false; // the next paint reads the rows again, even of a frame whose tick read them
        if (_store.modelChanged(change))
            setSelection(false);
        if (change.kind == ModelChange.Kind.headGone)
            dropHead(change.last);
        if (change.kind == ModelChange.Kind.count)
            _goal.replacedFrom(change.first); // a glide to a row that is no more goes its pixels and lands on none
        if (change.kind == ModelChange.Kind.everything)
        {
            halt(); // the rows are other ones: what coasted along the old ones is over, they start at their top
            _viewport.forgetPlace(); // the place kept would be a row of the old list
            _viewport.dropPending();
            _viewport.scrollToRow(0, 0);
            if (change.keepsFollowing && _follow.following)
                _placed.put(_viewport.state); // the same rows read anew: no list of another's, nor a move; the next paint puts the end in view
            else
                _newList = true;
            forgetPicks(); // the same numbers are other rows now: nothing stays picked (the host hears only a press cancelled, a leave of the mouse)
        }
        invalidate();
    }

    // The rows from `change.first` on replaced as they grew (`ModelChange.Kind.tailReplaced`), each with its id: the window
    // stays, as does a scroll under way (its moves are pixels, the rows above `first` the same); all that is picked stays if it
    // is above the rows replaced (`picksFrom`), else the current row alone, by its id, nobody told (the same row). A current row among them
    // that was not picked is no reason to let go of the others, nor is it picked now
    private void replaceTail(const ModelChange change)
    {
        const current = _current;
        const picked = _picker.selected >= 0;
        const touched = picksFrom(change.first);
        _store.modelChanged(change);
        size_t at;
        const found = rowOfKey(current, at);
        if (!touched)
            _picker.tailReplaced(change.first, found ? at : -1);
        else
        {
            forgetPicks();
            if (found)
                _picker.restore(at, picked);
        }
        _goal.replacedFrom(change.first); // a glide to a row that is no more goes its pixels and lands on none
        // `_placed` stays: the table moved nothing (followStep)
    }

    // One row came at `change.first`, or left it (`ModelChange.Kind.rowCame`, `rowLeft`): the window stays on the rows it showed; the
    // others stay picked, numbered as they are now, nobody told (the current row is the same row, or none). The text selected and a press
    // stay if they are above it: those on rows that moved are let go
    private void moveRow(const ModelChange change)
    {
        const text = textFrom(change.first), press = pressFrom(change.first);
        const came = change.kind == ModelChange.Kind.rowCame;
        _store.modelChanged(change);
        const before = _viewport.state;
        _viewport.moveRow(change.first, came);
        _placed.moveRow(change.first, came, before, _viewport.state); // the table moved the rows, nobody else did
        if (text)
            setSelection(false);
        if (press)
            letPressGo();
        _picker.moveRow(change.first, came);
        _goal.replacedFrom(change.first); // as in replaceTail
    }

    // The same rows in another order, maybe with more (`ModelChange.Kind.reordered`), each with its id: the current row is the same row again, alone
    // (picked if it was) and not shown, nobody told (`TableEvents.rowSelected` gave the host its id, which is the same; told, the host
    // would take it for a pick of the user's); the row the user
    // saw first (`firstSeenAnchor`) stands where it stood, unless the table follows the end (it goes on). What else was picked, the text selected, a press, a scroll under way, a place kept:
    // gone with the old order. An id not found (the model broke its promise): at the top, nothing current. The id of the row seen
    // is that of the row the last pass read, the store not brought up to date (`entry` would: it may let the rows go and read
    // them again of the model, in the new order already): what the user saw
    private void reorder(const ModelChange change)
    {
        const seen = firstSeenAnchor(_viewport.slots, _viewport.height);
        const seenKey = seen.valid ? heldKeyOf(seen.row) : RowKey.init;
        const current = _current;
        const picked = _picker.selected >= 0;
        _store.modelChanged(change);
        halt();
        _viewport.forgetPlace();
        _viewport.dropPending();
        forgetPicks();
        size_t at;
        if (rowOfKey(current, at))
            _picker.restore(at, picked); // nobody is told, as of rows gone from the top: the same row
        if (_follow.following)
            return; // the end stays in view: the next paint puts it there
        if (rowOfKey(seenKey, at))
            _viewport.scrollToRow(at, seen.at);
        else
        {
            _viewport.scrollToRow(0, 0);
            _newList = true;
        }
        _placed.put(_viewport.state); // no move of the user's
    }

    // Whether something picked is at the row `row` or after it: the rows picked, the text selected, a press
    private bool picksFrom(size_t row) const
    {
        const ranges = _picker.rows.ranges;
        return ranges.length && ranges[$ - 1].last >= row || textFrom(row) || pressFrom(row);
    }

    // Whether the text selected reaches the row `row` or one after it
    private bool textFrom(size_t row) const
    {
        return _picker.text.hasText && _picker.text.range.end.row >= row;
    }

    // Whether a press, the table's or the host's, is at the row `row` or after it, or where is not known
    private bool pressFrom(size_t row) const
    {
        if (_picker.text.pressed && (!_picker.text.pressHasPosition || _picker.text.pressPosition.row >= row))
            return true;
        return _mouse.heldRow >= cast(long) row;
    }

    // The current row moved (`PickPorts.moved`): its id is read now, while the rows are those the index was of
    private void currentMoved(long row)
    {
        _current = row >= 0 ? keyOf(cast(size_t) row) : RowKey.init;
    }

    // A row by its id (`RowData.id`), known as the rows are now: none for one that is not there
    private RowKey keyOf(size_t row)
    {
        auto e = entry(row);
        return e.valid ? RowKey(true, e.data.id) : RowKey.init;
    }

    // The id of a row the last pass read (on the screen), as the pass read it
    private RowKey heldKeyOf(size_t row)
    {
        auto e = _store.entry(row);
        return e.valid ? RowKey(true, e.data.id) : RowKey.init;
    }

    // The row of `key` in the rows as they are now: false for none, or one the model has no more
    private bool rowOfKey(const RowKey key, out size_t row)
    {
        return key.known && _store.model.indexOf(key.id, row);
    }

    // The rows before `gone` went from the top (`ModelChange.Kind.headGone`): the window stays on the rows it showed (at the top if
    // its first one went), what is picked and selected of the rows left stays with them (nobody is told: the current row is the
    // same row or none), a press on a row gone is cancelled, one on a row left goes on. Following the end goes on: the table moved
    // the rows, nobody else did
    private void dropHead(size_t gone)
    {
        const before = _viewport.state;
        _goal.dropHead(gone);
        if (_viewport.dropHead(gone))
            halt(); // what coasted along the rows on screen is over: they went
        _placed.dropHead(gone, before, _viewport.state);
        _picker.dropHead(gone);
        auto capture = _mouse.dropHead(gone);
        if (!_picker.text.dropHead(gone) && capture != Capture.letGo)
            capture = _mouse.cancel(); // the text press was on a row gone
        if (capture == Capture.letGo)
            cancelTextPress();
        captured(capture);
    }

    private void layoutChanged(const LayoutChange change)
    {
        if (change.kind == LayoutChange.Kind.room)
            _viewport.keepPlace(anchorPolicy); // the flex column is as wide as the room: the wrapped rows change their heights
        if (_store.layoutChanged(change))
            setSelection(false); // the cells the text is picked by have moved
        invalidate();
    }

    // ---- what the table is made of ----

    // A frame begins: the rows of the last pass are let go, the model is asked again for what this one needs. A pass is a frame: it
    // begins at the paint, or at the tick of the frame that moves the rows (the paint then draws the rows the tick read); the hits
    // between two frames read into the pass of the last one. A row the model changes in between comes with a change, which lets it go.
    private void beginPass()
    {
        _store.cache.beginPass();
    }

    // Everything a row or a hit needs, brought up to date: what the store keeps, then the window on the rows. The rows read stay for the pass
    private void prepare()
    {
        _store.ensure();
        _viewport.height(_store.space.regions.rows.h);
        const geometry = _store.space.fonts.geometry;
        _viewport.margins(geometry.marginTop, geometry.marginBottom); // scrolled with the rows
        _viewport.count(_store.itemCount);
        _viewport.minHeight(_store.fallbackHeight); // no row is lower than an empty one
        _viewport.restorePlace(); // the heights are known now
        // the room of the rows near the window is kept for that many rows and a reserve; a list scrolled by pixels, for all of its rows
        _store.cache.fit(_viewport.exact ? max(_viewport.slots.length, _store.itemCount) : _viewport.slots.length);
    }

    private ref const(Placements) places()
    {
        return _store.places();
    }

    // A row of the pass for a handler: the store is brought up to date first (a handler need not have been through `prepare`)
    private Entry* entry(size_t index)
    {
        _store.ensure();
        return _store.entry(index);
    }

    // Lays out the rows on the screen; when they are other rows (or other ones may stand on the screen), the host settles the widths of
    // the columns for its tables, this one among them (`measureWindow`): the rows seen set the widths, the widths set the heights of the
    // rows, the heights set which rows are seen (`ColumnHost.settle`). `widenOnly`: the widths only widen, for a layout repeated until the
    // rows stand where they are to (`land`): from the least widths each time, two sets of rows could take turns for ever
    private void layout(bool widenOnly = false)
    {
        prepare();
        _viewport.layout();
        _fitRounds = 0;
        if (_detached)
            return; // its rows set no widths: the host settles when it is back
        if (auto start = _store.fitStart(_viewport.slots))
        {
            _store.host.settle(widenOnly ? _store.host.fits : start);
            _fitRounds = _store.host.rounds;
        }
    }

    // The rows on the screen laid out by the widths of the host now: what a settling of the host measures of this table
    private const(RowSlot)[] measureWindow()
    {
        prepare();
        _viewport.layout();
        return _viewport.slots;
    }

    // ---- scrolling ----

    // What moves the rows by itself stops, and with it the place they were on their way to
    private void halt()
    {
        _motion.stop();
        _goal = Destination.init;
    }

    // The rows, laid out, are put where `to` says by the heights as they are, until they stand there: the rows that come into view set the
    // widths of the columns, the widths the heights, the heights where the place is. From the second round on the widths only widen, so the
    // rounds come to an end
    private void land(const Destination to)
    {
        foreach (round; 0 .. landRounds)
        {
            if (_viewport.standsAt(to))
                return;
            _viewport.goTo(to);
            layout(round > 0);
        }
    }

    // The rows, laid out, are where a glide or a jump left them: they are put where it was told to bring them
    private void landGoal()
    {
        if (!_goal.known || _motion.active)
            return;
        land(_goal);
        _goal = Destination.init;
    }

    // Somebody else than the table is about to move the rows (a bar, a key, a jump): what moves them by itself stops, and the move counts
    // for following the end (`Whereabouts`). Who moves `_viewport` in another way tells `_placed` itself
    private void foreignMove()
    {
        halt();
        _placed.noteMove();
    }

    /// The rows move by `pixels` (down is positive) at the next paint; what piled up stays within a screen
    void queueScroll(double pixels)
    {
        foreignMove();
        prepare();
        _viewport.queueScroll(pixels);
        invalidate();
    }

    /// A step of the mouse wheel of `pixels` at `timestampMs` (the clock of `tick`): the rows glide to it on the frames
    /// of the host; it ends a coast against it and speeds up one along it, and is not counted while the fingers move
    /// the rows or a spin from before them coasts on (`ScrollMotion`); a host without frames moves them at the next paint
    void wheel(double pixels, double timestampMs)
    {
        prepare();
        if (events.needFrame is null)
            queueScroll(pixels);
        else
        {
            const glided = _motion.active;
            const glides = _motion.wheel(pixels, timestampMs, _store.space.regions.rows.h);
            if (glides || glided && !_motion.active)
                _goal = Destination.init; // the wheel took over from a glide to a place, or put an end to it
            if (glides)
                events.needFrame();
        }
    }

    /// The fingers moved the rows by `pixels` on the trackpad at `timestampMs` (the clock of `tick`): they move now
    void pan(double pixels, double timestampMs)
    {
        _motion.dragStop(); // the fingers take over from a drag past the rows
        _motion.pan(pixels, timestampMs);
        _goal = Destination.init;
        _placed.noteMove();
        prepare();
        _viewport.scrollBy(pixels, _store.fallbackHeight);
        invalidate();
    }

    /// The fingers left the trackpad at `timestampMs`: the rows coast by the speed of the last moves, on the frames of
    /// the host (none without `events.needFrame`); true if they coast
    bool panEnd(double timestampMs)
    {
        if (events.needFrame is null || !_motion.release(timestampMs, coastPolicy))
        {
            halt();
            return false;
        }
        events.needFrame();
        return true;
    }

    /// The rows move by `pixels` now
    void scrollBy(double pixels)
    {
        foreignMove();
        prepare();
        _viewport.scrollBy(pixels, _store.fallbackHeight);
        invalidate();
    }

    /// The columns move sideways by `pixels` (right is positive), not past their ends: the scroll of the layout
    void scrollXBy(double pixels)
    {
        _store.ensure();
        setScrollX(places().scrollX + pixels);
    }

    // The columns stand `position` pixels scrolled sideways (0 .. what they need more than the room they have)
    private void setScrollX(double position)
    {
        import std.algorithm.comparison : max, min;

        _store.ensure();
        _store.layout.setScrollX(max(0.0, min(position, places().maxScrollX)));
    }

    /// What a horizontal scroll bar of the host shows (see `TableEvents.scrolledX`)
    ScrollMetrics scrollMetricsX()
    {
        _store.ensure();
        return metricsOf(places());
    }

    /// The columns stand where a horizontal bar at `fraction` (0 .. 1) says: that much of how far they can be scrolled
    void scrollToFractionX(double fraction)
    {
        _store.ensure();
        setScrollX(fraction * places().maxScrollX);
    }

    /// A thumb of the rows is pressed (`on`) or released: the scale of the bar stays as it was at the press (`RowViewport.holdScale`)
    void holdScale(bool on)
    {
        _viewport.holdScale(on);
    }

    /// The rows stand where a bar at `fraction` (0 .. 1) says (`RowViewport.scrollToFraction`): 0 the start, 1 the end
    void scrollToFraction(double fraction)
    {
        foreignMove();
        prepare();
        _viewport.scrollToFraction(fraction);
        if (fraction >= 1)
            _goal = Destination.atEnd; // the thumb is at the bottom: so is the last row, however high the rows there are
        invalidate();
    }

    /// The item `index` is the first row
    void scrollTo(size_t index)
    {
        foreignMove();
        _viewport.scrollTo(index);
        invalidate();
    }

    /// The first item and the part of it scrolled away, in the heights the viewport scrolls by: the first item's offset counts the margin
    /// above it (`RowViewport.state`); not a place for `scrollToRow`, which takes the rows' own tops
    ViewState position() const
    {
        return _viewport.state;
    }

    /// Where the rows lie in the table: the body less the margins at its sides (the ones above and under the rows are scrolled with them)
    Rect rowsArea()
    {
        _store.ensure(); // the regions, not a new pass
        return _store.space.regions.rows;
    }

    /// The body of the table, between the header and the footer, the margins around the rows in it (a scroll bar of the host runs along it)
    Rect bodyArea()
    {
        _store.ensure(); // the regions, not a new pass: a host asks this on every mouse move over its bar
        return _store.space.regions.body;
    }

    /// What a scroll bar of the host shows; `events.scrolled` tells when it changes
    ScrollMetrics scrollMetrics()
    {
        return _viewport.metrics();
    }

    /// The table may follow the end of its rows (as `tail -f`, or a terminal, does): `setFollowingEnd` turns it on, a move away from the end
    /// (the wheel, a bar, the keys, a jump) or a new list turns it off (not the same rows read anew: `ModelChange.keepsFollowing`). Off
    /// by default
    void followEnd(bool able)
    {
        _followEndAble = able;
        if (!able)
        {
            _follow = EndFollow.init;
            if (_toldFollowing) // the host shows the mode (a pinned bar): it is told it is over
            {
                _toldFollowing = false;
                if (events.followingEnd !is null)
                    events.followingEnd(false);
            }
        }
        _newList = true;
        invalidate();
    }

    /// Whether the table may follow the end of its rows (`followEnd`)
    bool mayFollowEnd() const
    {
        return _followEndAble;
    }

    /// Whether the table follows the end of its rows now. As the last paint left it
    bool isFollowingEnd() const
    {
        return _followEndAble && _follow.following;
    }

    /// The user turned following the end on or off (the badge of the scroll bar): on, the last row is put at the bottom at the next paint and
    /// kept there as the rows grow. Nothing if the table may not follow (`followEnd`)
    void setFollowingEnd(bool on)
    {
        if (!_followEndAble || on == _follow.following)
            return;
        halt(); // what coasted is over: the table stands where it is put
        _follow.following = on;
        _placed.put(_viewport.state); // where the rows stand now is no move of another's: it would turn the mode off before it began
        _newList = false; // nor are rows replaced since the last paint: the user asked for the end of these
        invalidate();
    }

    /// The last row is the one at the bottom, the margin under it in view (where End brings it too: `RowViewport.revealPlan`). With the time of the host the rows glide, as
    /// `scrollToPosition` does
    void scrollToEnd(double timestampMs = double.nan)
    {
        halt();
        prepare();
        if (_store.itemCount == 0)
            return;
        bringRows(Destination.atEnd, timestampMs);
        invalidate();
    }

    /// The width and the height of the room the rows lie in (the table less the header, the footer and the margins at the sides)
    Size size()
    {
        const rows = rowsArea();
        return Size(rows.w, rows.h);
    }

    /// The height of the item `index` (it is read, if the table has not done that yet)
    double rowHeight(size_t index)
    {
        _store.ensure();
        return _store.heightOf(index);
    }

    // Whether the row is in the room of the rows at least in part: a row that ends where it begins or begins where it ends is not (a glide
    // ends within a hair of a pixel)
    private static bool inSight(ref const RowSlot slot, double height)
    {
        enum hair = 1e-6;
        return slot.top + slot.height > hair && slot.top < height - hair;
    }

    /// The items in sight, part of an item counts: `[first, past the last)`, empty if there are none. As the last paint left them
    size_t[2] partlyVisibleRows()
    {
        const height = _store.space.regions.rows.h;
        size_t[2] range;
        bool any;
        foreach (ref slot; _viewport.slots)
        {
            if (!inSight(slot, height))
                continue;
            if (!any)
                range[0] = slot.index;
            range[1] = slot.index + 1;
            any = true;
        }
        return range;
    }

    /// The first item in sight and the first column in sight, both may be partly gone: where they stand from the corner of the room of the rows
    /// (a negative `dy`, `dx`). As the last paint left them; the first item and column when none is in sight
    CellPosition firstVisible()
    {
        return cellInSight(false);
    }

    /// The last item in sight and the last column in sight, as `firstVisible`
    CellPosition lastVisible()
    {
        return cellInSight(true);
    }

    // The first (or the last) item whole in sight; the first (or the last) partly in sight when none is whole (a row higher than the
    // window), the first item when none is in sight
    private long wholeRowInSight(bool last)
    {
        _store.ensure();
        const height = _store.space.regions.rows.h;
        enum hair = 0.5;
        long whole = -1, part = -1;
        foreach (ref slot; _viewport.slots)
        {
            if (!inSight(slot, height))
                continue;
            if (part < 0 || last)
                part = slot.index;
            if (slot.top >= -hair && slot.top + slot.height <= height + hair && (whole < 0 || last))
                whole = slot.index;
        }
        return whole >= 0 ? whole : part >= 0 ? part : cast(long) _viewport.state.first;
    }

    private CellPosition cellInSight(bool last)
    {
        _store.ensure();
        CellPosition at;
        const height = _store.space.regions.rows.h;
        foreach (ref slot; _viewport.slots) // a row that ends where the window begins or begins where it ends is not in sight
        {
            if (!inSight(slot, height))
                continue;
            at.row = slot.index;
            at.dy = slot.top;
            if (!last)
                break;
        }
        const p = places();
        foreach (ref c; p.columns)
        {
            if (c.area != Pin.none || c.x + c.width <= p.leftWidth || c.x >= p.leftWidth + p.middleWidth)
                continue;
            at.column = c.defIndex; // the scrolling columns that show at least a part, left to right
            at.dx = c.x - p.leftWidth;
            if (!last)
                break;
        }
        return at;
    }

    /// The top of the item `position.row` stands `position.dy` and the left of the column `position.column` `position.dx` from the corner of the room of the
    /// rows (a `dy` below the top shows the items before the row; the rows and the columns never go past their ends; a column that is pinned or that
    /// the model has not leaves the columns where they are). With the time of the host (`timestampMs`, the clock of `tick`) the rows glide to it, by the
    /// same `approach` as `reveal` (a row near out of view peeks in first, a place far off begins a few windows before it and
    /// glides quickly); without it they are moved now
    void scrollToPosition(CellPosition position, double timestampMs = double.nan)
    {
        import std.algorithm.comparison : min;

        halt();
        prepare();
        const row = min(position.row, _store.itemCount > 0 ? _store.itemCount - 1 : 0);
        bringRows(Destination(Destination.Kind.top, row, position.dy), timestampMs);
        const p = places();
        foreach (ref c; p.columns)
            if (c.defIndex == position.column && c.area == Pin.none)
                setScrollX(c.x - p.leftWidth + p.scrollX - position.dx); // the left of the column in the scrolling content, less where it is to stand
        invalidate();
    }

    // The rows go to where `to` (some place) says: by a glide on the frames of the host if it gave the time (`timestampMs`), else now
    private void bringRows(const Destination to, double timestampMs)
    {
        import std.math : isFinite;

        if (events.needFrame !is null && timestampMs.isFinite)
        {
            layout();
            jumpThenGlide(to, _viewport.topOf(_viewport.rowOf(to)), timestampMs);
            return;
        }
        _placed.noteMove();
        _viewport.goTo(to);
        _goal = to; // the paint finds the place again by the heights of the rows there
    }

    // ---- painting ----

    /// Draws the table: the whole of it is (0, 0, width, height) of `canvas`
    void paint(Canvas canvas)
    {
        const passOfTick = _passOfTick; // the rows of a tick are for the paint of its frame only, whatever this paint draws
        _passOfTick = false;
        if (_detached)
        {
            _frame.paintBlank(canvas); // nothing of the rows, nothing told: the place, the bars and the scroll stay as they were
            return;
        }
        if (!passOfTick)
            beginPass();
        prepare();
        _viewport.applyPending(_store.fallbackHeight);
        layout();
        landGoal();
        followStep();
        refreshHover(); // the rows may have moved under a mouse that did not
        const p = places();
        const picked = Picked(_picker.rows, _picker.currentRow, _picker.text.hasText, _picker.text.range, _mouse.overRow,
            _mouse.over.column, _mouse.heldRow, _mouse.heldColumn, _tableHasFocus);
        _frame.paint(canvas, _viewport.slots, p, picked, _viewport.marginsInView);
        if (p.scrollX != _store.layout.scrollX)
            _store.layout.setScrollX(p.scrollX); // the scroll the columns have after the clamp: the layout keeps it, it does not run ahead
        const metrics = _viewport.metrics();
        if (metrics != _reported.rows)
        {
            _reported.rows = metrics;
            if (events.scrolled !is null)
                events.scrolled(metrics);
        }
        const across = metricsOf(p);
        if (across != _reported.columns)
        {
            _reported.columns = across;
            if (events.scrolledX !is null)
                events.scrolledX(across);
        }
        tellPointer(); // the rows may have moved under the mouse
    }

    // The table follows the end of its rows as a terminal does (`EndFollow`): a move of another's up from where the table put them, away from the
    // end, turns following off (`Whereabouts`); while following, the end is put in view again at every paint (a growth, a larger window, a row
    // that came out taller)
    private void followStep()
    {
        if (!_followEndAble)
            return;
        const step = _follow.step(_placed.movedUp(_viewport.state), _viewport.endInView(), _newList);
        _newList = false;
        if (step == EndStep.stick)
            land(Destination.atEnd);
        _placed.put(_viewport.state);
        if (_toldFollowing != _follow.following)
        {
            _toldFollowing = _follow.following;
            if (events.followingEnd !is null)
                events.followingEnd(_toldFollowing);
        }
    }

    private static ScrollMetrics metricsOf(ref const Placements p)
    {
        import std.math : ceil, floor;

        // whole pixels: a fraction of one does not bring a bar and take it away
        const content = ceil(p.contentWidth), room = floor(p.middleWidth);
        if (!(content > room) || !(p.maxScrollX > 0))
            return ScrollMetrics.init;
        return ScrollMetrics(p.scrollX / p.maxScrollX, room / content);
    }

    // The text position under the point (x, y) of the table; false with no rows
    private bool positionAt(double x, double y, out Position at)
    {
        return _hits.positionAt(x, y, _picker.rows, at);
    }

    private void setSelection(bool has, Selection selection = Selection.init)
    {
        if (_picker.text.setText(has, selection))
            invalidate();
    }

    /// Whether some text is selected
    bool hasTextSelected() const
    {
        return _picker.text.hasText;
    }

    /// Selects the part of the text under the point a double click (a word) or a triple click (the cell) takes
    bool selectAt(double x, double y, bool word)
    {
        layoutNow();
        size_t cellRow, cellColumn;
        if (clickableCellAt(x, y, cellRow, cellColumn))
            return true; // a double click on a cell of a clickable column selects nothing, and nothing else takes it
        Selection part;
        bool any;
        if (!_hits.partAt(x, y, word, _picker.rows, part, any))
            return false;
        if (any)
        {
            setSelection(true, part);
            if (!_picker.isSelected(part.anchor.row))
                _picker.pick(part.anchor.row, Pick.replace); // the click that began this double click let go of the row
        }
        return true;
    }

    // The rows are laid out at least once: enough for what is asked of the rows on the screen, as the last paint showed them, and for what
    // the next paint finds again by itself (the hover, the pointer: asked at every move of the mouse, many between two paints of a dragged
    // thumb, each of which would lay out rows nobody sees)
    private void layoutIfNeeded()
    {
        if (_viewport.slots.length == 0)
            layout();
    }

    // The rows are laid out where the window stands now: for a press, a key, a hit whose answer is kept. The window may have moved since
    // the paint (a jump, another list), and what is chosen is what the next paint is about to show, so a jump not painted lands here too
    private void layoutNow()
    {
        if (_viewport.slots.length > 0 && !_viewport.stale)
            return;
        layout();
        landGoal();
    }

    // Where a drag reaches, wherever the mouse is: see `RowHits.dragPositionAt`
    private bool dragPositionAt(double x, double y, out Position at)
    {
        return _hits.dragPositionAt(x, y, _picker.text.pressPosition.row, _picker.rows, at);
    }

    /// Selects the text from the point to the point, as a drag does
    void selectBetween(double x1, double y1, double x2, double y2)
    {
        layoutNow();
        Position a, b;
        if (positionAt(x1, y1, a) && positionAt(x2, y2, b))
            setSelection(true, Selection(a, b));
    }

    /// The text for the clipboard: the text selected, else the row selected. A cell selected whole (or a row) gives its
    /// full text, its head too (a date with the time), if `wholeCellsInFull`; else and a part of a cell as shown.
    wstring copyText(bool wholeCellsInFull = false)
    {
        prepare();
        const p = places();
        bool changed;
        return _picker.text.copyText(_store.columns.wanted(changed), p, wholeCellsInFull, _picker.ranges);
    }

    /// The text `target` puts on the clipboard: the text selected (the rows if none), the rows picked, or the cell of the
    /// address (`row`, `column` of the model); cells and rows in full, heads too. Empty if there is none
    wstring textToCopy(CopyTarget target = CopyTarget.text, size_t row = 0, size_t column = 0)
    {
        prepare();
        const p = places();
        bool changed;
        const wanted = _store.columns.wanted(changed);
        CopiedRows copied;
        const text = target == CopyTarget.cell ? _picker.text.cellText(row, column, wanted)
            : _picker.text.copyText(wanted, p, true, _picker.ranges, target == CopyTarget.rows, copied);
        if (copied.cut && events.copyCut !is null)
            events.copyCut(copied);
        return text;
    }

    /// Picks every row (Cmd/Ctrl+A); the text selected is let go of, nothing scrolls
    void selectAll()
    {
        setSelection(false);
        _picker.selectAll(_store.itemCount);
    }

    /// What is at the point (x, y) of the table: the part, the row and the column, the text under it. Changes nothing: the owner
    /// of the menu decides what a click picks
    TableHit hitTest(double x, double y)
    {
        layoutNow();
        TableHit hit;
        hit.columnIndex = _store.columns.columnAt(places(), x); // the column under x, of a free point too
        hit.column = _store.columns.idOf(hit.columnIndex);
        hit.hasText = _picker.text.hasText;
        const target = targetAt(x, y); // the titles and the cells as the mouse finds them
        final switch (target.kind)
        {
        case TargetKind.header:
            hit.kind = HitKind.header;
            break;
        case TargetKind.cell:
            hit.kind = HitKind.cell;
            hit.row = target.row;
            hit.picked = _picker.isSelected(hit.row);
            hit.onText = _hits.textAt(x, y, _picker.rows, hit.text.offset, hit.text.word);
            break;
        case TargetKind.none: // the parts that are no thing of the mouse: the footer, a header with no columns, free room
            const area = areaAt(_store.space.regions, x, y);
            hit.kind = area == Area.footer ? HitKind.footer : area == Area.header ? HitKind.header : HitKind.free;
            break;
        }
        return hit;
    }

    /// The mouse is over the point (x, y) of the table, or over none (`x` NaN): the painter is told the row and the cell under it, and the
    /// table is painted again only when that is another cell
    void hoverAt(double x, double y)
    {
        layoutIfNeeded();
        _mouse.at(x, y);
        const before = _mouse.over;
        refreshHover();
        hoverMoved(before);
        tellPointer();
    }

    // The thing under the mouse was `before`: if it is another one now (a cell of the same row too: a cell has a hover of its own), the
    // row the mouse left and the one it came to are painted again
    private void hoverMoved(PointerTarget before)
    {
        if (_mouse.over == before)
            return;
        const was = before.kind == TargetKind.cell ? cast(long) before.row : -1, now = _mouse.overRow;
        if (was >= 0 && was != now)
            updateRow(cast(size_t) was);
        if (now >= 0)
            updateRow(cast(size_t) now);
    }

    /// A press of the table is on (any press of it, until the release or a cancel): the host holds the mouse
    bool pressed() const
    {
        return _mouse.pressed;
    }

    /// The kinds of things the host hears the mouse enter and leave (someone of it listens to them; they come at every frame of a scroll
    /// under the mouse): the presses, releases, clicks and cancels it hears always
    void hostHearsOver(OverKinds kinds)
    {
        _mouse.hostHearsOver(kinds);
    }

    // The thing under the mouse where it was last seen: asked again after the rows moved under it. True if it is another thing
    private bool refreshHover()
    {
        return _mouse.moveTo(targetAt(_mouse.x, _mouse.y));
    }

    // The host takes or lets go of the mouse as the input said, and hears what the mouse did
    private void captured(Capture change)
    {
        if (change != Capture.same)
            capture(change == Capture.take);
        tellPointer();
    }

    // The thing of the table at the point (x, y): a title, a cell of a real row, or none (NaN: out of the table)
    private PointerTarget targetAt(double x, double y)
    {
        if (x != x || y != y)
            return PointerTarget.init;
        size_t row;
        switch (areaAt(_store.space.regions, x, y))
        {
        case Area.header:
            return _store.columns.length == 0 ? PointerTarget.init : PointerTarget.header(_store.columns.columnAt(places(), x));
        case Area.rows:
            return _hits.realRowAt(y, row) ? PointerTarget.cell(row, _store.columns.columnAt(places(), x)) : PointerTarget.init;
        default:
            return PointerTarget.init;
        }
    }

    // The host hears what the mouse did since it was last told: after a move, a press, a release, and after a paint (the rows moved under it)
    private void tellPointer()
    {
        if (events.pointer !is null)
            _mouse.tell(events.pointer); // the host's own delegate: no closure made for each telling
        else
            _mouse.tell(null);
    }

    /// The stable id the model gave the row `item` (`RowData.id`); false if the row is not there (the rows changed since the click)
    bool rowId(size_t item, out ulong id)
    {
        auto e = entry(item);
        if (!e.valid)
            return false;
        id = e.data.id;
        return true;
    }

    /// The rows are other ones (a row came into the view or left it): nothing is picked, selected or hovered any more, a press is cancelled
    /// (the table's and the host's: it was on rows that are gone); the next paint asks what is under the mouse now
    void forgetPicks()
    {
        setSelection(false);
        _picker.selectRow(-1, Pick.replace);
        letPressGo();
    }

    // The press was on rows that are gone: the mouse first, so the host hears it cancelled and the mouse over nothing (not the old row
    // again) until the next paint asks what is under the point now; then the table's own press
    private void letPressGo()
    {
        const pressedRow = _mouse.heldRow, pressedColumn = _mouse.heldColumn;
        captured(_mouse.reset());
        if (pressedRow >= 0)
            updateCell(cast(size_t) pressedRow, pressedColumn);
        cancelTextPress();
    }

    /// What the model attached to the row `item` (`Extra.bits`), 0 for a row that is not there
    ulong rowExtra(size_t item)
    {
        auto e = entry(item);
        return e.valid ? e.data.extra.bits : 0;
    }

    /// The id of the column `defIndex` of the model
    string columnId(size_t defIndex)
    {
        return _store.columns.idOf(defIndex);
    }

    /// The pointer for the point (x, y): a hand over a cell of a clickable column (`ColumnDef.clickable`) of a real row, else the arrow.
    /// Cheap: asked at every move of the mouse
    PointerKind pointerAt(double x, double y)
    {
        layoutIfNeeded();
        size_t row, column;
        return clickableCellAt(x, y, row, column) ? PointerKind.hand : PointerKind.arrow;
    }

    // The point is on a cell of a real row in a clickable column: the row and the column of the model
    private bool clickableCellAt(double x, double y, out size_t row, out size_t column)
    {
        const t = targetAt(x, y);
        if (t.kind != TargetKind.cell || t.column >= _store.columns.length || !_store.columns.def(t.column).clickable)
            return false;
        row = t.row;
        column = t.column;
        return true;
    }

    /// A click for a context menu on the row: if it is picked the rows stay, else it becomes the only one (the text selected
    /// stays too)
    void contextPick(size_t row)
    {
        _picker.pickForContext(row);
    }

    // ---- the rows ----

    /// The selected item, -1 if none
    long selected() const
    {
        return _picker.selected;
    }

    /// Selects an item alone and shows it (a virtual item is not selected); the host is told, even if it was selected
    void select(long index)
    {
        halt(); // the row is shown: no glide takes it away
        _picker.select(index);
    }

    /// The item `index` is picked alone, quietly: nobody is told, nothing is scrolled or shown (a script that follows a row of another table, or goes to
    /// a message, scrolls by itself). A virtual item and one the model has not are not picked
    void pickRow(size_t index)
    {
        if (index >= _store.itemCount || isVirtualItem(index))
            return;
        _picker.pick(index, Pick.replace);
        invalidate();
    }

    /// @brief The rows of `ranges` are picked alone, quietly as `pickRow` (the rows of a range of records sorted apart): in any order,
    /// touching ones joined, those past the model left out, the first row current, the last the anchor. Nothing changes if none is there
    /// or the first is virtual. Sorts only if they come out of order. @return false if nothing changed
    bool pickRanges(const(RowRange)[] ranges)
    {
        import std.algorithm.sorting : isSorted, sort;

        const count = _store.itemCount;
        RowRange[] picked;
        foreach (range; ranges)
            if (range.first < count && range.first <= range.last)
                picked ~= RowRange(range.first, range.last < count ? range.last : count - 1);
        if (picked.length == 0)
            return false;
        if (!picked.isSorted!((a, b) => a.first < b.first))
            picked.sort!((a, b) => a.first < b.first);
        size_t joined = 0;
        foreach (range; picked[1 .. $])
            if (range.first <= picked[joined].last + 1)
            {
                if (range.last > picked[joined].last)
                    picked[joined].last = range.last;
            }
            else
                picked[++joined] = range;
        picked = picked[0 .. joined + 1];
        if (isVirtualItem(picked[0].first))
            return false;
        _picker.pickRanges(picked);
        invalidate();
        return true;
    }

    /// The current row, the one the other table follows: false if it is not picked (none, or taken out of the picked ones)
    bool currentRow(out long row) const
    {
        row = _picker.selected;
        return row >= 0;
    }

    /// Picks the item `index` by `mode` and shows it (`replace`: alone; `extend`: the rows from the anchor to it; `toggle`: it
    /// in or out; `extendAdd`: the rows from the anchor to it join the others). A virtual item is not picked. The host is told
    /// the current row when it changed, or always if `always`.
    void selectRow(long index, Pick mode, bool always = false, double timestampMs = double.nan)
    {
        halt();
        _picker.selectRow(index, mode, always, timestampMs);
    }

    /// Whether the item `index` is selected
    bool isSelected(size_t index) const
    {
        return _picker.isSelected(index);
    }

    /// How many items are selected
    ulong selectedCount() const
    {
        return _picker.count;
    }

    /// The items selected, as ranges, sorted: valid until the selection changes
    const(RowRange)[] selectedRanges() const
    {
        return _picker.ranges;
    }

    /// Lets go of the items selected
    void clearRows()
    {
        _picker.clear();
    }

    // What the picker asks of the table
    private bool isVirtualItem(size_t index)
    {
        return entry(index).data.kind == ItemKind.virtual_;
    }

    private bool rowAtHeight(double y, out size_t row)
    {
        return _hits.rowAt(y, row);
    }

    // The row is shown: laid out, and the rows go to it (by a glide on the frames of the host if it gave the time)
    private void showRow(size_t index, double timestampMs)
    {
        layout();
        revealRow(index, timestampMs);
    }

    private void toldRow(size_t index, bool delayed)
    {
        if (events.rowSelected is null)
            return;
        auto e = entry(index);
        events.rowSelected(index, e.valid ? e.data.id : 0, delayed);
    }

    // Shows the row `index`: the rows glide to it on the frames of the host if it gave the time (`timestampMs`, the clock of
    // `tick`), so the eye sees where they go (`jumpThenGlide`: a jump to where the glide begins first); else they are moved now
    private void revealRow(size_t index, double timestampMs)
    {
        const plan = _viewport.revealPlan(index, revealMargin);
        if (plan.needed)
            bringRows(Destination(plan.fromAbove ? Destination.Kind.fromAbove : Destination.Kind.fromBelow, index, revealMargin), timestampMs);
    }

    // The rows glide on the frames of the host to where `to` says, its row now at `top` (NaN: far off, not laid out): they jump first
    // to where the glide begins (`approach`, `RowViewport.jumpToGlide`). A far place glides quickly and a press stops it where it
    // is; a near one a press lands. The way is counted once, by the heights known now; where it ends the place is found again (`landGoal`).
    // The rows are laid out
    private void jumpThenGlide(const Destination to, double top, double timestampMs)
    {
        import std.math : abs, isNaN;

        enum hair = 1e-6; // what a glide leaves of a pixel is no way to go
        const row = _viewport.rowOf(to);
        const dy = _viewport.topFor(to);
        const jump = _viewport.jumpToGlide(row, dy, top, approach, _store.fallbackHeight);
        if (jump != Jump.none)
        {
            _placed.noteMove();
            layout();
            // the row was put `lead` windows from `dy`, itself more than a window above the top for a tall row: wherever it is now
            top = _viewport.topWithin(row, double.infinity);
        }
        if (top.isNaN)
            return; // no rows on the screen
        const far = jump == Jump.far;
        if (abs(top - dy) >= hair && _motion.glideTo(top - dy, timestampMs, far ? farShape : wheelShape, !far))
            events.needFrame();
        _goal = to;
    }

    /// The row `index` is shown: when it is not in view the rows move so that it stands with `revealMargin` pixels left on the side it came
    /// from, or at the top of the window if it does not fit with them; one taller than the window that came from above ends at the bottom of the
    /// window (see `RowViewport.revealPlan`). With the time of the host the rows glide
    void reveal(size_t index, double timestampMs = double.nan)
    {
        halt();
        layout();
        revealRow(index, timestampMs);
        invalidate();
    }

    // ---- input ----

    private void capture(bool on)
    {
        if (events.capture !is null)
            events.capture(on);
    }

    /// A press of the main button at the point; true if the table took it
    bool mouseDown(double x, double y, Pick mode = Pick.replace)
    {
        layoutNow();
        // a press that began before it never ended is over, a coast too, wherever it is pressed; a row gliding into view
        // lands now, so what is pressed (the second click of a double one) is where it is going to stay
        const goal = _goal;
        const lands = _motion.press();
        halt();
        if (lands)
        {
            _placed.noteMove();
            land(goal);
            invalidate();
        }
        _mouse.at(x, y);
        const hovered = _mouse.over; // a press where no move came before moves the hover there
        scope (exit)
            hoverMoved(hovered);
        if (y < _store.space.regions.rows.y)
        {
            captured(_mouse.press(targetAt(x, y), false)); // a title: a click of the host, nothing of the rows
            return true;
        }
        size_t cellRow, cellColumn;
        if (clickableCellAt(x, y, cellRow, cellColumn))
        {
            captured(_mouse.press(PointerTarget.cell(cellRow, cellColumn), true)); // picks nothing and selects nothing: the host gets the click
            updateCell(cellRow, cellColumn); // the cell shows that it is pressed
            return true;
        }
        captured(_mouse.press(targetAt(x, y), false));
        setSelection(false);
        Position at;
        const has = positionAt(x, y, at);
        _picker.text.pressBegin(x, y, has, at, _store.columns.columnAt(places(), x));
        _picker.press(y, mode); // a mode picks the row at the press, a drag from it goes over rows
        return true;
    }

    /// The mouse moved with a button down (after `mouseDown`, even outside the table)
    bool mouseMove(double x, double y)
    {
        if (!_picker.text.pressed)
            return false;
        if (!_picker.text.dragged(x, y))
            return true;
        const by = y - _store.space.regions.rows.y;
        const beyond = by < 0 ? by : by > _store.space.regions.rows.h ? by - _store.space.regions.rows.h : 0.0;
        if (events.needFrame !is null)
        {
            // the rows go on scrolling at a speed that grows with the distance, the mouse moving or not; the host
            // gives a frame if one is not on its way already, so a frame that never came is asked for again
            const rate = DragScroll.rateFor(beyond);
            _motion.dragTo(x, y, rate);
            if (rate != 0)
                events.needFrame();
        }
        if (_picker.rowDrag)
        {
            _picker.dragTo(y);
            return true;
        }
        Position at;
        if (_picker.text.pressHasPosition && dragPositionAt(x, y, at))
            setSelection(true, Selection(_picker.text.pressPosition, at));
        return true;
    }

    /// A frame of the host at `timestampMs` (milliseconds, from any start): the scrolls the table makes by itself move
    /// the rows (a drag past them, then the selection reaches under the mouse that has not moved; the coast after
    /// `panEnd`). True while the table wants the next frame: the host calls it again on the next one.
    bool tick(double timestampMs)
    {
        const step = _motion.tick(timestampMs);
        if (step.pixels != 0)
        {
            // the rows move now, by all of it (not through the wheel's queue, cut to a screen): the mouse is over the new
            // ones, a coast lands where it was aimed. The frame's pass begins here, the paint draws what it read
            beginPass();
            _passOfTick = true;
            prepare();
            _placed.noteMove();
            _viewport.scrollBy(step.pixels, _store.fallbackHeight);
            layout();
            landGoal(); // the last frame of a glide
            invalidate();
        }
        Position at;
        if (step.dragging && _picker.rowDrag)
            _picker.dragTo(step.y);
        else if (step.dragging && _picker.text.pressHasPosition && dragPositionAt(step.x, step.y, at))
            setSelection(true, Selection(_picker.text.pressPosition, at));
        return step.active;
    }

    /// Whether the table has the focus, as the host said (it has until the host says it has not)
    bool tableHasFocus() const
    {
        return _tableHasFocus;
    }

    /// The host says whether the table has the focus: a change repaints, the same again does not. The painter is told with every hook that
    /// may draw by it; the table itself draws nothing by it
    void tableHasFocus(bool on)
    {
        if (on == _tableHasFocus)
            return;
        _tableHasFocus = on;
        invalidate();
    }

    /// The window lost the mouse or the focus with a button down: the press is over, with no click and no scroll
    void cancelPress()
    {
        const pressedRow = _mouse.heldRow, pressedColumn = _mouse.heldColumn;
        captured(_mouse.cancel());
        if (pressedRow >= 0)
            updateCell(cast(size_t) pressedRow, pressedColumn);
        cancelTextPress();
    }

    // The table's own press (a text or a row drag) is over with no click and no scroll
    private void cancelTextPress()
    {
        if (!_picker.text.pressed)
            return;
        _picker.text.pressCancel();
        _picker.endPress();
        _motion.dragStop();
    }

    /// The button went up at `timestampMs` (the clock of `tick`): a click on a row cut at an edge brings it in by a glide on
    /// the frames of the host; without the time it is moved now
    bool mouseUp(double x, double y, double timestampMs = double.nan)
    {
        const target = targetAt(x, y); // before the click glides the row in
        _mouse.at(x, y);
        if (_mouse.cellHeld)
        {
            const pressedRow = _mouse.heldRow, pressedColumn = _mouse.heldColumn;
            captured(_mouse.release(target, false));
            updateCell(cast(size_t) pressedRow, pressedColumn); // and that it is not any more
            return true;
        }
        const rowDrag = _picker.rowDrag; // a press with a mode picked its row when it began
        const release = _picker.text.pressEnd();
        _picker.endPress();
        _motion.dragStop();
        if (!release.wasPressed)
        {
            if (_mouse.pressed)
                captured(_mouse.release(target, false)); // a title clicked
            else
                hoverAt(x, y); // a release of no press (another press, one cancelled): only the mouse is there
            return false;
        }
        captured(_mouse.release(target, !release.click));
        if (release.click && !rowDrag)
        {
            halt();
            _picker.click(release.position.row, timestampMs);
        }
        return true;
    }

    /// A key; true if the table used it
    bool key(Key k, Pick mode = Pick.replace, double timestampMs = double.nan)
    {
        layoutNow();
        halt();
        if (k == Key.escape)
        {
            if (!_picker.escape())
                return false;
            invalidate();
            return true;
        }
        const count = cast(long) _store.model.itemCount();
        if (count == 0)
            return false;
        const page = cast(long) max(1UL, _viewport.slots.length - 1);
        // from the row with the marker, picked or not, or the end of the rows left picked when it went; without one the arrows start from the rows on screen: down lands on the first
        // whole one, up on the last whole one (the step of `navigate` is taken from the row before or after it), the rest from the first
        long at = _picker.keysFrom;
        if (at < 0)
            at = k == Key.down ? wholeRowInSight(false) - 1 : k == Key.up ? wholeRowInSight(true) + 1 : cast(long) _viewport.state.first;
        setSelection(false);
        const to = navigate(k, at, count, page, (long i) => entry(cast(size_t) i).data.kind == ItemKind.virtual_);
        if (to >= 0)
            selectRow(to, mode, false, timestampMs);
        return true;
    }
}

version (unittest)
{
    import ptable.model : NumbersModel;
    import ptable.painter : RecordingCanvas;

    private struct Fixture
    {
        NumbersModel model;
        Table table;
        RecordingCanvas canvas;
        ColumnLayout layout;
        size_t invalidations;
    }

    // the first column is clickable
    private class ClickableModel : NumbersModel
    {
        this(size_t count) { super(count); }
        override TableColumn[] columns()
        {
            auto columns = super.columns();
            columns[0].def.clickable = true;
            return columns;
        }
    }

    private Fixture make(size_t rows, double width = 400, double height = 121)
    {
        Fixture f;
        f.model = new NumbersModel(rows);
        f.layout = new ColumnLayout;
        f.canvas = new RecordingCanvas;
        f.table = new Table(f.model, new ColumnHost(f.layout), portsOf(new Painter));
        f.table.resize(width, height);
        return f;
    }
}

@("Table: it paints the rows that fit under the header and reads only them from the model")
unittest
{
    auto f = make(1000); // 121 high: 21 of header, 100 of body, rows of 16
    f.table.paint(f.canvas);
    const stats = f.table.stats;
    assert(stats.rowsOnScreen == 7, "100 / 16 rounded up");
    assert(stats.cachedRows == 7, "the pass has read the rows of the window");
    assert(stats.fetches >= 7, "the model was asked for them");
}

@("Table: the rows a tick read are for the paint of its frame only: a paint of the background between does not hand them to the next one")
unittest
{
    auto f = make(1000);
    f.table.events.needFrame = () {};
    f.table.scrollTo(400);
    f.table.paint(f.canvas);
    f.table.wheel(-40, 0);
    f.table.tick(16); // the rows move: the tick begins the pass of its frame
    f.table.detach();
    f.table.paint(f.canvas); // the frame's paint draws the background only
    f.table.attach();
    const before = f.table.stats.fetches;
    f.table.paint(f.canvas);
    assert(f.table.stats.fetches - before >= f.table.stats.rowsOnScreen, "a paint of a frame of its own reads its rows");
}

@("Table: rows that look another way are read again at the next paint, where they stand: nothing measured anew, nothing picked lost")
unittest
{
    auto f = make(1000);
    f.table.scrollTo(400);
    f.table.paint(f.canvas);
    f.table.pickRow(402);
    const first = f.table.firstVisible;
    const height = f.table.rowHeight(401);
    size_t told;
    f.table.events.invalidate = () { ++told; };
    f.model.tell(ModelChange(ModelChange.Kind.looks));
    assert(told == 1, "painted again");
    const before = f.table.stats.fetches;
    f.table.paint(f.canvas);
    assert(f.table.stats.fetches - before == f.table.stats.rowsOnScreen, "the rows on the screen read again");
    assert(f.table.stats.fitRounds == 0, "no widths fit anew");
    assert(f.table.firstVisible == first && f.table.rowHeight(401) == height, "the place and the heights stay");
    assert(f.table.isSelected(402), "what was picked stays");
}

@("Table: a frame reads each row on the screen once, whether it scrolls on the frame of the host, by pixels or not at all")
unittest
{
    auto f = make(1000);
    f.table.events.needFrame = () {};
    f.table.scrollTo(400); // numbers of three digits around: the widths stay, no row is laid out again for another width
    f.table.paint(f.canvas);
    // the rows read by a frame: those on the screen after it, and at most the one the move passed over to get there
    void frame(scope void delegate() run, string what)
    {
        const before = f.table.stats.fetches;
        run();
        const stats = f.table.stats;
        assert(stats.fetches - before <= stats.rowsOnScreen + 1, what);
    }
    double t = 0;
    foreach (i; 0 .. 20)
    {
        if (i % 4 == 0)
            f.table.wheel(i % 8 ? -40 : 40, t);
        frame({ f.table.tick(t += 16); f.table.paint(f.canvas); }, "the wheel's glide: the tick read the rows of the frame, the paint draws them");
    }
    foreach (i; 0 .. 20)
        frame({ f.table.queueScroll(i % 2 ? 7 : -5); f.table.paint(f.canvas); }, "a scroll by pixels");
    const before = f.table.stats.fetches;
    f.table.paint(f.canvas);
    assert(f.table.stats.fetches - before == f.table.stats.rowsOnScreen, "a paint alone");
}

@("Table: the wheel moves the rows by the pixels at the next paint, up to a screen")
unittest
{
    auto f = make(1000);
    f.table.paint(f.canvas);
    f.table.queueScroll(40);
    f.table.queueScroll(40);
    f.table.paint(f.canvas);
    assert(f.table.position.first == 5 && f.table.position.offset == 0, "80 px of rows of 16");
    f.table.queueScroll(100_000);
    f.table.paint(f.canvas);
    assert(f.table.position.first == 5 + 6, "a pile is cut to a screen of 100 px: 6 rows and 4 px");
    f.table.queueScroll(-100_000);
    f.table.queueScroll(-100_000);
    f.table.paint(f.canvas);
    assert(f.table.position.first == 5, "a screen up: 100 px of it piled up, 80 of them are rows");
}

@("Table: a click selects the row and tells it, the keys move the selection and scroll it into view")
unittest
{
    auto f = make(1000);
    f.table.paint(f.canvas);
    ulong told = ulong.max;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { told = id; };
    assert(f.table.mouseDown(30, 21 + 16 * 2 + 3)); // the third row
    assert(f.table.mouseUp(30, 21 + 16 * 2 + 3));
    assert(f.table.selected == 2 && told == 2);
    f.table.key(Key.down);
    assert(f.table.selected == 3);
    f.table.key(Key.end);
    f.table.paint(f.canvas);
    assert(f.table.selected == 999 && f.table.position.first > 990, "the end is shown");
    f.table.key(Key.escape);
    assert(f.table.selected == -1);
}

@("Table: select all picks every row without scrolling and lets go of the text; copying rows only ignores the text")
unittest
{
    auto f = make(50);
    f.table.paint(f.canvas);
    f.table.selectAll();
    assert(f.table.selectedCount == 50 && f.table.position.first == 0);
    f.table.key(Key.down, Pick.extend);
    assert(f.table.selectedCount == 2, "Shift with a key goes on from the first row, the anchor");
    f.table.selectAll();
    f.table.selectBetween(30, 21 + 3, 60, 21 + 3);
    assert(f.table.hasTextSelected);
    const text = f.table.textToCopy(CopyTarget.text);
    assert(f.table.textToCopy(CopyTarget.rows).length > text.length, "the rows, not the text");
    f.table.selectAll();
    assert(!f.table.hasTextSelected, "the text goes");
}

@("Table: a copy of rows the limit of the format cut tells the host how many rows it took of how many; a whole one tells nothing")
unittest
{
    import ptable.testing : tabbedUpTo;

    auto f = make(50);
    auto ports = portsOf(new Painter);
    ports.copyFormat = tabbedUpTo(20);
    auto table = new Table(f.model, new ColumnHost(f.layout), ports);
    table.resize(400, 121);
    table.paint(f.canvas);
    size_t[2][] told;
    table.events.copyCut = (CopiedRows cut) { told ~= [cut.copied, cut.asked]; };
    table.selectAll();
    assert(table.textToCopy(CopyTarget.rows) == "0\trow 0\n1\trow 1"w && told == [[2, 50]]);
    table.selectRow(3, Pick.replace);
    assert(table.textToCopy(CopyTarget.rows).length && told.length == 1, "one row fits: nothing told");
}

@("Table: the pointer is a hand over the cells of a clickable column, the arrow over the others, the header and below the rows")
unittest
{
    auto f = make(2, 400, 300);
    f.model = null;
    auto model = new ClickableModel(2);
    auto table = new Table(model, new ColumnHost(f.layout), portsOf(new Painter));
    table.resize(400, 300);
    table.paint(f.canvas);
    assert(table.pointerAt(5, 21 + 3) == PointerKind.hand, "the first column: clickable");
    assert(table.pointerAt(395, 21 + 3) == PointerKind.arrow, "the second one is not");
    assert(table.pointerAt(5, 5) == PointerKind.arrow, "the header");
    assert(table.pointerAt(5, 250) == PointerKind.arrow, "below the rows");
}

@("Table: a press on a cell of a clickable column picks no row, selects no text and is a click for the host on the cell it began on; a double click selects nothing there")
unittest
{
    auto f = make(5, 400, 200);
    auto model = new ClickableModel(5);
    auto table = new Table(model, new ColumnHost(f.layout), portsOf(new Painter));
    table.resize(400, 200);
    table.paint(f.canvas);
    size_t clickedRow = size_t.max, clickedColumn = size_t.max;
    table.events.pointer = (in PointerMessage e) {
        if (e.action == PointerAction.click)
        {
            clickedRow = e.target.row;
            clickedColumn = e.target.column;
        }
    };
    const y = 21 + 16 * 2 + 3; // the third row
    assert(table.mouseDown(5, y) && table.mouseUp(5, y));
    assert(clickedRow == 2 && clickedColumn == 0 && table.selectedCount == 0 && !table.hasTextSelected, "a click, no row picked");
    clickedRow = size_t.max;
    table.mouseDown(5, y);
    assert(table.mouseUp(5, y + 16) && clickedRow == size_t.max, "released over another row: no click");
    assert(table.selectAt(5, y, true) && !table.hasTextSelected, "a double click selects nothing, and is taken");
    assert(table.mouseDown(60, y) && table.mouseUp(60, y) && table.selectedCount == 1, "another column: a click picks the row as before");
}

@("Table: the mouse over a cell is told to the painter, only the rows it leaves and comes to are painted again")
unittest
{
    auto f = make(5, 400, 200);
    f.table.paint(f.canvas);
    Rect[] areas;
    f.table.events.invalidateArea = (Rect area) { areas ~= area; };
    f.table.hoverAt(5, 21 + 3);
    assert(areas == [Rect(0, 21, 400, 16)], "the first row only");
    f.table.hoverAt(8, 21 + 5);
    assert(areas.length == 1, "the same cell: no news");
    f.table.hoverAt(395, 21 + 5);
    assert(areas.length == 2, "another column of the same row: the row once");
    f.table.hoverAt(5, 21 + 16 + 3);
    assert(areas == [Rect(0, 21, 400, 16), Rect(0, 21, 400, 16), Rect(0, 21, 400, 16), Rect(0, 37, 400, 16)], "the row left and the row come to");
    f.table.hoverAt(395, 5);
    assert(areas.length == 5 && areas[4] == Rect(0, 37, 400, 16), "over the header: the row is let go of");
    f.table.hoverAt(double.nan, double.nan);
    assert(areas.length == 5, "the mouse left: nothing to let go of");
}

@("Table: the mouse coming to a title or a cell, or leaving it, is told as a leave and an enter, once for each change")
unittest
{
    auto f = make(5, 400, 200);
    f.table.paint(f.canvas);
    f.table.hostHearsOver(OverKinds.all);
    PointerMessage[] told;
    f.table.events.pointer = (in PointerMessage e) { told ~= e; };
    alias enter = (PointerTarget t) => PointerMessage(PointerAction.enter, t);
    alias leave = (PointerTarget t) => PointerMessage(PointerAction.leave, t);
    f.table.hoverAt(5, 5);
    assert(told == [enter(PointerTarget.header(0))], "the title of the first column");
    f.table.hoverAt(8, 6);
    assert(told.length == 1, "the same title: no news");
    f.table.hoverAt(395, 5);
    assert(told[1 .. $] == [leave(PointerTarget.header(0)), enter(PointerTarget.header(1))], "the title of the second column");
    f.table.hoverAt(395, 21 + 3);
    assert(told[3 .. $] == [leave(PointerTarget.header(1)), enter(PointerTarget.cell(0, 1))], "down to a cell");
    f.table.hoverAt(395, 150);
    assert(told[5 .. $] == [leave(PointerTarget.cell(0, 1))], "below the rows: nothing is entered");
    f.table.hoverAt(5, 21 + 16 + 3);
    f.table.hoverAt(double.nan, double.nan);
    assert(told[6 .. $] == [enter(PointerTarget.cell(1, 0)), leave(PointerTarget.cell(1, 0))], "out of the table");
}

@("Table: the rows moving under a mouse that stays are told after the paint: the cell left and the one come to")
unittest
{
    auto f = make(100);
    f.table.paint(f.canvas);
    f.table.hostHearsOver(OverKinds.all);
    PointerMessage[] told;
    f.table.events.pointer = (in PointerMessage e) { told ~= e; };
    f.table.hoverAt(5, 21 + 3);
    told = null;
    f.table.scrollTo(10);
    assert(told.length == 0, "nothing before the paint");
    f.table.paint(f.canvas);
    assert(told.length == 2 && told[0] == PointerMessage(PointerAction.leave, PointerTarget.cell(0, 0))
        && told[1].action == PointerAction.enter && told[1].target.kind == TargetKind.cell && told[1].target.row != 0, "another row under it");
}

@("Table: a press and a release on a title is a click on it, on another title or after leaving it is not")
unittest
{
    auto f = make(5, 400, 200);
    f.table.paint(f.canvas);
    PointerTarget[] clicked;
    f.table.events.pointer = (in PointerMessage e) { if (e.action == PointerAction.click) clicked ~= e.target; };
    f.table.mouseDown(395, 5);
    f.table.mouseUp(395, 6);
    assert(clicked == [PointerTarget.header(1)]);
    f.table.mouseDown(395, 5);
    f.table.mouseUp(5, 5);
    assert(clicked.length == 1, "released over another title");
    assert(f.table.selectedCount == 0, "a title picks no row");
}

@("Table: a press on a title takes the mouse until the release, so a release outside the table ends it and no later release clicks it")
unittest
{
    auto f = make(5, 400, 200);
    f.table.paint(f.canvas);
    bool[] captured;
    f.table.events.capture = (bool on) { captured ~= on; };
    PointerTarget[] clicked;
    f.table.events.pointer = (in PointerMessage e) { if (e.action == PointerAction.click) clicked ~= e.target; };
    f.table.mouseDown(395, 5);
    assert(captured == [true], "the press takes the mouse");
    f.table.mouseUp(395, 500); // released far below the table: the table hears it, having the mouse
    assert(captured == [true, false] && clicked.length == 0, "the release lets it go, no click");
    f.table.mouseUp(395, 5); // a release with no press of its own (another button)
    assert(clicked.length == 0, "no press is left to click");
}

@("Table: the host holds what the mouse was over while a button is down: a leave at the press, the thing under the mouse after the release")
unittest
{
    import std.conv : to;

    auto f = make(5, 400, 200);
    f.table.paint(f.canvas);
    f.table.hostHearsOver(OverKinds.all);
    string[] told;
    f.table.events.pointer = (in PointerMessage m) { told ~= m.action.to!string ~ " " ~ m.target.kind.to!string ~ m.target.row.to!string; };
    const y = 21 + 16 + 3; // the second row
    f.table.hoverAt(5, y);
    f.table.mouseDown(5, y);
    assert(told == ["enter cell1", "down cell1", "leave cell1"]);
    told = null;
    f.table.hoverAt(5, y + 16); // a drag over the rows: the host hears nothing of the rows passed
    f.table.mouseMove(5, y + 16);
    assert(told.length == 0, "nothing while the button is down");
    f.table.mouseUp(5, y + 16);
    assert(told == ["up cell2", "enter cell2"], "released over another row: no click, the row under the mouse at last");
    told = null;
    f.table.cancelPress();
    assert(told.length == 0, "no press to cancel: nothing");
    f.table.mouseDown(5, y + 16);
    f.table.cancelPress();
    assert(told == ["down cell2", "leave cell2", "cancel cell2", "enter cell2"], "a cancel, then the row under the mouse again");
}

@("Table: the rows reset while a cell holds the press: the press is cancelled, the mouse let go, and its release clicks nothing")
unittest
{
    auto f = make(5, 400, 200);
    auto table = new Table(new ClickableModel(5), new ColumnHost(f.layout), portsOf(new Painter));
    table.resize(400, 200);
    table.paint(f.canvas);
    string[] told;
    bool[] captured;
    table.events.pointer = (in PointerMessage m) { told ~= m.action.to!string; };
    table.events.capture = (bool on) { captured ~= on; };
    table.hostHearsOver(OverKinds.all);
    const y = 21 + 16 * 2 + 3;
    table.mouseDown(5, y);
    table.forgetPicks();
    table.paint(f.canvas);
    assert(captured == [true, false]);
    assert(told == ["enter", "down", "leave", "cancel", "enter"],
        "the press cancelled with no enter of the row that is gone, then the paint tells what is under the mouse now");
    told = null;
    table.mouseUp(5, y);
    assert(told.length == 0, "no click on the row that is another one now");
}

@("Table: a click with no move of the mouse leaves it over the thing clicked: the next paint tells no leave")
unittest
{
    auto f = make(5, 400, 200);
    f.table.paint(f.canvas);
    f.table.hostHearsOver(OverKinds.all);
    string[] told;
    f.table.events.pointer = (in PointerMessage m) { told ~= m.action.to!string; };
    const y = 21 + 16 + 3;
    f.table.mouseDown(5, y); // no move came before: the press says where the mouse is
    f.table.mouseUp(5, y);
    f.table.paint(f.canvas);
    assert(told == ["enter", "down", "leave", "up", "click", "enter"], "the paint after asks what is under the same point");
}

@("Table: targetRect is where a title or a cell stands, a title as wide as the cells of its column; nothing and a row off the screen have none")
unittest
{
    auto f = make(100);
    f.table.paint(f.canvas);
    Rect title, cell;
    assert(f.table.targetRect(PointerTarget.header(1), title) && f.table.targetRect(PointerTarget.cell(2, 1), cell));
    assert(title.y == 0 && title.h == 21 && title.x == cell.x && title.w == cell.w, "the header, over its column");
    assert(cell.y == 21 + 16 * 2);
    assert(!f.table.targetRect(PointerTarget.init, title), "nothing");
    assert(!f.table.targetRect(PointerTarget.cell(90, 1), cell), "off the screen");
}

@("Table: targetRect of a title or a cell gone partly under a pinned column is the part seen")
unittest
{
    auto f = make(100);
    f.layout.setWidth("text", 600);
    f.layout.setPin("n", Pin.left);
    f.table.paint(f.canvas);
    f.table.scrollXBy(30);
    f.table.paint(f.canvas);
    Rect pinned, title, cell;
    assert(f.table.targetRect(PointerTarget.header(0), pinned));
    assert(f.table.targetRect(PointerTarget.header(1), title) && f.table.targetRect(PointerTarget.cell(2, 1), cell));
    assert(title.x == pinned.x + pinned.w, "begins where the pinned column ends");
    assert(cell.x == title.x && cell.w == title.w, "the cell likewise");
}

@("Table: updateHover paints again the row under the mouse only, none with the mouse elsewhere")
unittest
{
    auto f = make(10, 400, 200);
    f.table.paint(f.canvas);
    Rect[] areas;
    f.table.events.invalidateArea = (Rect area) { areas ~= area; };
    f.table.updateHover();
    assert(areas.length == 0);
    f.table.hoverAt(5, 21 + 16 * 2 + 3);
    areas = null;
    f.table.updateHover();
    assert(areas.length == 1 && areas[0].y == 21 + 16 * 2 && areas[0].h == 16 && areas[0].x == 0);
}

@("Table: cellRect is where a cell is on the screen, none for a row off it or a column that is not shown")
unittest
{
    auto f = make(100, 400, 200);
    f.table.paint(f.canvas);
    Rect area;
    assert(f.table.cellRect(3, 0, area) && area.y == 21 + 16 * 3 && area.h == 16 && area.x == 0 && area.w > 0);
    Rect second;
    assert(f.table.cellRect(3, 1, second) && second.x == area.right && second.y == area.y, "no line between the columns here: side by side");
    f.table.scrollBy(32);
    f.table.paint(f.canvas);
    Rect scrolled;
    assert(f.table.cellRect(3, 0, scrolled) && scrolled.y == 21 + 16, "two rows went up");
    assert(!f.table.cellRect(0, 0, scrolled) && !f.table.cellRect(5000, 0, scrolled) && !f.table.cellRect(3, 77, scrolled));
}

@("Table: updateRow and updateCell paint again the place of a row or a cell only, none for a row off the screen, the whole table with no host to tell areas")
unittest
{
    auto f = make(100, 400, 200);
    f.table.paint(f.canvas);
    Rect[] areas;
    size_t whole;
    f.table.events.invalidate = () { ++whole; };
    f.table.updateRow(3);
    assert(whole == 1, "no host that tells areas: all of it");
    f.table.events.invalidateArea = (Rect area) { areas ~= area; };
    f.table.updateRow(3);
    assert(areas == [Rect(0, 21 + 16 * 3, 400, 16)]);
    f.table.updateCell(3, 1);
    assert(areas.length == 2 && areas[1].y == 21 + 16 * 3 && areas[1].h == 16 && areas[1].x > 0 && areas[1].w > 0 && areas[1].right == 400, "the cell of the last column: no line right of it");
    f.table.updateRow(5000);
    f.table.updateCell(5000, 0);
    f.table.updateCell(3, 77);
    assert(areas.length == 2, "a row off the screen, a column that is not there: nothing");
}

@("Table: the cell under a still mouse is asked again when the rows scroll under it")
unittest
{
    static final class Spy : Painter
    {
        long hoverRow = -2;
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus)
        {
            if (row.state.hover)
                hoverRow = row.index;
        }
    }

    auto f = make(100, 400, 200);
    auto spy = new Spy;
    auto table = new Table(f.model, new ColumnHost(f.layout), portsOf(spy));
    table.resize(400, 200);
    auto canvas = new RecordingCanvas;
    table.paint(canvas);
    table.hoverAt(5, 21 + 3); // the first row
    table.paint(canvas);
    assert(spy.hoverRow == 0);
    table.scrollBy(32); // two rows of 16 up
    table.paint(canvas);
    assert(spy.hoverRow == 2, "the mouse did not move: the row under it is the third one now");
}

@("Table: forgetPicks lets go of the rows, the text and the hover")
unittest
{
    auto f = make(50, 400, 200);
    f.table.paint(f.canvas);
    f.table.selectAll();
    f.table.selectBetween(30, 21 + 3, 60, 21 + 3);
    f.table.hoverAt(5, 21 + 3);
    f.table.forgetPicks();
    assert(f.table.selectedCount == 0 && !f.table.hasTextSelected);
    ulong id;
    assert(f.table.rowId(2, id) && id == 2, "a row that is there has its id");
    assert(!f.table.rowId(5000, id), "a row that is not there has none");
}

@("Table: below the rows, and in a table with no rows, the point is free space with the column under it")
unittest
{
    auto few = make(2, 400, 300);
    few.table.paint(few.canvas);
    auto hit = few.table.hitTest(30, 200);
    assert(hit.kind == HitKind.free && hit.column.length > 0, "below the last row");
    assert(few.table.hitTest(30, 21 + 3).kind == HitKind.cell);
    auto none = make(0);
    none.table.paint(none.canvas);
    assert(none.table.hitTest(30, 60).kind == HitKind.free && none.table.hitTest(30, 5).kind == HitKind.header);
}

@("Table: a context click is only asked what it hits; the owner of the menu picks, and copies from the address")
unittest
{
    auto f = make(50);
    f.table.paint(f.canvas);
    f.table.key(Key.down);
    f.table.key(Key.down, Pick.extend);
    assert(f.table.selectedCount == 2);
    auto hit = f.table.hitTest(30, 21 + 16 + 3);
    assert(hit.kind == HitKind.cell && hit.row == 1 && hit.picked && !hit.hasText && f.table.selectedCount == 2, "asking changes nothing");
    assert(hit.onText && hit.text.word.length > 0 && hit.column.length > 0);
    hit = f.table.hitTest(30, 21 + 16 * 6 + 3);
    assert(hit.kind == HitKind.cell && hit.row == 6 && !hit.picked && f.table.selectedCount == 2);
    hit = f.table.hitTest(30, 5);
    assert(hit.kind == HitKind.header && hit.column.length > 0, "the header: a column, no row");
    assert(f.table.hitTest(395, 21 + 16 * 6 + 3).kind == HitKind.cell && !f.table.hitTest(395, 21 + 16 * 6 + 3).onText, "right of the text");
    f.table.contextPick(1);
    assert(f.table.selectedCount == 2, "on a row picked the rows stay");
    f.table.contextPick(6);
    assert(f.table.selectedCount == 1 && f.table.isSelected(6));
    assert(f.table.textToCopy(CopyTarget.cell, 6, 1) == "row 6"w, "the cell of the address, not the rows picked");
    assert(f.table.textToCopy(CopyTarget.rows) == "6\trow 6"w);
    assert(f.table.textToCopy(CopyTarget.cell, 600, 1) == ""w, "a row that is not there gives nothing");
}

@("Table: a drag selects the text across the cells, copying gives it by tabs and lines, a click drops it")
unittest
{
    auto f = make(100);
    f.table.paint(f.canvas);
    // the columns: N (width 10 + 7 by the longest text seen), text; the rows are at y = 21 + 16 i
    f.table.selectBetween(2, 21 + 3, 40, 21 + 16 + 3);
    assert(f.table.hasTextSelected);
    const copied = f.table.textToCopy();
    assert(copied.length > 0 && copied[0 .. 1] == "0");
    f.table.mouseDown(5, 21 + 3);
    assert(!f.table.hasTextSelected, "a press drops the selection");
    f.table.mouseUp(5, 21 + 3);
}

@("Table: a double click selects what the column of the cell says is under the mouse (a box: the cell), a triple one the cell")
unittest
{
    auto f = make(10);
    f.table.paint(f.canvas);
    const left = 24.0 + 3; // the first column is at least 24 wide, the text is padded by 3
    f.table.selectAt(left + 4 * 10 + 2, 21 + 3, true);
    assert(f.table.copyText == "row 0", "a box has no words: the cell");
    f.table.selectAt(left + 2, 21 + 3, false);
    assert(f.table.copyText == "row 0", "the whole cell");
}

@("Table: the model growing or changing is told to the host to paint again")
unittest
{
    auto f = make(10);
    size_t invalidations;
    f.table.events.invalidate = () { invalidations++; };
    f.table.paint(f.canvas);
    f.model.append(5);
    assert(invalidations >= 1);
    f.table.paint(f.canvas);
    assert(f.table.stats.rowsOnScreen == 7);
}

@("Table: a column grows to its longest text and the layout is shared: another table sees it")
unittest
{
    auto f = make(1000);
    f.table.paint(f.canvas);
    const before = f.layout.width("n");
    assert(before > 0, "the digits were measured");
    f.table.scrollTo(990);
    f.table.paint(f.canvas);
    assert(f.layout.width("n") > before, "three digits are wider than one");
    auto other = new Table(f.model, new ColumnHost(f.layout), portsOf(new Painter));
    other.resize(400, 121);
    other.paint(f.canvas);
    assert(f.layout.width("n") >= before, "the second table does not shrink what the first grew");
}

@("Table: a hidden column is not drawn and not copied")
unittest
{
    auto f = make(10);
    f.table.paint(f.canvas);
    f.table.selectBetween(0, 21 + 3, 399, 21 + 3);
    assert(f.table.copyText == "0\trow 0");
    f.layout.setVisible("n", false);
    f.table.paint(f.canvas);
    f.table.selectBetween(0, 21 + 3, 399, 21 + 3);
    assert(f.table.copyText == "row 0", "no first column");
}

@("Table: a click in a cell tells which cell, a drag does not")
unittest
{
    auto f = make(100);
    f.table.paint(f.canvas);
    size_t clickedItem = size_t.max, clickedColumn = size_t.max;
    f.table.events.pointer = (in PointerMessage e) {
        if (e.action == PointerAction.click && e.target.kind == TargetKind.cell)
        {
            clickedItem = e.target.row;
            clickedColumn = e.target.column;
        }
    };
    f.table.mouseDown(5, 21 + 16 + 3);
    f.table.mouseUp(5, 21 + 16 + 3);
    assert(clickedItem == 1 && clickedColumn == 0, "the first column of the model");
    clickedItem = size_t.max;
    f.table.mouseDown(100, 21 + 3);
    f.table.mouseMove(200, 21 + 3); // far enough: a drag
    f.table.mouseUp(200, 21 + 3);
    assert(clickedItem == size_t.max, "a drag is not a click");
}

@("Table: the footer and the margins above and under the rows are painted by the painter, a margin where it is in view")
unittest
{
    static class Padded : Painter
    {
        string[] seen;

        override TableGeometry geometry()
        {
            TableGeometry g;
            g.footerHeight = 20;
            g.marginTop = 4;
            g.marginBottom = 10;
            return g;
        }

        override void paintFooter(Canvas canvas, Rect area) { seen ~= "footer"; }
        override void paintEmpty(Canvas canvas, Rect area, EmptyZone zone) { seen ~= zone == EmptyZone.marginTop ? "above" : "below"; }
    }

    auto model = new NumbersModel(1000);
    auto painter = new Padded;
    auto table = new Table(model, new ColumnHost, portsOf(painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    assert(painter.seen == ["above", "footer"], "at the start the margin above the first row, the one under the last is far");
    // 200 - 21 header - 20 footer = 159 of rows, the first 4 under their top: 10 rows of 16 (the last cut)
    assert(table.stats.rowsOnScreen == 10);
    painter.seen = null;
    table.scrollToEnd();
    table.paint(new RecordingCanvas);
    assert(painter.seen == ["below", "footer"], "at the end the margin under the last row");
}

@("Table: a virtual item is not selected, the keys pass it")
unittest
{
    static class WithDays : TableModel
    {
        ModelListener[size_t] listeners;
        size_t itemCount() { return 20; }
        TableColumn[] columns() { return withBoxes([ColumnDef("t", "T", 24, true)]); }
        bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            row.kind = index % 5 == 0 ? ItemKind.virtual_ : ItemKind.real_;
            row.id = index;
            row.cells = [CellData("x"w)];
            return true;
        }

        bool indexOf(ulong rowId, out size_t index) { index = cast(size_t) rowId; return true; }
        size_t subscribe(ModelListener l) { listeners[0] = l; return 0; }
        void unsubscribe(size_t h) {}
    }

    auto table = new Table(new WithDays, new ColumnHost, portsOf(new Painter));
    table.resize(200, 200);
    table.paint(new RecordingCanvas);
    table.select(0);
    assert(table.selected == -1, "item 0 is a separator");
    table.select(1);
    assert(table.selected == 1);
    foreach (i; 0 .. 4)
        table.key(Key.down); // 2, 3, 4, then over the separator 5 to 6
    assert(table.selected == 6);
    table.key(Key.up);
    assert(table.selected == 4);
    table.key(Key.home);
    assert(table.selected == 1, "the first real row");
}

@("Table: the table does not read what the model attaches to a row: it reaches the painter as it was")
unittest
{
    static class Marked : NumbersModel
    {
        this() { super(5); }
        override bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            const ok = super.item(index, row, wanted);
            row.extra = Extra(0xABCD00 + index, null);
            row.cells[1].extra = Extra(7, null);
            return ok;
        }
    }

    static class Reading : Painter
    {
        ulong[] rows, cells;
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus) { rows ~= row.data.extra.bits; }
        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus)
        {
            if (!cell.isHeader)
                cells ~= cell.data.extra.bits;
        }
    }

    auto painter = new Reading;
    auto table = new Table(new Marked, new ColumnHost, portsOf(painter));
    table.resize(400, 121);
    table.paint(new RecordingCanvas);
    assert(painter.rows[0] == 0xABCD00 && painter.rows[4] == 0xABCD04);
    assert(painter.cells.length == 10 && painter.cells[1] == 7 && painter.cells[0] == 0);
}

@("Table: in a steady state a frame allocates nothing from the garbage collector, rows grouped by the heads of two columns too")
unittest
{
    import core.memory : GC;

    // the texts are made once, apart from the frames
    static final class Fixed : TableModel
    {
        wstring[] texts, times, shifts;
        TableColumn[] defs;
        ModelListener[size_t] listeners;

        this()
        {
            import ptable.cellparts : HeadedCellPartsExtractor, firstSpace;

            foreach (i; 0 .. 100)
            {
                texts ~= "row number "w ~ (cast(wchar)('0' + i % 10)) ~ " of text that is long enough to wrap in a column of 200 dips"w;
                times ~= "d"w ~ (cast(wchar)('0' + i / 10)) ~ " 12"w; // a day of ten rows
                shifts ~= "s"w ~ (cast(wchar)('0' + i / 3 % 10)) ~ " 7"w; // a shift of three: now and then with the day
            }
            defs = withBoxes([ColumnDef("n", "N"), ColumnDef("s", "S"), ColumnDef("t", "Text", 24, true)]);
            defs[0].parts = new immutable HeadedCellPartsExtractor(&firstSpace);
            defs[1].parts = defs[0].parts;
        }

        size_t itemCount() { return 100; }
        TableColumn[] columns() { return defs; }
        bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            row.kind = ItemKind.real_;
            row.id = index;
            row.cells.length = 3;
            row.cells[0] = CellData(times[index]);
            row.cells[1] = CellData(shifts[index]);
            row.cells[2] = CellData(texts[index]);
            return true;
        }

        bool indexOf(ulong rowId, out size_t index) { index = cast(size_t) rowId; return true; }
        size_t subscribe(ModelListener l) { return 0; }
        void unsubscribe(size_t h) {}
    }

    static final class Grouping : Painter
    {
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
    }

    static final class Null : Canvas
    {
        void fillRect(Rect area, Color color) {}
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

    auto table = new Table(new Fixed, new ColumnHost, portsOf(new Grouping));
    auto canvas = new Null;
    static void noFrame() {}
    import std.functional : toDelegate;
    table.events.needFrame = toDelegate(&noFrame);
    table.resize(300, 200);
    // the wheel, the fingers and their coast on frames, as a user scrolls
    double t = 0;
    void scrollAround(int frames)
    {
        foreach (i; 0 .. frames)
        {
            table.queueScroll(i % 2 ? 7 : -5);
            table.paint(canvas);
        }
        foreach (i; 0 .. frames)
        {
            table.wheel(i % 3 ? 300 : -200, t += 16);
            table.tick(t);
            table.paint(canvas);
        }
        foreach (i; 0 .. 10)
        {
            table.pan(i % 5 ? 12 : -8, t += 16);
            table.paint(canvas);
        }
        table.panEnd(t);
        foreach (i; 0 .. frames)
        {
            table.tick(t += 16);
            table.paint(canvas);
        }
    }

    scrollAround(30); // warms up: the columns, the arenas, the maps, the scratch arrays
    table.selectBetween(5, 30, 250, 120);
    table.paint(canvas);
    const before = GC.stats().allocatedInCurrentThread;
    scrollAround(100);
    assert(GC.stats().allocatedInCurrentThread == before, "a frame allocated from the garbage collector");
    // the mouse over the rows, the host hearing what it is over: the rows move under it at every frame
    size_t heard;
    table.events.pointer = (in PointerMessage m) { heard++; };
    table.hostHearsOver(OverKinds.all);
    table.hoverAt(30, 40);
    scrollAround(30);
    const over = GC.stats().allocatedInCurrentThread;
    scrollAround(100);
    foreach (i; 0 .. 100) // the mouse moves over the rows and the titles, a frame after each move
    {
        table.hoverAt(30 + i % 7 * 40, i % 5 ? 30 + i % 60 : 5);
        table.paint(canvas);
    }
    assert(heard > 0, "the host heard the rows moving under the mouse");
    assert(GC.stats().allocatedInCurrentThread == over, "the mouse over the rows allocated from the garbage collector");
}

@("Table: all the memory of the rows comes from the allocator the host gave and goes back to it on dispose")
unittest
{
    import std.experimental.allocator : allocatorObject;
    import std.experimental.allocator.building_blocks.stats_collector : Options, StatsCollector;
    import std.experimental.allocator.mallocator : Mallocator;

    // Static, not a local: the table and its row window are collected later, and what they finalize
    // gives the blocks back to the allocator, which counts them in `stats`. On the stack of this test
    // that is a write into the frame of whatever runs there by then (once a SIGBUS in other tests).
    static StatsCollector!(Mallocator, Options.bytesUsed) stats;
    stats = typeof(stats).init;
    auto allocator = allocatorObject(&stats);
    const base = stats.bytesUsed; // the object of the allocator is in it
    auto f = make(1000);
    auto ports = portsOf(new Painter);
    ports.memory = allocator;
    auto table = new Table(f.model, new ColumnHost, ports);
    table.resize(400, 121);
    table.paint(f.canvas);
    assert(stats.bytesUsed > base, "the rows are kept in the host's memory");
    table.dispose();
    assert(stats.bytesUsed == base, "given back");
}

@("Table: the model is asked only for the visible columns, and asked again when one is hidden")
unittest
{
    static class Spy : NumbersModel
    {
        bool[] lastWanted;
        size_t calls;
        this() { super(50); }
        override bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            calls++;
            lastWanted = wanted.dup;
            return super.item(index, row, wanted);
        }
    }

    auto model = new Spy;
    auto layout = new ColumnLayout;
    auto table = new Table(model, new ColumnHost(layout), portsOf(new Painter));
    table.resize(400, 121);
    table.paint(new RecordingCanvas);
    assert(model.lastWanted == [true, true]);
    const before = model.calls;
    layout.setVisible("n", false);
    table.paint(new RecordingCanvas);
    assert(model.calls > before, "the rows are read again");
    assert(model.lastWanted == [false, true], "the hidden column is not asked for");
}

@("Table: a change of the colors only repaints, one of the metrics reads the geometry and the fonts again")
unittest
{
    class Counting : Painter
    {
        int geometries;
        override TableGeometry geometry()
        {
            ++geometries;
            return super.geometry();
        }
    }

    auto painter = new Counting;
    auto table = new Table(new NumbersModel(100), new ColumnHost, portsOf(painter));
    int repaints;
    table.events.invalidate = () { ++repaints; };
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    const geometries = painter.geometries;
    repaints = 0;
    table.restyle(LookChange.colors);
    table.paint(new RecordingCanvas);
    assert(repaints == 1 && painter.geometries == geometries, "nothing measured is read again");
    table.restyle(LookChange.metrics);
    table.paint(new RecordingCanvas);
    assert(painter.geometries > geometries, "the geometry is read again (and the columns hear of it: a test of its own)");
}

@("Table: every column hears of a change of the look of metrics when the columns are read again, not of one of colors")
unittest
{
    import ptable.testing : BoxColumn;

    static final class Counting : BoxColumn
    {
        size_t looks;
        this(ColumnDef def) { super(def); }
        override void lookChanged() { ++looks; }
    }

    static final class Fixed : NumbersModel
    {
        TableColumn[] fixed;
        this() { super(100); fixed = [new Counting(ColumnDef("n", "N")), new Counting(ColumnDef("text", "Text", 24, true))]; }
        override TableColumn[] columns() { return fixed; }
    }

    auto model = new Fixed;
    auto table = new Table(model, new ColumnHost, portsOf(new Painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    size_t looks(size_t i) { return (cast(Counting) model.fixed[i]).looks; }
    assert(looks(0) == 1 && looks(1) == 1, "told once when they are first read");
    table.restyle(LookChange.colors);
    table.paint(new RecordingCanvas);
    assert(looks(0) == 1, "colors: nothing to measure again");
    table.restyle(LookChange.metrics);
    table.paint(new RecordingCanvas);
    assert(looks(0) == 2 && looks(1) == 2, "metrics: told again");
}

@("Table: a change of the fonts keeps the first row on the screen where it was, the policy of the host may choose another place")
unittest
{
    auto model = new NumbersModel(1000);
    auto table = new Table(model, new ColumnHost, portsOf(new Painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    table.scrollTo(500);
    table.paint(new RecordingCanvas);
    assert(table.stats.first == 500);
    model.line = 28; // a bigger font: the rows are taller
    table.restyle(LookChange.metrics);
    table.paint(new RecordingCanvas);
    assert(table.stats.first == 500, "the same row on top, not the same pixel offset of a list of other heights");

    model.line = 14;
    table.anchorPolicy = (const(RowSlot)[] slots) => ScrollAnchor(true, slots[$ - 1].index, 0, slots[$ - 1].top);
    const last = table.stats.first + table.stats.rowsOnScreen - 1;
    table.restyle(LookChange.metrics);
    table.paint(new RecordingCanvas);
    assert(table.stats.first + table.stats.rowsOnScreen - 1 >= last - 1, "the last row stays at its place by the policy");
}

@("Table: a header that the painter leaves to the font is as tall as the font needs, and follows it when it changes")
unittest
{
    class Auto : Painter
    {
        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.headerHeight = 0;
            return g;
        }
    }

    auto model = new NumbersModel(1000);
    auto table = new Table(model, new ColumnHost, portsOf(new Auto));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    // header 14 + 2 * (1 + 2) = 20; rows of 16: 180 px hold 11 and a quarter
    assert(table.stats.rowsOnScreen == 12);
    model.line = 28;
    table.restyle(LookChange.metrics);
    table.paint(new RecordingCanvas);
    // header 28 + 6 = 34; rows of 30: 166 px hold 5 and a bit
    assert(table.stats.rowsOnScreen == 6);
}

@("Table: a new list of rows starts at its top and does not bring back the place kept for the old one")
unittest
{
    auto model = new NumbersModel(1000);
    auto table = new Table(model, new ColumnHost, portsOf(new Painter));
    table.anchorPolicy = (const(RowSlot)[] slots) => ScrollAnchor(true, 3, 0, 0); // a place that is not where the window is
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    table.scrollTo(500);
    table.paint(new RecordingCanvas);
    model.line = 28;
    table.restyle(LookChange.metrics); // keeps the place: row 3
    model.tell(ModelChange(ModelChange.Kind.everything)); // and then a filter replaces the list
    table.paint(new RecordingCanvas);
    assert(table.stats.first == 0, "the new list starts at its top, not at the place kept (row 3) or where the window was (500)");
}

@("Table: a new list of rows starts at its top whatever coasted or was queued, the columns stay where they are")
unittest
{
    auto f = make(1000, 100, 121);
    f.layout.setWidth("n", 70);
    f.layout.setWidth("text", 150);
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(400, 1, 0, 40)); // the text column 40 from the left: the columns are 30 sideways
    f.table.queueScroll(300);
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(0, 0, 0, -30), "the top of the new rows; the columns were scrolled 30 sideways and stay");
    f.model.append(5);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.row == 0, "rows that come after stay under the top");
}

@("Table: a new list of rows forgets the rows picked and the current one: the same numbers are other rows now, and nobody is told")
unittest
{
    auto f = make(1000, 100, 121);
    f.table.paint(f.canvas);
    f.table.selectRow(3, Pick.replace);
    f.table.selectRow(5, Pick.toggle);
    size_t told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { ++told; };
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.paint(f.canvas);
    long row;
    assert(f.table.selectedCount == 0 && !f.table.currentRow(row) && told == 0);
    f.table.selectRow(7, Pick.replace);
    f.model.append(10);
    f.table.paint(f.canvas);
    assert(f.table.isSelected(7) && f.table.currentRow(row) && row == 7, "rows appended keep what is picked");
}

@("Table: rows gone from the top leave the window on the rows it showed, and what is picked of the rows left with them; nobody is told")
unittest
{
    auto f = make(1000);
    f.table.scrollTo(100);
    f.table.paint(f.canvas);
    f.table.selectRow(103, Pick.replace);
    f.table.selectRow(110, Pick.extend);
    size_t told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { ++told; };
    f.table.paint(f.canvas);
    const at = f.table.position; // the current row shown
    const fetches = f.table.stats.fetches;
    f.model.dropHead(60);
    f.table.paint(f.canvas);
    long row;
    assert(f.table.position == ViewState(at.first - 60, at.offset), "the same rows, as they are numbered now");
    assert(f.table.selectedCount == 8 && f.table.isSelected(43) && f.table.isSelected(50) && f.table.currentRow(row) && row == 50);
    assert(told == 0, "the current row is the same row");
    assert(f.table.stats.fetches - fetches <= f.table.stats.rowsOnScreen, "read for the paint, none measured anew");

    f.model.dropHead(45);
    f.table.paint(f.canvas);
    assert(f.table.position == ViewState(0, 0), "the rows of the window went: it is at the top");
    assert(f.table.selectedCount == 6 && f.table.isSelected(0) && f.table.isSelected(5) && f.table.currentRow(row) && row == 5);
    f.model.dropHead(10);
    f.table.paint(f.canvas);
    assert(f.table.selectedCount == 0 && !f.table.currentRow(row) && told == 0, "the current row went: none, nobody told");
    assert(f.table.key(Key.down) && f.table.currentRow(row) && row == 0, "the arrows start from the rows on screen");
}

@("Table: the same rows reordered: the current row is the same row, alone; the row seen first stands where it stood")
unittest
{
    import std.array : array;
    import std.range : iota, retro;

    auto f = make(1000);
    f.table.scrollTo(100);
    f.table.paint(f.canvas);
    f.table.scrollBy(-6); // the first row on the screen is cut
    f.table.paint(f.canvas);
    f.table.selectRow(103, Pick.replace);
    f.table.selectRow(104, Pick.extend);
    f.table.paint(f.canvas);
    const seen = firstSeenAnchor(f.table._viewport.slots, f.table._viewport.height);
    assert(seen.valid && seen.at >= 0, "a row seen whole");
    size_t[] told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { told ~= item; };
    f.model.reorder(iota(1000UL).retro.array); // the row i shows 999 - i
    f.table.paint(f.canvas);
    long row;
    assert(f.table.currentRow(row) && row == 999 - 104 && f.table.selectedCount == 1, "the current row alone, where it went");
    assert(told.length == 0, "nobody is told: the same row (a host following it would scroll the other table to it)");
    assert(f.table._viewport.topOf(999 - seen.row) == seen.at, "the row seen first stands where it stood");

    f.table.scrollTo(500); // the current row off the screen
    f.table.paint(f.canvas);
    const away = firstSeenAnchor(f.table._viewport.slots, f.table._viewport.height);
    f.model.reorder(iota(1000UL).array);
    f.table.paint(f.canvas);
    assert(f.table.currentRow(row) && row == 104, "current, though not shown");
    assert(f.table._viewport.topOf(999 - away.row) == away.at, "the window stays on what it showed, not on the current row");
}

@("Table: rows reordered with more of them come: the row seen first stands where it stood, the current row is the same row")
unittest
{
    import std.array : array;
    import std.range : iota;

    auto f = make(1000);
    f.table.scrollTo(400);
    f.table.paint(f.canvas);
    f.table.selectRow(403, Pick.replace);
    f.table.paint(f.canvas);
    const seen = firstSeenAnchor(f.table._viewport.slots, f.table._viewport.height);
    f.model.reorder(iota(1000UL, 1050UL).array ~ iota(1000UL).array); // 50 that waited come before them
    f.table.paint(f.canvas);
    long row;
    assert(f.table.currentRow(row) && row == 453);
    assert(f.table._viewport.topOf(seen.row + 50) == seen.at);
}

@("Table: rows replaced from one on as they grew (tailReplaced): the window stays where it was, the current row is the same row")
unittest
{
    import std.array : array;
    import std.range : chain, iota;

    auto f = make(1000);
    f.table.scrollTo(100);
    f.table.paint(f.canvas);
    f.table.scrollBy(-6);
    f.table.paint(f.canvas);
    f.table.selectRow(300, Pick.replace); // off the screen
    f.table.paint(f.canvas);
    const before = f.table.position;
    // 20 rows merged at 50: those from it on move down by 20
    f.model.reorderGrown(chain(iota(50UL), iota(1000UL, 1020UL), iota(50UL, 1000UL)).array, 50);
    f.table.paint(f.canvas);
    assert(f.table.position == before, "the window where it was");
    long row;
    assert(f.table.currentRow(row) && row == 320 && f.table.selectedCount == 1, "the current row by its id");
}

@("Table: rows reordered as they grew keep what was picked and the text selected above the first row replaced; else the current row alone")
unittest
{
    import std.array : array;
    import std.range : chain, iota;

    auto f = make(1000);
    f.table.paint(f.canvas);
    f.table.selectRow(2, Pick.replace);
    f.table.selectRow(4, Pick.extend);
    f.table.selectBetween(30, 21 + 3, 60, 21 + 16 + 3); // the text of rows 0 to 1
    const text = f.table.copyText();
    f.model.reorderGrown(chain(iota(10UL), iota(1000UL, 1020UL), iota(10UL, 1000UL)).array, 10);
    f.table.paint(f.canvas);
    long row;
    assert(f.table.currentRow(row) && row == 4 && f.table.selectedCount == 3, "the rows picked above it stay");
    assert(f.table.hasTextSelected && f.table.copyText() == text, "the text selected above it stays");

    f.model.reorderGrown(chain(iota(3UL), iota(2000UL, 2005UL), iota(3UL, 1000UL), iota(1000UL, 1020UL)).array, 3);
    f.table.paint(f.canvas);
    assert(f.table.currentRow(row) && row == 4 + 5 && f.table.selectedCount == 1, "touched: the current row alone");
    assert(!f.table.hasTextSelected);
}

@("Table: a row that left under the window: only a table that follows its end moves")
unittest
{
    import std.array : array;
    import std.range : iota;

    foreach (follows; [false, true])
    {
        auto f = make(1000);
        f.table.followEnd(true);
        f.table.paint(f.canvas);
        f.table.selectRow(2, Pick.replace);
        f.table.selectRow(4, Pick.extend);
        if (follows)
            f.table.setFollowingEnd(true);
        else
            f.table.scrollTo(100);
        f.table.paint(f.canvas);
        const before = f.table.position;
        f.model.moveRow(iota(999UL).array, false, 999);
        f.table.paint(f.canvas);
        long row;
        assert(f.table.currentRow(row) && row == 4 && f.table.selectedCount == 3);
        assert(f.table.isFollowingEnd == follows && (f.table.position == before) == !follows);
        assert(!follows || f.table._viewport.endInView, "the last row left is in view");
    }
}

@("Table: a row that came or left above the window leaves it on the rows it showed; at the top of the list the window stays at the top")
unittest
{
    import std.array : array;
    import std.range : chain, iota, only;

    auto f = make(1000);
    f.table.scrollTo(100);
    f.table.paint(f.canvas);
    f.table.scrollBy(6); // the first row on the screen is cut
    f.table.paint(f.canvas);
    const at = f.table.position;
    assert(at == ViewState(100, 6));
    f.model.moveRow(chain(iota(50UL), iota(51UL, 1000UL)).array, false, 50);
    f.table.paint(f.canvas);
    assert(f.table.position == ViewState(99, 6), "a row above it left");
    f.model.moveRow(iota(1000UL).array, true, 50);
    f.table.paint(f.canvas);
    assert(f.table.position == at, "and came back");
    f.model.moveRow(chain(iota(100UL), only(2000UL), iota(100UL, 1000UL)).array, true, 100);
    f.table.paint(f.canvas);
    assert(f.table.position == ViewState(101, 6), "right above the first one");
    f.model.moveRow(chain(iota(100UL), only(2000UL), iota(101UL, 1000UL)).array, false, 101);
    f.table.paint(f.canvas);
    assert(f.table.position == ViewState(101, 0), "the first one itself: the next one is whole");

    f.table.scrollTo(0);
    f.table.paint(f.canvas);
    f.model.moveRow(chain(only(3000UL), iota(100UL), only(2000UL), iota(101UL, 1000UL)).array, true, 0);
    f.table.paint(f.canvas);
    assert(f.table.position == ViewState(0, 0), "the top of the list");
}

@("Table: a row that came or left moves the current row, which is the same row, though the model answers by a later order already")
unittest
{
    import std.array : array;
    import std.range : chain, iota;

    auto f = make(1000);
    f.table.paint(f.canvas);
    f.table.selectRow(300, Pick.replace);
    // 50 left, and 5 rows were merged at 200 in the same round: told one after the other, the model is of after both
    auto numbers = chain(iota(50UL), iota(51UL, 200UL), iota(2000UL, 2005UL), iota(200UL, 1000UL)).array;
    f.model.moveRow(numbers, false, 50);
    f.model.reorderGrown(numbers, 199);
    f.table.paint(f.canvas);
    long row;
    assert(f.table.currentRow(row) && f.model.order[cast(size_t) row] == 300, "the row that was current");
}

@("Table: the keys go on from the end of the rows picked when the current row left")
unittest
{
    import std.array : array;
    import std.range : chain, iota;

    foreach (upwards; [false, true])
    {
        auto f = make(1000);
        f.table.paint(f.canvas);
        f.table.selectRow(upwards ? 14 : 10, Pick.replace);
        f.table.selectRow(upwards ? 10 : 14, Pick.extend);
        const gone = upwards ? 10 : 14;
        f.model.moveRow(chain(iota(cast(ulong) gone), iota(gone + 1UL, 1000UL)).array, false, gone);
        f.table.paint(f.canvas);
        assert(f.table.selectedRanges == [RowRange(10, 13)]);
        f.table.key(upwards ? Key.up : Key.down, Pick.extend);
        assert(f.table.selectedRanges == [upwards ? RowRange(9, 13) : RowRange(10, 14)]);
    }
}

@("Table: a row that left takes itself alone from the rows picked, one that came is not picked; the current row is the same row or none")
unittest
{
    import std.algorithm.iteration : filter;
    import std.array : array;
    import std.range : chain, iota, only;

    foreach (upwards; [false, true]) // the current row is the last picked, or the first
    {
        auto f = make(100);
        f.table.paint(f.canvas);
        f.table.selectRow(upwards ? 99 : 50, Pick.replace);
        f.table.selectRow(upwards ? 50 : 99, Pick.extend);
        f.table.scrollTo(40);
        f.table.paint(f.canvas);
        const before = f.table.position;
        f.model.moveRow(iota(99UL).array, false, 99);
        f.table.paint(f.canvas);
        long row;
        assert(f.table.selectedRanges == [RowRange(50, 98)] && f.table.position == before);
        assert(upwards ? f.table.currentRow(row) && row == 50 : !f.table.currentRow(row), "the one that left was current");

        // Amid the rows picked (a log sorted by time), with rows appended too
        f.model.moveRow(chain(iota(60UL), iota(61UL, 99UL), iota(200UL, 203UL)).array, false, 60);
        f.table.paint(f.canvas);
        assert(f.table.selectedRanges == [RowRange(50, 97)]);
        f.model.moveRow(chain(iota(55UL), only(300UL), iota(55UL, 60UL), iota(61UL, 99UL), iota(200UL, 203UL)).array, true, 55);
        f.table.paint(f.canvas);
        assert(f.table.selectedRanges == [RowRange(50, 54), RowRange(56, 98)], "the row that came is not picked");
        assert(!upwards || f.table.currentRow(row) && row == 50);
    }
}

@("Table: a row that left or came lets go of the text selected and of a press only from it on")
unittest
{
    import std.array : array;
    import std.range : iota;

    auto f = make(100);
    f.table.paint(f.canvas);
    f.table.selectRow(2, Pick.replace);
    f.table.selectBetween(30, 21 + 3, 60, 21 + 16 + 3); // the text of rows 0 to 1
    const text = f.table.copyText();
    f.model.moveRow(iota(99UL).array, false, 99);
    f.table.paint(f.canvas);
    assert(f.table.hasTextSelected && f.table.copyText() == text, "above the row that left");
    f.model.moveRow([0UL] ~ iota(2UL, 99UL).array, false, 1);
    f.table.paint(f.canvas);
    long row;
    assert(!f.table.hasTextSelected && f.table.currentRow(row) && row == 1 && f.table.selectedCount == 1);

    f.table.mouseDown(30, 21 + 16 * 4 + 3, Pick.replace); // row 4
    assert(f.table._picker.text.pressed);
    f.model.moveRow([0UL] ~ iota(2UL, 98UL).array, false, 97);
    assert(f.table._picker.text.pressed, "a press above goes on");
    f.model.moveRow([0UL] ~ iota(3UL, 98UL).array, false, 1);
    assert(!f.table._picker.text.pressed, "its row is another one: no click of it");
}

@("Table: rows reordered as they grew that touch what is picked keep a scroll under way: the window is not moved")
unittest
{
    import std.array : array;
    import std.range : chain, iota;

    auto f = make(1000);
    f.table.events.needFrame = () {};
    f.table.scrollTo(400);
    f.table.paint(f.canvas);
    f.table.selectRow(30, Pick.replace);
    f.table.wheel(-40, 0); // a step of the wheel: it glides on the frames
    assert(f.table.tick(16));
    f.table.paint(f.canvas);
    const moved = f.table.position;
    f.model.reorderGrown(chain(iota(3UL), iota(2000UL, 2005UL), iota(3UL, 1000UL)).array, 3); // the current row moves
    f.table.paint(f.canvas);
    long row;
    assert(f.table.currentRow(row) && row == 30 + 5, "touched: the current row alone");
    assert(f.table.position == moved && f.table.tick(32), "the glide goes on");
    f.table.paint(f.canvas);
    assert(f.table.position != moved);
}

@("Table: rows reordered, or replaced as they grew, leave a current row that was not picked not picked, and the rows picked above them")
unittest
{
    import std.array : array;
    import std.range : chain, iota, retro;

    auto f = make(1000);
    f.table.paint(f.canvas);
    long row;
    f.table.selectRow(5, Pick.replace);
    f.table.key(Key.escape); // the marker stays, no row is picked
    f.model.reorder(iota(1000UL).retro.array);
    f.table.paint(f.canvas);
    assert(f.table.selectedCount == 0 && !f.table.currentRow(row), "Escape let go of it: a new order does not pick it back");
    f.table.key(Key.up);
    assert(f.table.currentRow(row) && row == 993, "the arrows go on from it, where it went");

    f.model.reorder(iota(1000UL).array);
    f.table.selectRow(2, Pick.replace);
    f.table.selectRow(50, Pick.toggle);
    f.table.selectRow(50, Pick.toggle); // taken out again: current, not picked
    f.model.reorderGrown(chain(iota(20UL), iota(1000UL, 1005UL), iota(20UL, 1000UL)).array, 20);
    f.table.paint(f.canvas);
    assert(f.table.selectedRanges == [RowRange(2, 2)], "the rows picked are above the ones replaced");
    f.table.selectRow(57, Pick.extend);
    assert(f.table.selectedRanges == [RowRange(55, 57)], "the row taken out went to 55: a range starts there");
}

@("Table: a press before the first paint of another list picks a row of it, or none, never a row it has not")
unittest
{
    auto f = make(5000);
    f.table.scrollTo(500);
    f.table.paint(f.canvas);
    f.model.count = 3;
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.mouseDown(30, 21 + 40, Pick.toggle);
    f.table.mouseUp(30, 21 + 40);
    assert(f.table.selectedRanges == [RowRange(2, 2)], "row 2 is at 32 to 48 of the new list");

    auto shorter = make(5000);
    shorter.table.scrollTo(500);
    shorter.table.paint(shorter.canvas);
    shorter.model.count = 3;
    shorter.model.tell(ModelChange(ModelChange.Kind.count, 3, 3)); // the rows after went
    shorter.table.mouseDown(30, 21 + 40, Pick.toggle);
    shorter.table.mouseUp(30, 21 + 40);
    assert(shorter.table.selectedCount == 0 || shorter.table.selectedRanges[$ - 1].last < 3);
}

@("Table: a copy of the text selected the limit of the format cut tells the host too")
unittest
{
    auto model = new NumbersModel(1000);
    auto ports = portsOf(new Painter);
    ports.copyFormat = CopyFormat("\t"w, "\n"w, 20);
    auto table = new Table(model, new ColumnHost(new ColumnLayout), ports);
    table.resize(400, 121);
    table.paint(new RecordingCanvas);
    size_t[2][] told;
    table.events.copyCut = (CopiedRows cut) { told ~= [cut.copied, cut.asked]; };
    table.selectBetween(3, 21 + 3, 60, 21 + 16 * 4 + 3);
    assert(table.hasTextSelected && table.textToCopy().length <= 20 && told.length == 1);
    assert(told[0][0] < told[0][1] && told[0][1] == 5);
}

@("Table: rows reordered of which the current one and the one seen first are not found: at the top, nothing current")
unittest
{
    import std.array : array;
    import std.range : iota;

    auto f = make(1000);
    f.table.scrollTo(100);
    f.table.paint(f.canvas);
    f.table.selectRow(103, Pick.replace);
    f.table.paint(f.canvas);
    f.model.reorder(iota(5000UL, 6000UL).array);
    f.table.paint(f.canvas);
    long row;
    assert(!f.table.currentRow(row) && f.table.position == ViewState(0, 0));
}

@("Table: rows reordered while it follows the end: it goes on following")
unittest
{
    import std.array : array;
    import std.range : iota, retro;

    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.model.reorder(iota(30UL).retro.array);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table._viewport.endInView());
}

@("Table: rows replaced from one on as they grew, a move of the user's before the paint: up from the end it stops the following, else it goes on")
unittest
{
    import std.array : array;
    import std.range : chain, iota;

    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.model.reorderGrown(chain(iota(20UL), iota(30UL, 35UL), iota(20UL, 30UL)).array, 20);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 34, "nobody moved it: the new end in view");

    f.table.scrollBy(-48);
    f.model.reorderGrown(chain(iota(20UL), iota(30UL, 40UL), iota(20UL, 30UL)).array, 20);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.lastVisible.row < 34, "the user went up: it does not snap back");
}

@("Table: rows gone from the top keep the text selected of the rows left; an end gone starts it at the first row left")
unittest
{
    auto f = make(1000);
    f.table.paint(f.canvas);
    f.table.selectBetween(30, 21 + 3, 60, 21 + 16 * 3 + 3); // from row 0 to row 3
    const before = f.table.copyText();
    assert(f.table.hasTextSelected && before.length > 0);
    f.model.dropHead(2);
    f.table.paint(f.canvas);
    assert(f.table.hasTextSelected && f.table.copyText().length > 0 && f.table.copyText() != before, "what is left of it");
    f.model.dropHead(5);
    f.table.paint(f.canvas);
    assert(!f.table.hasTextSelected, "both ends went");
}

@("Table: the same rows read anew (a log opened again) keep following the end; another new list ends it")
unittest
{
    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.model.count = 5;
    f.model.tell(ModelChange(ModelChange.Kind.everything, 0, 0, true));
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd, "the same log: following goes on");
    f.model.append(40);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 44, "the end of the rows that came after");
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd, "another list: following ends");
}

@("Table: rows gone from the top while the end is followed: it is followed on")
unittest
{
    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.model.append(20);
    f.model.dropHead(25);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 24, "the end in view, the mode on");
    f.model.append(5);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 29);
}

@("Table: rows gone from the top: a press on a row left goes on and clicks it, one on a row gone is cancelled")
unittest
{
    auto f = make(1000);
    f.table.scrollTo(10);
    f.table.paint(f.canvas);
    f.table.mouseDown(30, 21 + 16 * 2 + 3); // row 12
    f.model.dropHead(4);
    f.table.paint(f.canvas);
    f.table.mouseUp(30, 21 + 16 * 2 + 3);
    long row;
    assert(f.table.currentRow(row) && row == 8, "the row pressed, as it is numbered now");

    f.table.mouseDown(30, 21 + 3); // row 6, the first one in the window
    f.model.dropHead(7);
    f.table.paint(f.canvas);
    f.table.mouseUp(30, 21 + 3);
    assert(f.table.currentRow(row) && row == 1, "the press was cancelled: the release picked nothing");
}

@("Table: without a current row the arrows start from the rows on screen: down picks the first whole one, up the last whole one")
unittest
{
    long row;
    auto f = make(1000); // rows 16 high under 100 of body
    f.table.paint(f.canvas);
    assert(f.table.key(Key.down) && f.table.currentRow(row) && row == 0, "the top row, whole: it is not passed over");

    foreach (key, expected; [Key.down: 1L, Key.up: 5L])
    {
        auto g = make(1000);
        g.table.scrollToPosition(CellPosition(0, 0, -8, 0)); // row 0 is half gone, rows 1 to 5 are whole, row 6 is cut by the bottom
        g.table.paint(g.canvas);
        assert(g.table.key(key) && g.table.currentRow(row) && row == expected, key == Key.down ? "the first whole row" : "the last whole row");
    }
}

@("Table: a hit right after a resize, before any paint, finds the row by the new size")
unittest
{
    auto f = make(1000);
    f.table.resize(400, 121);
    f.table.paint(f.canvas);
    f.table.resize(400, 301); // the rows are not laid out for it yet
    assert(f.table.selectAt(100, 280, false), "a point only the new height has");
    assert(f.table.copyText().length > 0 && f.table.hasTextSelected());
}

@("Table: a drag past the rows keeps scrolling on frames while the mouse is still, and the selection follows; letting go stops it")
unittest
{
    auto f = make(1000, 400, 121);
    int asked;
    f.table.events.needFrame = () { ++asked; };
    f.table.paint(f.canvas);
    f.table.mouseDown(50, 30);
    f.table.mouseMove(300, 60); // a drag, inside the rows
    assert(asked == 0 && !f.table.tick(0), "no scroll inside the rows");
    f.table.mouseMove(300, 300); // far below the rows
    assert(asked == 1, "one request for frames");
    f.table.mouseMove(300, 310);
    assert(asked == 2, "asked at each move: the host keeps one frame on its way, a frame that never came is asked for again");
    assert(f.table.tick(1000), "the first frame starts the clock");
    f.table.paint(f.canvas);
    const first = f.table.stats.first;
    assert(f.table.tick(1100), "wants the next frame");
    f.table.paint(f.canvas);
    assert(f.table.stats.first > first, "scrolled with the mouse still");
    assert(f.table.hasTextSelected(), "the selection reaches under the mouse");
    f.table.mouseUp(300, 310);
    assert(!f.table.tick(1200), "no frames after the button went up");
    f.table.mouseMove(300, 310);
    assert(!f.table.tick(1300));
}

@("Table: a press cancelled (the focus was lost) ends the scroll of a drag, and a new press starts clean")
unittest
{
    auto f = make(1000, 400, 121);
    int asked;
    f.table.events.needFrame = () { ++asked; };
    f.table.paint(f.canvas);
    f.table.mouseDown(50, 30);
    f.table.mouseMove(300, 60);
    f.table.mouseMove(300, 300);
    assert(f.table.tick(0) && asked >= 1);
    f.table.cancelPress();
    assert(!f.table.tick(16), "no frames after the press was cancelled");
    f.table.mouseMove(300, 310);
    assert(!f.table.tick(32), "and no drag without a press");
}

@("Table: a pan scrolls at once, a fast release coasts on frames and lands where the coast policy says")
unittest
{
    import std.math : isClose;

    auto f = make(1000, 400, 121);
    int asked;
    f.table.events.needFrame = () { ++asked; };
    f.table.paint(f.canvas);
    foreach (i; 1 .. 11)
        f.table.pan(16, i * 16.0); // a row of 16 px a frame: 1000 px a second
    f.table.paint(f.canvas);
    assert(f.table.position.first == 10 && f.table.position.offset == 0, "the pan moved the rows at once");
    double asks = 0;
    f.table.coastPolicy = (double distance) { asks = distance; return 80.0; }; // five rows
    assert(f.table.panEnd(160) && asked == 1, "a fast release coasts and asks for frames");
    assert(asks > 0);
    double t = 160;
    while (f.table.tick(t += 16) && t < 10_000)
        f.table.paint(f.canvas);
    f.table.paint(f.canvas);
    assert(f.table.position.first == 15 && isClose(f.table.position.offset + 1, 1), "landed on the distance of the policy");
    assert(!f.table.tick(t + 16), "and wants no more frames");
}

@("Table: the coast survives its own frames, the wheel takes over from it, a press, a key, a jump, a selection, the scroll bar stop it")
unittest
{
    static void coast(ref Fixture f)
    {
        foreach (i; 1 .. 11)
            f.table.pan(16, i * 16.0);
        assert(f.table.panEnd(160));
        assert(f.table.tick(176) && f.table.tick(192), "its own frames do not stop it");
    }

    auto f = make(1000, 400, 121);
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    coast(f);
    f.table.mouseDown(50, 60);
    f.table.mouseUp(50, 60);
    assert(!f.table.tick(208), "a press");
    coast(f);
    f.table.mouseDown(50, 10); // on the header
    f.table.mouseUp(50, 10);
    assert(!f.table.tick(208), "a press on the header");
    coast(f);
    f.table.key(Key.down);
    assert(!f.table.tick(208), "a key");
    coast(f);
    f.table.paint(f.canvas);
    const down = f.table.position.first;
    f.table.wheel(-100, 200); // a new turn of the wheel, up
    for (double t = 208; f.table.tick(t) && t < 5000; t += 16) {}
    f.table.paint(f.canvas);
    assert(f.table.position.first < down, "the wheel took over from the coast");
    coast(f);
    f.table.key(Key.down);
    coast(f);
    f.table.scrollTo(500);
    assert(!f.table.tick(208), "a jump");
    coast(f);
    f.table.select(700);
    assert(!f.table.tick(208), "a row selected from outside");
    coast(f);
    f.table.queueScroll(20);
    assert(!f.table.tick(208), "a scroll queued");
    coast(f);
    f.table.scrollToPosition(CellPosition(20, 0, 0, 0), double.nan);
    assert(!f.table.tick(208), "the scroll bar");
}

@("Table: a coast lands on its distance in a table lower than a frame's step")
unittest
{
    auto f = make(1000, 400, 41); // 20 of body: a step of a long coast is more than that
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    foreach (i; 1 .. 11)
        f.table.pan(16, i * 16.0);
    f.table.coastPolicy = (double distance) => 1600.0; // a hundred rows
    assert(f.table.panEnd(160));
    for (double t = 176; f.table.tick(t) && t < 10_000; t += 16)
        f.table.paint(f.canvas);
    f.table.paint(f.canvas);
    assert(f.table.position.first == 110, "no step was cut to the screen");
}

@("Table: a pan ends the scroll of a drag past the rows")
unittest
{
    auto f = make(1000, 400, 121);
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    f.table.mouseDown(50, 30);
    f.table.mouseMove(300, 60);
    f.table.mouseMove(300, 300);
    assert(f.table.tick(0));
    f.table.pan(5, 16);
    assert(!f.table.tick(32), "the fingers took over");
}

@("Table: a slow release or a host that gives no frames does not coast")
unittest
{
    import ptable.inertia : leastFlingSpeed;

    auto f = make(1000, 400, 121);
    f.table.paint(f.canvas);
    foreach (i; 1 .. 11)
        f.table.pan(16, i * 16.0);
    assert(!f.table.panEnd(160), "no frames: no coast");

    f.table.events.needFrame = () {};
    const slow = leastFlingSpeed / 2 * 16 / 1000; // the pixels of a move in 16 ms at half the least speed that coasts
    foreach (i; 1 .. 11)
        f.table.pan(slow, 1000 + i * 16.0);
    assert(!f.table.panEnd(1160), "too slow");

}

@("Table: a step of the wheel glides to its pixels on frames; a host without frames moves them at the next paint")
unittest
{
    auto f = make(1000, 400, 121);
    int asked;
    f.table.events.needFrame = () { ++asked; };
    f.table.paint(f.canvas);
    f.table.wheel(32, 1000);
    assert(asked == 1, "frames asked for");
    assert(f.table.tick(1000) && f.table.tick(1016));
    f.table.paint(f.canvas);
    assert(f.table.position.first == 0 && f.table.position.offset > 0, "a share of it at a frame");
    for (double t = 1032; f.table.tick(t) && t < 5000; t += 16) {}
    f.table.paint(f.canvas);
    assert(f.table.position.first == 2 && f.table.position.offset < 1e-9, "all of it in the end");

    auto still = make(1000, 400, 121);
    still.table.paint(still.canvas);
    still.table.wheel(32, 0);
    still.table.paint(still.canvas);
    assert(still.table.position.first == 2, "no frames: at the next paint");
}

@("Table: a row under a margin stands below it; a press in the margin finds no row")
unittest
{
    import ptable.testing : DatedModel;

    static final class Grouping : Painter
    {
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
    }

    auto model = new DatedModel(100, 3);
    auto table = new Table(model, new ColumnHost, portsOf(new Grouping));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    // header 21; row 0 (no margin: its head is in the header) 21..37; rows 1, 2 to 69; row 3: a margin 69..89, the row 89..105
    assert(table.selectAt(50, 30, false), "the first row");
    assert(!table.selectAt(50, 75, false), "the margin of the next day");
    assert(table.selectAt(5, 95, false), "the next day's first row");
}

@("Table.stuckHead: the head over the title of a column that groups, of the rows on top; none elsewhere and with no rows")
unittest
{
    import ptable.testing : DatedModel;

    static final class Grouping : Painter
    {
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
    }

    auto table = new Table(new DatedModel(100, 3), new ColumnHost, portsOf(new Grouping));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    const(wchar)[] head;
    assert(table.stuckHead(0, head) && head == "d0"w);
    assert(!table.stuckHead(1, head), "a column that does not group");
    table.scrollBy(58); // the margin above row 3 is going up: the head under it is still of the day above
    table.paint(new RecordingCanvas);
    assert(table.stuckHead(0, head) && head == "d0"w);
    table.scrollBy(40); // it is gone
    table.paint(new RecordingCanvas);
    assert(table.stuckHead(0, head) && head == "d1"w);

    auto empty = new Table(new DatedModel(0, 3), new ColumnHost, portsOf(new Grouping));
    empty.resize(400, 200);
    assert(!empty.stuckHead(0, head), "no rows");
}

@("Table: a row of a margin that reads as none, the table not told yet, has no head: the paint goes on")
unittest
{
    import ptable.model : ModelListener, RowData;
    import ptable.testing : DatedModel;

    static final class Grouping : Painter
    {
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
    }

    // a `DatedModel` whose first `gone` rows read as none, as the head of a stream's ring does until its trim is told
    static final class Going : TableModel
    {
        DatedModel dated;
        size_t gone;
        this() { dated = new DatedModel(100, 3); }
        size_t itemCount() { return dated.itemCount; }
        TableColumn[] columns() { return dated.columns; }
        bool item(size_t index, ref RowData row, const(bool)[] wanted) { return index >= gone && dated.item(index, row, wanted); }
        bool indexOf(ulong rowId, out size_t index) { return dated.indexOf(rowId, index); }
        size_t subscribe(ModelListener listener) { return dated.subscribe(listener); }
        void unsubscribe(size_t handle) { dated.unsubscribe(handle); }
    }

    auto model = new Going;
    auto table = new Table(model, new ColumnHost, portsOf(new Grouping));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    model.gone = 50;
    table.paint(new RecordingCanvas);
}

@("Table: an empty table with grouped rows shows its header as it is, no head over it")
unittest
{
    import ptable.testing : DatedModel;

    static final class Seen : Painter
    {
        string[] calls;
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus) { if (cell.isHeader) calls ~= "title"; }
        override void paintGroup(Canvas canvas, ref GroupContext group, bool tableHasFocus) { calls ~= "group"; }
    }

    auto painter = new Seen;
    auto table = new Table(new DatedModel(0, 3), new ColumnHost, portsOf(painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    assert(painter.calls == ["title", "title"], "the titles, no head");
}

@("Table: a change of the columns of the model (their order too) lets go of the text selected: its places are of the old cells")
unittest
{
    auto model = new NumbersModel(100);
    auto table = new Table(model, new ColumnHost, portsOf(new Painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    table.selectBetween(4, 21 + 5, 30, 21 + 5);
    assert(table.hasTextSelected);
    model.tell(ModelChange(ModelChange.Kind.columns));
    assert(!table.hasTextSelected, "the columns were told to have changed");
}

@("Table: a cell selected whole is copied in full when the copy asks, as shown when not; a part of it as shown")
unittest
{
    import ptable.testing : DatedModel;

    auto table = new Table(new DatedModel(100, 3), new ColumnHost, portsOf(new Painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    assert(table.selectAt(5, 21 + 5 + 16 * 4, false)); // the time cell of row 4
    assert(table.copyText(true) == "d1 t4" && table.copyText(false) == "t4" && table.copyText() == "t4");
    assert(table.textToCopy() == "d1 t4");
    table.selectBetween(4, 21 + 5 + 16 * 4, 9, 21 + 5 + 16 * 4); // from before "t" to after it (the right half of the glyph)
    assert(table.copyText(true) == "t");
}

@("Table: a drag selects to the text nearest the mouse: over a margin, below and above the rows, outside the columns")
unittest
{
    import ptable.testing : DatedModel;

    static final class Grouping : Painter
    {
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
    }

    auto table = new Table(new DatedModel(100, 3), new ColumnHost, portsOf(new Grouping));
    table.resize(400, 200); // rows 21..200: row 0 21..37, 1, 2 to 69; row 3 a margin 69..89, the row 89..105; ...
    table.paint(new RecordingCanvas);
    table.mouseDown(5, 25); // the time of row 0
    table.mouseMove(5, 75); // down into the margin of row 3
    assert(table.copyText() == "t0\trow 0\nt1\trow 1\nt2\trow 2", "down to the end of the row above the margin");
    table.mouseUp(5, 75);

    table.mouseDown(9, 95); // after the first character of row 3 (the right half of the glyph)
    table.mouseMove(5, 75); // up into its margin
    assert(table.copyText() == "t", "up to the start of the row under the margin");
    table.mouseUp(5, 75);

    table.mouseDown(9, 95); // after the first character of row 3
    table.mouseMove(5, -50); // far above the rows, over the header and past it
    assert(table.copyText() == "t0\trow 0\nt1\trow 1\nt2\trow 2\nt", "up to the first row in sight, from its start");
    table.mouseUp(5, -50);

    table.mouseDown(5, 25);
    table.mouseMove(390, 500); // far below the rows and right of the columns
    assert(table.hasTextSelected() && table.copyText().length > "t0\trow 0\nt1".length, "to the last row in sight");
    table.mouseUp(390, 500);
}

@("Table: while a drag past the rows scrolls them, the selection goes on with the rows coming in, up to the first row")
unittest
{
    import ptable.testing : DatedModel;

    static final class Grouping : Painter
    {
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
    }

    auto table = new Table(new DatedModel(100, 3), new ColumnHost, portsOf(new Grouping));
    table.events.needFrame = () {};
    table.resize(400, 200);
    auto canvas = new RecordingCanvas;
    table.paint(canvas);
    table.mouseDown(5, 25);
    table.mouseMove(5, 260); // below the rows: they scroll
    for (double t = 0; t < 1000; t += 16)
    {
        table.tick(t);
        table.paint(canvas);
    }
    import std.algorithm.searching : canFind;
    const text = table.copyText();
    assert(table.position.first > 10, "scrolled");
    assert(text.canFind("t" ~ (table.position.first + 3).to!string), "the selection reaches the rows that came in");
    table.mouseUp(5, 260);

    // up past the top until the rows stop: the selection reaches the first row of all
    table.mouseDown(5, 120);
    table.mouseMove(5, -60);
    for (double t = 2000; t < 6000; t += 16)
    {
        table.tick(t);
        table.paint(canvas);
    }
    assert(table.position.first == 0 && table.position.offset == 0, "at the top");
    assert(table.copyText().length > 0 && table.copyText()[0 .. 3] == "t0\t", "from the first row of all");
}

@("Table: a long drag up past the rows of many groups paints every frame to the top")
unittest
{
    import ptable.testing : DatedModel;

    static final class Grouping : Painter
    {
        override TableGeometry geometry() { TableGeometry g; g.groupHeight = 20; return g; }
    }

    auto table = new Table(new DatedModel(3000, 3), new ColumnHost, portsOf(new Grouping));
    table.events.needFrame = () {};
    table.resize(400, 300);
    auto canvas = new RecordingCanvas;
    table.scrollTo(2000);
    table.paint(canvas);
    table.mouseDown(5, 150);
    table.mouseMove(5, -200); // far above: the fastest scroll
    for (double t = 0; t < 120_000 && table.tick(t); t += 16)
        table.paint(canvas);
    table.paint(canvas);
    assert(table.position.first == 0 && table.copyText()[0 .. 3] == "t0\t", "at the top, selected from the first row");
}

@("Table: with the margins of its host the columns, the rows and a hit stand between them, and the margins are painted as room")
unittest
{
    class Margined : Painter
    {
        Rect[] rowAreas;
        Rect[] cellAreas;
        Rect[] beside;

        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus) { rowAreas ~= row.area; }
        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus) { if (!cell.isHeader) cellAreas ~= cell.area; }
        override void paintEmpty(Canvas canvas, Rect area, EmptyZone zone) { if (zone == EmptyZone.marginLeft || zone == EmptyZone.marginRight) beside ~= area; }
    }

    auto painter = new Margined;
    auto host = new ColumnHost;
    host.setMargins(SideMargins(20, 10));
    auto table = new Table(new NumbersModel(100), host, portsOf(painter));
    table.resize(400, 121);
    table.paint(new RecordingCanvas);
    assert(painter.rowAreas[0].x == 20 && painter.rowAreas[0].w == 370, "a row spans the block between the margins");
    assert(painter.cellAreas[0].x == 20, "the first column starts at the margin");
    assert(painter.beside == [Rect(0, 21, 20, 100), Rect(390, 21, 10, 100)], "the margins are painted as room");
    assert(table.rowsArea() == Rect(20, 21, 370, 100));
    // a press in the left margin is left of the columns: the first column, the first character
    assert(table.selectAt(3, 30, false), "a hit in the margin finds the row");
    assert(table.hasTextSelected());
}

@("Table: the tables of one host stand between its margins left and right, and a change of them moves both")
unittest
{
    auto host = new ColumnHost;
    auto main = new Table(new NumbersModel(100), host, portsOf(new Painter));
    auto search = new Table(new NumbersModel(3), host, portsOf(new Painter));
    main.resize(400, 121);
    search.resize(400, 121);
    auto canvas = new RecordingCanvas;
    main.paint(canvas);
    search.paint(canvas);
    assert(main.rowsArea() == Rect(0, 21, 400, 100) && search.rowsArea() == Rect(0, 21, 400, 100), "no margins by default");
    host.setMargins(SideMargins(20, 10));
    main.paint(canvas);
    search.paint(canvas);
    assert(main.rowsArea() == Rect(20, 21, 370, 100) && search.rowsArea() == Rect(20, 21, 370, 100), "both between the new margins");
    Rect cell;
    assert(main.cellRect(0, 0, cell) && cell.x == 20 && search.cellRect(0, 0, cell) && cell.x == 20, "the columns of both start at the margin");
    size_t rooms;
    host.subscribe((const LayoutChange change) { if (change.kind == LayoutChange.Kind.room) ++rooms; });
    host.setMargins(SideMargins(0, 0));
    assert(host.width == 400, "narrower margins: the room of the columns is known at once, before a table lays out again");
    main.paint(canvas);
    search.paint(canvas);
    assert(rooms == 1, "told once: the room of the tables themselves did not change");
    assert(main.rowsArea() == Rect(0, 21, 400, 100) && search.rowsArea() == Rect(0, 21, 400, 100));
}

@("Table: margins wider and higher than the table: the one above gives way to the first row, the ones at the sides leave the columns no room")
unittest
{
    class Spaced : Painter
    {
        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.marginTop = 300;
            return g;
        }
    }

    auto tall = new Table(new NumbersModel(100), new ColumnHost, portsOf(new Spaced));
    tall.resize(400, 121);
    auto canvas = new RecordingCanvas;
    tall.paint(canvas);
    assert(tall.rowsArea().h == 100 && tall.partlyVisibleRows == [0, 1], "the margin gives way: the first row at the bottom of the window");
    Rect cell;
    assert(tall.cellRect(0, 0, cell) && cell.bottom == 121);
    assert(!tall.selectAt(50, 60, false), "no row to hit in the margin");
    tall.scrollBy(50);
    tall.scrollToEnd();
    tall.paint(canvas);

    auto host = new ColumnHost;
    host.setMargins(SideMargins(300, 300));
    auto wide = new Table(new NumbersModel(100), host, portsOf(new Painter));
    wide.resize(400, 121);
    wide.paint(canvas);
    assert(wide.rowsArea().w == 0 && host.width == 0, "the columns have no room");
    wide.scrollXBy(50);
    wide.paint(canvas);
    wide.selectAt(50, 30, false);
}

@("Table: the margins above and under the rows are scrolled with them: the window keeps the body's height, the end stands over the bottom one")
unittest
{
    class Spaced : Painter
    {
        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.marginTop = 4;
            g.marginBottom = 10;
            return g;
        }
    }

    auto table = new Table(new NumbersModel(100), new ColumnHost, portsOf(new Spaced));
    table.resize(400, 121); // the rows 21 .. 121: 100 high, rows of 16
    auto canvas = new RecordingCanvas;
    table.paint(canvas);
    assert(table.rowsArea() == Rect(0, 21, 400, 100), "the margins take no room of the window");
    Rect cell;
    assert(table.cellRect(0, 0, cell) && cell.y == 25, "at the start the first row under the top margin");
    table.scrollBy(4);
    table.paint(canvas);
    assert(table.cellRect(0, 0, cell) && cell.y == 21, "the margin scrolls away with the rows");
    table.scrollToEnd();
    table.paint(canvas);
    assert(table.cellRect(99, 0, cell) && cell.bottom == 111, "the last row ends where the bottom margin begins");
    table.scrollBy(50);
    table.paint(canvas);
    assert(table.cellRect(99, 0, cell) && cell.bottom == 111, "and no further");
    table.scrollBy(-5);
    table.paint(canvas);
    assert(table.cellRect(99, 0, cell) && cell.bottom == 116, "a scroll back moves the margin out first");
}

@("Table: the host is told the current row: at once for a click and a selection asked for, delayed for a drag over rows and for the keys")
unittest
{
    auto f = make(100, 400, 301);
    struct Told { size_t item; bool delayed; }
    Told[] told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { told ~= Told(item, delayed); };
    f.table.paint(f.canvas);
    const y = (size_t row) => 21.0 + 16 * row + 3;
    f.table.mouseDown(30, y(2));
    f.table.mouseUp(30, y(2));
    assert(told == [Told(2, false)], "a click follows at once");
    told = null;
    f.table.key(Key.down);
    assert(told == [Told(3, true)], "a step of the keys: the host waits for the row to rest");
    told = null;
    f.table.select(9);
    assert(told == [Told(9, false)], "a selection asked for");
    told = null;
    f.table.mouseDown(30, y(4), Pick.toggle);
    f.table.mouseMove(30, y(6));
    assert(told == [Told(4, false), Told(6, true)], "a press with a mode picks at once, the drag from it is delayed");
}

@("Table.pickRow: picks the row alone, tells nobody and scrolls nothing; the row the other table follows is the current one")
unittest
{
    auto f = make(100, 400, 121);
    size_t told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { ++told; };
    f.table.paint(f.canvas);
    long row;
    assert(!f.table.currentRow(row), "nothing picked: no current row");
    f.table.pickRow(50);
    f.table.paint(f.canvas);
    assert(told == 0 && f.table.isSelected(50) && f.table.selectedCount == 1, "picked quietly");
    assert(f.table.firstVisible.row == 0, "and not shown: the place is where it was");
    assert(f.table.currentRow(row) && row == 50);
    f.table.pickRow(51);
    assert(!f.table.isSelected(50) && f.table.isSelected(51) && told == 0, "alone: the other is let go");
    f.table.mouseDown(30, 21 + 3, Pick.toggle); // Cmd+click takes the current row out of the picked ones
    f.table.mouseUp(30, 21 + 3);
    f.table.pickRow(1_000_000);
    assert(!f.table.isSelected(1_000_000) && f.table.selectedCount > 0, "a row that is not there is not picked");
}

@("Table.pickRanges: picks the rows of ranges in any order alone, quietly, joined; the first row current; past the end none")
unittest
{
    import ptable.rowranges : RowRange;

    auto f = make(100, 400, 121);
    size_t told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { ++told; };
    f.table.paint(f.canvas);
    f.table.pickRow(3);
    assert(f.table.pickRanges([RowRange(40, 41), RowRange(10, 12), RowRange(13, 13), RowRange(98, 1_000),
        RowRange(500, 600)]));
    assert(told == 0 && f.table.selectedRanges == [RowRange(10, 13), RowRange(40, 41), RowRange(98, 99)],
        "sorted, touching ones joined, cut at the last row");
    long row;
    assert(f.table.currentRow(row) && row == 10, "the first row is the current one");
    assert(!f.table.pickRanges([RowRange(500, 600)]));
    assert(f.table.selectedCount == 8, "none there: nothing changes");
}

@("Table.reveal: a row below the window comes in with the margin under it, one above with the margin over it; a row in view stays; with no time of the host a far one jumps there")
unittest
{
    auto f = make(1000, 100, 121); // the window is 100 high, the rows 16
    f.table.revealMargin = 24;
    f.table.paint(f.canvas);
    f.table.reveal(2);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(0, 0, 0, 0), "in view: nothing moves");
    f.table.reveal(8); // 128: below the window
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(4, 0, -4, 0), "row 8 at 60: 100 - 24 - 16, with 24 under it");
    f.table.reveal(2); // above the window
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(0, 0, -8, 0), "row 2 at 24, the margin over it (the first rows are 8 above)");
    f.table.reveal(500);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(496, 0, -4, 0), "far off below: the same place, by a jump");
    f.table.reveal(10);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(8, 0, -8, 0), "far off above: row 10 at 24");
}

@("Table.reveal: with the time of the host a far row jumps to the approach's lead of windows from its place, on the side it comes from, and glides the rest")
unittest
{
    import std.math : abs;

    auto f = make(1000, 100, 121); // the window is 100 high, the rows 16
    f.table.revealMargin = 24;
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    const lead = Table.approach.lead * f.table.rowsArea.h;
    const landsBelow = f.table.rowsArea.h - f.table.revealMargin - f.table.rowHeight(0); // where a row from below lands, the margin under it
    double now = 1000;
    f.table.reveal(500, now);
    f.table.paint(f.canvas);
    assert(abs(topByHeights(f.table, 500) - (landsBelow + lead)) < 1e-4, "row 500 starts the lead under its place");
    while (f.table.tick(now += 16)) {}
    f.table.paint(f.canvas);
    assert(near(f.table.firstVisible, CellPosition(496, 0, -4, 0)), "landed: row 500 at 60, the margin under it");
    f.table.reveal(10, now += 16);
    f.table.paint(f.canvas);
    assert(abs(topByHeights(f.table, 10) - (f.table.revealMargin - lead)) < 1e-4, "row 10 starts the lead over its place, the margin over it");
    while (f.table.tick(now += 16)) {}
    f.table.paint(f.canvas);
    assert(near(f.table.firstVisible, CellPosition(8, 0, -8, 0)), "landed: row 10 at 24, the margin over it");
}

@("Table.reveal: a glide to a far row is not taken for a stale step of the wheel after a touch of the trackpad")
unittest
{
    auto f = make(1000, 100, 121);
    f.table.revealMargin = 24;
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    f.table.wheel(30, 0); // a spin of the wheel begins ...
    f.table.pan(0, 100); // ... the fingers touch the trackpad ...
    f.table.panEnd(110);
    f.table.reveal(500, 250); // ... and a jump comes within the quiet time of the spin
    double now = 250;
    while (f.table.tick(now += 16)) {}
    f.table.paint(f.canvas);
    assert(f.table.partlyVisibleRows[0] <= 500 && f.table.partlyVisibleRows[1] > 500, "row 500 is in view");
}

@("Table.reveal: with the time of the host the last row, far off, lands where it stands without the time (the end of the rows)")
unittest
{
    auto glides = make(1000, 100, 121), jumps = make(1000, 100, 121);
    foreach (f; [glides, jumps])
    {
        f.table.revealMargin = 24;
        f.table.paint(f.canvas);
    }
    glides.table.events.needFrame = () {};
    double now = 1000;
    glides.table.reveal(999, now);
    while (glides.table.tick(now += 16)) {}
    glides.table.paint(glides.canvas);
    jumps.table.reveal(999);
    jumps.table.paint(jumps.canvas);
    assert(near(glides.table.firstVisible, jumps.table.firstVisible) && glides.table.partlyVisibleRows[1] == 1000);
    glides.table.reveal(0, now += 16);
    while (glides.table.tick(now += 16)) {}
    glides.table.paint(glides.canvas);
    assert(near(glides.table.firstVisible, CellPosition(0, 0, 0, 0)), "and the first one from the end");
}

@("Table.reveal: a row that does not fit the window with its margin is brought to the top; with no margin set it comes to the edge it came from")
unittest
{
    auto f = make(100, 100, 41); // the window is 20 high: a row of 16 and a margin of 24 do not fit
    f.table.revealMargin = 24;
    f.table.paint(f.canvas);
    f.table.reveal(5);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(5, 0, 0, 0));
    auto g = make(1000, 100, 121);
    g.table.paint(g.canvas);
    g.table.reveal(8); // no margin: the bottom of the row at the bottom of the window
    g.table.paint(g.canvas);
    assert(g.table.firstVisible == CellPosition(2, 0, -12, 0), "row 8 ends at 100: 84 + 16");
}

@("Table: a click on a row taller than the window that covers it does not scroll it, twice or more; one cut at an edge is brought to cover it")
unittest
{
    auto f = make(10, 100, 31); // the rows have 10 of the window and are 16 high
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(2, 0, -3, 0), double.nan); // row 2 covers the window: 3 above it, 3 below
    f.table.paint(f.canvas);
    const y = 21.0 + 5;
    foreach (i; 0 .. 3)
    {
        f.table.mouseDown(30, y);
        f.table.mouseUp(30, y);
        f.table.paint(f.canvas);
        assert(f.table.isSelected(2) && f.table.firstVisible == CellPosition(2, 0, -3, 0), "the same place after every click");
    }
    f.table.scrollToPosition(CellPosition(2, 0, 4, 0), double.nan); // it starts 4 under the top, ends 6 below the bottom
    f.table.paint(f.canvas);
    f.table.mouseDown(30, 21.0 + 6);
    f.table.mouseUp(30, 21.0 + 6);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(2, 0, 0, 0), "cut at the bottom: its top comes to the top of the window");
    f.table.scrollToPosition(CellPosition(2, 0, -12, 0), double.nan); // 12 of it are above: the last 4 are in the window (10 high), at the top
    f.table.paint(f.canvas);
    f.table.mouseDown(30, 21.0 + 2);
    f.table.mouseUp(30, 21.0 + 2);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(2, 0, -6, 0), "cut at the top: it does not fit, its bottom comes to the bottom of the window");
}

@("Table: with the time of the host a click on a row cut at an edge brings it in by a glide on the frames")
unittest
{
    auto f = make(10, 100, 31); // the rows have 10 of the window and are 16 high
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(2, 0, 4, 0), double.nan); // it starts 4 under the top, ends 6 below the bottom
    f.table.paint(f.canvas);
    double now = 1000;
    f.table.mouseDown(30, 21.0 + 6);
    f.table.mouseUp(30, 21.0 + 6, now);
    f.table.paint(f.canvas);
    assert(f.table.isSelected(2) && f.table.firstVisible == CellPosition(1, 0, -12, 0), "picked now, the rows not moved yet: row 2 still 4 under the top");
    while (f.table.tick(now += 16)) {}
    f.table.paint(f.canvas);
    assert(near(f.table.firstVisible, CellPosition(2, 0, 0, 0)), "landed: its top at the top of the window");
}

@("Table: a press while a clicked row glides in lands it at once: the second click of a double one finds the rows still")
unittest
{
    auto f = make(10, 100, 31); // the rows have 10 of the window and are 16 high
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(2, 0, 4, 0), double.nan); // it starts 4 under the top, ends 6 below the bottom
    f.table.paint(f.canvas);
    double now = 1000;
    f.table.mouseDown(30, 21.0 + 6);
    f.table.mouseUp(30, 21.0 + 6, now);
    f.table.tick(now += 16); // a part of the way
    f.table.mouseDown(30, 21.0 + 6);
    f.table.paint(f.canvas);
    assert(near(f.table.firstVisible, CellPosition(2, 0, 0, 0)) && !f.table.tick(now += 16), "landed at the press, nothing left to glide");
    f.table.mouseUp(30, 21.0 + 6, now);
}

@("Table: a press while the rows glide to a far row stops them where they are: what is pressed is what was seen")
unittest
{
    auto f = make(1000, 100, 121);
    f.table.revealMargin = 24;
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    double now = 1000;
    f.table.reveal(500, now);
    f.table.tick(now += 16);
    f.table.paint(f.canvas);
    const seen = f.table.firstVisible;
    f.table.mouseDown(30, 21.0 + 3);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == seen && !f.table.tick(now += 16), "stopped at the press");
    f.table.mouseUp(30, 21.0 + 3);
}

@("Table: a glide to the end or the start of the rows aims where the row can stand: no frame is asked once the rows stop")
unittest
{
    auto f = make(1000, 100, 121);
    f.table.revealMargin = 24; // the last row with 24 under it, the first with 24 over it: neither can be
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    double now = 1000;
    size_t idle(size_t row)
    {
        f.table.reveal(row, now += 16);
        f.table.paint(f.canvas);
        auto last = f.table.firstVisible;
        size_t frames;
        while (f.table.tick(now += 16))
        {
            f.table.paint(f.canvas);
            if (f.table.firstVisible == last)
                ++frames;
            last = f.table.firstVisible;
        }
        return frames;
    }

    assert(idle(999) == 0 && f.table.partlyVisibleRows[1] == 1000, "the end");
    assert(idle(0) == 0 && f.table.firstVisible == CellPosition(0, 0, 0, 0), "the start");
}

@("Table: a click on a row picks it alone, a click on a picked one too (lets go of nothing), one on another row picks only that")
unittest
{
    auto f = make(1000, 400, 300);
    f.table.paint(f.canvas);
    ulong[] told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { told ~= id; };
    const y = (size_t row) => 21.0 + 16 * row + 3;
    f.table.mouseDown(30, y(2));
    f.table.mouseUp(30, y(2));
    assert(f.table.isSelected(2) && f.table.selectedCount == 1 && told == [2]);
    f.table.mouseDown(30, y(2));
    f.table.mouseUp(30, y(2));
    assert(f.table.isSelected(2) && f.table.selectedCount == 1, "a second click does not let go (for now)");
    f.table.mouseDown(30, y(3), Pick.replace);
    f.table.mouseUp(30, y(3));
    f.table.mouseDown(30, y(1), Pick.toggle);
    f.table.mouseUp(30, y(1));
    assert(f.table.selectedRanges == [RowRange(1, 1), RowRange(3, 3)]);
    f.table.mouseDown(30, y(3));
    f.table.mouseUp(30, y(3));
    assert(f.table.selectedRanges == [RowRange(3, 3)], "a click on a row among many picks only it");
    f.table.mouseDown(30, y(5));
    f.table.mouseUp(30, y(5));
    assert(f.table.selectedRanges == [RowRange(5, 5)]);
}

@("Table: Shift extends from the anchor, Shift and Cmd add the range to the rows, Cmd toggles a row")
unittest
{
    auto f = make(1000, 400, 300);
    f.table.paint(f.canvas);
    const y = (size_t row) => 21.0 + 16 * row + 3;
    f.table.mouseDown(30, y(1));
    f.table.mouseUp(30, y(1));
    f.table.mouseDown(30, y(4), Pick.extend);
    f.table.mouseUp(30, y(4));
    assert(f.table.selectedRanges == [RowRange(1, 4)] && f.table.selected == 4);
    f.table.mouseDown(30, y(6), Pick.toggle);
    f.table.mouseUp(30, y(6));
    f.table.mouseDown(30, y(7), Pick.extendAdd);
    f.table.mouseUp(30, y(7));
    assert(f.table.selectedRanges == [RowRange(1, 4), RowRange(6, 7)]);
    f.table.mouseDown(30, y(2), Pick.toggle);
    f.table.mouseUp(30, y(2));
    assert(f.table.selectedRanges == [RowRange(1, 1), RowRange(3, 4), RowRange(6, 7)] && !f.table.isSelected(2));
}

@("Table: a drag with Shift picks the rows between the press and the mouse, with Cmd over the rows picked before")
unittest
{
    auto f = make(1000, 400, 300);
    f.table.paint(f.canvas);
    const y = (size_t row) => 21.0 + 16 * row + 3;
    f.table.mouseDown(30, y(0));
    f.table.mouseUp(30, y(0));
    f.table.mouseDown(30, y(3), Pick.toggle);
    f.table.mouseMove(30, y(4));
    f.table.mouseMove(30, y(5));
    assert(f.table.selectedRanges == [RowRange(0, 0), RowRange(3, 5)], "the text is not selected: rows are");
    assert(!f.table.hasTextSelected);
    f.table.mouseMove(30, y(2));
    assert(f.table.selectedRanges == [RowRange(0, 0), RowRange(2, 3)], "back over the rows picked before the drag");
    f.table.mouseUp(30, y(2));
    f.table.mouseDown(30, y(5), Pick.replace);
    f.table.mouseUp(30, y(5));
    f.table.mouseDown(30, y(6), Pick.extend);
    f.table.mouseMove(30, y(8));
    f.table.mouseUp(30, y(8));
    assert(f.table.selectedRanges == [RowRange(5, 8)], "Shift: from the anchor, no rows kept");
}

@("Table: Shift and the keys extend the rows from the anchor, a key at the edge of the log tells nothing")
unittest
{
    auto f = make(10);
    f.table.paint(f.canvas);
    size_t told;
    f.table.events.rowSelected = (size_t item, ulong id, bool delayed) { ++told; };
    f.table.select(3);
    assert(told == 1);
    f.table.key(Key.down, Pick.extend);
    f.table.key(Key.down, Pick.extend);
    assert(f.table.selectedRanges == [RowRange(3, 5)] && f.table.selected == 5 && told == 3);
    f.table.key(Key.up, Pick.extend);
    assert(f.table.selectedRanges == [RowRange(3, 4)]);
    f.table.key(Key.down);
    assert(f.table.selectedRanges == [RowRange(5, 5)], "a plain key: only the row");
    f.table.key(Key.end);
    f.table.key(Key.end);
    assert(f.table.selected == 9 && told == 6 - 1 + 1 - 1 + 1, "the second End at the end of the log tells nothing");
}

@("Table: Shift and the arrows past the bottom of the window scroll by the row, and the way back shrinks the rows picked")
unittest
{
    auto f = make(100, 400, 121); // 100 of rows: 6 and a bit
    f.table.paint(f.canvas);
    f.table.select(3);
    foreach (i; 0 .. 8)
    {
        f.table.key(Key.down, Pick.extend);
        f.table.paint(f.canvas);
    }
    assert(f.table.selectedRanges == [RowRange(3, 11)] && f.table.selected == 11);
    assert(f.table.position.first == 6 || f.table.position.first == 5, "by the row, not by the page: the row 11 is at the bottom");
    foreach (i; 0 .. 5)
    {
        f.table.key(Key.up, Pick.extend);
        f.table.paint(f.canvas);
    }
    assert(f.table.selectedRanges == [RowRange(3, 6)] && f.table.selected == 6, "the rows are those between the anchor and the row");
    foreach (i; 0 .. 6)
    {
        f.table.key(Key.up, Pick.extend);
        f.table.paint(f.canvas);
    }
    assert(f.table.selectedRanges == [RowRange(0, 3)], "past the anchor the other way");
}

@("Table: a row picked by a key just past the window glides into view on the frames of the host, the rows picked are as at once")
unittest
{
    auto f = make(100, 400, 121);
    int asked;
    f.table.events.needFrame = () { ++asked; };
    f.table.paint(f.canvas);
    f.table.select(5);
    assert(f.table.position.first == 0);
    f.table.key(Key.down, Pick.extend, 1000);
    f.table.key(Key.down, Pick.extend, 1010);
    f.table.paint(f.canvas);
    assert(f.table.selectedRanges == [RowRange(5, 7)] && asked > 0, "picked now, the rows glide");
    const before = f.table.position;
    for (double t = 1016; f.table.tick(t) && t < 5000; t += 16) {}
    f.table.paint(f.canvas);
    assert(f.table.position.first >= before.first && f.table.position.first > 0, "and arrive: the row is at the bottom");
    const last = f.table.stats.first + f.table.stats.rowsOnScreen - 1;
    assert(last >= 7, "row 7 is shown");
}

@("Table: a key that picks a hidden row shows at once as much of it as the approach peeks, at most half of it, and the rows glide the rest")
unittest
{
    import std.math : abs;

    auto glides = make(1000, 100, 121), jumps = make(1000, 100, 121); // the window is 100 high, the rows 16
    foreach (f; [glides, jumps])
    {
        f.table.revealMargin = 24;
        f.table.paint(f.canvas);
        f.table.scrollToPosition(CellPosition(0, 0, -12, 0), double.nan); // row 6 ends at the bottom, row 7 just under it
        f.table.paint(f.canvas);
        f.table.select(6);
    }
    glides.table.events.needFrame = () {};
    const window = glides.table.rowsArea.h, row = glides.table.rowHeight(0);
    const shown = min(Table.approach.peek, row / 2);
    double now = 1000;
    glides.table.key(Key.down, Pick.replace, now);
    glides.table.paint(glides.canvas);
    assert(abs(topByHeights(glides.table, 7) - (window - shown)) < 1e-4, "row 7 peeks in at the bottom at once");
    while (glides.table.tick(now += 16)) {}
    glides.table.paint(glides.canvas);
    jumps.table.key(Key.down);
    jumps.table.paint(jumps.canvas);
    assert(near(glides.table.firstVisible, jumps.table.firstVisible) && near(jumps.table.firstVisible, CellPosition(3, 0, -4, 0)),
        "landed where a key with no time puts it: row 7 at 60, the margin under it");

    auto up = make(1000, 100, 121);
    up.table.revealMargin = 24;
    up.table.events.needFrame = () {};
    up.table.paint(up.canvas);
    up.table.scrollToPosition(CellPosition(10, 0, 0, 0), double.nan); // row 9 ends at the top
    up.table.paint(up.canvas);
    up.table.select(10);
    up.table.key(Key.up, Pick.replace, now += 16);
    up.table.paint(up.canvas);
    assert(abs(topByHeights(up.table, 9) - (shown - row)) < 1e-4, "row 9 peeks in at the top at once, by as much");
    while (up.table.tick(now += 16)) {}
    up.table.paint(up.canvas);
    assert(near(up.table.firstVisible, CellPosition(7, 0, -8, 0)), "landed: row 9 at 24, the margin over it");
}

@("Table: a key that picks a hidden tall row shows as much of it as the approach peeks at once, not half of it")
unittest
{
    import std.math : abs;

    enum peek = Table.approach.peek;
    enum row = 16.0, line = 4 * peek; // a line so high above a row that the peek is far less than half of the row
    enum window = 2 * row + line; // rows 0 and 1, row 2 just under them
    class Tall : Painter // rows of 16 and the line above each but the first
    {
        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.rowBorder = line;
            return g;
        }
    }

    auto table = new Table(new NumbersModel(100), new ColumnHost(new ColumnLayout), portsOf(new Tall));
    table.resize(400, TableGeometry.init.headerHeight + window);
    table.events.needFrame = () {};
    auto canvas = new RecordingCanvas;
    table.paint(canvas);
    table.select(1);
    table.key(Key.down, Pick.replace, 1000);
    table.paint(canvas);
    assert(abs(topByHeights(table, 2) - (window - peek)) < 1e-4, "row 2 peeks in by the peek at once");
}

@("Table: the row the keys move from is painted as focused, picked or not, and only that one")
unittest
{
    static final class Marks : Painter
    {
        size_t[] focused;
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus)
        {
            if (row.state.focused)
                focused ~= row.index;
        }
    }

    auto marks = new Marks;
    auto table = new Table(new NumbersModel(100), new ColumnHost, portsOf(marks));
    table.resize(400, 121);
    table.paint(new RecordingCanvas);
    assert(marks.focused.length == 0, "no row is current yet");
    table.select(2);
    table.key(Key.down, Pick.extend);
    marks.focused = null;
    table.paint(new RecordingCanvas);
    assert(marks.focused == [3], "the row of the last pick, not the whole range");
    table.clearRows();
    marks.focused = null;
    table.paint(new RecordingCanvas);
    assert(marks.focused == [3], "still where the keys are, with no row picked");
}

@("Table: the keys move from the row with the marker, picked or not")
unittest
{
    auto f = make(100, 400, 300);
    f.table.paint(f.canvas);
    f.table.select(10);
    f.table.clearRows();
    f.table.key(Key.down);
    assert(f.table.selected == 11, "from the row 10 that was current, not from the top of the window");
    f.table.select(5);
    f.table.mouseDown(30, 21 + 16 * 5 + 3, Pick.toggle);
    f.table.mouseUp(30, 21 + 16 * 5 + 3);
    assert(!f.table.isSelected(5));
    f.table.key(Key.up);
    assert(f.table.selected == 4, "a row taken away by Cmd stays where the keys are");
}

@("Table: the columns wider than the room scroll sideways, not past their ends, and the host is told in pixels")
unittest
{
    auto f = make(100, 100, 121); // 100 wide: the columns need more
    f.layout.setWidth("n", 70);
    f.layout.setWidth("text", 150); // 70 + 150 = 220 wide
    ScrollMetrics told;
    size_t tells;
    f.table.events.scrolledX = (ScrollMetrics m) { told = m; ++tells; };
    f.table.paint(f.canvas);
    assert(told == ScrollMetrics(0, 100.0 / 220) && tells == 1, "100 of 220 in view");
    f.table.scrollXBy(30);
    f.table.paint(f.canvas);
    assert(told.fraction == 30.0 / 120 && tells == 2, "30 of the 120 they can scroll");
    f.table.scrollXBy(500);
    f.table.paint(f.canvas);
    assert(told.fraction == 1, "not past the end: 220 - 100");
    f.table.scrollToFractionX(0.5);
    f.table.paint(f.canvas);
    assert(f.layout.scrollX == 60 && told.fraction == 0.5, "a bar at the middle");
    f.table.scrollXBy(-1000);
    f.table.paint(f.canvas);
    assert(told.fraction == 0);
    f.table.paint(f.canvas);
    assert(tells == 5, "nothing changed: not told again");
}

version (unittest)
{
    // the same place, give or take what a glide leaves of a pixel
    private bool near(CellPosition a, CellPosition b)
    {
        import std.math : abs;

        return a.row == b.row && a.column == b.column && abs(a.dy - b.dy) < 1e-4 && abs(a.dx - b.dx) < 1e-4;
    }

    // where the top of the row `row` stands from the top of the window, by the first row in sight and the heights between; the table is to
    // be painted first: `firstVisible` is as the last paint left it
    private double topByHeights(Table table, size_t row)
    {
        const first = table.firstVisible;
        double top = first.dy;
        foreach (i; first.row .. row)
            top += table.rowHeight(i);
        foreach (i; row .. first.row)
            top -= table.rowHeight(i);
        return top;
    }
}

@("Table: a column is as wide as the texts of the rows on the screen need: it grows to a long one, narrows when it is out of sight, a row below the window sets nothing, the user's width stays")
unittest
{
    static class LongModel : NumbersModel
    {
        size_t longRow = 3;
        this() { super(100); }
        override bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            const ok = super.item(index, row, wanted);
            if (index == longRow)
                row.cells[0] = CellData("x"w ~ "0123456789012345678901234567890123456789"w);
            return ok;
        }
    }

    auto model = new LongModel;
    auto layout = new ColumnLayout;
    auto table = new Table(model, new ColumnHost(layout), portsOf(new Painter));
    table.resize(400, 121); // 7 rows
    auto canvas = new RecordingCanvas;
    table.paint(canvas);
    assert(layout.fitWidth("n") == 41 * 10 + 6, "row 3 is on the screen: the column is as wide as its text and paddings");
    table.scrollToPosition(CellPosition(50, 0, 0, 0), double.nan);
    table.paint(canvas);
    assert(layout.fitWidth("n") < 40, "row 3 is out of sight: the column narrowed to the rows now on the screen");
    model.longRow = 56; // in the window
    table.scrollToPosition(CellPosition(0, 0, 0, 0), double.nan);
    table.paint(canvas);
    model.longRow = 8; // just below the window of rows 0 .. 6
    table.scrollToPosition(CellPosition(1, 0, 0, 0), double.nan);
    table.paint(canvas);
    table.scrollToPosition(CellPosition(0, 0, 0, 0), double.nan);
    table.paint(canvas);
    assert(layout.fitWidth("n") < 40, "a row below the window sets no width");
    model.longRow = 3;
    table.scrollToPosition(CellPosition(50, 0, 0, 0), double.nan);
    table.paint(canvas);
    layout.setWidth("n", 200);
    table.scrollToPosition(CellPosition(0, 0, 0, 0), double.nan);
    table.paint(canvas);
    assert(layout.explicitWidth("n") == 200 && layout.width("n") == 416, "what the user set stays, the longer text still widens it");
    table.scrollToPosition(CellPosition(50, 0, 0, 0), double.nan);
    table.paint(canvas);
    assert(layout.explicitWidth("n") == 200 && layout.width("n") == 200, "and holds when the text is gone");
}

@("Table: the widths and the heights of wrapped rows settle: a paint takes a few rounds, the next one asks for nothing, wherever the window stands")
unittest
{
    import ptable.column : CellInput, CellLayout;
    import ptable.memory : Arena;
    import ptable.testing : BoxColumn;
    import std.math : ceil;

    // the flex column wraps: a row is as high as its lines, which the width left by the other column gives
    static final class Lines : BoxColumn
    {
        this(ColumnDef def) { super(def); }
        override CellLayout layout(ref const CellInput cell, double width, ref Arena arena)
        {
            CellLayout done;
            const lines = ceil((cell.data.text.length * glyph + 2 * pad) / (width > 1 ? width : 1));
            done.height = 16 * (lines < 1 ? 1 : lines);
            return done;
        }
    }

    static final class Wrapped : NumbersModel
    {
        this() { super(300); }
        override TableColumn[] columns()
        {
            auto columns = withBoxes([ColumnDef("n", "N"), ColumnDef("text", "Text", 24, true)]);
            columns[1] = new Lines(columns[1].def);
            return columns;
        }
        override bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            const ok = super.item(index, row, wanted);
            // the first column is wide in some rows only, the second is long everywhere: the wider the first, the higher the rows
            row.cells[0] = CellData(index % 7 == 0 ? "0123456789012345678901234567890"w : index % 3 == 0 ? "0123456789"w : "0"w);
            row.cells[1] = CellData("a text of a hundred and twenty characters, long enough to break into lines in any column of this table, as it must be"w);
            return ok;
        }
    }

    auto layout = new ColumnLayout;
    auto table = new Table(new Wrapped, new ColumnHost(layout), portsOf(new Painter));
    table.resize(400, 121);
    size_t invalidations;
    table.events.invalidate = () { ++invalidations; };
    auto canvas = new RecordingCanvas;
    foreach (row; 0 .. 120)
    {
        table.scrollToPosition(CellPosition(row, 0, row % 5 * -3.0, 0), double.nan);
        table.paint(canvas);
        assert(table.stats.fitRounds <= 8, "the widths of the window settled");
        const before = invalidations;
        table.paint(canvas);
        assert(invalidations == before && table.stats.fitRounds <= 1, "a paint with nothing changed asks for no other");
    }
}

version (unittest)
{
    // Rows whose first column shows `level` (the level of a log: a long name in one table, a short one in another)
    private final class Levels : NumbersModel
    {
        wstring level;
        this(size_t count, wstring level)
        {
            super(count);
            this.level = level;
        }

        override bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            const ok = super.item(index, row, wanted);
            if (ok)
                row.cells[0] = CellData(level);
            return ok;
        }
    }

    private enum longLevel = "a level of a long name"w, shortLevel = "info"w;

    // How wide the column "n" of a table alone with rows of `level` is
    private double aloneWidth(wstring level)
    {
        auto host = new ColumnHost;
        auto table = new Table(new Levels(100, level), host, portsOf(new Painter));
        table.resize(400, 121);
        table.paint(new RecordingCanvas);
        return host.layout.width("n");
    }
}

@("Table: two tables of one host settle the widths together: a column is as wide as the table that needs it most, and the paints come to rest")
unittest
{
    const wide = aloneWidth(longLevel), narrow = aloneWidth(shortLevel);
    assert(wide > narrow);
    auto host = new ColumnHost;
    auto main = new Table(new Levels(100, longLevel), host, portsOf(new Painter));
    auto search = new Table(new Levels(1, shortLevel), host, portsOf(new Painter)); // the search after an anchor: one row
    main.resize(400, 121);
    search.resize(400, 60);
    size_t asked;
    main.events.invalidate = () { ++asked; };
    search.events.invalidate = () { ++asked; };
    auto canvas = new RecordingCanvas;
    foreach (round; 0 .. 3)
    {
        main.paint(canvas);
        search.paint(canvas);
    }
    assert(host.layout.width("n") == wide, "the column is as wide as the table that needs it most");
    const before = asked;
    main.paint(canvas);
    search.paint(canvas);
    assert(asked == before, "the paints came to rest: no table asks for another (the hang of an anchor set)");
    assert(host.layout.width("n") == wide);
}

@("Table: tables of one host place the columns in the least room of theirs: a wider one shows them as the narrower does")
unittest
{
    import ptable.viewport : ScrollMetrics;

    auto host = new ColumnHost;
    auto wide = new Table(new NumbersModel(10), host, portsOf(new Painter));
    auto narrow = new Table(new NumbersModel(10), host, portsOf(new Painter));
    ScrollMetrics wideX, narrowX;
    wide.events.scrolledX = (ScrollMetrics m) { wideX = m; };
    narrow.events.scrolledX = (ScrollMetrics m) { narrowX = m; };
    wide.resize(400, 121);
    narrow.resize(300, 121);
    auto canvas = new RecordingCanvas;
    foreach (round; 0 .. 2)
    {
        wide.paint(canvas);
        narrow.paint(canvas);
    }
    Rect inWide, inNarrow;
    assert(wide.cellRect(0, 1, inWide) && narrow.cellRect(0, 1, inNarrow));
    assert(inWide.w == inNarrow.w && inNarrow.right <= 300, "the room of the columns is the least of the two, the columns as wide in both");
    assert(narrowX == wideX, "the bars below show the same");
}

@("Table: a disposed table of a host gives up what it needed: the column of the other narrows at once and it is painted again")
unittest
{
    const narrow = aloneWidth(shortLevel);
    auto host = new ColumnHost;
    auto main = new Table(new Levels(100, shortLevel), host, portsOf(new Painter));
    auto search = new Table(new Levels(5, longLevel), host, portsOf(new Painter));
    main.resize(400, 121);
    search.resize(400, 60);
    auto canvas = new RecordingCanvas;
    main.paint(canvas);
    search.paint(canvas);
    assert(host.layout.width("n") > narrow, "the search holds the column wide");
    size_t asked;
    main.events.invalidate = () { ++asked; };
    search.dispose();
    assert(host.layout.width("n") == narrow, "the column narrows to the rows of the main table");
    assert(asked > 0, "the main table is painted again");
}

@("Table: a silently detached table asks nothing of the others of its host, not even when it is disposed")
unittest
{
    auto host = new ColumnHost;
    auto main = new Table(new Levels(100, shortLevel), host, portsOf(new Painter));
    auto search = new Table(new Levels(5, longLevel), host, portsOf(new Painter));
    main.resize(400, 121);
    search.resize(300, 60);
    auto canvas = new RecordingCanvas;
    main.paint(canvas);
    search.paint(canvas);
    const wide = host.layout.width("n");
    size_t asked, told;
    main.events.invalidate = () { ++asked; };
    search.events.invalidate = () { ++asked; };
    host.subscribe((const LayoutChange change) { ++told; });
    search.detachSilently();
    assert(!search.attached);
    search.resize(350, 60); // out of the host: its size and its rows are nobody else's business
    search.cancelPress();
    asked = 0;
    search.dispose();
    assert(told == 0, "no change of the room or of the widths is told");
    assert(host.layout.width("n") == wide, "the columns of the other are not fit anew");
    assert(asked == 0, "nobody is painted again");
}

@("Table: a detached table gives its host no widths and no room, draws its background only and keeps its place; attached again, it counts")
unittest
{
    static final class Rows : Painter
    {
        size_t rows;
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus) { ++rows; }
    }

    const narrow = aloneWidth(shortLevel);
    auto host = new ColumnHost;
    auto main = new Table(new Levels(100, shortLevel), host, portsOf(new Painter));
    auto painter = new Rows;
    auto search = new Table(new Levels(50, longLevel), host, portsOf(painter));
    main.resize(400, 121);
    search.resize(400, 121);
    auto canvas = new RecordingCanvas;
    search.scrollTo(20);
    main.paint(canvas);
    search.paint(canvas);
    const wide = host.layout.width("n");
    const first = search.stats.first;
    assert(wide > narrow && first > 0);

    search.detach();
    assert(host.layout.width("n") == narrow, "the main table alone sets the widths");
    search.resize(300, 121);
    assert(host.width == 400, "the room of a detached table does not count");
    host.layout.setScrollX(1000);
    painter.rows = 0;
    search.paint(canvas);
    assert(painter.rows == 0, "no rows are drawn");
    assert(host.layout.scrollX == 1000, "the scroll of the columns is not touched");
    assert(search.stats.first == first, "the place of the rows stays");

    search.attach();
    assert(host.width == 300, "its room counts again");
    main.paint(canvas);
    search.paint(canvas);
    assert(host.layout.width("n") == wide, "its rows set the widths again");
    assert(painter.rows > 0 && search.stats.first == first, "it shows its rows where they stood");
}

@("Table: the area of a cell is that of its column, the row less the line above it; the first row has none")
unittest
{
    static final class Lined : Painter
    {
        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.columnBorder = 2;
            g.rowBorder = 3;
            return g;
        }
    }

    auto host = new ColumnHost;
    auto table = new Table(new NumbersModel(10), host, portsOf(new Lined));
    table.resize(400, 121);
    table.paint(new RecordingCanvas);
    const column = host.places(0).columns[0];
    Rect area;
    assert(table.cellRect(2, 0, area));
    assert(area.x == column.x && area.w == column.width, "the column: the line between the columns is not a part of it");
    assert(area.h == table.rowHeight(2) - 3, "the row less the line above it");
    Rect first;
    assert(table.cellRect(0, 0, first) && first.h == table.rowHeight(0) && area.y - 3 > first.bottom - 1, "the first row, whole; the line between");
}

@("Table: the host says whether the table has the focus: a change repaints, the same again does not, and every hook of the painter is told")
unittest
{
    import std.algorithm.searching : all;

    static final class Telling : Painter
    {
        bool[] told; // what each hook was told, in the order they were called
        override void paintRow(Canvas canvas, ref const RowContext row, bool tableHasFocus) { told ~= tableHasFocus; }
        override void paintRowOver(Canvas canvas, ref const RowContext row, bool tableHasFocus) { told ~= tableHasFocus; }
        override void paintCell(Canvas canvas, ref CellContext cell, bool tableHasFocus) { told ~= tableHasFocus; }
        override void paintTextSelection(Canvas canvas, Rect area, bool tableHasFocus) { told ~= tableHasFocus; }
    }

    auto painter = new Telling;
    auto layout = new ColumnLayout;
    auto table = new Table(new NumbersModel(20), new ColumnHost(layout), portsOf(painter));
    table.resize(400, 121);
    size_t invalidations;
    table.events.invalidate = () { ++invalidations; };
    auto canvas = new RecordingCanvas;
    assert(table.tableHasFocus, "a table has the focus until the host says it has not");
    table.selectBetween(1, 0, 20, 5);
    table.paint(canvas);
    assert(painter.told.length > 0 && painter.told.all!(a => a), "told that it has");
    invalidations = 0;
    table.tableHasFocus = false;
    assert(!table.tableHasFocus && invalidations == 1, "a change repaints");
    table.tableHasFocus = false;
    assert(invalidations == 1, "the same again does not");
    painter.told = null;
    table.paint(canvas);
    assert(painter.told.length > 0 && painter.told.all!(a => !a), "every hook: no focus");
}

@("Table: the size of the room of the rows, the rows and the cells in sight, and the height of a row")
unittest
{
    auto f = make(100, 100, 121);
    f.layout.setWidth("n", 70);
    f.layout.setWidth("text", 150);
    f.table.paint(f.canvas);
    assert(f.table.size == Size(100, 100) && f.table.rowHeight(5) == 16);
    assert(f.table.partlyVisibleRows == [0, 7], "the seventh is cut at 100: [first, past the last)");
    assert(f.table.firstVisible == CellPosition(0, 0, 0, 0));
    assert(f.table.lastVisible == CellPosition(6, 1, 96, 70), "the last row starts at 96, the last column at 70");
    f.table.scrollXBy(30);
    f.table.queueScroll(40);
    f.table.paint(f.canvas);
    assert(f.table.partlyVisibleRows == [2, 9]);
    assert(f.table.firstVisible == CellPosition(2, 0, -8, -30), "rows of 16: 40 px is two rows and 8 px of the third; the columns went 30 sideways");
    assert(f.table.lastVisible == CellPosition(8, 1, 88, 40));
    f.layout.setPin("n", Pin.left);
    f.table.scrollToPosition(CellPosition(2, 1, -8, 0), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.column == 1, "a pinned column does not scroll: the first of the scrolling ones");
}

@("Table: a table with no rows shows none")
unittest
{
    auto f = make(0, 100, 121);
    f.table.paint(f.canvas);
    assert(f.table.partlyVisibleRows == [0, 0]);
    assert(f.table.firstVisible == CellPosition(0, 0, 0, 0));
}

@("Table.scrollToPosition: the top of a row and the left of a column at dy and dx from the corner of the room of the rows")
unittest
{
    auto f = make(100, 100, 121);
    f.layout.setWidth("n", 70);
    f.layout.setWidth("text", 150);
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(10, 1, -5, 0), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(10, 1, -5, 0), "what the table reports is what it was told");
    f.table.scrollToPosition(CellPosition(10, 0, 20, 0), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(8, 0, -12, 0), "row 10 is 20 below the top: the row before it whole and 4 of the one before");
    f.table.scrollToPosition(CellPosition(1, 0, 40, 0), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.row == 0 && f.table.firstVisible.dy == 0, "the rows start sooner: they stay at their start");
    f.table.scrollToPosition(CellPosition(0, 1, 0, 30), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible == CellPosition(0, 0, 0, -40), "the text column 30 from the left: the first column 40 of it is gone");
    f.table.scrollToPosition(CellPosition(0, 99, 0, 0), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.dx == -40, "a column the model does not have: the columns stay");
    f.table.scrollToPosition(CellPosition(1_000_000, 1, 0, -1000), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.partlyVisibleRows[1] == 100 && f.table.firstVisible.column == 1, "not past the ends");
    f.layout.setPin("n", Pin.left);
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(0, 0, 0, 0), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.row == 0 && f.table.firstVisible.column == 1, "a pinned column has no place to scroll to: the columns stay");
}

@("Table.scrollToPosition: with the time of the host the rows glide to a place near, far off they jump to the approach's lead of windows from it and glide the rest")
unittest
{
    import std.math : abs;

    auto f = make(1000, 100, 121);
    f.table.events.needFrame = () {};
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(3, 0, 0, 0), 1000);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.row == 0, "near, in view: not there yet, the frames take it");
    double now = 1000;
    while (f.table.tick(now += 16)) {}
    f.table.paint(f.canvas);
    assert(near(f.table.firstVisible, CellPosition(3, 0, 0, 0)), "landed where it was told");
    f.table.scrollToPosition(CellPosition(700, 0, 20, 0), now += 16);
    f.table.paint(f.canvas);
    assert(abs(topByHeights(f.table, 700) - (20 + Table.approach.lead * f.table.rowsArea.h)) < 1e-4,
        "far off: row 700 jumped to the lead under its place; the glide is left");
    while (f.table.tick(now += 16)) {}
    f.table.paint(f.canvas);
    assert(near(f.table.firstVisible, CellPosition(698, 0, -12, 0)), "landed: row 700 is 20 from the top");
    f.table.scrollToPosition(CellPosition(3, 0, 0, 0), double.nan);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.row == 3, "no time: at once");
}

@("Table: following the end: turned on by the command, the table keeps its last row in view as the rows grow")
unittest
{
    auto f = make(30, 100, 121); // rows of 16 in a window of 100
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd, "nothing turned it on");
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.partlyVisibleRows[1] == 30, "the command puts the end in view");
    f.model.append(10);
    f.table.paint(f.canvas);
    const last = f.table.lastVisible;
    assert(f.table.isFollowingEnd && last.row == 39 && last.dy + 16 <= 100 + 1e-6, "the new last row is in view, whole");
    f.model.append(1000);
    f.table.paint(f.canvas);
    assert(f.table.lastVisible.row == 1039, "a large growth: the end all the same");
    f.table.setFollowingEnd(false);
    f.model.append(10);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.lastVisible.row == 1039, "turned off: the rows stay");
}

@("Table: following the end: a table scrolled up stays where it is when the rows grow")
unittest
{
    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(5, 0, 0, 0));
    f.table.paint(f.canvas);
    f.model.append(10);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.firstVisible.row == 5 && f.table.firstVisible.dy == 0);
}

@("Table: following the end: a move up on the frame of a growth wins over the following")
unittest
{
    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.model.append(5);
    f.table.queueScroll(-48); // three rows up, at the same paint
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.lastVisible.row < 34, "the user went up: it does not snap back");
    f.model.append(5);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.lastVisible.row < 39);
}

@("Table: following the end: a jump, the End or the wheel to the end do not turn it on; while on, the wheel down keeps it, a jump away turns it off")
unittest
{
    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(24, 0, 0, 0)); // the last six rows fit under 100
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd, "a jump to the end");
    f.table.scrollToEnd();
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd, "the End");
    f.table.scrollToPosition(CellPosition(0, 0, 0, 0));
    f.table.paint(f.canvas);
    foreach (i; 0 .. 6) // a step is cut to a window
    {
        f.table.wheel(100_000, 0);
        f.table.paint(f.canvas);
    }
    assert(!f.table.isFollowingEnd && f.table.lastVisible.row == 29, "the wheel down to the end");
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.table.wheel(100_000, 0);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd, "the wheel down at the end");
    f.table.scrollToPosition(CellPosition(10, 0, 0, 0));
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.firstVisible.row == 10, "a jump away");
}

@("Table: following the end: a new list starts at the top and not following, a short one too (a file being loaded)")
unittest
{
    auto f = make(1000, 100, 121);
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd);
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.firstVisible.row == 0 && f.table.lastVisible.row < 10, "the rows are other ones: the top, not following");
    f.model.count = 3;
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd, "three rows fit in the window: still not following");
    f.model.append(1000);
    f.table.paint(f.canvas);
    assert(f.table.firstVisible.row == 0, "the table stays at the top of the file that fills it");
}

@("Table: following the end: a resize and rows that turn out taller keep the end while following, and leave a table that is not")
unittest
{
    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.table.resize(100, 221); // the window is 200 high now
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 29 && f.table.firstVisible.row == 29 - 12, "it stays at the end of the bigger window");
    f.model.line = 28;
    f.table.restyle(LookChange.metrics);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 29, "taller rows do not drop the mode");
    f.table.scrollToPosition(CellPosition(2, 0, 0, 0));
    f.table.paint(f.canvas);
    f.table.resize(100, 121);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.firstVisible.row == 2, "not following: the resize leaves the place");
}

@("Table: following the end is off unless the table may follow; the host is told of a change once")
unittest
{
    auto f = make(30, 100, 121);
    f.table.paint(f.canvas);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.firstVisible.row == 0, "a table that may not follow ignores the command");
    auto told = new bool[0];
    f.table.events.followingEnd = (bool on) { told ~= on; };
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.table.paint(f.canvas);
    f.model.append(3);
    f.table.paint(f.canvas);
    f.table.scrollToPosition(CellPosition(0, 0, 0, 0));
    f.table.paint(f.canvas);
    f.table.paint(f.canvas);
    assert(told == [true, false], "on by the command, off up: once each, not at every paint");
}

@("Table: following the end: the command given after the rows were replaced, before the paint, is kept")
unittest
{
    auto f = make(1000, 100, 121);
    f.table.followEnd(true);
    f.table.paint(f.canvas);
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 999);
}

@("Table: following the end: the host is told when the table may no longer follow")
unittest
{
    auto f = make(30, 100, 121);
    auto told = new bool[0];
    f.table.events.followingEnd = (bool on) { told ~= on; };
    f.table.followEnd(true);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.table.followEnd(false);
    f.table.paint(f.canvas);
    assert(told == [true, false] && !f.table.isFollowingEnd);
}

@("Table: the scroll sideways the layout keeps follows the clamp when the columns get narrower")
unittest
{
    auto f = make(100, 100, 121);
    f.layout.setWidth("n", 70);
    f.layout.setWidth("text", 150);
    f.table.paint(f.canvas);
    f.table.scrollXBy(500); // to the end: 120
    f.layout.setWidth("text", 100); // 170 wide: the end is 70
    f.table.paint(f.canvas);
    assert(f.layout.scrollX == 70 && f.table.scrollMetricsX().fraction == 1, "the layout does not keep what the columns cannot show");
}

@("Table: asking where the rows lie does not begin a new pass: the rows of the pass stay")
unittest
{
    auto f = make(100);
    f.table.paint(f.canvas);
    const read = f.table.stats.cachedRows;
    assert(read > 0);
    f.table.rowsArea();
    f.table.rowsArea();
    assert(f.table.stats.cachedRows == read, "the pass is the frame's: asking is not a frame");
}

version (unittest)
{
    import ptable.column : Measured;

    // notes of 10 dips a character, `noteHeight` high; remembers where it painted them and how often it measured
    private class Noted : Painter
    {
        double noteHeight = 16;
        int measured;
        Rect[] notes;

        override TableGeometry geometry()
        {
            auto g = super.geometry();
            g.headerHeight = 0;
            return g;
        }

        override Measured headerNoteSize(const(wchar)[] note)
        {
            ++measured;
            return Measured(note.length * 10, note.length * 10, noteHeight);
        }

        override void paintHeaderNote(Canvas canvas, Rect area, const(wchar)[] note)
        {
            notes ~= area;
        }
    }
}

@("Table: a header left to the fonts has the room of a taller note, before there is one")
unittest
{
    auto painter = new Noted;
    painter.noteHeight = 40;
    auto table = new Table(new NumbersModel(10), new ColumnHost, portsOf(painter));
    table.resize(400, 200);
    auto canvas = new RecordingCanvas;
    table.paint(canvas);
    Rect title;
    assert(table.targetRect(PointerTarget.header(0), title) && title.h == 40);
}

@("Table: a new header note is measured and only the header is painted again: no row is read, nothing is laid out")
unittest
{
    auto painter = new Noted;
    auto table = new Table(new NumbersModel(10), new ColumnHost, portsOf(painter));
    table.resize(400, 200);
    auto canvas = new RecordingCanvas;
    table.paint(canvas);
    Rect before;
    table.targetRect(PointerTarget.header(1), before);
    const fetches = table.stats.fetches, measured = painter.measured;
    Rect[] areas;
    size_t whole;
    table.events.invalidateArea = (Rect r) { areas ~= r; };
    table.events.invalidate = () { ++whole; };

    table.setHeaderNote("note"w);
    assert(areas == [Rect(0, 0, 400, before.h)] && whole == 0);
    assert(painter.measured == measured + 1 && table.stats.fetches == fetches);
    table.setHeaderNote("note"w);
    assert(areas.length == 1 && painter.measured == measured + 1, "the same note: nothing");

    table.paint(canvas);
    Rect after;
    table.targetRect(PointerTarget.header(1), after);
    assert(after == before);
    assert(painter.notes.length == 1 && painter.notes[0].right == after.right && painter.notes[0].w == 40);
}

@("Table: updateHeader paints only the header again and the room under it asked: no row is read, nothing is measured; all of it before the table is laid out")
unittest
{
    auto table = new Table(new NumbersModel(10), new ColumnHost, portsOf(new Noted));
    Rect[] areas;
    size_t whole;
    table.events.invalidateArea = (Rect r) { areas ~= r; };
    table.events.invalidate = () { ++whole; };
    table.updateHeader();
    assert(areas.length == 0 && whole == 1, "not laid out yet: all of it");

    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    Rect title;
    table.targetRect(PointerTarget.header(1), title);
    const fetches = table.stats.fetches;
    areas = null;
    whole = 0;
    table.updateHeader();
    assert(areas == [Rect(0, 0, 400, title.h)] && whole == 0, "the header only");
    table.updateHeader(3);
    assert(areas[$ - 1] == Rect(0, 0, 400, title.h + 3), "and the room under it a mark reaches");
    assert(table.stats.fetches == fetches, "no row read");
}

@("Table: a header note that does not fit beside the title of the last column is not painted at all")
unittest
{
    auto painter = new Noted;
    auto table = new Table(new NumbersModel(10), new ColumnHost, portsOf(painter));
    table.resize(400, 200);
    auto canvas = new RecordingCanvas;
    wchar[100] wide = 'x';
    table.setHeaderNote(wide[]);
    table.paint(canvas);
    assert(painter.notes.length == 0);
}

@("Table: a painter that measures no width for the header note draws none")
unittest
{
    final class Unmeasured : Noted
    {
        override Measured headerNoteSize(const(wchar)[] note) { return Measured(0, 0, noteHeight); }
    }

    auto painter = new Unmeasured;
    auto table = new Table(new NumbersModel(10), new ColumnHost, portsOf(painter));
    table.resize(400, 200);
    table.setHeaderNote("note"w);
    table.paint(new RecordingCanvas);
    assert(painter.notes.length == 0);
}

@("Table: the header note stays in the seen part of a wide last column scrolled sideways")
unittest
{
    auto painter = new Noted;
    auto layout = new ColumnLayout;
    auto table = new Table(new NumbersModel(10), new ColumnHost(layout), portsOf(painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    layout.setWidth("text", 3000); // one line a row: the text wider than the table
    layout.setScrollX(2000);
    table.setHeaderNote("note"w);
    table.paint(new RecordingCanvas);
    assert(painter.notes.length == 1, "scrolled: the note in the seen part of the last column");
    assert(painter.notes[0].right <= 400);
}

@("Table: the header note goes to the column whose seen part ends rightmost: a wide last column scrolled past the pinned ones, a pinned one at the right")
unittest
{
    auto painter = new Noted;
    auto layout = new ColumnLayout;
    auto table = new Table(new NumbersModel(10), new ColumnHost(layout), portsOf(painter));
    table.resize(400, 200);
    table.paint(new RecordingCanvas);
    table.setHeaderNote("note"w);
    layout.setPin("n", Pin.left);
    layout.setWidth("text", 3000);
    layout.setScrollX(2000); // the text column begins far left of the pinned one
    table.paint(new RecordingCanvas);
    assert(painter.notes.length == 1 && painter.notes[0].x > 100, "in the text column, not in the pinned one");

    layout.setPin("n", Pin.right);
    table.paint(new RecordingCanvas);
    Rect pinned;
    assert(table.targetRect(PointerTarget.header(0), pinned));
    assert(painter.notes.length == 1 || painter.notes[1].x >= pinned.x, "in the column pinned at the right, or none if it has no room");
}

version (unittest)
{
    // A table of names and texts broken into lines, on a host that gives frames
    private struct Wrapped
    {
        import ptable.testing : LinesModel;

        LinesModel model;
        Table table;
        RecordingCanvas canvas;
        double now = 1000;

        this(const(size_t)[] names, const(size_t)[] texts, double width, double height)
        {
            model = new LinesModel(names, texts);
            canvas = new RecordingCanvas;
            table = new Table(model, new ColumnHost(new ColumnLayout), portsOf(new Painter));
            table.events.needFrame = () {};
            table.revealMargin = 24;
            table.followEnd(true);
            table.resize(width, height);
            table.paint(canvas);
        }

        // Names of 4 to 25 characters, most of them short, and texts of a line to a dozen, as in a log of an application
        static Wrapped logLike(uint seed, size_t rows = 600)
        {
            import std.random : Random, uniform;

            auto random = Random(seed);
            auto names = new size_t[rows], texts = new size_t[rows];
            foreach (i; 0 .. rows)
            {
                names[i] = uniform(0, 12, random) == 0 ? uniform(16, 26, random) : uniform(4, 13, random);
                texts[i] = uniform(0, 4, random) == 0 ? uniform(100, 300, random) : uniform(20, 100, random);
            }
            return Wrapped(names, texts, 900, 421);
        }

        // The frames of the host until nothing moves
        void settle()
        {
            table.paint(canvas);
            foreach (frame; 0 .. 500)
            {
                const more = table.tick(now += 16);
                table.paint(canvas);
                if (!more)
                    return;
            }
            assert(false, "it glides for ever");
        }

        // Whether all of the row is in the window
        bool whole(size_t row)
        {
            foreach (ref slot; table._viewport.slots)
                if (slot.index == row)
                    return slot.top > -0.5 && slot.top + slot.height < table._viewport.height + 0.5;
            return false;
        }
    }
}

@("Table: a glide from far below to a row taller than the window brings it into view, though it begins farther above than its place is")
unittest
{
    auto texts = new size_t[1000];
    texts[] = 10;
    texts[0] = texts[300] = 2500; // more than two windows high
    auto f = Wrapped(null, texts, 500, 221);
    foreach (row; [0, 300])
    {
        f.table.scrollToFraction(0.8);
        f.table.paint(f.canvas);
        f.table.reveal(row, f.now);
        f.settle();
        const seen = f.table.partlyVisibleRows;
        assert(seen[0] <= row && seen[1] > row);
        assert(f.table.rowHeight(row) > 2 * f.table.size.h, "a tall one");
    }
}

@("Table: a glide, a jump and the thumb land where they were told, though the rows on the way and at the place set other widths and heights")
unittest
{
    import std.math : abs;
    import std.random : Random, uniform;

    foreach (uint seed; 0 .. 30)
    {
        auto f = Wrapped.logLike(seed);
        const last = f.model.count - 1;
        f.table.key(Key.end, Pick.replace, f.now);
        f.settle();
        assert(f.whole(last) && f.table._viewport.endInView, "End");
        f.table.key(Key.home, Pick.replace, f.now);
        f.settle();
        assert(f.table.position == ViewState(0, 0), "Home");
        auto random = Random(seed);
        foreach (i; 0 .. 6)
        {
            const row = uniform(0, last, random);
            f.table.reveal(row, i % 2 ? double.nan : f.now);
            f.settle();
            assert(f.whole(row), "a row shown, by a glide and at once");
        }
        f.table.scrollToPosition(CellPosition(300, 0, 100, 0), f.now);
        f.settle();
        assert(abs(f.table._viewport.topOf(300) - 100) < 1e-4, "a place asked for");
        f.table.scrollToFraction(1);
        f.table.paint(f.canvas);
        assert(f.table._viewport.endInView, "the thumb at the bottom, one move of it");
    }
}

@("Table: a press lands a glide to a near row where the row belongs by the heights as they are then")
unittest
{
    foreach (uint seed; 0 .. 30)
    {
        auto f = Wrapped.logLike(seed);
        f.table.scrollTo(200);
        f.table.paint(f.canvas);
        const next = f.table.partlyVisibleRows[1];
        f.table.reveal(next, f.now);
        f.table.tick(f.now += 16);
        f.table.mouseDown(30, 21 + 100);
        f.table.paint(f.canvas);
        assert(f.whole(next) && !f.table.tick(f.now += 16));
        f.table.mouseUp(30, 21 + 100, f.now);
    }
}

@("Table: following the end: a growth, a resize and the other table's widths keep the last row whole in view and the mode on")
unittest
{
    import std.random : Random, uniform;

    foreach (uint seed; 0 .. 10)
    {
        auto f = Wrapped.logLike(seed);
        auto random = Random(seed);
        const all = f.model.count;
        f.model.count = all / 2;
        f.model.tell(ModelChange(ModelChange.Kind.everything));
        f.table.setFollowingEnd(true);
        f.table.paint(f.canvas);
        while (f.model.count + 4 < all)
        {
            f.model.append(uniform(1, 4, random));
            f.table.paint(f.canvas);
            assert(f.table.isFollowingEnd && f.whole(f.model.count - 1), "a growth");
        }
        double width = 900, height = 421;
        foreach (step; 0 .. 60)
        {
            width -= uniform(0, 6, random);
            height += uniform(-3, 5, random);
            f.table.resize(width, height);
            f.table.paint(f.canvas);
            assert(f.table.isFollowingEnd && f.whole(f.model.count - 1), "a drag of the window's edge");
        }
        auto other = new Table(Wrapped.logLike(seed + 100).model, f.table._store.host, portsOf(new Painter));
        other.resize(900, 421);
        foreach (step; 0 .. 20)
        {
            other.scrollBy(60);
            other.paint(f.canvas);
            f.table.paint(f.canvas);
            assert(f.table.isFollowingEnd && f.whole(f.model.count - 1), "the other table of the host scrolls");
        }
        other.dispose();
    }
}

@("Table: following the end: the wheel down on the frame of a growth keeps it, the wheel up ends it")
unittest
{
    auto f = make(30, 100, 121);
    f.table.followEnd(true);
    f.table.setFollowingEnd(true);
    f.table.paint(f.canvas);
    f.model.append(10);
    f.table.queueScroll(20);
    f.table.paint(f.canvas);
    assert(f.table.isFollowingEnd && f.table.lastVisible.row == 39, "down is towards the end");
    f.model.append(10);
    f.table.queueScroll(-20);
    f.table.paint(f.canvas);
    assert(!f.table.isFollowingEnd && f.table.lastVisible.row < 49);
}

@("Table: a change of the width before the first paint of a new list, a new order or a jump keeps the new place, not the one painted last")
unittest
{
    import std.array : array;
    import std.range : iota, retro;

    Fixture at3000()
    {
        auto f = make(5000);
        f.table.scrollTo(3000);
        f.table.paint(f.canvas);
        return f;
    }

    auto list = at3000();
    list.model.count = 4000;
    list.model.tell(ModelChange(ModelChange.Kind.everything));
    list.table.resize(390, 121);
    list.table.paint(list.canvas);
    assert(list.table.firstVisible.row == 0, "a new list: its top");

    auto order = at3000();
    order.model.reorder(iota(5000UL).retro.array);
    order.table.resize(390, 121);
    order.table.paint(order.canvas);
    assert(order.table.firstVisible.row == 1999, "the record seen first, where it went");

    auto jump = at3000();
    jump.table.scrollTo(100);
    jump.table.resize(390, 121);
    jump.table.paint(jump.canvas);
    assert(jump.table.firstVisible.row == 100);
}

@("Table: a press while the rows glide to a row that was replaced on the way stops them where they are")
unittest
{
    foreach (kind; [ModelChange.Kind.count, ModelChange.Kind.tailReplaced])
    {
        auto f = Wrapped.logLike(1);
        f.table.scrollTo(300);
        f.table.paint(f.canvas);
        f.table.reveal(f.table.lastVisible.row + 3, f.now);
        f.table.tick(f.now += 16);
        f.table.tick(f.now += 16);
        assert(f.table._motion.active && f.table._goal.known);
        f.model.tell(ModelChange(kind, 301, 600));
        assert(f.table._motion.active && !f.table._goal.known);
        f.table.mouseDown(50, 100);
        f.table.mouseUp(50, 100);
        assert(!f.table._motion.active);
        f.settle();
    }
}

@("Table: a step of the wheel that ends a glide to a row leaves the rows there: they do not go to the row at the next paint")
unittest
{
    auto f = Wrapped.logLike(1);
    f.table.scrollTo(300);
    f.table.paint(f.canvas);
    f.table.reveal(f.table.lastVisible.row + 3, f.now);
    const left = f.table._viewport.topOf(f.table._goal.row) - f.table._viewport.topFor(f.table._goal);
    f.table.wheel(-left, f.now);
    assert(!f.table._motion.active, "a step as long as the way left");
    const before = f.table.position;
    f.table.paint(f.canvas);
    assert(f.table.position == before);
}

@("Table: the mouse over the rows between two moves of the thumb reads no rows: the next paint finds what is under it")
unittest
{
    import std.algorithm.iteration : sum;
    import ptable.testing : DatedModel;

    // The rows read by nine moves of the thumb, with the mouse asked about at each, or not
    size_t readsOf(bool asked)
    {
        auto model = new DatedModel(10_000, 10);
        auto table = new Table(model, new ColumnHost(new ColumnLayout), portsOf(new Painter));
        table.resize(400, 321);
        auto canvas = new RecordingCanvas;
        table.paint(canvas);
        const before = model.reads.byValue.sum;
        foreach (i; 1 .. 10)
        {
            table.scrollToFraction(i / 10.0);
            if (!asked)
                continue;
            table.hoverAt(double.nan, double.nan);
            table.hoverAt(20, 100);
            table.pointerAt(20, 100);
        }
        const reads = model.reads.byValue.sum - before;
        table.paint(canvas);
        assert(!asked || table._mouse.overRow >= table.firstVisible.row, "what the paint put under it");
        return reads;
    }

    assert(readsOf(true) <= readsOf(false) + 1, "the row under the mouse as it was painted at most");
}

@("Table: a key after a jump, or after another list, goes from the rows about to be shown, not from those painted last")
unittest
{
    auto f = Wrapped.logLike(1);
    f.table.scrollTo(300);
    f.table.paint(f.canvas);
    f.model.tell(ModelChange(ModelChange.Kind.everything));
    f.table.key(Key.down);
    assert(f.table.selected == 0, "the first row of the new list");
    f.table.paint(f.canvas);
    f.table.key(Key.escape);
    f.table.forgetPicks();
    f.table.scrollToEnd();
    f.table.key(Key.up);
    f.table.paint(f.canvas);
    assert(f.table.selected == 599 && f.whole(599), "the last one, at the end");
}
