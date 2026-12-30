//! How rows are picked in a table: the set of the rows selected (`RowRanges`), the row a range from the keys or the mouse
//! starts at (the anchor) and the row the last pick made current. The rules of one pick replacing, extending or toggling
//! another live here, as pure functions of what was picked; the host decides which keys mean which `Pick` (nothing here knows
//! a key). Pure. See docs/stories/painted-table.md.
module ptable.rowpicks;

import ptable.rowranges : RowRange, RowRanges;

/// What a pick does to the rows already picked
enum Pick : ubyte
{
    replace, /// only this row
    extend, /// the rows from the anchor to this one, and no others
    toggle, /// this row in or out, the others stay
    extendAdd, /// the rows from the anchor to this one join the others
}

struct RowPicks
{
    RowRanges ranges; /// the rows picked
    long anchor = -1; /// where a range from `extend` starts: the row of the last pick that was not an extension
    long current = -1; /// the row of the last pick (the keyboard's row, the one the other table follows)
    private RowRange[] _base; // the rows picked before a drag: the drag adds to them
    private long _dragRow = -1; // the row the drag reached last

    /// Picks the row `index` by `mode`; true if the rows picked or the current row changed
    bool pick(size_t index, Pick mode)
    {
        const from = anchor < 0 ? index : cast(size_t) anchor;
        bool changed;
        final switch (mode)
        {
        case Pick.replace:
            changed = ranges.only(index);
            anchor = index;
            break;
        case Pick.extend:
            changed = ranges.setRange(from, index);
            anchor = from;
            break;
        case Pick.toggle:
            changed = ranges.toggle(index);
            anchor = index;
            break;
        case Pick.extendAdd:
            changed = ranges.add(from, index);
            anchor = from;
            break;
        }
        changed |= current != cast(long) index;
        current = index;
        return changed;
    }

    /// The rows of `picked` alone (sorted, disjoint, not touching), the current row its first and the anchor its last: the
    /// anchor and the current row as a Shift+click would leave them, so Shift with an arrow moves the top end. True if the rows
    /// picked or the current row changed
    bool assign(const(RowRange)[] picked)
    {
        assert(picked.length, "rows to pick");
        const changed = ranges.ranges != picked || current != cast(long) picked[0].first;
        ranges.assign(picked);
        current = picked[0].first;
        anchor = picked[$ - 1].last;
        return changed;
    }

    /// A plain click on the row `index`: only it, but a click on a row that is picked lets go of all the rows, it too (`deselect`
    /// false: not that, the click is the second one of a double click). True if something changed
    bool click(size_t index, bool deselect = true)
    {
        if (deselect && ranges.has(index))
        {
            anchor = index;
            current = index;
            return ranges.clear();
        }
        return pick(index, Pick.replace);
    }

    /// A press of the mouse that may begin a drag over rows: what is picked now is kept under the drag if `keepRows`
    void beginDrag(bool keepRows)
    {
        _base = keepRows ? ranges.ranges.dup : null;
        _dragRow = current; // the row of the press was picked by it: staying on it changes nothing
    }

    /// The mouse dragged to the row `index`: the rows kept, and those from the anchor to it. True if something changed
    bool dragTo(size_t index)
    {
        if (cast(long) index == _dragRow)
            return false;
        _dragRow = index;
        const from = anchor < 0 ? index : cast(size_t) anchor;
        ranges.assign(_base);
        ranges.add(from, index);
        current = index;
        return true;
    }

    /// A click for a context menu on the row `index`: a row picked keeps the rows, another becomes the only one
    bool keepContext(size_t index)
    {
        bool changed;
        if (!ranges.has(index))
        {
            changed = ranges.only(index);
            anchor = index;
        }
        changed |= current != cast(long) index;
        current = index;
        return changed;
    }

    /// All of the `count` rows are picked; the anchor and the current row stay where they are (the first row if none): nothing
    /// scrolls, and Shift with an arrow goes on from where the user was. True if the rows picked or the current row changed
    bool all(size_t count)
    {
        if (count == 0)
            return false;
        bool changed = ranges.setRange(0, count - 1);
        if (anchor < 0)
            anchor = 0;
        if (current < 0)
        {
            current = 0;
            changed = true;
        }
        return changed;
    }

    /// The row the other table is to follow: the current one if it is picked, else none (-1)
    long followed() const
    {
        return current >= 0 && ranges.has(cast(size_t) current) ? current : -1;
    }

    /// No row is picked; the current row stays. True if there were
    bool clearRows()
    {
        return ranges.clear();
    }

    /// The row that was current is `index` now, the rows being other ones: picked alone if it was `picked`, else only current (Escape, or a
    /// toggle, let go of it: a new order of the rows is no pick)
    void restore(size_t index, bool picked)
    {
        ranges.clear();
        if (picked)
            ranges.only(index);
        anchor = current = index;
    }

    /// The rows from `first` on are other ones, none of them picked. A current row among them is `currentNow` (-1: it is no more); an anchor
    /// among them goes to the current row, wherever that is. The rows picked above stay
    void tailReplaced(size_t first, long currentNow)
    {
        if (current >= cast(long) first)
            current = currentNow;
        if (anchor >= cast(long) first)
            anchor = current;
    }

    /// A row came at `index`, the numbers from there on are one more: what was picked stays so, the row that came is not. A drag goes on
    /// from where it is
    void rowCame(size_t index)
    {
        moveRows((ref RowRanges r) { r.rowCame(index); }, (long row) => row >= cast(long) index ? row + 1 : row);
    }

    /// The row `index` went, the numbers after it are one less: the others stay picked. A current row that went gives its place to the next
    /// row of its range, else to `nearest`, the row nearest to it as the rows are numbered now (-1: none is left); if it was the only
    /// one picked, that one is picked instead, or none with `leavesNonePicked`. An anchor that went goes to the next row of its range too, else to the current row
    void rowLeft(size_t index, long nearest, bool leavesNonePicked = false)
    {
        const wasCurrent = current == cast(long) index, wasAnchor = anchor == cast(long) index;
        const wasPicked = ranges.has(index);
        const inRange = !wasPicked ? -1 : index > 0 && ranges.has(index - 1) ? cast(long) index - 1
            : ranges.has(index + 1) ? cast(long) index : -1;
        moveRows((ref RowRanges r) { r.rowLeft(index); },
            (long row) => row == cast(long) index ? -1 : row > cast(long) index ? row - 1 : row);
        if (wasCurrent)
        {
            current = inRange >= 0 ? inRange : nearest;
            if (wasPicked && ranges.empty && current >= 0 && !leavesNonePicked)
                ranges.only(cast(size_t) current);
        }
        if (wasAnchor)
            anchor = inRange >= 0 ? inRange : current;
    }

    // Every row it holds moves: the sets of them by `ofSet`, the single ones by `ofRow`
    private void moveRows(scope void delegate(ref RowRanges) ofSet, scope long delegate(long) ofRow)
    {
        ofSet(ranges);
        anchor = ofRow(anchor);
        current = ofRow(current);
        _dragRow = ofRow(_dragRow);
        if (_base.length)
        {
            RowRanges base;
            base.assign(_base);
            ofSet(base);
            _base = base.ranges.dup;
        }
    }

    /// The rows before `gone` went from the top of the list: the others stay picked, `gone` lower; a current row that went is none (-1),
    /// and so is an anchor, unless rows of the range it is in are left: the range starts at the first of them then, so Shift goes on
    /// from the rows picked, not from the one under the mouse. A drag goes on from where it is
    void dropHead(size_t gone)
    {
        const rangeLeft = anchor >= 0 && anchor < cast(long) gone && ranges.lastOf(cast(size_t) anchor) >= cast(long) gone;
        static long shifted(long row, size_t gone)
        {
            return row < 0 || row < cast(long) gone ? -1 : row - cast(long) gone;
        }

        ranges.dropHead(gone);
        anchor = rangeLeft ? 0 : shifted(anchor, gone);
        current = shifted(current, gone);
        _dragRow = shifted(_dragRow, gone);
        if (_base.length)
        {
            RowRanges base;
            base.assign(_base);
            base.dropHead(gone);
            _base = base.ranges.dup;
        }
    }

    /// Nothing is picked and no row is current (the rows shown are other ones)
    bool reset()
    {
        const had = !ranges.empty || current >= 0;
        ranges.clear();
        anchor = current = -1;
        return had;
    }
}

@("RowPicks.assign: the rows alone, the current row the first, the anchor the last; Shift moves the top end")
unittest
{
    RowPicks p;
    p.pick(3, Pick.replace);
    assert(p.assign([RowRange(10, 14)]) && p.ranges.ranges == [RowRange(10, 14)] && p.current == 10 && p.anchor == 14);
    assert(!p.assign([RowRange(10, 14)]), "the same: nothing changed");
    p.pick(11, Pick.extend);
    assert(p.ranges.ranges == [RowRange(11, 14)], "Shift+Down lets the first row go, the others stay");
}

@("RowPicks.rowLeft, rowCame: the others stay picked; a current row or an anchor that left is the next row of its range")
unittest
{
    RowPicks p;
    p.click(10);
    p.pick(14, Pick.extend);
    p.rowLeft(14, 13);
    assert(p.ranges.ranges == [RowRange(10, 13)] && p.current == 13 && p.anchor == 10, "the current one left");
    p.rowCame(3);
    assert(p.ranges.ranges == [RowRange(11, 14)] && p.current == 14 && p.anchor == 11);

    RowPicks up;
    up.click(14);
    up.pick(10, Pick.extend);
    up.rowLeft(14, 13);
    assert(up.current == 10 && up.anchor == 13, "picked from the bottom up");
    up.pick(9, Pick.extend);
    assert(up.ranges.ranges == [RowRange(9, 13)], "Shift goes on from the rows picked");
    up.rowLeft(9, 8);
    assert(up.ranges.ranges == [RowRange(9, 12)] && up.current == 9 && up.anchor == 12, "the top end left: the next one down, not the one above");
    up.rowLeft(5, 4);
    assert(up.ranges.ranges == [RowRange(8, 11)] && up.current == 8 && up.anchor == 11);

    RowPicks drag;
    drag.click(2);
    drag.pick(6, Pick.toggle);
    drag.beginDrag(true);
    drag.dragTo(9);
    drag.rowLeft(9, 8);
    assert(drag.ranges.ranges == [RowRange(2, 2), RowRange(6, 8)]);
    drag.rowCame(0);
    drag.dragTo(8);
    assert(drag.ranges.ranges == [RowRange(3, 3), RowRange(7, 8)], "the rows kept under the drag went with it");
}

@("RowPicks.rowLeft: the current row that left gives its place to the row nearest to it, however it was picked: no jump over the rows")
unittest
{
    RowPicks alone;
    alone.click(99);
    alone.rowLeft(99, 98);
    assert(alone.ranges.ranges == [RowRange(98, 98)] && alone.current == 98 && alone.anchor == 98, "the only one picked: picked in its place");

    RowPicks all;
    all.click(99);
    all.all(100);
    all.rowLeft(99, 98);
    assert(all.ranges.ranges == [RowRange(0, 98)] && all.current == 98 && all.anchor == 98, "not the far end of the rows picked");

    RowPicks apart;
    apart.click(5);
    apart.pick(99, Pick.toggle);
    apart.rowLeft(99, 98);
    assert(apart.ranges.ranges == [RowRange(5, 5)] && apart.current == 98, "the others stay picked, none is added to them");

    RowPicks letGo;
    letGo.click(99);
    letGo.clearRows();
    letGo.rowLeft(99, 98);
    assert(letGo.ranges.empty && letGo.current == 98, "one that was not picked is not picked after it");

    RowPicks none;
    none.click(99);
    none.rowLeft(99, 98, true);
    assert(none.ranges.empty && none.current == 98 && none.anchor == 98, "none picked in its place, as asked: only the place of the keys");

    RowPicks others;
    others.click(5);
    others.pick(99, Pick.toggle);
    others.rowLeft(99, 98, true);
    assert(others.ranges.ranges == [RowRange(5, 5)] && others.current == 98, "the others stay picked all the same");

    RowPicks last;
    last.click(0);
    last.rowLeft(0, -1);
    assert(last.ranges.empty && last.current == -1 && last.anchor == -1, "no row is left");
}

@("RowPicks.dropHead: the rows left stay picked and current where they went; a current row or an anchor gone is none")
unittest
{
    RowPicks p;
    p.click(10);
    p.pick(14, Pick.extend);
    p.dropHead(4);
    assert(p.ranges.ranges == [RowRange(6, 10)] && p.anchor == 6 && p.current == 10);
    p.dropHead(8);
    assert(p.ranges.ranges == [RowRange(0, 2)] && p.anchor == 0 && p.current == 2, "its first rows went: the range starts at the first one left");
    p.pick(5, Pick.extend);
    assert(p.ranges.ranges == [RowRange(0, 5)], "Shift goes on from there, not from the row under the mouse");
    p.pick(2, Pick.replace);
    p.pick(9, Pick.toggle);
    p.pick(2, Pick.toggle);
    p.dropHead(3);
    assert(p.anchor == -1 && p.ranges.ranges == [RowRange(6, 6)], "a row alone, or none: gone with it");
    p.pick(6, Pick.replace);
    p.dropHead(7);
    assert(p.ranges.empty && p.current == -1);

    RowPicks d;
    d.click(5);
    d.beginDrag(true);
    d.dragTo(9);
    d.dropHead(2);
    assert(d.dragTo(9) && d.ranges.ranges == [RowRange(3, 9)], "the drag goes on from the anchor, lower");
}

@("RowPicks: a click picks only its row and makes it current")
unittest
{
    RowPicks picks;
    assert(picks.pick(5, Pick.replace) && picks.pick(7, Pick.replace));
    assert(picks.ranges.ranges == [RowRange(7, 7)] && picks.current == 7 && picks.anchor == 7);
}

@("RowPicks: extend picks from the anchor either way, and without one only the row")
unittest
{
    RowPicks picks;
    picks.pick(10, Pick.replace);
    picks.pick(14, Pick.extend);
    assert(picks.ranges.ranges == [RowRange(10, 14)] && picks.current == 14);
    picks.pick(8, Pick.extend);
    assert(picks.ranges.ranges == [RowRange(8, 10)], "the range starts from the same row again");
    RowPicks fresh;
    fresh.pick(3, Pick.extend);
    assert(fresh.ranges.ranges == [RowRange(3, 3)]);
}

@("RowPicks: toggle adds or removes a row and starts the next range from it, extendAdd keeps the others")
unittest
{
    RowPicks picks;
    picks.pick(2, Pick.replace);
    picks.pick(6, Pick.toggle);
    assert(picks.ranges.ranges == [RowRange(2, 2), RowRange(6, 6)]);
    picks.pick(3, Pick.toggle);
    assert(picks.ranges.ranges == [RowRange(2, 3), RowRange(6, 6)], "adjacent rows join");
    picks.pick(2, Pick.toggle);
    assert(picks.ranges.ranges == [RowRange(3, 3), RowRange(6, 6)]);
    picks.pick(5, Pick.extend);
    assert(picks.ranges.ranges == [RowRange(2, 5)], "from the row of the last toggle");

    RowPicks more;
    more.pick(1, Pick.replace);
    more.pick(10, Pick.toggle);
    more.pick(12, Pick.extendAdd);
    assert(more.ranges.ranges == [RowRange(1, 1), RowRange(10, 12)]);
}

@("RowPicks: a pick says whether anything changed; the same row again changes nothing")
unittest
{
    RowPicks picks;
    assert(picks.pick(4, Pick.replace));
    assert(!picks.pick(4, Pick.replace), "a key at the edge of the log: no news");
    assert(picks.pick(5, Pick.extend) && !picks.pick(5, Pick.extend));
}

@("RowPicks: a click on a row that is picked lets go of all the rows, on another picks only that; a double click's second click does not let go")
unittest
{
    RowPicks picks;
    picks.click(4);
    assert(picks.click(4) && picks.ranges.empty && picks.current == 4 && picks.followed == -1, "the row is not picked, the other table follows none");
    picks.click(4);
    picks.pick(6, Pick.extend);
    assert(picks.click(5) && picks.ranges.empty, "one of many: all of them go, it too");
    picks.pick(4, Pick.replace);
    picks.pick(6, Pick.extend);
    assert(picks.click(9) && picks.ranges.ranges == [RowRange(9, 9)], "a row that is not picked: only it");
    assert(!picks.click(9, false) && picks.ranges.ranges == [RowRange(9, 9)], "the second click of a double one");
}

@("RowPicks: a drag picks from the anchor to the row under the mouse, over the rows kept if asked")
unittest
{
    RowPicks picks;
    picks.pick(2, Pick.replace);
    picks.pick(20, Pick.toggle);
    picks.beginDrag(true);
    assert(picks.dragTo(23) && picks.ranges.ranges == [RowRange(2, 2), RowRange(20, 23)]);
    assert(!picks.dragTo(23), "the same row under the mouse: nothing");
    picks.dragTo(17);
    assert(picks.ranges.ranges == [RowRange(2, 2), RowRange(17, 20)] && picks.current == 17, "back over the base, not over what the drag added");
    picks.pick(5, Pick.replace);
    picks.beginDrag(false);
    picks.dragTo(8);
    assert(picks.ranges.ranges == [RowRange(5, 8)], "the rows before are not kept");
}

@("RowPicks: a context click keeps the rows if it is on one, else picks it; followed is the current row if picked")
unittest
{
    RowPicks picks;
    picks.pick(3, Pick.replace);
    picks.pick(9, Pick.extend);
    assert(picks.keepContext(5) && picks.ranges.ranges == [RowRange(3, 9)] && picks.current == 5);
    assert(picks.followed == 5);
    assert(picks.keepContext(20) && picks.ranges.ranges == [RowRange(20, 20)]);
    assert(picks.clearRows() && picks.followed == -1 && picks.current == 20);
    assert(picks.reset() && picks.current == -1 && picks.anchor == -1 && !picks.reset());
}

@("RowPicks: all picks every row and keeps the anchor and the current row, the first one if there are none; no rows: nothing")
unittest
{
    RowPicks picks;
    assert(!picks.all(0) && picks.current == -1);
    assert(picks.all(10) && picks.ranges.ranges == [RowRange(0, 9)] && picks.anchor == 0 && picks.current == 0);
    assert(!picks.all(10), "again: no news");
    picks.pick(4, Pick.replace);
    assert(picks.all(10) && picks.anchor == 4 && picks.current == 4, "the user's place stays");
    picks.pick(3, Pick.extend);
    assert(picks.ranges.ranges == [RowRange(3, 4)], "Shift with a key goes on from the anchor");
}
