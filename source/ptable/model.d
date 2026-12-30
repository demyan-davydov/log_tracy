//! What a table is given to show: the model of its rows (`TableModel`), the data of a row (`RowData`)
//! and what a model tells when it changes. The table asks, it keeps no rows: the cells are read again
//! by their row. Nothing here knows of logs: a row is cells of text and *extra data*, an opaque pair
//! of a number and a pointer the table carries from the model to the painter without reading it. See docs/stories/painted-table.md.
//!
//! The words of the texts of a cell, kept by every comment of the package:
//! - text: the model's text of a cell, what a copy of the whole cell gives; a head is cut from it;
//!   `full` only where it stands against a part in a copy.
//! - head / body: only the two parts `CellPartsExtractor` cuts of the text.
//! - shown: what the cell shows: the column's own shown text (`CellData.shown`), else the body (`shownOf`).
//!   Positions, the layout, the drawing, the hit tests and the parts copied are in it.
//! In the entry of the table (ptable/rowreader) a cell keeps only what it shows: there `CellData.text` is the shown text.
module ptable.model;

import ptable.cellparts : CellPartsExtractor;
import ptable.column : TableColumn;
import ptable.layout : ColumnDef;

/// A real row of the data, or one the model adds (a separator with a date, a mark of a gap)
enum ItemKind : ubyte
{
    real_,
    virtual_,
}

/// A part of a cell with data for the painter (what a search found and by which chip, a link). The model gives it in UTF-16
/// units of the text (`CellData.text`), and none for a cell with a shown text of its own; the entry of the table has it in
/// units of what the cell shows (ptable/rowreader)
struct Fragment
{
    size_t start, end;
    Extra extra;
}

/// What the model attaches to a row, a cell or a column for the painter, and the table never reads:
/// flags, a kind, a level, a pointer to something of the application's own. The two sides agree on what
/// it means; for the table it is only carried.
struct Extra
{
    ulong bits;
    const(void)* pointer;
}

/// The text of a cell and what the model attaches to it. In the entry of the table (ptable/rowreader) `text` is what the cell
/// shows, `shown` and `ownShown` unset: `shownOf` is a rule of the model's cells
struct CellData
{
    wstring text;
    Extra extra;
    /// What the cell shows when it is not the body of its text (`ownShown`): a slice of the text or a text of its own
    wstring shown;
    bool ownShown; /// `shown` is the column's own shown text of this cell, an empty one too
}

/// What the cell `cell` of a column whose cells consist of `parts` shows: its own shown text, else the body of its text. The one
/// rule of the entry (RowReader) and of the copy (RowCopier): the offsets of a selection and the parts copied are in the same text
const(wchar)[] shownOf(return ref const CellData cell, immutable CellPartsExtractor parts) pure nothrow @nogc @safe
{
    return cell.ownShown ? cell.shown : parts.body(cell.text);
}

/// What a model gives for an item
struct RowData
{
    ItemKind kind;
    /// Stable while the data lives: the same row has the same id after the model changed, a table keeps
    /// its selection and its place by it. Virtual items have ids of their own.
    ulong id;
    Extra extra; /// whatever the painter needs to know of the row: its level, a mark of the application
    CellData[] cells; /// in the order of `TableModel.columns`; a virtual item may have fewer
    Fragment[][] fragments; /// by cell, for the cells that have some; may be empty
    size_t span; /// the columns a virtual item's first cell spans, 0: all
}

/// What changed in a model
struct ModelChange
{
    enum Kind : ubyte
    {
        everything, /// start again: the data, the columns, the count; the table is at its top (the columns stay where they are)
        count, /// items were added or removed from `first` on
        rows, /// the items from `first` to `last` (not including) changed, their count did not
        columns, /// the columns changed
        looks, /// the rows look another way (a mark, a color the world outside them gives), their texts and heights the same: read again
        /// the items before `last` went from the top (`first` is 0); the others are the same items, `last` lower now. What the
        /// table keeps of them (the place of the window, the rows picked, the text selected, the press) goes with them
        headGone,
        /// the same items in another order, maybe with more come among them: each with the id it had (`RowData.id`), `indexOf` answers by the new order
        /// already. The table keeps its current row and the row it showed first by their ids (`RowChanges.reordered`). `first`,
        /// `last` and `keepsFollowing` are not used
        reordered,
        /// the items from `first` on are others, and there may be more; those before it the same, each item with the id it
        /// had, `indexOf` answering by the new order already (a log sorted by time whose records were merged as it grew).
        /// The table's window stays where it was, as does a scroll under way; what is picked stays if all of it is before
        /// `first`, else the current row alone, by its id (`RowChanges.tailReplaced`). `last` and `keepsFollowing` are not used
        tailReplaced,
        /// one item came at `first`, the numbers from there on are one more; others may have come after the last (a record that came
        /// into the view as its text grew). The table's window stays on the rows it showed, as does a scroll under way; the rows picked stay
        /// picked, the one that came is not (`RowChanges.rowCame`). `last` and `keepsFollowing` are not used
        rowCame,
        /// the item `first` went, the numbers after it are one less; others may have come after the last. As `rowCame`; if the row that
        /// went was the current one, the row nearest to it is now, picked in its place or not by `leavesNonePicked` (`RowPicks.rowLeft`)
        rowLeft,
    }

    Kind kind;
    size_t first, last;
    /// of `everything`: the same rows read anew (a log opened again), not another list: following the end goes on
    bool keepsFollowing;
    /// of `rowLeft`: when the only row picked went, none is picked after it, the nearest one is only current (the keys go on from it)
    bool leavesNonePicked;
}

alias ModelListener = void delegate(const ModelChange change);

/// The rows of a table. Called on the thread of the window only.
interface TableModel
{
    /// The items to show: rows and virtual items, all of them, hidden ones are not here (that is the
    /// model's to decide)
    size_t itemCount();

    /// The columns, in their order; the payload column that takes the rest is the `flex` one
    TableColumn[] columns();

    /// Fills `row` with the item `index`; false if there is none (the data changed since the count
    /// was read, the file is lost): the table shows an empty row. The arrays of `row` are the model's
    /// to reuse and the texts in it only have to live until the next call: the table copies what it keeps.
    /// `wanted[i]` says whether the cell of the column `i` is needed (a hidden column is not): the model
    /// need not format the others and leaves them empty; a `wanted` shorter than the columns means yes.
    bool item(size_t index, ref RowData row, const(bool)[] wanted);

    /// The index of the item with `rowId`, false if the model has none
    bool indexOf(ulong rowId, out size_t index);

    /// Calls `listener` when the model changes; the handle is for `unsubscribe`
    size_t subscribe(ModelListener listener);
    void unsubscribe(size_t handle);
}

version (unittest)
{
    /// A model of rows made of the numbers: for the tests of the tables
    class NumbersModel : TableModel
    {
        size_t count;
        size_t base; /// the number of the item 0: those before it went from the top (`dropHead`)
        ulong[] order; /// the number of each item when set (`reorder`), else `base` + its index
        double line = 14; /// the height of the text of its columns
        ModelListener[size_t] listeners;
        size_t nextHandle;

        this(size_t count)
        {
            this.count = count;
        }

        size_t itemCount() { return count; }

        TableColumn[] columns()
        {
            import ptable.testing : withBoxes;

            return withBoxes([ColumnDef("n", "N"), ColumnDef("text", "Text", 24, true)], line);
        }

        bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            import std.conv : to;

            if (index >= count)
                return false;
            const n = order.length ? order[index] : base + index;
            row.id = n;
            row.kind = ItemKind.real_;
            row.cells = [CellData(n.to!wstring), CellData("row "w ~ n.to!wstring)];
            return true;
        }

        bool indexOf(ulong rowId, out size_t index)
        {
            import std.algorithm.searching : countUntil;

            if (order.length)
            {
                const at = order.countUntil(rowId);
                index = at >= 0 ? cast(size_t) at : 0;
                return at >= 0;
            }
            index = cast(size_t)(rowId - base);
            return rowId >= base && rowId - base < count;
        }

        /// The items show the numbers of `numbers` (as many as there are items, or more): tells the table they were reordered
        void reorder(ulong[] numbers)
        {
            order = numbers;
            count = numbers.length;
            tell(ModelChange(ModelChange.Kind.reordered));
        }

        /// The items show the numbers of `numbers`, of which there may be more: the rows from `first` on replaced as the
        /// rows grew (`ModelChange.Kind.tailReplaced`)
        void reorderGrown(ulong[] numbers, size_t first)
        {
            order = numbers;
            count = numbers.length;
            tell(ModelChange(ModelChange.Kind.tailReplaced, first));
        }

        /// The items show the numbers of `numbers`: one came at the row `row`
        void rowCame(ulong[] numbers, size_t row)
        {
            order = numbers;
            count = numbers.length;
            tell(ModelChange(ModelChange.Kind.rowCame, row));
        }

        /// The items show the numbers of `numbers`: the row `row` left (`leavesNonePicked`: `ModelChange.leavesNonePicked`)
        void rowLeft(ulong[] numbers, size_t row, bool leavesNonePicked = false)
        {
            order = numbers;
            count = numbers.length;
            ModelChange change = {kind: ModelChange.Kind.rowLeft, first: row, leavesNonePicked: leavesNonePicked};
            tell(change);
        }

        size_t subscribe(ModelListener listener)
        {
            listeners[nextHandle] = listener;
            return nextHandle++;
        }

        void unsubscribe(size_t handle)
        {
            listeners.remove(handle);
        }

        /// Tells the listeners `change`
        void tell(ModelChange change)
        {
            foreach (l; listeners.values)
                l(change);
        }

        /// The model grows: tells the table
        void append(size_t more)
        {
            const first = count;
            count += more;
            foreach (l; listeners.values)
                l(ModelChange(ModelChange.Kind.count, first, count));
        }

        /// The first `gone` items go from the top: tells the table
        void dropHead(size_t gone)
        {
            base += gone;
            count -= gone;
            foreach (l; listeners.values)
                l(ModelChange(ModelChange.Kind.headGone, 0, gone));
        }
    }
}

@("TableModel: a table asks an item by its index and finds it again by its id")
unittest
{
    auto model = new NumbersModel(5);
    RowData row;
    assert(model.item(3, row, null) && row.id == 3 && row.cells[1].text == "row 3");
    assert(!model.item(5, row, null), "no such row");
    size_t index;
    assert(model.indexOf(row.id, index) && index == 3);
    assert(!model.indexOf(99, index));
}

@("shownOf: the column's own shown text, an empty one too, else the body of the text")
unittest
{
    import ptable.cellparts : HeadedCellPartsExtractor, firstSpace, trivialCellParts;

    auto timed = new immutable HeadedCellPartsExtractor(&firstSpace);
    const plain = CellData("2026/11/18 12:00"w);
    assert(shownOf(plain, timed) == "12:00" && shownOf(plain, trivialCellParts) == "2026/11/18 12:00", "the body");
    const labelled = CellData("FLDA 3 0a 0b"w, Extra.init, "3 / 9"w, true);
    assert(shownOf(labelled, timed) == "3 / 9" && shownOf(labelled, trivialCellParts) == "3 / 9", "its own, whatever the parts");
    const empty = CellData("hidden"w, Extra.init, ""w, true);
    assert(shownOf(empty, trivialCellParts).length == 0, "an empty own shown text is no body");
}

@("TableModel: the listeners hear the model grow until they unsubscribe")
unittest
{
    auto model = new NumbersModel(2);
    ModelChange[] seen;
    const handle = model.subscribe((const ModelChange c) { seen ~= c; });
    model.append(3);
    model.unsubscribe(handle);
    model.append(1);
    assert(seen == [ModelChange(ModelChange.Kind.count, 2, 5)]);
}
