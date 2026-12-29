//! How a table's model turns the views of a document it hears (ui/view_listeners) into `ModelChange`s, and where its rows begin
//! among the positions of the view. Free of Sciter. The rule is that of ReadyView.dataVersion (ui/main_view_fsm): under one version
//! a view grows at its end, the ring of a stream lets rows go from its top (`headGone`), a row comes or goes in place (`recount`,
//! `textGrown`), a new version replaces it; the version
//! right after (or a few after, told as one: ViewVersion.steps), of its records reordered (ViewVersion.reordering), is the rows there were, and maybe more, in another order
//! (`reordered`: a log that grows had records that waited for a batch), or the rows there were and more as records were merged into a sorted log (Reorder.tailMerged: the window stays where it was).
module ui.log_table.view_events;

import ptable.model : ModelChange;
import ui.reordering : Reorder, Reordering;
import ui.view_listeners : ViewVersion;

/// Turns the views shown into the changes of one model: rows appended under the same version, rows gone from the top when the
/// ring of a stream let them go, the same rows reordered when the next version is of them in another order
/// (ViewVersion.reordering) or the rows there were and more as records were merged into it (Reorder.tailMerged), everything
/// else when the view was replaced or has no content. The rows of the model are the
/// positions of the view from its first one (the first it was told: `begin`, a view replaced, a trim): a row `i` is the position
/// `first + i`
struct ViewChangeTracker
{
    private bool _known;
    private uint _version;
    private size_t _count; // the rows the model was told it has
    private size_t _first; // the position of the row 0

    /// The model starts on the view `shown` as it is, its positions end at `end` and begin at `first`: what it has now is
    /// read of it, what comes after is told
    void begin(ViewVersion shown, size_t end, size_t first)
    {
        _first = first;
        _known = shown.has;
        _version = shown.value;
        _count = rows(end);
    }

    /// The views told next are of another document in the place of the one heard: their versions start anew
    void restart()
    {
        _known = false;
    }

    /// The rows of a view whose positions end at `end`: those from its first one
    size_t rows(size_t end) const pure nothrow @nogc @safe
    {
        return end > _first ? end - _first : 0;
    }

    /// The position of the row `row`
    size_t positionOf(size_t row) const pure nothrow @nogc @safe
    {
        return _first + row;
    }

    /// The row of the position `position`; false for one before the first (gone)
    bool rowOf(size_t position, out size_t row) const pure nothrow @nogc @safe
    {
        if (position < _first)
            return false;
        row = position - _first;
        return true;
    }

    /// `shown` is the view now, its positions end at `end` and begin at `first`. Returns false if the table has nothing to hear.
    bool next(ViewVersion shown, size_t end, size_t first, out ModelChange change)
    {
        // The first position of a view never goes back under one version: an earlier one is of a view
        // built anew whose version happens to be the same (a document opened anew in the tab)
        const replaced = !shown.has || !_known || shown.value != _version || first < _first || rows(end) < _count;
        const firstBefore = _first;
        if (replaced)
            _first = first; // a view built anew begins at its own first, lower too
        const count = rows(end);
        scope (exit)
        {
            _known = shown.has;
            _version = shown.value;
            _count = count;
        }
        if (replaced)
        {
            // Only if the version heard is among those reordered (the one before, or further back: ViewVersion.steps), and of
            // as many rows from the same first or more (records that waited for a batch or came meanwhile): else something more changed
            const how = shown.reordering.how;
            const reordered = how != Reorder.none && count >= _count && _known && isReorderedFrom(shown, _version) && first == firstBefore;
            change = ModelChange(!reordered ? ModelChange.Kind.everything
                : how == Reorder.tailMerged ? ModelChange.Kind.tailReplaced : ModelChange.Kind.reordered);
            size_t row;
            if (change.kind == ModelChange.Kind.tailReplaced)
                change.first = rowOf(shown.reordering.from, row) ? row : 0; // the first row replaced; 0: gone
            return true;
        }
        if (count == _count)
            return false;
        change = ModelChange(ModelChange.Kind.count, _count, count);
        return true;
    }

    // The content of `shown` is that of the version `heard`, reordered
    private static bool isReorderedFrom(ViewVersion shown, uint heard) pure nothrow @nogc @safe
    {
        return shown.value > heard && shown.value - heard <= shown.steps;
    }

    /// An anchor brought a row into the view, or took one out of it, under the same version: its positions end at `end` now.
    /// Returns the rows it has now, for the caller to tell the model; what is appended next is counted from them
    size_t recount(size_t end)
    {
        return _count = rows(end);
    }

    /// What a text grown made of the row of its message
    enum GrownRow : ubyte
    {
        stayed, /// it is where it was: it reads otherwise
        came, /// into the view
        left,
    }

    /// The text of the record at `position` grew: its row there `moved` so, under the same version, whose positions end at `end`
    /// now. A row that stayed is read again; one that came or left is told as such, what is appended next counted after it, but
    /// after the rows the model was told of it is among the rows appended, counted with them. Returns false if the model has
    /// nothing to hear: no row more of those, a row that stayed not told yet, or a row gone from the top
    bool textGrown(size_t position, GrownRow moved, size_t end, out ModelChange change)
    {
        size_t row;
        const held = rowOf(position, row);
        if (!held || row >= _count && moved == GrownRow.stayed)
            return false;
        if (moved != GrownRow.stayed)
        {
            const told = _count;
            _count = rows(end);
            change = row >= told ? ModelChange(ModelChange.Kind.count, told, _count)
                : ModelChange(moved == GrownRow.came ? ModelChange.Kind.rowCame : ModelChange.Kind.rowLeft, row);
            return row < told || _count != told;
        }
        change = ModelChange(ModelChange.Kind.rows, row, row + 1);
        return true;
    }

    /// The head of the log went: the view begins at `first` now, read of it. Rows went from the top if it begins later than the
    /// model's row 0; one that begins earlier was built anew (its `next` starts again)
    bool headTrimmed(size_t first, out ModelChange change)
    {
        if (first <= _first)
            return false;
        const gone = first - _first;
        _first = first;
        _count = _count > gone ? _count - gone : 0;
        change = ModelChange(ModelChange.Kind.headGone, 0, gone);
        return true;
    }
}

@("ViewChangeTracker: rows appended under the same version are a count change from the old count")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    assert(t.next(ViewVersion(true, 1), 10, 0, c) && c.kind == ModelChange.Kind.everything, "the first one is a start");
    assert(t.next(ViewVersion(true, 1), 25, 0, c) && c == ModelChange(ModelChange.Kind.count, 10, 25));
    assert(!t.next(ViewVersion(true, 1), 25, 0, c), "nothing new");
}

@("ViewChangeTracker: a new version, a view without content or a smaller count start again")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.next(ViewVersion(true, 1), 10, 0, c);
    assert(t.next(ViewVersion(true, 2), 10, 0, c) && c.kind == ModelChange.Kind.everything, "replaced by a filter");
    assert(t.next(ViewVersion(false, 0), 0, 0, c) && c.kind == ModelChange.Kind.everything, "cancelled");
    assert(t.next(ViewVersion(true, 2), 5, 0, c) && c.kind == ModelChange.Kind.everything, "back, the version is not trusted");
    assert(t.next(ViewVersion(true, 2), 3, 0, c) && c.kind == ModelChange.Kind.everything, "it only grows under a version");
}

@("ViewChangeTracker: a row an anchor took out or brought in is no other list: rows appended after it are counted from what it left")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.next(ViewVersion(true, 1), 10, 0, c);
    assert(t.recount(9) == 9, "taken out");
    assert(!t.next(ViewVersion(true, 1), 9, 0, c), "told already");
    assert(t.next(ViewVersion(true, 1), 10, 0, c) && c == ModelChange(ModelChange.Kind.count, 9, 10), "as many came as left");
    assert(t.recount(11) == 11 && !t.next(ViewVersion(true, 1), 11, 0, c), "brought in");
}

@("ViewChangeTracker: rows gone from the top under one version are told gone, the rows after grow from the count left")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.begin(ViewVersion.init, 0, 0);
    t.next(ViewVersion(true, 1), 10, 0, c);
    assert(t.headTrimmed(4, c) && c == ModelChange(ModelChange.Kind.headGone, 0, 4));
    assert(t.rows(10) == 6 && t.positionOf(0) == 4);
    size_t row;
    assert(t.rowOf(7, row) && row == 3 && !t.rowOf(3, row), "a position gone has no row");
    assert(t.next(ViewVersion(true, 1), 12, 4, c) && c == ModelChange(ModelChange.Kind.count, 6, 8), "grown from what was left");
    assert(!t.headTrimmed(4, c), "told once: the view begins where the model does");
}

@("ViewChangeTracker: a view that begins earlier under the same version was replaced: the head never goes back")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.begin(ViewVersion.init, 0, 5);
    t.next(ViewVersion(true, 2), 5, 5, c); // a filtered view whose rows all went
    // The document opened anew in the tab: its view has the version the old one had
    assert(t.next(ViewVersion(true, 2), 20, 0, c) && c.kind == ModelChange.Kind.everything);
    assert(t.positionOf(0) == 0 && t.rows(20) == 20);
}

@("ViewChangeTracker: a view built anew begins at its own first; a trim told after it, of the view it replaced, changes nothing")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.begin(ViewVersion.init, 0, 5);
    t.next(ViewVersion(true, 1), 20, 5, c);
    assert(t.rows(20) == 15, "a view subscribed to after a trim begins at its first");
    assert(t.next(ViewVersion(true, 2), 3, 0, c) && c.kind == ModelChange.Kind.everything && t.positionOf(0) == 0, "a filter: from 0");
    assert(!t.headTrimmed(0, c), "the trim was of the view replaced: this one begins at 0");
    assert(t.next(ViewVersion(true, 3), 30, 8, c) && t.positionOf(0) == 8, "no filter: from the first record left");
}

@("ViewChangeTracker: the rows of the version before reordered, more of them maybe, are told as such; anything else is a new list")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.next(ViewVersion(true, 1), 10, 0, c);
    assert(t.next(ViewVersion(true, 2, Reordering(Reorder.sameRows)), 10, 0, c) && c.kind == ModelChange.Kind.reordered, "the same rows reordered");
    assert(!t.next(ViewVersion(true, 2, Reordering(Reorder.sameRows)), 10, 0, c), "shown again, marked as each view of its version: nothing new");
    assert(t.next(ViewVersion(true, 3, Reordering(Reorder.sameRows)), 12, 2, c) && c.kind == ModelChange.Kind.everything,
        "as many rows from another first: other rows");
    assert(t.next(ViewVersion(true, 5, Reordering(Reorder.sameRows)), 12, 2, c) && c.kind == ModelChange.Kind.everything,
        "a version between was not heard (a filter, a second change of the order): a new list");
    assert(t.next(ViewVersion(true, 6, Reordering(Reorder.sameRows)), 14, 2, c) && c.kind == ModelChange.Kind.reordered,
        "the rows there were and more: those that waited for a batch, back in the order of the file");
    assert(t.rows(14) == 12);
    assert(t.next(ViewVersion(true, 7, Reordering(Reorder.sameRows)), 13, 2, c) && c.kind == ModelChange.Kind.everything, "never fewer");
    assert(t.next(ViewVersion(false, 0), 0, 0, c) && c.kind == ModelChange.Kind.everything);
    assert(t.next(ViewVersion(true, 1, Reordering(Reorder.sameRows)), 0, 0, c) && c.kind == ModelChange.Kind.everything, "no content before");
}

@("ViewChangeTracker: the version after, reordered as the rows grew (tailReplaced), may have more rows: its tail replaced, keeping the scroll")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.next(ViewVersion(true, 1), 10, 0, c);
    assert(t.next(ViewVersion(true, 2, Reordering(Reorder.tailMerged, 6)), 14, 0, c) && c.kind == ModelChange.Kind.tailReplaced);
    assert(c.first == 6, "the first row replaced: what is picked above it stays");
    assert(t.next(ViewVersion(true, 3, Reordering(Reorder.sameRows)), 15, 0, c) && c.kind == ModelChange.Kind.reordered);
    assert(t.next(ViewVersion(true, 4, Reordering(Reorder.tailMerged)), 12, 0, c) && c.kind == ModelChange.Kind.everything, "never fewer");
}

@("ViewChangeTracker: several reorderings told as one, of the versions since the one heard, are told as such")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.next(ViewVersion(true, 3), 10, 0, c);
    assert(t.next(ViewVersion(true, 6, Reordering(Reorder.tailMerged, 4), 3), 16, 0, c) && c.kind == ModelChange.Kind.tailReplaced
        && c.first == 4);
    assert(t.next(ViewVersion(true, 8, Reordering(Reorder.sameRows), 3), 16, 0, c) && c.kind == ModelChange.Kind.reordered,
        "one of them heard already: a table made between");
    assert(t.next(ViewVersion(true, 11, Reordering(Reorder.sameRows), 2), 16, 0, c) && c.kind == ModelChange.Kind.everything,
        "a version before them was not heard");
}

@("ViewChangeTracker: a model made on a view that is there hears only what comes after")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.begin(ViewVersion(true, 2), 25, 5);
    assert(t.rows(25) == 20 && !t.next(ViewVersion(true, 2), 25, 5, c), "the view it was made on");
    assert(t.next(ViewVersion(true, 2), 27, 5, c) && c == ModelChange(ModelChange.Kind.count, 20, 22));
    t.begin(ViewVersion(false, 0), 0, 0);
    assert(t.next(ViewVersion(true, 1), 3, 0, c) && c.kind == ModelChange.Kind.everything, "made on a view without content");
}

@("ViewChangeTracker: the views of another document in the place of the one heard start again, whatever their version")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.next(ViewVersion(true, 1), 10, 0, c);
    t.restart();
    assert(t.next(ViewVersion(true, 1), 12, 0, c) && c.kind == ModelChange.Kind.everything);
}

@("ViewChangeTracker: a text grown is its row read again, or that row came or left; a row not told yet is counted later")
unittest
{
    ViewChangeTracker t;
    ModelChange c;
    t.begin(ViewVersion(true, 1), 15, 5);
    alias Row = ViewChangeTracker.GrownRow;
    assert(t.textGrown(14, Row.stayed, 15, c) && c == ModelChange(ModelChange.Kind.rows, 9, 10), "the rows begin at position 5");
    assert(!t.textGrown(15, Row.stayed, 16, c), "it came and grew at once");
    assert(!t.textGrown(4, Row.stayed, 16, c), "gone from the top");
    assert(t.textGrown(14, Row.left, 14, c) && c == ModelChange(ModelChange.Kind.rowLeft, 9), "left");
    assert(!t.next(ViewVersion(true, 1), 14, 5, c), "the rows it left are counted");
    assert(t.textGrown(16, Row.came, 17, c) && c == ModelChange(ModelChange.Kind.count, 9, 12), "with two rows not told before it");
    assert(t.next(ViewVersion(true, 1), 18, 5, c) && c == ModelChange(ModelChange.Kind.count, 12, 13));
    assert(!t.textGrown(18, Row.left, 18, c), "it left before it was told");
    assert(t.textGrown(8, Row.came, 20, c) && c == ModelChange(ModelChange.Kind.rowCame, 3), "amid the rows (sorted by time), and one more");
    assert(!t.next(ViewVersion(true, 1), 20, 5, c));
}
