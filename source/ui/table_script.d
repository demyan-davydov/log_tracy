//! The calls the script makes to the log table (`logTableCall("reveal", ...)`) as a list of commands over a
//! `TableControl`: which method does what with which arguments and defaults, and what it answers. Free of Sciter: the
//! behavior converts the values of Sciter into `ScriptArgs` and the answer into a value of Sciter, and implements
//! `TableControl` with the table it has. The calls of the checks and the measurements (`jump`, `render`, `stats`, ...)
//! are in a build with the debug channel only.
module ui.table_script;

import ptable.tablehit : CopyTarget;
import ptable.rowranges : RowRange;
import ptable.table : OverKinds;
import utils.date_order : DateOrder;
import utils.interval_set : addJoined, Interval;
import std.math : isNaN;

/// A call's arguments after its method, as numbers and as texts; a value that is not a number is NaN, not a text empty
struct ScriptArgs
{
    const(double)[] numbers;
    const(const(wchar)[])[] texts;

    /// The argument `index` as a text, empty if there is none or it is not a text
    const(wchar)[] text(size_t index) const
    {
        return index < texts.length ? texts[index] : null;
    }

    size_t count() const
    {
        return numbers.length;
    }

    /// The argument `index` as a number, `fallback` if there is none or it is not a number
    double number(size_t index, double fallback = 0) const
    {
        return index < numbers.length && !numbers[index].isNaN ? numbers[index] : fallback;
    }
}

/// What a call answers
struct ScriptResult
{
    enum Kind : ubyte
    {
        nothing,
        number,
        text,
    }

    Kind kind;
    long value; /// of a number: the microseconds a call took, for the checks
    wstring text;

    static ScriptResult ofNumber(long value)
    {
        return ScriptResult(Kind.number, value);
    }

    static ScriptResult ofText(wstring text)
    {
        return ScriptResult(Kind.text, 0, text);
    }
}

/// The records of the rows picked in a table (TableControl.pickedRecords)
struct PickedRecords
{
    Interval[] records; /// of the first rows picked, ascending, adjacent ones joined
    size_t unread; /// the rows picked after them, not walked
    bool hasCurrent; /// a row is current: the one picked last, which the other table follows
    size_t current; /// the record of the current row
}

/// @brief The records of the rows picked in a table: by pickedRecordsOf where they rise with the rows (`recordsRise`,
/// DocumentView.recordsRise), else by pickedRunsOf. The index may show another order while the rows are read: records
/// that rose at the start and don't at the end are read again as runs
PickedRecords pickedOf(const(RowRange)[] ranges, size_t rows, size_t max, scope bool delegate() recordsRise,
    scope bool delegate(size_t row, out size_t record) recordOf,
    scope void delegate(size_t rowFirst, size_t rowLast, scope bool delegate(size_t record, size_t count) nothrow run)
        runsOf)
{
    if (recordsRise())
    {
        auto picked = pickedRecordsOf(ranges, rows, max, recordOf);
        if (recordsRise())
            return picked;
    }
    return pickedRunsOf(ranges, rows, max, runsOf);
}

/// @brief The records of the rows `ranges` (rows picked, sorted) as intervals, at most `max`
/// of them: the rows after those are counted (unread). For a view whose records rise with its rows
/// (DocumentView.recordsRise; else pickedRunsOf), so rows
/// `a` to `b` are a run of records that follow one another when their records are as far apart as they are: a run is
/// found by steps of 1, 2, 4... and then by halves, a few asks for a short one and a long one alike
/// @param rows - the rows of the table: those picked past them are none
/// @param recordOf - finds the record of a row, cheaply; false for a row gone with the head of the log (those before
///   the first left)
PickedRecords pickedRecordsOf(const(RowRange)[] ranges, size_t rows, size_t max,
    scope bool delegate(size_t row, out size_t record) recordOf)
{
    import std.algorithm.comparison : min;

    PickedRecords picked;
    foreach (i, whole; ranges)
    {
        if (whole.first >= rows)
            break;
        const range = RowRange(whole.first, min(whole.last, rows - 1));
        size_t row = range.first;
        while (row <= range.last)
        {
            if (picked.records.length >= max)
            {
                picked.unread += range.last - row + 1;
                foreach (rest; ranges[i + 1 .. $])
                    if (rest.first < rows)
                        picked.unread += min(rest.last, rows - 1) - rest.first + 1;
                return picked;
            }
            size_t record;
            if (!recordOf(row, record))
            {
                size_t first; // rows with no record are before the first left
                if (!firstWith(row + 1, range.last, recordOf, first))
                    break;
                row = first;
                continue;
            }
            if (picked.records.length && record <= picked.records[$ - 1].last)
                return picked; // they don't rise any more: pickedOf reads them again
            const last = runEnd(row, record, range.last, recordOf);
            const lastRecord = record + (last - row);
            picked.records.addJoined(Interval(record, lastRecord));
            row = last + 1;
        }
    }
    return picked;
}

/// @brief pickedRecordsOf of a view whose records don't rise with its rows (sorted by time): the view tells the records of
/// rows as runs. The intervals of the first `max` runs, sorted and joined; the rows after them are counted
/// @param runsOf - tells the records of the rows `rowFirst` to `rowLast` as runs (DocumentView.recordRunsOf)
PickedRecords pickedRunsOf(const(RowRange)[] ranges, size_t rows, size_t max,
    scope void delegate(size_t rowFirst, size_t rowLast, scope bool delegate(size_t record, size_t count) nothrow run)
        runsOf)
{
    import std.algorithm.comparison : min;
    import std.algorithm.sorting : sort;

    PickedRecords picked;
    Interval[] runs;
    foreach (i, whole; ranges)
    {
        if (whole.first >= rows)
            break;
        const last = min(whole.last, rows - 1);
        size_t row = whole.first; // the first row not told yet
        runsOf(whole.first, last, (size_t record, size_t count) nothrow {
            if (runs.length >= max)
                return false;
            runs ~= Interval(record, record + count - 1);
            row += count;
            return true;
        });
        if (runs.length >= max && row <= last)
        {
            picked.unread += last - row + 1;
            foreach (rest; ranges[i + 1 .. $])
                if (rest.first < rows)
                    picked.unread += min(rest.last, rows - 1) - rest.first + 1;
            break;
        }
    }
    runs.sort!((a, b) => a.first < b.first);
    foreach (run; runs)
        picked.records.addJoined(run);
    return picked;
}

// The last row of the run of `row` (of the record `record`) up to `last`: steps of 1, 2, 4... while the records follow
// one another, then halves between the last step that held and the first that didn't
private size_t runEnd(size_t row, size_t record, size_t last, scope bool delegate(size_t row, out size_t record) recordOf)
{
    bool follows(size_t at)
    {
        size_t found;
        return recordOf(at, found) && found - record == at - row;
    }

    size_t low = row, high = last, step = 1; // low holds; past high none does
    while (low < high)
    {
        const at = high - low > step ? low + step : high;
        if (!follows(at))
        {
            high = at - 1;
            break;
        }
        low = at;
        step *= 2;
    }
    while (low < high)
    {
        const middle = low + (high - low + 1) / 2;
        if (follows(middle))
            low = middle;
        else
            high = middle - 1;
    }
    return low;
}

// The first row of `from` to `last` with a record, those without one before those with it; false if none has
private bool firstWith(size_t from, size_t last, scope bool delegate(size_t row, out size_t record) recordOf,
    out size_t found)
{
    size_t low = from, high = last + 1;
    while (low < high)
    {
        const middle = low + (high - low) / 2;
        size_t record;
        if (recordOf(middle, record))
            high = middle;
        else
            low = middle + 1;
    }
    found = low;
    return low <= last;
}

@("pickedRecordsOf: the records of the rows picked as intervals, adjacent ones joined; past `max` intervals the rows counted")
unittest
{
    import utils.interval_set : Interval;

    const size_t[] shown = [0, 1, 2, 5, 6, 7, 8, 20, 21, 30]; // the records of the rows of a filtered view
    size_t asked;
    bool recordOf(size_t row, out size_t record)
    {
        ++asked;
        if (row >= shown.length)
            return false;
        record = shown[row];
        return true;
    }

    const all = pickedRecordsOf([RowRange(0, 9)], 10, 100, &recordOf);
    assert(all == PickedRecords([Interval(0, 2), Interval(5, 8), Interval(20, 21), Interval(30, 30)], 0));
    assert(pickedRecordsOf([RowRange(0, 9)], 10, 2, &recordOf) == PickedRecords([Interval(0, 2), Interval(5, 8)], 3),
        "rows 7 to 9 not walked: counted");
    assert(pickedRecordsOf([RowRange(5, 6), RowRange(7, 7)], 10, 9, &recordOf)
        == PickedRecords([Interval(7, 8), Interval(20, 20)], 0));
    assert(pickedRecordsOf([RowRange(1, 2), RowRange(4, 5)], 10, 9, &recordOf)
        == PickedRecords([Interval(1, 2), Interval(6, 7)], 0));
    assert(pickedRecordsOf([RowRange(2, 2), RowRange(3, 3)], 10, 1, &recordOf) == PickedRecords([Interval(2, 2)], 1));
    assert(pickedRecordsOf([RowRange(8, 12), RowRange(14, 15)], 10, 9, &recordOf)
        == PickedRecords([Interval(21, 21), Interval(30, 30)], 0), "rows past the last: none");
    assert(pickedRecordsOf([RowRange(0, 0), RowRange(14, 15)], 10, 0, &recordOf) == PickedRecords(null, 1),
        "rows not walked past the last: not counted");
    assert(pickedRecordsOf(null, 10, 4, &recordOf) == PickedRecords.init);

    bool headGone(size_t row, out size_t record) // the rows before 4 gone with the head of a stream
    {
        ++asked;
        record = row;
        return row >= 4;
    }

    assert(pickedRecordsOf([RowRange(0, 9)], 1000, 9, &headGone) == PickedRecords([Interval(4, 9)], 0));
    asked = 0;
    assert(pickedRecordsOf([RowRange(0, 999_999)], 1_000_000, 9, &headGone)
        == PickedRecords([Interval(4, 999_999)], 0));
    assert(asked < 100, "a long run of records found by steps and halves, not row by row");
    bool apart(size_t row, out size_t record) // no two rows' records adjacent: each row an interval
    {
        ++asked;
        record = row * 2;
        return true;
    }

    asked = 0;
    assert(pickedRecordsOf([RowRange(0, 999_999)], 1_000_000, 1000, &apart).records.length == 1000);
    assert(asked < 4000, "a short run costs a few asks, not the halves of the rest of the range");
}

@("pickedRunsOf: records that don't rise with the rows (sorted by time) told as runs, sorted and joined")
unittest
{
    import utils.interval_set : Interval;

    static immutable size_t[] shown = [5, 6, 7, 0, 1, 2, 8, 9, 3, 4]; // the records of the rows, sorted by time

    void runsOf(size_t first, size_t last, scope bool delegate(size_t record, size_t count) nothrow run)
    {
        size_t from = first;
        foreach (row; first + 1 .. last + 2)
            if (row > last || shown[row] != shown[row - 1] + 1)
            {
                if (!run(shown[from], row - from))
                    return;
                from = row;
            }
    }

    assert(pickedRunsOf([RowRange(0, 9)], 10, 100, &runsOf) == PickedRecords([Interval(0, 9)], 0),
        "every record: one interval");
    assert(pickedRunsOf([RowRange(0, 1), RowRange(3, 3)], 10, 9, &runsOf)
        == PickedRecords([Interval(0, 0), Interval(5, 6)], 0), "ascending by record");
    assert(pickedRunsOf([RowRange(0, 9)], 10, 2, &runsOf)
        == PickedRecords([Interval(0, 2), Interval(5, 7)], 4), "the rows of the first runs: the others counted");
    assert(pickedRunsOf([RowRange(8, 12)], 10, 9, &runsOf) == PickedRecords([Interval(3, 4)], 0),
        "rows past the last: none");
}

@("pickedOf: the views sorted while the rows are read: read again as runs, no record missing")
unittest
{
    import utils.interval_set : Interval;

    static immutable size_t[] byTime = [1, 2, 3, 0]; // the records of the rows once sorted
    bool sorted;
    bool recordOf(size_t row, out size_t record)
    {
        record = sorted ? byTime[row] : row;
        sorted = sorted || row >= 2; // the index switches the order once the third row is read
        return row < byTime.length;
    }

    void runsOf(size_t first, size_t last, scope bool delegate(size_t record, size_t count) nothrow run)
    {
        foreach (row; first .. last + 1)
            if (!run(byTime[row], 1))
                return;
    }

    const picked = pickedOf([RowRange(0, 0), RowRange(2, 2), RowRange(3, 3)], 4, 9, () => !sorted, &recordOf, &runsOf);
    assert(picked == PickedRecords([Interval(0, 1), Interval(3, 3)], 0));
}

/// Which row `TableControl.rowOf` answers for a message the table doesn't show (logTableCall("rowOf", message, how)); the script
/// names the same values (`RowOf` of resources/log-table-view.js)
enum RowOf : ubyte
{
    exact, /// no row: the message is not shown, the answer is -1
    nearest, /// of the first message after it the table shows, else its last row (Go to Message)
}

/// What the script can ask of the table drawn by D
interface TableControl
{
    /// The row `row` is the first on the screen; `now`: drawn at once. Answers the microseconds it took.
    long jump(size_t row, bool now);

    /// What the table shows as JSON (`viewJson`): the size of the room of the rows, the rows in sight, the first and the last cell in sight
    wstring view();

    /// The height of the row `index`, as text
    wstring rowHeight(size_t index);

    /// The row `row` is shown: when it is not in view it comes in with a margin on the side it came from, or at the top if it does not fit
    /// (`Table.reveal`); `smooth`: by a glide on the frames, else at once
    void reveal(size_t row, bool smooth);

    /// The row `row` is picked alone, quietly: nobody is told and nothing scrolls (the script scrolls by itself)
    void pickRow(size_t row);

    /// The rows of the records `recordFirst`..`recordLast` the table shows are picked alone, quietly as `pickRow` (a range of a
    /// finding): in pieces where they are sorted apart, the topmost of their rows current (`Table.pickRanges`; not that of
    /// `recordFirst` when sorted). Answers that row, -1 if the table shows none of them (nothing changes then)
    long pickRecords(size_t recordFirst, size_t recordLast);

    /// The current row, the one the other table follows, as JSON `{"row": item, "id": message}`; `null` if no row is picked
    wstring currentRow();

    /// The records of the rows picked, `max` intervals of them at most (pickedRecordsOf),
    /// and the record of the current row; of the window (not of the script): the rows move as the head of a stream's
    /// log goes, the records don't
    PickedRecords pickedRecords(size_t max);

    /// The row of the message `message`, else as `how` says (RowOf); -1 if there is none. The rows are the table's: the head of a
    /// stream's log gone, they are the positions of its view less its first (ui/log_table/document_model `DocumentRows`)
    long rowOf(size_t message, RowOf how);

    /// The top of the row `row` stands `dy` and the left of the column `column` `dx` from the corner of the room of the rows (`CellPosition`); `smooth`:
    /// the rows glide to it on the frames, else they are moved at once
    void scrollTo(size_t row, size_t column, double dy, double dx, bool smooth);

    /// As a wheel step of `pixels`, at once; `now`: drawn at once. Answers the microseconds it took.
    long scrollBy(double pixels, bool now);

    /// The fingers moved the rows by `pixels` on the trackpad (down is positive) and the columns by `across` (right is positive),
    /// now: the time is the table's clock. A move is along one axis: the one it goes farther on.
    void pan(double pixels, double across);

    /// The fingers left the trackpad, now: the rows coast if they went fast
    void panEnd();

    /// Draws at once without changing anything; answers the microseconds (the cost of a window's frame)
    long render();

    /// Wrap the Payload by the text engine of Sciter (1) or by the glyphs (0)
    void setWrap(bool bySciter);

    /// How many text layouts the host keeps
    void setLimits(size_t texts);

    /// The Payload wrapped, or every row one line with the Payload cut at its cell (the setting of the log tables)
    void wrapPayload(bool on);

    /// The order the dates are written in (the setting of the log tables)
    void dateOrder(DateOrder order);

    void resetStats();

    /// The text from the point to the point, as a drag does (for checks)
    void select(double x1, double y1, double x2, double y2);

    /// The word (or the cell) under the point
    void selectWord(double x, double y, bool word);

    /// The text a copy takes: whole cells with their heads (the date with the time), as Cmd+C, unless `wholeCellsInFull` is false
    wstring copyText(bool wholeCellsInFull);
    /// The text, the rows or the cell of the message `message` in the column `column` go to the clipboard (a message, not a row: the
    /// rows of a menu open may move under it, a message gone copies nothing)
    void copy(CopyTarget target, size_t message, size_t column);
    wstring hitTest(double x, double y); /// what is at the point, JSON (`TableHit.toJson`)
    void anchorApplied(size_t message, bool moved); /// an anchor was set or cleared on the message `message`; `moved`: its row came into the view or left it
    void updateRow(size_t item); /// only the place of the row `item` is painted again (for the checks; what an animation does)
    void updateCell(size_t item, size_t column); /// the same for a cell: the column of the model
    void contextPick(size_t row); /// the click for the menu was on this row: it keeps the rows picked, or is picked alone
    /// The table leaves its column host for a while, not seen (a bottom panel collapsed): its rows set no width, its room no room
    /// of the columns (`Table.detach`)
    void detach();
    /// The table is back with its column host (`Table.attach`)
    void attach();
    void headerNote(const(wchar)[] note); /// the note at the right of the header; empty: none
    void hearOver(OverKinds kinds); /// the script hears the mouse enter and leave the titles, the cells (a handler of the view listens)

    /// The measurements as JSON
    wstring stats();
}

/// Does the call `method` with `args` on `control`; false for a method it does not know. The calls of the checks and the
/// measurements (`dispatchChecks`) are there only in a build with the debug channel (version DebugChannel): the script of the
/// application never makes them, a check makes them through the channel (`eval "logTableCall('stats')"`)
bool dispatch(TableControl control, const(char)[] method, ScriptArgs args, out ScriptResult result)
{
    switch (method)
    {
    case "reveal":
        control.reveal(cast(size_t) args.number(0), args.number(1) != 0);
        return true;
    case "pickRow":
        control.pickRow(cast(size_t) args.number(0));
        return true;
    case "pickRecords":
        // logTableCall("pickRecords", recordFirst, recordLast): the row gone to, -1 without both or with none shown
        const first = args.number(0, -1), last = args.number(1, -1);
        result = ScriptResult.ofNumber(first >= 0 && last >= 0
            ? control.pickRecords(first >= size_t.max ? size_t.max : cast(size_t) first,
                last >= size_t.max ? size_t.max : cast(size_t) last) : -1);
        return true;
    case "currentRow":
        result = ScriptResult.ofText(control.currentRow());
        return true;
    case "rowOf":
        // logTableCall("rowOf", message, how): the row of the message in the table (RowOf), -1 if none
        const message = args.number(0, -1); // a double: past size_t, past every message
        const how = args.number(1);
        const known = how >= RowOf.min && how <= RowOf.max && how == cast(RowOf) how; // a whole value of RowOf
        result = ScriptResult.ofNumber(message >= 0 && known
            ? control.rowOf(message >= size_t.max ? size_t.max : cast(size_t) message, cast(RowOf) how) : -1);
        return true;
    case "pan":
        control.pan(args.number(0), args.number(1, 0));
        return true;
    case "panEnd":
        control.panEnd();
        return true;
    case "copy":
        // logTableCall("copy", 0): the text or the rows as Cmd+C; 1: the rows; 2, message, column: the cell of the address. Only a
        // cell needs the message: the others copy without one (a cell of no message, -1)
        const kind = args.number(0, 0), message = args.number(1, 0), column = args.number(2, 0);
        const cell = kind == CopyTarget.cell;
        if (kind >= 0 && kind <= CopyTarget.max && (!cell || (message >= 0 && column >= 0))) // a cell that is none copies nothing
            control.copy(cast(CopyTarget) kind, cell ? cast(size_t) message : 0, cell ? cast(size_t) column : 0);
        return true;
    case "hitTest":
        result = ScriptResult.ofText(control.hitTest(args.number(0), args.number(1)));
        return true;
    case "anchorApplied":
        control.anchorApplied(cast(size_t) args.number(0), args.number(1) != 0);
        return true;
    case "contextPick":
        control.contextPick(cast(size_t) args.number(0));
        return true;
    case "detach": // the table is not seen: out of its column host (the bottom panel collapsed)
        control.detach();
        return true;
    case "attach":
        control.attach();
        return true;
    case "setHeaderNote":
        control.headerNote(args.text(0));
        return true;
    case "hearOver":
        control.hearOver(OverKinds(args.number(0) != 0, args.number(1) != 0)); // headers, cells
        return true;
    default:
        version (DebugChannel)
            return dispatchChecks(control, method, args, result);
        else
            return false;
    }
}

version (DebugChannel)
{
    // The calls of the checks and the measurements: the experiments (docs/experiments/2026-11-19-painted-rows-d.md) and the debug channel
    private bool dispatchChecks(TableControl control, const(char)[] method, ScriptArgs args, ref ScriptResult result)
    {
        switch (method)
        {
            case "jump":
                result = ScriptResult.ofNumber(control.jump(cast(size_t) args.number(0), args.number(1) != 0));
                return true;
            case "view":
                result = ScriptResult.ofText(control.view());
                return true;
            case "rowHeight":
                result = ScriptResult.ofText(control.rowHeight(cast(size_t) args.number(0)));
                return true;
            case "scrollTo":
                control.scrollTo(cast(size_t) args.number(0), cast(size_t) args.number(1), args.number(2), args.number(3), args.number(4) != 0);
                return true;
            case "scrollBy":
                result = ScriptResult.ofNumber(control.scrollBy(args.number(0), args.number(1) != 0));
                return true;
            case "render":
                result = ScriptResult.ofNumber(control.render());
                return true;
            case "setWrap":
                control.setWrap(args.number(0) != 0);
                return true;
            case "setLimits":
                control.setLimits(cast(size_t) args.number(0, 6000)); // the layouts of both generations, as by default (ui/sciter_table/host)
                return true;
            case "wrapPayload":
                control.wrapPayload(args.number(0) != 0);
                return true;
            case "resetStats":
                control.resetStats();
                return true;
            case "select":
                control.select(args.number(0), args.number(1), args.number(2), args.number(3));
                return true;
            case "selectWord":
                control.selectWord(args.number(0), args.number(1), args.number(2) == 0); // 0 the word, 1 the cell
                return true;
            case "copyText":
                result = ScriptResult.ofText(control.copyText(args.number(0, 1) != 0)); // as Cmd+C unless 0
                return true;
            case "updateRow":
                control.updateRow(cast(size_t) args.number(0));
                return true;
            case "updateCell":
                control.updateCell(cast(size_t) args.number(0), cast(size_t) args.number(1));
                return true;
            case "stats":
                result = ScriptResult.ofText(control.stats());
                return true;
        default:
            return false;
        }
    }
}

/// The tables the script talks to, by the number the script wrote on the element of each (its attribute `table`): a table is there from its attach to its detach
struct TableRegistry
{
    private TableControl[size_t] _controls;

    /// The table `control` was attached as `id`
    void attach(size_t id, TableControl control)
    {
        _controls[id] = control;
    }

    /// The table `control` was detached (whichever number it has; twice, or one never attached: nothing)
    void detach(TableControl control)
    {
        size_t[] gone;
        foreach (id, held; _controls)
            if (held is control)
                gone ~= id;
        foreach (id; gone)
            _controls.remove(id);
    }

    /// The table with the number `id`, null if there is none
    TableControl get(size_t id)
    {
        if (auto found = id in _controls)
            return *found;
        return null;
    }

    /// Every table there is: what is told to all of them (the setting of the wrap of the Payload)
    void each(scope void delegate(TableControl) call)
    {
        foreach (control; _controls.values)
            call(control);
    }

    /// How many tables there are
    size_t length() const
    {
        return _controls.length;
    }
}

version (unittest)
{
    import std.conv : to;

    // writes down what it is asked
    private final class Noting : TableControl
    {
        string[] calls;

        long jump(size_t row, bool now) { calls ~= "jump " ~ row.to!string ~ " " ~ now.to!string; return 11; }
        wstring view() { calls ~= "view"; return `{"first":{}}`w; }
        wstring rowHeight(size_t index) { calls ~= "rowHeight " ~ index.to!string; return "16"w; }
        void pickRow(size_t row) { calls ~= "pickRow " ~ row.to!string; }
        long pickRecords(size_t recordFirst, size_t recordLast)
        {
            calls ~= "pickRecords " ~ recordFirst.to!string ~ " " ~ recordLast.to!string;
            return 12;
        }
        void reveal(size_t row, bool smooth) { calls ~= "reveal " ~ row.to!string ~ " " ~ smooth.to!string; }
        PickedRecords pickedRecords(size_t max) { return PickedRecords.init; }
        wstring currentRow() { calls ~= "currentRow"; return `{"row":3,"id":30}`w; }
        long rowOf(size_t message, RowOf how) { calls ~= "rowOf " ~ message.to!string ~ " " ~ how.to!string; return 7; }
        void scrollTo(size_t row, size_t column, double dy, double dx, bool smooth)
        {
            calls ~= "scrollTo " ~ row.to!string ~ " " ~ column.to!string ~ " " ~ dy.to!string ~ " " ~ dx.to!string ~ " " ~ smooth.to!string;
        }
        long scrollBy(double pixels, bool now) { calls ~= "scrollBy " ~ pixels.to!string ~ " " ~ now.to!string; return 12; }
        long render() { calls ~= "render"; return 13; }
        void pan(double pixels, double across) { calls ~= "pan " ~ pixels.to!string ~ " " ~ across.to!string; }
        void panEnd() { calls ~= "panEnd"; }
        void setWrap(bool bySciter) { calls ~= "setWrap " ~ bySciter.to!string; }
        void setLimits(size_t texts) { calls ~= "setLimits " ~ texts.to!string; }
        void wrapPayload(bool on) { calls ~= "wrapPayload " ~ on.to!string; }
        void dateOrder(DateOrder order) { calls ~= "dateOrder " ~ order.to!string; }
        void resetStats() { calls ~= "resetStats"; }
        void select(double x1, double y1, double x2, double y2) { calls ~= "select " ~ [x1, y1, x2, y2].to!string; }
        void selectWord(double x, double y, bool word) { calls ~= "selectWord " ~ x.to!string ~ " " ~ y.to!string ~ " " ~ word.to!string; }
        wstring copyText(bool wholeCellsInFull) { calls ~= "copyText " ~ wholeCellsInFull.to!string; return "text"w; }
        void copy(CopyTarget target, size_t message, size_t column) { calls ~= "copy " ~ target.to!string ~ " " ~ message.to!string ~ " " ~ column.to!string; }
        wstring hitTest(double x, double y) { calls ~= "hitTest " ~ x.to!string ~ " " ~ y.to!string; return `{"row":1}`w; }
        void contextPick(size_t row) { calls ~= "contextPick " ~ row.to!string; }
        void detach() { calls ~= "detach"; }
        void attach() { calls ~= "attach"; }
        void headerNote(const(wchar)[] note) { calls ~= "headerNote " ~ note.to!string; }
        void hearOver(OverKinds kinds) { calls ~= "hearOver " ~ kinds.headers.to!string ~ " " ~ kinds.cells.to!string; }
        void updateRow(size_t item) { calls ~= "updateRow " ~ item.to!string; }
        void updateCell(size_t item, size_t column) { calls ~= "updateCell " ~ item.to!string ~ " " ~ column.to!string; }
        void anchorApplied(size_t message, bool moved) { calls ~= "anchorApplied " ~ message.to!string ~ " " ~ moved.to!string; }
        wstring stats() { calls ~= "stats"; return "{}"w; }
    }
}

@("dispatch: each call reaches its method with its arguments, and answers what the method did")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    assert(dispatch(control, "jump", ScriptArgs([500, 1]), result) && result == ScriptResult.ofNumber(11));
    assert(dispatch(control, "scrollBy", ScriptArgs([-80]), result) && result == ScriptResult.ofNumber(12));
    assert(dispatch(control, "render", ScriptArgs(), result) && result == ScriptResult.ofNumber(13));
    assert(dispatch(control, "copyText", ScriptArgs(), result) && result == ScriptResult.ofText("text"));
    assert(dispatch(control, "stats", ScriptArgs(), result) && result.kind == ScriptResult.Kind.text);
    dispatch(control, "select", ScriptArgs([1, 2, 3, 4]), result);
    assert(dispatch(control, "pan", ScriptArgs([-7.5]), result) && result.kind == ScriptResult.Kind.nothing);
    assert(dispatch(control, "pan", ScriptArgs([1, 4]), result));
    assert(dispatch(control, "panEnd", ScriptArgs(), result));
    assert(dispatch(control, "copyText", ScriptArgs([0]), result));
    assert(dispatch(control, "copy", ScriptArgs(), result) && dispatch(control, "copy", ScriptArgs([2, 7, 3]), result));
    assert(dispatch(control, "hitTest", ScriptArgs([5, 6]), result) && result == ScriptResult.ofText(`{"row":1}`w));
    assert(dispatch(control, "contextPick", ScriptArgs([4]), result));
    assert(dispatch(control, "hearOver", ScriptArgs([1, 0]), result));
    assert(dispatch(control, "updateRow", ScriptArgs([4]), result) && dispatch(control, "updateCell", ScriptArgs([4, 2]), result));
    assert(dispatch(control, "anchorApplied", ScriptArgs([9, 1]), result) && dispatch(control, "anchorApplied", ScriptArgs([8]), result));
    assert(dispatch(control, "copy", ScriptArgs([7, 1, 1]), result) && dispatch(control, "copy", ScriptArgs([2, -1, 1]), result), "no kind or row like that: known call, nothing copied");
    assert(dispatch(control, "copy", ScriptArgs([1, -1, 3]), result), "the rows of a cell of no message");
    assert(control.calls == ["jump 500 true", "scrollBy -80 false", "render", "copyText true", "stats", "select [1, 2, 3, 4]",
        "pan -7.5 0", "pan 1 4", "panEnd", "copyText false",
        "copy text 0 0", "copy cell 7 3", "hitTest 5 6", "contextPick 4", "hearOver true false", "updateRow 4", "updateCell 4 2", "anchorApplied 9 true", "anchorApplied 8 false",
        "copy rows 0 0"]);
}

@("dispatch: rowOf answers the row of a message, exact or nearest; no message is no row")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    assert(dispatch(control, "rowOf", ScriptArgs([42]), result) && result == ScriptResult.ofNumber(7));
    assert(dispatch(control, "rowOf", ScriptArgs([42, 1]), result) && result == ScriptResult.ofNumber(7));
    assert(dispatch(control, "rowOf", ScriptArgs([42, 9]), result) && result == ScriptResult.ofNumber(-1), "a mode it doesn't know: none");
    assert(dispatch(control, "rowOf", ScriptArgs([42, 1.5]), result) && result == ScriptResult.ofNumber(-1), "not a mode: none");
    assert(dispatch(control, "rowOf", ScriptArgs([42, -1]), result) && result == ScriptResult.ofNumber(-1), "below every mode: none");
    assert(dispatch(control, "rowOf", ScriptArgs(), result) && result == ScriptResult.ofNumber(-1), "none asked: none, the table not asked");
    assert(dispatch(control, "rowOf", ScriptArgs([-3]), result) && result == ScriptResult.ofNumber(-1), "no message");
    assert(dispatch(control, "rowOf", ScriptArgs([1e30, 1]), result), "past every message: the last row");
    assert(control.calls == ["rowOf 42 exact", "rowOf 42 nearest", "rowOf " ~ size_t.max.to!string ~ " nearest"]);
}

@("dispatch: pickRecords picks the rows of the records from the first to the last and answers the row to go to; without both, -1")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    assert(dispatch(control, "pickRecords", ScriptArgs([4, 9]), result) && result == ScriptResult.ofNumber(12));
    assert(dispatch(control, "pickRecords", ScriptArgs([4]), result) && result == ScriptResult.ofNumber(-1), "no last");
    assert(dispatch(control, "pickRecords", ScriptArgs([-1, 3]), result) && result == ScriptResult.ofNumber(-1), "no first");
    assert(control.calls == ["pickRecords 4 9"]);
}

@("dispatch: detach and attach take the table out of its column host and back, in every build")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    assert(dispatch(control, "detach", ScriptArgs(), result) && result.kind == ScriptResult.Kind.nothing);
    assert(dispatch(control, "attach", ScriptArgs(), result));
    assert(control.calls == ["detach", "attach"]);
}

@("dispatch: view answers JSON, rowHeight text, scrollTo takes the cell and the offsets, smooth is off unless asked")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    assert(dispatch(control, "view", ScriptArgs(), result) && result == ScriptResult.ofText(`{"first":{}}`w));
    assert(dispatch(control, "rowHeight", ScriptArgs([5]), result) && result == ScriptResult.ofText("16"w));
    assert(dispatch(control, "scrollTo", ScriptArgs([12, 1, -5, 40, 1]), result) && result.kind == ScriptResult.Kind.nothing);
    assert(dispatch(control, "scrollTo", ScriptArgs([3, 0, 0, 0]), result));
    assert(dispatch(control, "pickRow", ScriptArgs([7]), result) && result.kind == ScriptResult.Kind.nothing);
    assert(dispatch(control, "currentRow", ScriptArgs(), result) && result == ScriptResult.ofText(`{"row":3,"id":30}`w));
    assert(dispatch(control, "reveal", ScriptArgs([9, 1]), result) && dispatch(control, "reveal", ScriptArgs([4]), result));
    assert(control.calls == ["view", "rowHeight 5", "scrollTo 12 1 -5 40 true", "scrollTo 3 0 0 0 false", "pickRow 7", "currentRow", "reveal 9 true", "reveal 4 false"]);
}

@("dispatch: what a call leaves out is the default, a word is 0 and a cell 1, a value that is no number is the default")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    dispatch(control, "setLimits", ScriptArgs(), result);
    dispatch(control, "setLimits", ScriptArgs([100]), result);
    dispatch(control, "selectWord", ScriptArgs([5, 6, 0]), result);
    dispatch(control, "selectWord", ScriptArgs([5, 6, 1]), result);
    dispatch(control, "setWrap", ScriptArgs([double.nan]), result);
    dispatch(control, "wrapPayload", ScriptArgs([1]), result);
    dispatch(control, "wrapPayload", ScriptArgs([0]), result);
    dispatch(control, "resetStats", ScriptArgs(), result);
    assert(control.calls == ["setLimits 6000", "setLimits 100", "selectWord 5 6 true",
        "selectWord 5 6 false", "setWrap false", "wrapPayload true", "wrapPayload false", "resetStats"]);
}

@("dispatch: a method it does not know is false and answers nothing")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    assert(!dispatch(control, "teleport", ScriptArgs([1]), result));
    assert(result.kind == ScriptResult.Kind.nothing && control.calls.length == 0);
}

@("TableRegistry: tables by their numbers, a detach takes away only its own, a call to all reaches each")
unittest
{
    TableRegistry tables;
    auto a = new Noting, b = new Noting;
    assert(tables.get(1) is null && tables.length == 0);
    tables.attach(1, a);
    tables.attach(2, b);
    assert(tables.get(1) is a && tables.get(2) is b && tables.get(3) is null && tables.length == 2);
    tables.detach(a);
    assert(tables.get(1) is null && tables.get(2) is b, "another table's detach does not take this one away");
    tables.detach(a); // twice, or one never attached
    assert(tables.length == 1);
    tables.attach(3, a);
    size_t told;
    tables.each((TableControl c) { ++told; c.wrapPayload(true); });
    assert(told == 2 && a.calls == ["wrapPayload true"] && b.calls == ["wrapPayload true"]);
    tables.detach(b);
    tables.detach(a);
    assert(tables.length == 0);
}

@("table script: setHeaderNote gives the text, none for no argument")
unittest
{
    auto control = new Noting;
    ScriptResult result;
    assert(dispatch(control, "setHeaderNote", ScriptArgs([double.nan], ["12 rows"w]), result));
    assert(dispatch(control, "setHeaderNote", ScriptArgs(), result));
    assert(control.calls == ["headerNote 12 rows", "headerNote "]);
}
