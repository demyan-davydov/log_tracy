//! What a table keeps when its rows change under it (`ModelChange`): the window on the rows it showed, the rows picked and the current one,
//! known by its id, where the rows were told to come to stand. One method for each way the rows change; the store is brought up to date in
//! it, in the order the others need. The table gives it its parts and what it does by itself (`RowChangePorts`); it paints and tells the
//! host nothing. See docs/stories/painted-table.md.
module ptable.rowchanges;

import ptable.destination : Destination;
import ptable.endfollow : Whereabouts;
import ptable.model : ModelChange;
import ptable.rowpicker : RowPicker;
import ptable.rowstore : RowStore;
import ptable.tablepointer : TablePointer;
import ptable.viewport : firstSeenAnchor, RowViewport;

/// Where the table's rows stand, beside the viewport's own state: the table and `RowChanges` share it
final class Standing
{
    Whereabouts placed; /// where the table last put the rows by itself, and whether somebody moved them up since
    Destination goal; /// where the rows are told to come to stand and do not yet surely (none: nowhere): a glide on its way, or a jump to be painted
    bool newList = true; /// the rows are other ones (or not yet any): whether the end is followed is read anew at the next paint
}

/// What the table does of itself as its rows change
struct RowChangePorts
{
    bool delegate(size_t row, out ulong id) rowId; /// the id of the row as the rows are now (`Table.rowId`)
    void delegate() halt; /// what moves the rows by itself stops
    void delegate() dropText; /// the text selected is let go
    void delegate() letPressGo; /// the press was on rows that are gone
    void delegate() forgetPicks; /// nothing is picked, selected or pressed any more
}

final class RowChanges
{
    private RowStore _store;
    private RowViewport _viewport;
    private RowPicker _picker;
    private TablePointer _mouse;
    private Standing _standing;
    private RowChangePorts _ports;
    // The current row by its id, read whenever it moves (`currentMoved`): what a reorder finds it by, the rows at its index being
    // others by then
    private RowKey _current;

    this(RowStore store, RowViewport viewport, RowPicker picker, TablePointer mouse, Standing standing)
    {
        _store = store;
        _viewport = viewport;
        _picker = picker;
        _mouse = mouse;
        _standing = standing;
    }

    /// Sets what the table does of itself: before the first change
    void ports(RowChangePorts ports)
    {
        _ports = ports;
    }

    /// The current row moved (`PickPorts.moved`), -1 for none: its id is read now, while the rows are those the index was of
    void currentMoved(long row)
    {
        _current = RowKey.init;
        if (row >= 0)
            _current.known = _ports.rowId(cast(size_t) row, _current.id);
    }

    /// The rows are other ones (`ModelChange.Kind.everything`), the store brought up to date already: they start at their top, nothing
    /// is picked. `keepsFollowing`: the same rows read anew while the table follows its end, which goes on
    void replaced(bool keepsFollowing)
    {
        _ports.halt(); // what coasted along the old ones is over
        _viewport.forgetPlace(); // the place kept would be a row of the old list
        _viewport.dropPending();
        _viewport.scrollToRow(0, 0);
        if (keepsFollowing)
            _standing.placed.put(_viewport.state); // no list of another's, nor a move; the next paint puts the end in view
        else
            _standing.newList = true;
        _ports.forgetPicks(); // the same numbers are other rows now (the host hears only a press cancelled, a leave of the mouse)
    }

    /// The rows from `change.first` on replaced as they grew (`ModelChange.Kind.tailReplaced`), each with its id: the window
    /// stays, as does a scroll under way (its moves are pixels, the rows above `first` the same); all that is picked stays if it
    /// is above the rows replaced (`picksFrom`), else the current row alone, by its id, nobody told (the same row). A current row among them
    /// that was not picked is no reason to let go of the others, nor is it picked now
    void tailReplaced(const ModelChange change)
    {
        const current = _current;
        const picked = _picker.selected >= 0;
        const touched = picksFrom(change.first);
        _store.modelChanged(change);
        size_t at;
        const found = rowOf(current, at);
        if (!touched)
            _picker.tailReplaced(change.first, found ? at : -1);
        else
        {
            _ports.forgetPicks();
            if (found)
                _picker.restore(at, picked);
        }
        _standing.goal.replacedFrom(change.first); // a glide to a row that is no more goes its pixels and lands on none
        // `placed` stays: the table moved nothing (Table.followStep)
    }

    /// One row came at `change.first` (`ModelChange.Kind.rowCame`): the window stays on the rows it showed; the rows picked stay so, numbered
    /// as they are now, nobody told (the current row is the same row). The text selected and a press stay if they are above it
    void rowCame(const ModelChange change)
    {
        const row = change.first;
        const held = heldFrom(row);
        _store.modelChanged(change);
        const before = _viewport.state;
        _viewport.rowCame(row);
        _standing.placed.rowCame(row, before, _viewport.state); // the table moved the rows, nobody else did
        letGo(held);
        _picker.rowCame(row);
        _standing.goal.replacedFrom(row); // as in tailReplaced
    }

    /// The row `change.first` left (`ModelChange.Kind.rowLeft`): as `rowCame`; if it was the current one, the row nearest to it is
    /// current instead (`RowPicker.rowLeft`)
    void rowLeft(const ModelChange change)
    {
        const row = change.first;
        const held = heldFrom(row);
        _store.modelChanged(change);
        const before = _viewport.state;
        _viewport.rowLeft(row);
        _standing.placed.rowLeft(row, before, _viewport.state);
        letGo(held);
        _picker.rowLeft(row, _store.itemCount(), change.leavesNonePicked);
        _standing.goal.replacedFrom(row);
    }

    /// The same rows in another order, maybe with more (`ModelChange.Kind.reordered`), each with its id: the current row is the same row again, alone
    /// (picked if it was) and not shown, nobody told (`TableEvents.rowSelected` gave the host its id, which is the same; told, the host
    /// would take it for a pick of the user's); the row the user
    /// saw first (`firstSeenAnchor`) stands where it stood, unless the table follows the end (it goes on). What else was picked, the text selected, a press, a scroll under way, a place kept:
    /// gone with the old order. An id not found (the model broke its promise): at the top, nothing current. The id of the row seen
    /// is that of the row the last pass read, the store not brought up to date (`Table.rowId` would: it may let the rows go and read
    /// them again of the model, in the new order already): what the user saw
    void reordered(const ModelChange change, bool followsEnd)
    {
        const seen = firstSeenAnchor(_viewport.slots, _viewport.height);
        const seenKey = seen.valid ? heldKeyOf(seen.row) : RowKey.init;
        const current = _current;
        const picked = _picker.selected >= 0;
        _store.modelChanged(change);
        _ports.halt();
        _viewport.forgetPlace();
        _viewport.dropPending();
        _ports.forgetPicks();
        size_t at;
        if (rowOf(current, at))
            _picker.restore(at, picked); // nobody is told, as of rows gone from the top: the same row
        if (followsEnd)
            return; // the end stays in view: the next paint puts it there
        if (rowOf(seenKey, at))
            _viewport.scrollToRow(at, seen.at);
        else
        {
            _viewport.scrollToRow(0, 0);
            _standing.newList = true;
        }
        _standing.placed.put(_viewport.state); // no move of the user's
    }

    /// The rows before `gone` went from the top (`ModelChange.Kind.headGone`), the store brought up to date already: the window stays on the
    /// rows it showed (at the top if its first one went), what is picked of the rows left stays with them (nobody is told: the current
    /// row is the same row or none). Following the end goes on: the table moved the rows, nobody else did. The text selected and
    /// the press are the table's to move
    void headGone(size_t gone)
    {
        const before = _viewport.state;
        _standing.goal.dropHead(gone);
        if (_viewport.dropHead(gone))
            _ports.halt(); // what coasted along the rows on screen is over: they went
        _standing.placed.dropHead(gone, before, _viewport.state);
        _picker.dropHead(gone);
    }

    // The text selected and the press that rows moved under
    private struct Held
    {
        bool text, press;
    }

    private Held heldFrom(size_t row) const
    {
        return Held(textFrom(row), pressFrom(row));
    }

    private void letGo(Held held)
    {
        if (held.text)
            _ports.dropText();
        if (held.press)
            _ports.letPressGo();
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

    // The id of a row the last pass read (on the screen), as the pass read it
    private RowKey heldKeyOf(size_t row)
    {
        auto e = _store.entry(row);
        return e.valid ? RowKey(true, e.data.id) : RowKey.init;
    }

    // The row of `key` in the rows as they are now: false for none, or one the model has no more
    private bool rowOf(const RowKey key, out size_t row)
    {
        return key.known && _store.model.indexOf(key.id, row);
    }
}

// A row by its id (`RowData.id`); not known: no row
private struct RowKey
{
    bool known;
    ulong id;
}
