//! The table of a log: the rows of a view of a document (its model), the table that
//! draws them in the look of the log table, and the scroll bar beside it, made and let go of together; the sort marks of its titles
//! by the order the document shows, which it hears itself (`showOrder`), as it does the anchors (`anchorChanged`). It has the measurer it is given
//! and knows no Sciter: the behavior that shows it (ui/log_table_behavior) joins it to an element.
module ui.log_table.log_table;

import domain.document : Document, RecordRows;
import domain.document_id : DocumentId;
import ptable.columnar : ColumnarModel;
import ptable.columnhost : ColumnHost;
import ptable.regions : SideMargins;
import ptable.lookchange : LookChange;
import ptable.scrollbar : ScrollBar;
import ptable.scrolledtable : ScrolledTable;
import ptable.table : Table, TableEvents;
import ptable.selection : CopyFormat;
import ptable.tablehit : CopyTarget;
import ptable.tableports : TablePorts;
import ptable_text.measurer : TextMeasurer;
import ui.table_script : RowOf;
import std.meta : AliasSeq;
import ui.app_session : AppSession;
import ui.log_table.document_model : DocumentRows, LogColumnLook, LogRow, documentTableModel;
import ui.log_table.log_look : LogLook;
import ui.log_table.painter : LogPainter, LogScrollBarPainter;
import ui.log_table.log_columns : indexColumnId;
import ui.log_table.order_marks : orderMarksOf;
import ui.log_table.sort_mark : SortMark;
import ui.log_table.table_settings : TableSettings;
import ui.view_listeners : OrderShown, ViewListener;
version (unittest) import ui.view_listeners : ViewVersion;

/// What a log table shows (a view of a document and the column host the tables of the document share) and the settings it starts with
struct TableSource
{
    AppSession session;
    DocumentId docId;
    bool search;
    ColumnHost host;
    TableSettings settings; /// of the application, as they are when the table is made
}

/// What follows a change of the look, in the order that matters: when the metrics changed (the fonts, their sizes, the
/// spacing) the host drops what it measured first (`beforeMetrics`), only then the table reads its metrics again
/// (`restyle`); a change of the colors only repaints, there is nothing to drop
void applyLookChange(LookChange change, scope void delegate() beforeMetrics, scope void delegate(LookChange) restyle)
{
    if ((change & LookChange.metrics) != 0 && beforeMetrics !is null)
        beforeMetrics();
    restyle(change);
}

/// How a copy of the log table joins its texts: the cells of a row by tabs, the rows by new lines (a table to paste
/// into a sheet), a million characters at most
enum CopyFormat logCopyFormat = CopyFormat("\t"w, "\n"w, 1_000_000);

// A row that comes into view has this much room from the edge it came from, in dips
private enum double logRevealMargin = 24;
// The width of a scroll bar in dips: the hover area at the edge, the wide thumb is 9 (12, a dip wider: the user, 2026-11-20); a trial value
private enum double logScrollBarWidth = 13;

/// A press of a table holds the merges of its document's views once however often the mouse is captured meanwhile,
/// till it is let go or the table goes (`end`): a hold kept would stop the merges for good (Document.holdMerges). What
/// `hold` gave (`Held`: the document) is given to `release`, which finds out by it whether that one is still there
/// (AppSession.tableLetsGo)
struct PressHold(Held)
{
    private bool _pressed;
    private Held _held;

    /// The mouse captured (`on`) or let go: `hold` once a press began, `release` of what it held once it ended
    void capture(bool on, scope Held delegate() hold, scope void delegate(Held held) release)
    {
        if (on == _pressed)
            return;
        _pressed = on;
        if (on)
            _held = hold();
        else
        {
            auto held = _held;
            _held = Held.init;
            release(held);
        }
    }

    /// The table goes: a press held is let go
    void end(scope void delegate(Held held) release)
    {
        capture(false, null, release);
    }
}

final class LogTable
{
    /// The look's metrics changed (the fonts, their sizes, the spacing): the host drops what it measured. Called before
    /// the table reads its metrics again, and only for a change of the metrics.
    void delegate() beforeMetrics;

    private ColumnarModel!LogRow _model;
    private DocumentRows _rows; // the rows of the view: which one shows a message
    private Table _table;
    private ScrolledTable _scrolled; // the table with its scroll bar beside it
    private LogLook _look;
    private size_t _lookHandle;
    private LogColumnLook _columnLook; // what the columns are made with: the model reads it at every row
    private SortMark[string] _sortMarks; // how the table is sorted, by the ids of the columns: kept here, the columns are made anew
    private size_t _viewsHandle; // the table hears the order its document shows (showOrder) and its anchors (anchorChanged) while it is there
    private TableSource _source;
    private PressHold!Document _press; // the document a press holds the merges of

    /// The model listens to the document and the table to the look from now on, until `dispose`
    this(TableSource source, LogLook look, TextMeasurer measurer)
    {
        ColumnHost host = source.host;
        _source = source;
        _look = look;
        _columnLook.look = look;
        _columnLook.measurer = measurer;
        _columnLook.anchorsFull = () => source.session.doc(source.docId).anchorsFull; // the document says whether there is room
        _columnLook.sortMarkOf = (string id) => _sortMarks.get(id, SortMark.none); // the same delegate each time: no column made again for it
        _columnLook.settings = source.settings;
        readSpacing(_columnLook, look);
        AliasSeq!(_model, _rows) = documentTableModel(source.session, source.docId, source.search, () => _columnLook)[];
        auto ports = TablePorts(new LogPainter(look, measurer));
        ports.copyFormat = logCopyFormat;
        host.setMargins(sidesOf(look)); // the same for the tables of a document: each gives the look's, the host keeps one
        _table = new Table(_model, host, ports);
        _table.revealMargin = logRevealMargin;
        _table.followEnd(true); // the rows of a document grow (a file being written): the table at its end follows it, as a terminal does
        _scrolled = new ScrolledTable(_table, new ScrollBar(new LogScrollBarPainter(look)), new ScrollBar(new LogScrollBarPainter(look)));
        _scrolled.bar.width = _scrolled.across.width = logScrollBarWidth;
        showOrder(source.session.lastOrderShown(source.docId)); // a table made later starts as its document shows
        ViewListener ears;
        ears.orderChanged = (in OrderShown order) { showOrder(order); };
        ears.anchorChanged = (in RecordRows rows) { anchorChanged(source.search ? rows.search : rows.main); };
        _viewsHandle = source.session.subscribeViews(source.docId, ears);
        _lookHandle = look.subscribe((const LookChange change) {
            host.setMargins(sidesOf(look)); // nothing told when they are the same
            readSpacing(_columnLook, look);
            applyLookChange(change, beforeMetrics, (LookChange c) { _table.restyle(c); });
        });
    }

    // What of the column look follows the spacing of the look: at the start and after a change of the look
    private static void readSpacing(ref LogColumnLook columnLook, const LogLook look)
    {
        columnLook.payloadPadLeft = look.spacing.payloadPadLeft;
        columnLook.payloadPadRight = look.spacing.payloadPadRight;
        columnLook.rowPadTop = look.spacing.rowPadTop;
        columnLook.rowPadBottom = look.spacing.rowPadBottom;
        // the look's own least widths, not a copy: the columns only read them, and a change of the look replaces them
        columnLook.minWidths = cast(double[string]) look.spacing.minWidths;
    }

    // The margins left and right of the rows the look asks for
    private static SideMargins sidesOf(LogLook look)
    {
        return SideMargins(look.spacing.rowsMarginLeft, look.spacing.rowsMarginRight);
    }

    /// The settings of the application the table shows its log by
    TableSettings settings() const
    {
        return _columnLook.settings;
    }

    /// ditto: a change makes the columns anew and measures the rows again (their lines, the runs a style cuts, the dates), the place is kept
    void settings(TableSettings now)
    {
        if (now == _columnLook.settings)
            return;
        _columnLook.settings = now;
        _table.restyle(LookChange.metrics);
    }

    /// The order the views of the document show (`OrderShown`) as the sort marks over the titles (ui/log_table/order_marks): of
    /// the Index and of the column a sort by time goes by (Document.timeSortColumnId), the marks before replaced whole (none left on
    /// a column of another format). It only shows them: it sorts nothing. The table hears it itself (ViewListener.orderChanged)
    void showOrder(in OrderShown order)
    {
        const marks = orderMarksOf(order);
        SortMark[string] now;
        if (marks.index != SortMark.none)
            now[indexColumnId] = marks.index;
        auto document = _source.session.doc(_source.docId);
        const time = document is null ? "" : document.timeSortColumnId;
        if (marks.time != SortMark.none && time.length)
            now[time] = marks.time;
        if (now == _sortMarks)
            return;
        _sortMarks = now;
        _table.updateHeader();
    }

    /// The note at the right of the header (`Table.setHeaderNote`); empty: none
    void headerNote(const(wchar)[] note)
    {
        _table.setHeaderNote(note);
    }

    // An anchor was set or cleared; the model has told the table its row by now (`DocumentRows` listens first). `moved`: the row came into
    // the view or left it, the rows after it are other ones: nothing stays picked
    private void anchorChanged(bool moved)
    {
        if (moved)
            _table.forgetPicks();
        _table.updateHover(); // the sign under the mouse depends on whether there is room: it may have changed with this anchor
    }

    /// The row of the message `message` in the table, else as `how` says for a message it doesn't show (RowOf); false if
    /// there is none (no rows, or `RowOf.exact`)
    bool rowOf(size_t message, RowOf how, out size_t row)
    {
        final switch (how)
        {
        case RowOf.exact: return _rows.rowOf(message, row);
        case RowOf.nearest: return _rows.nearestRowOf(message, row);
        }
    }

    /// The message of the row `row`; false if there is none
    bool messageOf(size_t row, out size_t message)
    {
        return _rows.messageOf(row, message);
    }

    /// @brief The rows of the messages `recordFirst`..`recordLast` the table shows are picked alone, quietly (Table.pickRanges): in
    /// pieces where they are sorted apart, joined as they come where one touches the one before.
    /// @param row - the topmost of their rows, the current one (not that of `recordFirst` when sorted).
    /// @return false if it shows none of them, or the topmost is virtual (nothing picked)
    bool pickRecords(size_t recordFirst, size_t recordLast, out size_t row)
    {
        import ptable.rowranges : RowRange;

        RowRange[] ranges;
        _rows.rowRunsOf(recordFirst, recordLast, (size_t from, size_t count) nothrow {
            const last = from + count - 1;
            if (ranges.length && ranges[$ - 1].last + 1 == from)
                ranges[$ - 1].last = last;
            else if (ranges.length && last + 1 == ranges[$ - 1].first)
                ranges[$ - 1].first = from;
            else
                ranges ~= RowRange(from, last);
            return true;
        });
        if (ranges.length == 0 || !table.pickRanges(ranges))
            return false;
        long current;
        if (!table.currentRow(current))
            return false;
        row = cast(size_t) current;
        return true;
    }

    /// The records rise with the rows (DocumentView.recordsRise)
    bool recordsRise()
    {
        return _rows.recordsRise();
    }

    /// The records of the rows `rowFirst` to `rowLast` as runs (DocumentView.recordRunsOf)
    void recordRunsOf(size_t rowFirst, size_t rowLast, scope bool delegate(size_t record, size_t count) nothrow run)
    {
        _rows.recordRunsOf(rowFirst, rowLast, run);
    }

    /// The rows of the table
    size_t rowCount()
    {
        return _rows.count();
    }

    /// What a copy from the context menu takes (`CopyTarget`): the text or the rows picked, or the cell of the message `message` in
    /// the column `column` of the model; empty for a cell of a message the table doesn't show (gone with the head of a stream's log
    /// while the menu was open)
    wstring copyOf(CopyTarget target, size_t message, size_t column)
    {
        size_t row;
        if (target == CopyTarget.cell && !_rows.rowOf(message, row))
            return null;
        return _table.textToCopy(target, row, column);
    }

    Table table() { return _table; }
    ScrolledTable scrolled() { return _scrolled; }

    /// What the table tells its host (the table's and the bar's)
    ref TableEvents events() { return _scrolled.events; }

    /// The host captured the mouse (`on`; a press or a drag of the table or its bars) or let it go: the document holds
    /// the merges of its sorted views meanwhile, so that no rows move under the drag (AppSession.tableHolds)
    void captured(bool on)
    {
        _press.capture(on, () => _source.session.tableHolds(_source.docId),
            (Document held) => _source.session.tableLetsGo(_source.docId, held));
    }

    /// The table and the model let go of the document and the column host. Silently: the tables of a host go together, and
    /// this is called while Sciter takes them off (`Table.detachSilently`)
    void dispose()
    {
        _look.unsubscribe(_lookHandle);
        _source.session.unsubscribeViews(_viewsHandle);
        _table.detachSilently(); // first: nothing after it may fit the widths of the host
        _table.cancelPress(); // a drag that was on goes with the table
        _press.end((Document held) => _source.session.tableLetsGo(_source.docId, held));
        _table.dispose();
        _model.dispose(); // the model stops hearing its source
    }
}

@("PressHold: one hold a press however often the mouse is captured, let go once, of what it held, and by the end of the table")
unittest
{
    string[] told;
    PressHold!string press;
    string holder = "a"; // what a hold holds now: a document opened anew takes the place of another
    auto hold = () { told ~= "hold " ~ holder; return holder; };
    auto release = (string held) { told ~= "letGo " ~ held; };
    press.capture(true, hold, release);
    press.capture(true, hold, release);
    press.capture(false, hold, release);
    press.capture(false, hold, release);
    assert(told == ["hold a", "letGo a"], "captured twice in one press (the bar and the table): once");
    press.end(release);
    assert(told == ["hold a", "letGo a"], "none held: nothing to let go");
    press.capture(true, hold, release);
    holder = "b";
    press.end(release);
    assert(told == ["hold a", "letGo a", "hold a", "letGo a"], "held as the table goes: what it held let go");
}

@("applyLookChange: the host drops what it measured before the table reads its metrics, and only for a change of the fonts")
unittest
{
    string[] order;
    applyLookChange(LookChange.metrics, () { order ~= "drop"; }, (LookChange c) { order ~= "restyle"; });
    assert(order == ["drop", "restyle"]);
    order = null;
    applyLookChange(LookChange.colors, () { order ~= "drop"; }, (LookChange c) { order ~= "restyle"; });
    assert(order == ["restyle"], "colors: nothing to drop");
    order = null;
    applyLookChange(LookChange.metrics, null, (LookChange c) { order ~= "restyle"; });
    assert(order == ["restyle"], "no host hook is no failure");
}

version (unittest)
{
    // A text log of `lines` lines in the temporary folder, opened in a session of its own and loaded whole
    private struct TestLog
    {
        AppSession session;
        DocumentId id;
        string path;

        void close()
        {
            import std.file : remove;

            session.closeAll();
            remove(path);
        }
    }

    // Three lines of candump (a Time column) out of time order: a sort is offered
    private enum outOfOrder = "(1600000002.000000) can0 123#00\n(1600000001.000000) can0 123#00\n(1600000003.000000) can0 123#00\n";

    // A log of `lines` lines of plain text, or of the `lines` lines of `text` (candump: a Time column), loaded in a session
    private TestLog openTestLog(string name, size_t lines, string text = null)
    {
        import core.thread : Thread;
        import core.time : msecs;
        import std.array : replicate;
        import std.file : tempDir, write;
        import std.path : buildPath;
        import domain.document : Document;
        import domain.document_store : DocumentStore;
        import domain.log_document : LogDocument;
        import log_core.log_format : ChoiceOrigin, FormatChoice;
        import ui.app_settings : AppSettings;

        TestLog log;
        log.path = buildPath(tempDir(), name);
        write(log.path, text !is null ? text : "a line of the log with some words in it\n".replicate(lines));
        log.session = new AppSession(AppSettings.init, new DocumentStore(),
            (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin), (in AppSettings s) {});
        log.id = log.session.openFile(log.path).docId;
        foreach (attempt; 0 .. 500)
        {
            log.session.dispatchEvents();
            log.session.takeScriptCalls();
            if (log.session.doc(log.id).mainView.itemsCount == lines && log.session.doc(log.id).state.loaded)
                break; // loaded: what can be sorted is known, and told
            Thread.sleep(10.msecs);
        }
        assert(log.session.doc(log.id).mainView.itemsCount == lines, "the log is loaded");
        return log;
    }
}

@("LogTable: an anchor cleared in the results of a growing log takes its row out: the lines written after keep the place and the selection")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.stdio : File;
    import ptable.painter : RecordingCanvas;
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : defaultLogLook;

    string lines;
    foreach (i; 0 .. 300)
        lines ~= i % 3 ? "a line dropped\n" : "a line kept\n";
    auto opened = openTestLog("log_tracy_log_table_anchor_out.log", 300, lines);
    scope (exit) opened.close();
    auto doc() { return opened.session.doc(opened.id); }
    void pump(bool delegate() done)
    {
        foreach (attempt; 0 .. 500)
        {
            opened.session.dispatchEvents();
            opened.session.takeScriptCalls();
            if (done())
                return;
            Thread.sleep(10.msecs);
        }
        assert(false, "the log did not come to the state awaited");
    }

    assert(opened.session.startChipSearch(opened.id, `[{"text": "kept", "kind": "text", "matchCase": false}]`) == "");
    pump(() => doc.searchView.itemsCount == 100);
    auto log = new LogTable(TableSource(opened.session, opened.id, true, new ColumnHost), defaultLogLook(), new FakeMeasurer);
    scope (exit) log.dispose();
    log.table.resize(400, 300);
    auto canvas = new RecordingCanvas;
    size_t all, found; // the records and the results awaited
    bool shown; // the results were told to the tables since both are there
    ViewListener ears;
    ears.viewShown = (bool search, ViewVersion v) {
        shown = shown || search && doc.mainView.itemsCount == all && doc.searchView.itemsCount == found;
    };
    const handle = opened.session.subscribeViews(opened.id, ears); // after the table: it heard the view when this does
    scope (exit) opened.session.unsubscribeViews(handle);
    // Written to the log and shown: the results have `count` rows, as the table does
    void grow(string line, size_t count)
    {
        all = doc.mainView.itemsCount + 1;
        found = count;
        shown = false;
        File(opened.path, "ab").write(line); // the document holds the file: Windows refuses std.file.append
        pump(() => shown);
        log.table.paint(canvas);
    }

    grow("a line kept\n", 101);
    opened.session.setAnchor(opened.id, 100, true);
    assert(doc.searchView.itemsCount == 102, "listed by its anchor");
    grow("a line dropped\n", 102); // the views told with its row in them
    opened.session.setAnchor(opened.id, 100, false);
    assert(doc.searchView.itemsCount == 101);
    log.table.scrollTo(40);
    log.table.select(45);
    log.table.paint(canvas);
    const first = log.table.position.first;
    assert(first > 0);
    grow("a line dropped\n", 101);
    assert(log.table.position.first == first && log.table.selected == 45, "a line not found changes nothing");
    grow("a line kept\n", 102);
    assert(log.table.position.first == first && log.table.selected == 45, "a row more at the end");
    log.table.setFollowingEnd(true);
    log.table.paint(canvas);
    opened.session.setAnchor(opened.id, 100, true);
    grow("a line dropped\n", 103);
    opened.session.setAnchor(opened.id, 100, false);
    grow("a line dropped\n", 102);
    assert(log.table.isFollowingEnd, "the end is followed on");
}

@("DocumentRows: the rows of the main view look another way when the search view is shown anew (what the search found marks them)")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import ptable.model : ModelChange;
    import ui.log_table.document_model : DocumentRows;

    auto opened = openTestLog("log_tracy_log_table_found.log", 50);
    scope (exit) opened.close();
    auto main = new DocumentRows(opened.session, opened.id, false);
    auto search = new DocumentRows(opened.session, opened.id, true);
    ModelChange[] heardMain, heardSearch;
    main.subscribe((const ModelChange c) { heardMain ~= c; });
    search.subscribe((const ModelChange c) { heardSearch ~= c; });
    assert(opened.session.startChipSearch(opened.id, `[{"text": "words", "kind": "text", "matchCase": false}]`) == "");
    import std.algorithm.searching : canFind;

    // The count grows on the worker's thread, the views are told of at a dispatch: wait for the news itself, not only for the count
    // (the count may reach 50 right after a dispatch, which told nothing yet)
    size_t attempts;
    for (; attempts < 500; ++attempts)
    {
        opened.session.dispatchEvents();
        opened.session.takeScriptCalls();
        if (opened.session.doc(opened.id).searchView.itemsCount == 50
            && heardMain.canFind!(c => c.kind == ModelChange.Kind.looks))
            break;
        Thread.sleep(10.msecs);
    }

    // What the test saw, for a failure on a machine where it can't be watched (a runner of CI)
    string seen()
    {
        import std.algorithm.iteration : map;
        import std.format : format;

        auto doc = opened.session.doc(opened.id);
        return format("after %s of 500 attempts: found %s, main rows %s; the main rows heard %s, the search rows %s",
            attempts, doc.searchView.itemsCount, doc.mainView.itemsCount,
            heardMain.map!(c => c.kind), heardSearch.map!(c => c.kind));
    }

    assert(heardMain.canFind!(c => c.kind == ModelChange.Kind.looks), "the main rows show what was found: " ~ seen());
    assert(!heardSearch.canFind!(c => c.kind == ModelChange.Kind.looks), "the search rows are told their own view as rows");
}

@("DocumentColumns: what a chip finds carries the chip's color, not its place in the query")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import ptable.memory : Buffer, mallocAllocator;
    import ptable.model : Fragment;
    import ui.log_table.document_model : DocumentColumns, DocumentRows, LogRow;

    auto opened = openTestLog("log_tracy_log_table_chip_colors.log", 5);
    scope (exit) opened.close();
    // "a line of the log with some words in it": "line" at 2, "words" at 28
    assert(opened.session.startChipSearch(opened.id, `[{"text": "line", "kind": "text", "matchCase": false, "color": 5},
        {"text": "words", "kind": "text", "matchCase": false, "color": 2}]`) == "");
    foreach (attempt; 0 .. 500)
    {
        opened.session.dispatchEvents();
        opened.session.takeScriptCalls();
        if (opened.session.doc(opened.id).searchView.itemsCount == 5)
            break;
        Thread.sleep(10.msecs);
    }
    assert(opened.session.doc(opened.id).searchView.itemsCount == 5, "the search found every line");
    auto rows = new DocumentRows(opened.session, opened.id, true);
    LogRow row;
    assert(rows.fetch(0, row));
    auto payload = new DocumentColumns(opened.session, opened.id, null).get()[$ - 1];
    auto found = Buffer!Fragment(mallocAllocator());
    payload.fragments(row, found);
    assert(found.length == 2);
    assert(found[][0].start == 2 && found[][0].extra.bits == 5 && found[][1].start == 28 && found[][1].extra.bits == 2);
}

@("LogTable: the margins left and right of the rows in the look are those of its column host, from the start and after a change of the look")
unittest
{
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : LogSpacing, defaultLogLook;

    auto look = defaultLogLook();
    LogSpacing spacing;
    spacing.rowsMarginLeft = 10;
    spacing.rowsMarginRight = 20;
    look.setSpacing(spacing);
    auto opened = openTestLog("log_tracy_log_table_margins.log", 50);
    scope (exit) opened.close();
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), look, new FakeMeasurer);
    log.table.resize(400, 300);
    assert(log.table.rowsArea.x == 10 && log.table.rowsArea.w == 370);
    spacing.rowsMarginLeft = 5;
    look.setSpacing(spacing);
    assert(log.table.rowsArea.x == 5 && log.table.rowsArea.w == 375);
    log.dispose();
}

@("LogTable: the row of a message is the table's; a copy from the menu takes the cell of its message, none of a message not shown")
unittest
{
    import ptable.painter : RecordingCanvas;
    import ptable_text.testing : FakeMeasurer;
    import ptable.rowranges : RowRange;
    import ui.log_table.log_look : defaultLogLook;

    auto opened = openTestLog("log_tracy_log_table_copy_of.log", 5);
    scope (exit) opened.close();
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), defaultLogLook(), new FakeMeasurer);
    scope (exit) log.dispose();
    log.table.resize(400, 300);
    size_t row;
    assert(log.rowOf(3, RowOf.exact, row) && row == 3);
    assert(!log.rowOf(9, RowOf.exact, row) && log.rowOf(9, RowOf.nearest, row) && row == 4,
        "past the end: none, the nearest is the last row");
    assert(log.pickRecords(2, 9, row) && row == 2 && log.table.selectedRanges == [RowRange(2, 4)],
        "the rows of a range of records: those shown");
    assert(!log.pickRecords(7, 9, row), "none shown: no row");
    enum index = 1; // the Index column: the number of the message
    log.table.paint(new RecordingCanvas); // the columns are read
    assert(log.table.columnId(index) == "index" && log.copyOf(CopyTarget.cell, 2, index) == "2"w);
    assert(log.copyOf(CopyTarget.cell, 9, index).length == 0, "a message the table doesn't show copies nothing");
}

@("LogTable: a disposed table leaves its column host silently: the other table of the host is not told to lay out anew")
unittest
{
    import ptable.layout : LayoutChange;
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : defaultLogLook;

    auto opened = openTestLog("log_tracy_log_table_silent_dispose.log", 5);
    scope (exit) opened.close();
    auto host = new ColumnHost;
    auto look = defaultLogLook();
    auto stays = new LogTable(TableSource(opened.session, opened.id, false, host), look, new FakeMeasurer);
    scope (exit) stays.dispose();
    auto goes = new LogTable(TableSource(opened.session, opened.id, true, host), look, new FakeMeasurer);
    stays.table.resize(400, 300);
    goes.table.resize(300, 300); // the narrower one sets the room of the columns
    size_t told;
    host.subscribe((const LayoutChange change) { ++told; });
    goes.dispose();
    assert(told == 0, "the room is another now, but nobody is asked to follow it");
}

@("LogTable: a table made not to wrap the Payload has rows of one line from the start")
unittest
{
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : defaultLogLook;

    auto opened = openTestLog("log_tracy_log_table_no_wrap.log", 5);
    scope (exit) opened.close();
    auto wrapped = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), defaultLogLook(), new FakeMeasurer);
    scope (exit) wrapped.dispose();
    auto cut = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost, TableSettings(wrapPayload: false)), defaultLogLook(), new FakeMeasurer);
    scope (exit) cut.dispose();
    wrapped.table.resize(300, 300); // the Payload does not fit in one line
    cut.table.resize(300, 300);
    assert(cut.table.rowHeight(0) < wrapped.table.rowHeight(0), "the Payload is cut, not wrapped");
}

@("LogTable.showOrder: the titles mark the order its document shows, from the start, also once the columns are made again; only the header is painted again")
unittest
{
    import domain.document : OrderUnavailable, ViewOrder;
    import ptable.ports : Canvas, Color, FontId, LineStyle, Rect;
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : defaultLogLook;

    static final class SortMarks : Canvas
    {
        Color mark;
        size_t marks; // the corners of the marks sorted
        void fillRect(Rect area, Color color) {}
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) { marks += color == mark; }
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) {}
    }

    auto look = defaultLogLook();
    auto opened = openTestLog("log_tracy_log_table_sort_mark.log", 3, outOfOrder);
    scope (exit) opened.close();
    assert(opened.session.doc(opened.id).timeSortColumnId.length, "candump: a Time column");
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), look, new FakeMeasurer);
    scope (exit) log.dispose();
    log.table.resize(600, 300);
    SortMarks paint()
    {
        auto canvas = new SortMarks;
        canvas.mark = look.palette.headerSortMark;
        log.table.paint(canvas);
        return canvas;
    }

    assert(paint().marks == 1, "the order of the file from the start: the Index");
    Rect[] areas;
    size_t whole;
    log.events.invalidateArea = (Rect r) { areas ~= r; };
    log.events.invalidate = () { ++whole; };
    log.showOrder(OrderShown(ViewOrder.file, true));
    assert(areas.length == 1 && areas[0].y == 0 && whole == 0, "the header only");
    const sorting = paint();
    assert(sorting.marks == 1, "the Index sorted; the Time column being sorted by is not marked yet");
    log.showOrder(OrderShown(ViewOrder.file, true));
    assert(areas.length == 1, "the same marks: nothing");
    log.showOrder(OrderShown(ViewOrder.file, false, OrderUnavailable.alreadyByTime));
    assert(paint().marks == 2, "by time already: both");
    change(log, (ref s) { s.wrapPayload = false; }); // the columns are made again
    assert(paint().marks == 2, "the columns made anew show them too");
    log.showOrder(OrderShown(ViewOrder.byTime));
    const byTime = paint();
    assert(byTime.marks == 1, "by time: the Time column alone");
}

@("LogTable: the order its document shows is heard by the table itself, as the session tells it")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import ptable.ports : Rect;
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : defaultLogLook;

    auto opened = openTestLog("log_tracy_log_table_order_heard.log", 3, outOfOrder);
    scope (exit) opened.close();
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), defaultLogLook(), new FakeMeasurer);
    scope (exit) log.dispose();
    size_t header;
    log.events.invalidateArea = (Rect r) { ++header; };
    opened.session.startTimeSort(opened.id);
    foreach (attempt; 0 .. 500)
    {
        opened.session.dispatchEvents();
        opened.session.takeScriptCalls();
        if (header)
            break;
        Thread.sleep(10.msecs);
    }
    assert(header, "the marks of the change asked, or of its end, painted");
}

@("LogTable: the wrap of the Payload turned off and on for a table that is there changes the height of its rows")
unittest
{
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : defaultLogLook;

    auto opened = openTestLog("log_tracy_log_table_wrap_toggle.log", 5);
    scope (exit) opened.close();
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), defaultLogLook(), new FakeMeasurer);
    scope (exit) log.dispose();
    log.table.resize(300, 300);
    const wrapped = log.table.rowHeight(0);
    change(log, (ref s) { s.wrapPayload = false; });
    assert(log.table.rowHeight(0) < wrapped);
    change(log, (ref s) { s.wrapPayload = true; });
    assert(log.table.rowHeight(0) == wrapped);
}

// The settings of `log` with `edit` done to them, as the application changes one and keeps the others
version (unittest) private void change(LogTable log, scope void delegate(ref TableSettings) edit)
{
    auto now = log.settings;
    edit(now);
    log.settings = now;
}

@("LogTable: the parts of the Payload told apart by color are turned off and on for a table that is there, the rows keep their place")
unittest
{
    import std.array : replicate;
    import ptable.ports : Canvas, Color, FontId, LineStyle, Rect;
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : defaultLogLook;

    static final class Inks : Canvas
    {
        size_t[Color] texts; // how many texts were drawn in a color
        void drawText(FontId font, const(wchar)[] text, double x, double baseline, Color color) { ++texts[color]; }
        void fillRect(Rect area, Color color) {}
        void drawParagraph(FontId font, const(wchar)[] text, double x, double top, double width, Color color) {}
        void fillRoundRect(Rect area, double radius, Color color) {}
        void strokeEllipse(double cx, double cy, double rx, double ry, double width, Color color) {}
        void fillPolygon(const(double)[] xy, Color color) {}
        void fillCircle(double cx, double cy, double radius, Color fill, Color line) {}
        void pushClip(Rect area) {}
        void popClip() {}
        void fillLine(Rect area, Color color, LineStyle style) {}
    }

    auto look = defaultLogLook();
    auto opened = openTestLog("log_tracy_log_table_syntax_toggle.log", 200, "a line of the log that took 12 seconds\n".replicate(200));
    scope (exit) opened.close();
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), look, new FakeMeasurer);
    scope (exit) log.dispose();
    log.table.resize(900, 300);
    log.table.queueScroll(700);
    bool toldIn(LogTable shown)
    {
        auto canvas = new Inks;
        shown.table.paint(canvas);
        return (look.palette.syntaxNumber in canvas.texts) !is null;
    }

    bool told() { return toldIn(log); }

    assert(told());
    const first = log.table.stats.first;
    assert(first > 0);
    change(log, (ref s) { s.payloadSyntax = false; });
    assert(!told() && log.table.stats.first == first);
    change(log, (ref s) { s.payloadSyntax = true; });
    assert(told() && log.table.stats.first == first);

    auto source = TableSource(opened.session, opened.id, false, new ColumnHost);
    source.settings.payloadSyntax = false;
    auto plain = new LogTable(source, look, new FakeMeasurer);
    scope (exit) plain.dispose();
    plain.table.resize(900, 300);
    assert(!toldIn(plain), "a table made with the setting off starts so");
}

@("LogTable: the room left of the Payload in a changed look reaches the columns of a table that is there")
unittest
{
    import ptable_text.testing : FakeMeasurer;
    import ui.log_table.log_look : LogSpacing, defaultLogLook;

    auto look = defaultLogLook();
    auto opened = openTestLog("log_tracy_log_table_spacing.log", 5);
    scope (exit) opened.close();
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), look, new FakeMeasurer);
    scope (exit) log.dispose();
    log.table.resize(1200, 300); // the Payload fits in one line
    const oneLine = log.table.rowHeight(0);
    LogSpacing spacing;
    spacing.payloadPadLeft = 1000;
    look.setSpacing(spacing);
    assert(log.table.rowHeight(0) > oneLine, "little room left for the text: it wraps");
}

@("LogTable: the rows of a document scrolled frame after frame take no memory of the garbage collector")
unittest
{
    import core.memory : GC;
    import core.thread : Thread;
    import core.time : msecs;
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import domain.document : Document;
    import domain.document_store : DocumentStore;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import ptable.ports : Canvas, Color, FontId, LineStyle, Rect;
    import ptable_text.testing : FakeMeasurer;
    import ui.app_settings : AppSettings;
    import ui.log_table.log_look : defaultLogLook;

    static final class Null : Canvas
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

    auto opened = openTestLog("log_tracy_log_table_frames.log", 2000);
    scope (exit) opened.close();
    auto log = new LogTable(TableSource(opened.session, opened.id, false, new ColumnHost), defaultLogLook(), new FakeMeasurer);
    scope (exit) log.dispose();
    static void noFrame() {}
    import std.functional : toDelegate;
    log.table.events.needFrame = toDelegate(&noFrame);
    log.table.resize(400, 300);
    auto canvas = new Null;
    double t = 0;
    void scrollAround(int frames)
    {
        foreach (i; 0 .. frames)
        {
            log.table.queueScroll(i % 2 ? 37 : -25);
            log.table.paint(canvas);
        }
        foreach (i; 0 .. frames)
        {
            log.table.wheel(i % 3 ? 300 : -200, t += 16);
            log.table.tick(t);
            log.table.paint(canvas);
        }
    }

    scrollAround(30); // warms up the columns, the arenas, the maps, the scratch arrays; the Index is marked sorted from the start, as in the app
    const before = GC.stats().allocatedInCurrentThread;
    scrollAround(100);
    assert(GC.stats().allocatedInCurrentThread == before, "a frame allocated from the garbage collector");
}
