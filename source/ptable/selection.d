//! The text selected across the cells and rows of a table (docs/stories/painted-table.md). Pure, no Sciter.
//!
//! A selection is an anchor (where the drag began) and a focus (where the mouse is now). A
//! position is the row of the view, the cell of the row (as the cells stand on the screen) and a
//! place between two characters of what that cell shows (`Position.at`, a caret; ptable/model: the words); the text between
//! the two ends is selected, `[start, end)`. And the text of a copy, of the text selected and of whole rows (ptable/rowcopy) alike: rows
//! joined up to the limit of the format, counted (`CopiedText`, `CopiedRows`).
module ptable.selection;

version (unittest) import ptable.testing : plainText, tabbed, tabbedUpTo;
import ptable.column : CellTexts, TableColumn;

import std.algorithm.comparison : max, min;

public import ptable.column : Position;

/// Where a drag began and where it is
struct Selection
{
    Position anchor, focus;
}

/// The selection after the rows before `gone` went from the top: an end left is `gone` rows lower, an end that went is the start
/// of the first row left (the rest of the text stays selected). False if both went: nothing of it is left
bool dropHead(ref Selection selection, size_t gone) pure nothrow @nogc @safe
{
    static bool shift(ref Position at, size_t gone)
    {
        if (at.row < gone)
        {
            at = Position(0, 0, Position.begin);
            return false;
        }
        at.row -= gone;
        return true;
    }

    const anchorLeft = shift(selection.anchor, gone);
    const focusLeft = shift(selection.focus, gone);
    return anchorLeft || focusLeft;
}

/// The selection in the order of the text
struct TextRange
{
    Position start, end;
}

TextRange textRange(const Selection selection) pure nothrow @nogc @safe
{
    return selection.anchor <= selection.focus ? TextRange(selection.anchor, selection.focus)
        : TextRange(selection.focus, selection.anchor);
}

private bool cellInRange(const TextRange range, size_t row, size_t col) pure nothrow @nogc @safe
{
    const cell = Position(row, col, 0);
    return cell >= Position(range.start.row, range.start.col, 0) && cell <= Position(range.end.row, range.end.col, 0);
}

/// The selected part of the cell `col` of the row `row` whose text has `length` units: [from, to)
struct Part
{
    bool any;
    size_t from, to;
}

Part cellPart(const TextRange range, size_t row, size_t col, size_t length) pure nothrow @nogc @safe
{
    if (length == 0 || !cellInRange(range, row, col))
        return Part.init;
    const from = row == range.start.row && col == range.start.col ? min(range.start.at, length) : 0;
    const to = row == range.end.row && col == range.end.col ? min(range.end.at, length) : length;
    return to > from ? Part(true, from, to) : Part.init;
}

/// How a copy joins its texts: what stands between two cells of a row and between two rows, and the most characters it takes
/// (whole rows of it; a single row over it is cut). The host's: the table knows no tab or new line
struct CopyFormat
{
    wstring cells;
    wstring rows;
    size_t limit;
}

/// A cell's texts for a copy: its full text and what it shows, and its column
struct CopyCell
{
    CellTexts texts;
    const(TableColumn) column; /// the column the cell is of: it cuts the text for the clipboard
}

/// How many rows a copy took of how many it was asked for (those the model has, less the ones that have no text to give, met before it
/// stopped): fewer when the limit of the format stopped it
struct CopiedRows
{
    size_t copied;
    size_t asked;
    bool part; /// the only row copied is over the limit by itself: only its beginning was taken

    bool cut() const
    {
        return copied < asked || part;
    }
}

/// The text of a copy being put together, row after row, at most `format.limit` characters of whole rows; a first row over it by itself is
/// cut, not dropped
struct CopiedText
{
    import std.array : Appender;

    private CopyFormat _format;
    private Appender!wstring _text;
    private CopiedRows _rows;

    this(CopyFormat format, size_t asked)
    {
        _format = format;
        _rows.asked = asked;
    }

    /// One of the rows asked for has no text to give
    void skip()
    {
        --_rows.asked;
    }

    /// The next row; false if there is no room for it, or for more after it
    bool add(wstring line)
    {
        const first = _rows.copied == 0; // not the length of the text: the rows before may be empty
        const length = _text[].length + (first ? 0 : _format.rows.length) + line.length;
        if (length > _format.limit && !first)
            return false;
        if (!first)
            _text ~= _format.rows;
        ++_rows.copied;
        _rows.part = length > _format.limit;
        _text ~= _rows.part ? beginningOf(line, _format.limit) : line;
        return !_rows.part;
    }

    wstring text() const
    {
        return _text[];
    }

    CopiedRows rows() const
    {
        return _rows;
    }

    // At most `limit` units of the line, no pair of them in two
    private static wstring beginningOf(wstring line, size_t limit)
    {
        const inPair = limit > 0 && line[limit] >= 0xDC00 && line[limit] < 0xE000 && line[limit - 1] >= 0xD800 && line[limit - 1] < 0xDC00;
        return line[0 .. inPair ? limit - 1 : limit];
    }
}

/// The selected text for the clipboard: the cells of a row and the rows joined as `format` says, at most its `limit` characters of
/// whole rows (`CopiedText`; `copied`: how many of them). `cellTextsOf(row)` gives the texts of a row's cells, null
/// if the row can't be read (it is left out); `rowCount` is the rows of the view. The offsets of `range` are in what the
/// cells show; a cell selected whole gives its full text (its head too, or the text its own shown text stands for) if `wholeCellsInFull`.
wstring rangeText(const TextRange range, scope const(CopyCell)[] delegate(size_t) cellTextsOf, in CopyFormat format,
    size_t rowCount, bool wholeCellsInFull, out CopiedRows copied)
{
    if (rowCount == 0 || range.start.row >= rowCount)
        return "";
    const last = min(range.end.row, rowCount - 1);
    auto result = CopiedText(format, last - range.start.row + 1);
    foreach (row; range.start.row .. last + 1)
    {
        const cells = cellTextsOf(row);
        if (cells is null)
        {
            result.skip();
            continue;
        }
        wstring line;
        bool firstCell = true;
        foreach (col, ref cell; cells)
        {
            if (!cellInRange(range, row, col))
                continue;
            const part = cellPart(range, row, col, cell.texts.shown.length);
            if (!firstCell)
                line ~= format.cells;
            firstCell = false;
            if (part.any)
                line ~= cell.column.copyPart(cell.texts, part.from, part.to, wholeCellsInFull);
        }
        if (!result.add(line))
            break;
    }
    copied = result.rows;
    return result.text;
}

/// How far in dips the mouse moves from a press before it is a drag selecting text
enum double dragThreshold = 3;

bool isDrag(double pressX, double pressY, double x, double y) pure nothrow @nogc @safe
{
    import std.math : hypot;

    return hypot(x - pressX, y - pressY) >= dragThreshold;
}

@("dropHead: the ends of a selection left are as many rows lower, one gone is the start of the first row left, both gone is none")
unittest
{
    auto s = Selection(Position(9, 2, 4), Position(3, 1, 7));
    assert(dropHead(s, 2) && s == Selection(Position(7, 2, 4), Position(1, 1, 7)));
    assert(dropHead(s, 4) && s == Selection(Position(3, 2, 4), Position(0, 0, Position.begin)), "its start went: from the first row left");
    assert(!dropHead(s, 4), "both went");
}

@("textRange: in the order of the text whichever end was first")
unittest
{
    const a = Position(2, 3, 4), b = Position(2, 5, 0);
    assert(textRange(Selection(a, b)) == TextRange(a, b));
    assert(textRange(Selection(b, a)) == TextRange(a, b));
}

@("cellPart: the text between the two carets, the cells between are whole, others are out")
unittest
{
    const range = TextRange(Position(1, 2, 3), Position(3, 1, 2));
    assert(cellPart(range, 1, 2, 10) == Part(true, 3, 10), "the first cell from its caret");
    assert(cellPart(range, 1, 5, 10) == Part(true, 0, 10), "a later cell of the first row");
    assert(cellPart(range, 2, 0, 4) == Part(true, 0, 4), "a row between");
    assert(cellPart(range, 3, 1, 10) == Part(true, 0, 2), "the end cell up to its caret");
    assert(!cellPart(range, 3, 2, 10).any, "after the end");
    assert(!cellPart(range, 1, 1, 10).any, "before the start");
    assert(!cellPart(range, 2, 0, 0).any, "an empty cell");
}

@("cellPart: the ends of a cell are its limits; two carets at one place select nothing")
unittest
{
    const range = TextRange(Position(0, 1, Position.begin), Position(0, 1, Position.end));
    assert(cellPart(range, 0, 1, 5) == Part(true, 0, 5));
    assert(!cellPart(TextRange(Position(0, 1, 2), Position(0, 1, 2)), 0, 1, 5).any);
}

version (unittest)
{
    // `rangeText` for the tests that ask only for the text
    private wstring rangeText(const TextRange range, scope const(CopyCell)[] delegate(size_t) cellTextsOf, in CopyFormat format,
        size_t rowCount, bool wholeCellsInFull)
    {
        CopiedRows copied;
        return .rangeText(range, cellTextsOf, format, rowCount, wholeCellsInFull, copied);
    }

    // The cells of rows of plain texts
    private const(CopyCell)[][] plainCells(const wstring[][] rows)
    {
        const(CopyCell)[][] cells;
        foreach (row; rows)
        {
            const(CopyCell)[] line;
            foreach (text; row)
                line ~= CopyCell(CellTexts(text, text), plainText);
            cells ~= line;
        }
        return cells;
    }
}

@("rangeText: cells by tabs, rows by new lines, an empty cell keeps its tab")
unittest
{
    const rows = plainCells([["0"w, "aaa", "bbb"], ["1"w, "", "ddd"], ["2"w, "eee", "fff"]]);
    const range = TextRange(Position(0, 1, 1), Position(2, 1, 2));
    const text = rangeText(range, (size_t r) => rows[r], tabbed, rows.length, true);
    assert(text == "aa\tbbb\n1\t\tddd\n2\tee"w, "whole rows between the ends, the cells of the end row up to its end");
}

@("rangeText: the limit stops at whole rows, an unreadable row is left out, the end may outlast the view")
unittest
{
    const rows = plainCells([["aaaa"w], ["bbbb"w], ["cccc"w]]);
    const range = TextRange(Position(0, 0, 0), Position(10, 0, Position.end));
    assert(rangeText(range, (size_t r) => rows[r], tabbed, 3, false) == "aaaa\nbbbb\ncccc");
    assert(rangeText(range, (size_t r) => rows[r], tabbedUpTo(8), 3, false) == "aaaa", "only whole rows within the limit");
    assert(rangeText(range, (size_t r) => r == 1 ? null : rows[r], tabbed, 3, false) == "aaaa\ncccc");
}

@("rangeText: how many rows it took of all selected; a first row over the limit is cut, not dropped, and no character in two")
unittest
{
    const rows = plainCells([["aaaa"w], ["bbbb"w], ["cccc"w]]);
    const range = TextRange(Position(0, 0, 0), Position(10, 0, Position.end));
    CopiedRows copied;
    rangeText(range, (size_t r) => rows[r], tabbed, 3, false, copied);
    assert(copied == CopiedRows(3, 3) && !copied.cut);
    rangeText(range, (size_t r) => rows[r], tabbedUpTo(9), 3, false, copied);
    assert(copied == CopiedRows(2, 3) && copied.cut);
    rangeText(range, (size_t r) => r == 0 ? null : rows[r], tabbed, 3, false, copied);
    assert(copied == CopiedRows(2, 2), "a row that can't be read is not asked for");
    assert(rangeText(range, (size_t r) => rows[r], tabbedUpTo(3), 3, false, copied) == "aaa" && copied == CopiedRows(1, 3, true));
    const wide = plainCells([["ab\U0001F600"w]]);
    assert(rangeText(range, (size_t r) => wide[r], tabbedUpTo(3), 1, false, copied) == "ab" && copied.cut, "one row, a part of it");
}

@("isDrag")
unittest
{
    assert(!isDrag(0, 0, dragThreshold / 2, dragThreshold / 2), "a tremble under the threshold, aslant");
    assert(isDrag(0, 0, dragThreshold, 0));
}

@("rangeText: offsets are in what a cell shows; the whole of it gives the full text when asked, a part of it never")
unittest
{
    const cells = [CopyCell(CellTexts("2026/11/18 12:34:56"w, "12:34:56"w), plainText), CopyCell(CellTexts("row"w, "row"w), plainText)];
    const(CopyCell)[] of(size_t row) { return cells; }

    const whole = textRange(Selection(Position(0, 0, 0), Position(0, 0, 8)));
    assert(rangeText(whole, &of, tabbed, 1, false) == "12:34:56", "as shown");
    assert(rangeText(whole, &of, tabbed, 1, true) == "2026/11/18 12:34:56", "in full");
    const part = textRange(Selection(Position(0, 0, 3), Position(0, 0, 5)));
    assert(rangeText(part, &of, tabbed, 1, true) == "34", "a part is as shown");
    const both = textRange(Selection(Position(0, 0, 0), Position(0, 1, 3)));
    assert(rangeText(both, &of, tabbed, 1, true) == "2026/11/18 12:34:56\trow");
}

@("rangeText: a cell whose column is an object has its text cut by the column")
unittest
{
    import ptable.layout : ColumnDef;

    final class Brackets : TableColumn
    {
        this() { super(ColumnDef("b", "B")); }

        override wstring copyPart(const CellTexts texts, size_t from, size_t to, bool inFull) const
        {
            return "["w ~ texts.shown[from .. to] ~ "]"w;
        }
    }

    auto column = new Brackets;
    const cells = [CopyCell(CellTexts("abcdef"w, "abcdef"w), plainText), CopyCell(CellTexts("xyz"w, "xyz"w), column)];
    const range = TextRange(Position(0, 0, 1), Position(0, 1, 2));
    assert(rangeText(range, (size_t row) => cells, tabbed, 1, false) == "bcdef\t[xy]"w, "the cell of the column is its own, the other is cut by the table");
}

