//! The text of rows and of a selection for the clipboard. It reads the model apart from the row cache (a
//! copy may be long and must not push the rows on the screen out), the cells in the order they stand on the screen, each as its
//! text and what it shows (`shownOf`, the rule of the entry too): a part copies a part of what it shows, a whole cell its text.
module ptable.rowcopy;

version (unittest) import ptable.column : TableColumn;
version (unittest) import ptable.testing : tabbed, tabbedUpTo;
import ptable.column : CellTexts;
import ptable.columnset : ColumnSet;
import ptable.layout : Placements;
import ptable.model;
import ptable.rowranges : RowRange;
import ptable.selection : CopiedRows, CopiedText, CopyCell, CopyFormat, rangeText, TextRange;

final class RowCopier
{
    private TableModel _model;
    private ColumnSet _columns;
    private RowData _spare;
    private CopyCell[] _cells;
    private CopyFormat _format;

    /// The texts are joined as `format` says
    this(TableModel model, ColumnSet columns, CopyFormat format)
    {
        _model = model;
        _columns = columns;
        _format = format;
    }

    /// The texts of the selectable cells of an item, in the order they stand: the full text of each and what it shows (`shownOf`);
    /// null for a virtual or lost item. Valid until the next call.
    const(CopyCell)[] cellsOf(size_t item, const(bool)[] wanted, ref const Placements p)
    {
        if (!_model.item(item, _spare, wanted) || _spare.kind == ItemKind.virtual_)
            return null;
        _cells.length = 0;
        assumeSafeAppend(_cells);
        foreach (c; _columns.selectable(p))
        {
            const defIndex = c.defIndex;
            const column = _columns.column(defIndex);
            if (defIndex >= _spare.cells.length)
            {
                _cells ~= CopyCell(CellTexts.init, column);
                continue;
            }
            const cell = &_spare.cells[defIndex];
            _cells ~= CopyCell(CellTexts(cell.text, cast(wstring) shownOf(*cell, column.cellParts)), column);
        }
        return _cells;
    }

    /// The full text of the cell of the column `column` of the model in the row `item`, a head too; "" for a virtual or lost item
    /// or a column the row has no cell of
    wstring cellText(size_t item, size_t column, const(bool)[] wanted)
    {
        if (!_model.item(item, _spare, wanted) || _spare.kind == ItemKind.virtual_ || column >= _spare.cells.length)
            return ""w;
        return _spare.cells[column].text.idup;
    }

    /// The text of a range of the selected text; a cell selected whole is its full text if `wholeCellsInFull`
    wstring ofRange(TextRange range, const(bool)[] wanted, ref const Placements p, bool wholeCellsInFull)
    {
        CopiedRows copied;
        return ofRange(range, wanted, p, wholeCellsInFull, copied);
    }

    /// The same, and how many rows it took of how many the range has (`copied`)
    wstring ofRange(TextRange range, const(bool)[] wanted, ref const Placements p, bool wholeCellsInFull, out CopiedRows copied)
    {
        return rangeText(range, (size_t row) => cellsOf(row, wanted, p), _format, _model.itemCount(), wholeCellsInFull, copied);
    }

    /// The rows of `ranges` (sorted), joined as the format says, in their order: the rows the model has and that are real ones. The text
    /// stops before the row that would make it longer than the limit of the format; a range of millions of rows is read only as far.
    wstring ofRows(const(RowRange)[] ranges, const(bool)[] wanted, ref const Placements p, bool wholeCellsInFull)
    {
        CopiedRows copied;
        return ofRows(ranges, wanted, p, wholeCellsInFull, copied);
    }

    /// The same, and how many rows it took of how many were asked (`copied`)
    wstring ofRows(const(RowRange)[] ranges, const(bool)[] wanted, ref const Placements p, bool wholeCellsInFull, out CopiedRows copied)
    {
        const count = _model.itemCount();
        size_t asked;
        foreach (range; ranges)
            if (range.first < count)
                asked += (range.last < count ? range.last : count - 1) - range.first + 1;
        auto text = CopiedText(_format, asked);
        rowsOfAll: foreach (range; ranges)
        {
            if (range.first >= count)
                break;
            const last = range.last < count ? range.last : count - 1;
            foreach (row; range.first .. last + 1)
            {
                const cells = cellsOf(row, wanted, p);
                if (cells is null)
                    text.skip(); // a virtual one
                else if (!text.add(lineOf(cells, wholeCellsInFull)))
                    break rowsOfAll;
            }
        }
        copied = text.rows;
        return text.text;
    }

    /// The cells of an item, joined as the format says: their full texts if `wholeCellsInFull`, else as they are shown
    wstring ofRow(size_t item, const(bool)[] wanted, ref const Placements p, bool wholeCellsInFull)
    {
        return lineOf(cellsOf(item, wanted, p), wholeCellsInFull);
    }

    private wstring lineOf(const(CopyCell)[] cells, bool wholeCellsInFull)
    {
        wstring line;
        foreach (i, ref cell; cells)
            line ~= (i ? _format.cells : ""w) ~ cell.column.copyCell(cell.texts, wholeCellsInFull);
        return line;
    }
}

@("RowCopier: the rows of ranges, one per line, in their order, none past the end or virtual, and no more than the limit")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;

    auto model = new NumbersModel(10);
    auto columns = new ColumnSet(new ColumnLayout);
    columns.refresh(model.columns());
    const p = placeColumns(columns.columns, new ColumnLayout, 300);
    auto copier = new RowCopier(model, columns, tabbed);
    assert(copier.ofRows([RowRange(1, 2), RowRange(4, 4)], null, p, true) == "1\trow 1\n2\trow 2\n4\trow 4"w);
    assert(copier.ofRows([RowRange(8, 20)], null, p, true) == "8\trow 8\n9\trow 9"w, "the rows the model has");
    assert(copier.ofRows(null, null, p, true) == ""w);
    assert(new RowCopier(model, columns, tabbedUpTo(20)).ofRows([RowRange(0, 9)], null, p, true) == "0\trow 0\n1\trow 1"w,
        "stops before the row that would pass the limit");
}

@("RowCopier: how many rows went into the text of all asked: all of them, or fewer when the limit stopped it")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;

    auto model = new NumbersModel(10);
    auto columns = new ColumnSet(new ColumnLayout);
    columns.refresh(model.columns());
    const p = placeColumns(columns.columns, new ColumnLayout, 300);
    CopiedRows copied;
    new RowCopier(model, columns, tabbed).ofRows([RowRange(1, 2), RowRange(4, 4)], null, p, true, copied);
    assert(copied == CopiedRows(3, 3) && !copied.cut);
    new RowCopier(model, columns, tabbedUpTo(20)).ofRows([RowRange(0, 9)], null, p, true, copied);
    assert(copied == CopiedRows(2, 10) && copied.cut, "the limit stopped it after two");
    new RowCopier(model, columns, tabbed).ofRows([RowRange(8, 20)], null, p, true, copied);
    assert(copied == CopiedRows(2, 2), "the rows the model has are all that was asked");
}

@("RowCopier: the text of one cell by its row and column of the model, none for a row or a column that is not there")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;

    auto model = new NumbersModel(10);
    auto copier = new RowCopier(model, new ColumnSet(new ColumnLayout), tabbed);
    assert(copier.cellText(3, 0, null) == "3"w && copier.cellText(3, 1, null) == "row 3"w);
    assert(copier.cellText(3, 7, null) == ""w && copier.cellText(30, 0, null) == ""w);
}

@("RowCopier: a row is its selectable cells with tabs between, a range is its rows")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;
    import ptable.selection : Position, Selection, textRange;

    auto model = new NumbersModel(5);
    auto columns = new ColumnSet(new ColumnLayout);
    columns.refresh(model.columns());
    const p = placeColumns(columns.columns, new ColumnLayout, 300);
    auto copier = new RowCopier(model, columns, tabbed);
    assert(copier.ofRow(3, null, p, true) == "3\trow 3"w);
    assert(copier.cellsOf(99, null, p) is null, "no such item");
    const range = textRange(Selection(Position(1, 0, 0), Position(2, 1, 5)));
    assert(copier.ofRange(range, null, p, true) == "1\trow 1\n2\trow 2"w);
}

@("RowCopier: a cell with a head is its body, or its full text for a whole cell when asked")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;
    import ptable.selection : Position, Selection, textRange;
    import ptable.testing : DatedModel;

    auto model = new DatedModel(10, 3);
    auto columns = new ColumnSet(new ColumnLayout);
    columns.refresh(model.columns());
    const p = placeColumns(columns.columns, new ColumnLayout, 300);
    auto copier = new RowCopier(model, columns, tabbed);
    assert(copier.ofRow(4, null, p, false) == "t4\trow 4"w);
    assert(copier.ofRow(4, null, p, true) == "d1 t4\trow 4"w);
    const timeCell = textRange(Selection(Position(4, 0, 0), Position(4, 0, 2)));
    assert(copier.ofRange(timeCell, null, p, true) == "d1 t4"w && copier.ofRange(timeCell, null, p, false) == "t4"w);
}

@("RowCopier: a cell with a shown text of its own copies a part of what it shows, its text when selected whole or copied with its row")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;
    import ptable.selection : Position, Selection, textRange;
    import ptable.testing : DatedModel;

    auto model = new DatedModel(10, 3);
    model.labelled = 4;
    auto columns = new ColumnSet(new ColumnLayout);
    columns.refresh(model.columns());
    const p = placeColumns(columns.columns, new ColumnLayout, 300);
    auto copier = new RowCopier(model, columns, tabbed);
    const part = textRange(Selection(Position(4, 1, 2), Position(4, 1, 5)));
    assert(copier.ofRange(part, null, p, true) == "bel"w, "a part of the label, by its offsets");
    const whole = textRange(Selection(Position(4, 1, 0), Position(4, 1, 7)));
    assert(copier.ofRange(whole, null, p, true) == "row 4 0a 0b"w && copier.ofRange(whole, null, p, false) == "label 4"w);
    assert(copier.ofRow(4, null, p, true) == "d1 t4\trow 4 0a 0b"w && copier.ofRow(4, null, p, false) == "t4\tlabel 4"w);
    assert(copier.cellText(4, 1, null) == "row 4 0a 0b"w, "a cell from the menu: its text");
}

@("RowCopier: a row is read once for the copy of rows, and a single row over the limit is cut, not dropped")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;
    import ptable.testing : DatedModel;

    auto model = new DatedModel(10, 3);
    auto columns = new ColumnSet(new ColumnLayout);
    columns.refresh(model.columns());
    const p = placeColumns(columns.columns, new ColumnLayout, 300);
    auto copier = new RowCopier(model, columns, tabbed);
    copier.ofRows([RowRange(2, 4)], null, p, true);
    assert(model.reads[2] == 1 && model.reads[3] == 1 && model.reads[4] == 1, "one read of the model for each");
    auto short_ = new RowCopier(model, columns, tabbedUpTo(4));
    assert(short_.ofRows([RowRange(2, 4)], null, p, true) == "d0 t"w, "a row longer than the limit is cut to it");
}

@("RowCopier: rows with no text take a line each in a copy, the first ones too")
unittest
{
    import ptable.layout : ColumnLayout, placeColumns;

    static final class Blank : NumbersModel
    {
        this() { super(4); }
        override bool item(size_t index, ref RowData row, const(bool)[] wanted)
        {
            const ok = super.item(index, row, wanted);
            row.cells = [CellData(index < 2 ? ""w : "a"w)];
            return ok;
        }

        override TableColumn[] columns()
        {
            return super.columns()[0 .. 1];
        }
    }

    auto columns = new ColumnSet(new ColumnLayout);
    auto model = new Blank;
    columns.refresh(model.columns());
    const p = placeColumns(columns.columns, new ColumnLayout, 300);
    CopiedRows copied;
    assert(new RowCopier(model, columns, tabbed).ofRows([RowRange(0, 3)], null, p, true, copied) == "\n\na\na"w && copied == CopiedRows(4, 4));
    assert(new RowCopier(model, columns, tabbedUpTo(2)).ofRows([RowRange(0, 3)], null, p, true, copied) == "\n"w && copied == CopiedRows(2, 4),
        "the limit counts their ends of lines");
}
