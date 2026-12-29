//! The rows of a view of a document for the log table (ptable): the view as a `RowSource` (`DocumentRows`,
//! which tells the changes of the document), the columns as the log table shows them (`documentColumns`:
//! ui/row_cells; a record of a file sent in the log shows its label in the Payload, `transferLabel`), the marks of a row (`LogMarks`:
//! its level, found, anchored, the rule it matches, the glyph of its transfer) found once when the row is read and
//! given to the row and the cells that draw by them, and the model both tables of a
//! document are made of (`documentTableModel`, a `ColumnarModel` of ptable). Free of Sciter.
//! docs/stories/painted-table.md.
module ui.log_table.document_model;

import domain.document_id : DocumentId;
import domain.document : DocumentView, RecordRows, TextGrown;
import domain.document_item : DocumentItem;
import log_core.log_format : ColumnInfo, ColumnKind, TransferKind;
import log_core.log_level : LogLevel;
import log_core.rule_filter : RuleId;
import log_core.search_filter : MatchBuffer;
import ptable.columnar : Column, ColumnarModel, RowSource;
import ptable.column : TableColumn;
import ptable.layout : ColumnDef;
import ptable.listeners : Listeners;
import ptable.memory : Buffer, mallocAllocator;
import ptable.model;
import ptable.ports : Color;
import ptable.cellparts : HeadedCellPartsExtractor, firstSpace;
import ptable_text.columnstyle : ColumnStyle;
import ptable_text.measurer : TextMeasurer;
import ptable_text.columnstyle : Halign, Valign;
import ui.app_session : AppSession;
import ui.log_table.sort_mark : SortMark;
import ui.log_table.text_column : TextColumn;
import ui.log_table.marks;
import ui.log_table.log_columns : anchorColumnId, AnchorColumn, indexColumnId, LevelColumn, LevelInkColumn, PayloadColumn;
import ui.log_table.column_widths : anchorMinWidth, columnMinWidth, columnMinWidthKey, indexMinWidth, minWidthOf, payloadMinWidth;
import ui.log_table.log_look : LogColor, LogFont, LogLook, defaultLogLook;
import ui.log_table.log_syntax : LogSyntax;
import ui.log_table.table_settings : TableSettings;
import ui.log_table.view_events : ViewChangeTracker;
import ui.row_cells : putColumnText, putNumber, tableZone, transferLabel;
import ui.view_listeners : ViewListener, ViewVersion;

import std.datetime.timezone : TimeZone;
import utils.date_order : DateOrder;
import std.typecons : Tuple;
import std.uni : toLower;

/// The parts of a cell of time: its date heads the rows of its day ("2026/11/18 12:34:56.000001", `putTime`); a time
/// since boot or none has no date
immutable HeadedCellPartsExtractor timeParts = new immutable HeadedCellPartsExtractor(&firstSpace);

/// What the look and the settings say of the columns of the log table: the room left and right of the Payload text (less than 0:
/// the geometry's), the settings of the application for the log tables, and what the columns ask as they draw. The model compares it with what the columns were
/// made with (`DocumentColumns.get`): any field changed makes them anew, a delegate counts as changed unless it is the same one
struct LogColumnLook
{
    double payloadPadLeft = -1, payloadPadRight = -1;
    TableSettings settings; /// of the application: the wrap of the Payload, the order of the dates...
    LogLook look; /// the colors the columns that draw by themselves read; null: the default look
    bool delegate() anchorsFull; /// whether no room is left for another anchor: null, there is always room
    TextMeasurer measurer; /// what the columns measure their texts and fonts by; null: nothing (a test)
    string formatId; /// the format of the document: its columns have the least widths the CSS names by it (`dlt-time`)
    double[string] minWidths; /// the least widths of the columns in dips by their keys (`ui.log_table.column_widths`); none: those of the code
    bool delegate(RuleId rule, out Color color) ruleColor; /// the color of a filter rule the anchor shows; null: none
    double rowPadTop = -1, rowPadBottom = -1; /// the room above and under the text of every cell; less than 0: the geometry's
    SortMark delegate(string columnId) sortMarkOf; /// how the table is sorted by a column (`TextColumn.sortMarkOf`); null: by none
}

/// A row of a view of a document as the log table reads it: the record and its marks, found once when it is read (`DocumentRows.fetch`):
/// the columns draw by them and need not look for the rule again
struct LogRow
{
    DocumentItem item;
    LogMarks marks;
}

/// The marks of a row whose record is `item` and matches the filter rule `rule` (not valid: none)
LogMarks logMarksOf(ref const DocumentItem item, RuleId rule)
{
    return LogMarks(item.message.level, item.found, item.anchored, rule, transferGlyphOf(item.transfer.kind));
}

// The glyph the Payload draws before the label of a record of a transfer of the kind `kind`
private TransferGlyph transferGlyphOf(TransferKind kind) pure nothrow @nogc @safe
{
    final switch (kind)
    {
    case TransferKind.none:
        return TransferGlyph.none;
    case TransferKind.data:
        return TransferGlyph.packet;
    case TransferKind.start:
    case TransferKind.end:
    case TransferKind.error:
        return TransferGlyph.file;
    }
}

/// The columns of a table of the log: a column of the anchor marks, the Index, the columns of the
/// format but the Payload, which takes the rest and is the last; a column of time groups the rows by its date.
/// Pure, for the tests.
TableColumn[] logColumns(const(ColumnInfo)[] columns, LogColumnLook look = LogColumnLook.init)
{
    auto palette = look.look !is null ? look.look : defaultLogLook();
    auto anchorDef = ColumnDef(anchorColumnId, "⚓", minWidthOf(look.minWidths, anchorColumnId, anchorMinWidth));
    anchorDef.selectable = false;
    anchorDef.clickable = true; // a click sets or clears the anchor
    auto anchor = new AnchorColumn(anchorDef, palette, look.anchorsFull, look.ruleColor, look.measurer);
    anchor.style.cell.halign = Halign.center; // the mark stands in the middle of its cell
    auto index = new TextColumn(ColumnDef(indexColumnId, "Index", minWidthOf(look.minWidths, indexColumnId, indexMinWidth)), palette, look.measurer);
    index.style.cell.halign = Halign.right;
    anchor.style.header.halign = index.style.header.halign = Halign.center;
    anchor.style.cell.font = index.style.cell.font = LogFont.aux;
    index.style.cell.ink = LogColor.aux; // a number that helps to read the row, not what it says: muted
    anchor.style.header.font = LogFont.markHeader; // its title is the mark itself
    anchor.style.cell.keepInViewY = index.style.cell.keepInViewY = true; // in a row the Payload makes tall, they stay in the part seen
    anchor.style.cell.valign = index.style.cell.valign = Valign.middle;
    // the room above and under the text, the same in every cell: the rows stand apart by it, not by stripes
    anchor.style.cell.padTop = index.style.cell.padTop = look.rowPadTop;
    anchor.style.cell.padBottom = index.style.cell.padBottom = look.rowPadBottom;
    anchor.sortMarkOf = index.sortMarkOf = look.sortMarkOf;
    TableColumn[] made = [anchor, index];
    foreach (i, ref c; columns)
    {
        const def = i + 1 == columns.length ? ColumnDef(c.id, c.title, minWidthOf(look.minWidths, "payload", payloadMinWidth), true)
            : ColumnDef(c.id, c.title, minWidthOf(look.minWidths, columnMinWidthKey(look.formatId, c.id), columnMinWidth));
        TextColumn column = c.kind == ColumnKind.Level ? new LevelColumn(def, palette, look.measurer)
            : c.byLevel ? new LevelInkColumn(def, palette, look.measurer)
            : def.flex ? new PayloadColumn(def, palette, look.measurer, look.settings.payloadSyntax ? new LogSyntax : null)
            : new TextColumn(def, palette, look.measurer);
        // the numbers and texts of the columns stand at their right side, a level in the middle, the Payload at its left;
        // the titles are in the middle but the Payload's
        column.style.cell.halign = c.kind == ColumnKind.Level ? Halign.center : Halign.right;
        column.style.cell.font = c.kind == ColumnKind.Level ? LogFont.level : LogFont.aux;
        if (c.kind != ColumnKind.Level && !def.flex)
            column.style.cell.ink = LogColor.aux; // times, ids, types: muted, the Payload and the levels in their own
        column.style.header.halign = Halign.center;
        column.sortMarkOf = look.sortMarkOf;
        column.style.cell.keepInViewY = !def.flex; // the Payload makes the row tall, the others stay in the part of it seen
        column.style.cell.valign = Valign.middle;
        column.style.cell.padTop = look.rowPadTop;
        column.style.cell.padBottom = look.rowPadBottom;
        if (def.flex)
        {
            column.style.cell.halign = column.style.header.halign = Halign.left;
            column.style.cell.font = LogFont.payload; // the font of the window or a monospace one, as the settings say (ui/log_table/look_json)
            // the text of the last column and its title start a bit further from its border
            column.style.cell.padLeft = column.style.header.padLeft = look.payloadPadLeft;
            column.style.cell.padRight = column.style.header.padRight = look.payloadPadRight;
            column.style.wrap = look.settings.wrapPayload;
        }
        column.style.group.halign = Halign.center; // the head of a group of rows (the date) stands in the middle of its plate
        column.style.group.font = LogFont.groupHead; // bold, the titles of the header keep their own font
        if (c.kind == ColumnKind.Time)
            column.parts = timeParts;
        made ~= column;
    }
    return made;
}


/// The columns of a table of the log as ptable's columns of a `LogRow`: the anchor marks (no text), the Index, and a column of the format
/// each. The anchor, the Index, the level and the Payload draw by the marks of the row: their cells carry them; the Payload by the
/// fragments it is told too. A record of a file sent in the log shows its label in the Payload (`transferLabel`), not its text.
Column!LogRow[] documentColumns(const(ColumnInfo)[] infos, immutable TimeZone zone, LogColumnLook look = LogColumnLook.init,
    void delegate(ref const LogRow, ref Buffer!Fragment) payloadFragments = null)
{
    auto made = logColumns(infos, look);
    auto columns = new Column!LogRow[made.length];
    foreach (i, column; made)
        columns[i].column = column;
    columns[1].text = (ref const LogRow row, ref Buffer!wchar into) { putNumber(into, row.item.realIndex); };
    // what a column that draws more than text draws by is in the data of its own cell, not of the row
    Extra delegate(ref const LogRow) marks = (ref const LogRow row) => packMarks(row.marks);
    columns[0].extra = columns[1].extra = marks;
    foreach (i; 0 .. infos.length)
    {
        columns[2 + i].text = formatColumnText(infos, i, zone, look.settings.dateOrder);
        if (infos[i].kind == ColumnKind.Level || infos[i].byLevel)
            columns[2 + i].extra = marks;
    }
    columns[$ - 1].fragments = payloadFragments; // what the search found shows in the Payload, the last column
    columns[$ - 1].extra = marks; // the glyph of a file sent in the log (PayloadColumn)
    columns[$ - 1].shownText = (ref const LogRow row, const(wchar)[] text, wchar[] scratch) nothrow @nogc
        => transferLabel(row.item.transfer, row.item.transferName, row.item.transferDate, scratch); // null for a record of no transfer: its text
    return columns;
}

// The writer of the cell of the column `at` of the format. A function of its own: a closure made in a loop
// shares the variables of the loop's function (every column would write the last one's text)
private void delegate(ref const LogRow, ref Buffer!wchar) formatColumnText(const(ColumnInfo)[] infos, size_t at, immutable TimeZone zone,
    DateOrder dateOrder)
{
    return (ref const LogRow row, ref Buffer!wchar into) {
        putColumnText(into, row.item.message, infos[at], zone, dateOrder);
    };
}

/// The extra data of a row of the log: its marks
Extra rowExtraOf(ref const LogRow row)
{
    return packMarks(row.marks);
}

/// A view of a document as the rows of a table; tells the changes of the document by the rule of
/// ReadyView.dataVersion: rows appended under one version, the changes in place told by themselves, everything
/// for a new one. Its rows are the positions of the view from the first one it was told (`ViewChangeTracker`): until a trim is told,
/// the rows gone read as none, nothing moves
final class DocumentRows : RowSource!LogRow
{
    private AppSession _session;
    private DocumentId _docId;
    private bool _search;
    private ViewChangeTracker _tracker;
    private Listeners!ModelChange _listeners;
    private size_t _sessionHandle;
    private bool _hearing;
    private bool _reread; // the same log opened anew: the views shown till one has content are its rows read anew

    this(AppSession session, DocumentId docId, bool search)
    {
        _session = session;
        _docId = docId;
        _search = search;
    }

    private DocumentView view()
    {
        auto doc = _session.doc(_docId);
        return _search ? doc.searchView : doc.mainView;
    }

    size_t count()
    {
        return _tracker.rows(view().itemsCount());
    }

    /// The record at `index` and its marks: the filter rule it matches is looked for here, once a row
    bool fetch(size_t index, ref LogRow row)
    {
        if (!view().fetchItem(_tracker.positionOf(index), row.item))
            return false;
        row.marks = logMarksOf(row.item, _session.ruleOf(_docId, row.item));
        return true;
    }

    ulong idOf(ref const LogRow row)
    {
        return row.item.realIndex;
    }

    bool indexOf(ulong rowId, out size_t position)
    {
        return rowOf(cast(size_t) rowId, position);
    }

    /// The row of the message `message`; false if the view doesn't show it (a message gone with the head of the log too)
    bool rowOf(size_t message, out size_t row)
    {
        size_t position;
        return view().positionOf(message, position) && _tracker.rowOf(position, row);
    }

    /// The message of the row `row`, not read (DocumentView.recordAt): cheap; false if there is none (gone, or past
    /// the last)
    bool messageOf(size_t row, out size_t message)
    {
        return view().recordAt(_tracker.positionOf(row), message);
    }

    /// @brief Tells `run(row, count)` the rows that show the messages [recordFirst, recordLast] as runs, in the order of
    /// the messages (DocumentView.positionRunsOf); the rows gone are left out
    void rowRunsOf(size_t recordFirst, size_t recordLast, scope bool delegate(size_t row, size_t count) nothrow run)
    {
        view().positionRunsOf(recordFirst, recordLast, (size_t position, size_t count) nothrow {
            const top = _tracker.positionOf(0); // the first position left
            if (position + count <= top)
                return true;
            const from = position > top ? position : top;
            size_t row;
            return !_tracker.rowOf(from, row) || run(row, count - (from - position));
        });
    }

    /// The records rise with the rows (DocumentView.recordsRise): not while they are sorted by time
    bool recordsRise()
    {
        return view().recordsRise();
    }

    /// The records of the rows `rowFirst` to `rowLast` as runs (DocumentView.recordRunsOf)
    void recordRunsOf(size_t rowFirst, size_t rowLast, scope bool delegate(size_t record, size_t count) nothrow run)
    {
        view().recordRunsOf(_tracker.positionOf(rowFirst), _tracker.positionOf(rowLast), run);
    }

    /// The row nearest to the message `message` (DocumentView.nearestPositionOf: Go to Message): its own, of the first message
    /// after it the view shows, else the last; false for an empty view
    bool nearestRowOf(size_t message, out size_t row)
    {
        size_t position;
        return view().nearestPositionOf(message, position) && _tracker.rowOf(position, row);
    }

    // The session is listened to while somebody listens to the rows
    size_t subscribe(ModelListener listener)
    {
        if (!_hearing)
        {
            _hearing = true;
            // A table made on a view that is there reads what it has, and begins where the view does (after a trim)
            _tracker.begin(_session.viewVersion(_docId, _search), view().itemsCount(), view().firstPosition());
            ViewListener ears;
            ears.viewShown = &viewShown;
            ears.columnsChanged = &columnsChanged;
            ears.rulesChanged = &rulesChanged;
            ears.headTrimmed = &headTrimmed;
            ears.anchorChanged = &anchorChanged;
            ears.textGrown = &textGrown;
            ears.replaced = () { _tracker.restart(); };
            ears.reread = () { _reread = true; };
            _sessionHandle = _session.subscribeViews(_docId, ears);
        }
        return _listeners.add(listener);
    }

    void unsubscribe(size_t handle)
    {
        _listeners.remove(handle);
        if (_hearing && _listeners.length == 0)
        {
            _hearing = false;
            _session.unsubscribeViews(_sessionHandle);
        }
    }

    // A view of the document was shown anew: this view's own grows or is replaced; the search view shown anew marks other rows of the
    // main view found (`DocumentItem.found`, the matches of the chips), which look another way
    private void viewShown(bool search, ViewVersion shown)
    {
        ModelChange change;
        if (search == _search)
        {
            if (_tracker.next(shown, view().itemsCount(), view().firstPosition(), change))
            {
                // The same log read anew is no other list: following the end goes on (rule 30 of .ai/rules/ux.md)
                change.keepsFollowing = _reread && change.kind == ModelChange.Kind.everything;
                tell(change);
            }
            if (shown.has)
                _reread = false;
        }
        else if (search)
            tell(ModelChange(ModelChange.Kind.looks));
    }

    // The ring let the head of the log go: the rows before the first one of the view now went from the top. Read of the view, not
    // told: a view built anew meanwhile begins at its own first
    private void headTrimmed()
    {
        ModelChange change;
        if (_tracker.headTrimmed(view().firstPosition(), change))
            tell(change);
    }

    // The rule a row matches with a color may be another one: the rows look another way
    private void rulesChanged()
    {
        tell(ModelChange(ModelChange.Kind.looks));
    }

    private void columnsChanged()
    {
        tell(ModelChange(ModelChange.Kind.columns));
    }

    // An anchor was set or cleared: the row of its message changed. If it came into the view or left it, the rows
    // after it are other ones. A row that is in the view is read again where it stands; one that left it is not found, so from the
    // start of the view on
    private void anchorChanged(in RecordRows rows)
    {
        const moved = _search ? rows.search : rows.main;
        const rowsNow = moved ? _tracker.recount(view().itemsCount()) : 0;
        size_t row;
        const found = rowOf(rows.message, row);
        if (moved)
            tell(ModelChange(ModelChange.Kind.count, found ? row : 0, rowsNow));
        else if (found)
            tell(ModelChange(ModelChange.Kind.rows, row, row + 1));
    }

    // The text of the last message grew: its row is read and measured again, or came into the view, or left it
    private void textGrown(in TextGrown grown)
    {
        alias Row = ViewChangeTracker.GrownRow;
        const at = _search ? grown.searchAt : grown.mainAt;
        if (at == TextGrown.nowhere)
            return;
        size_t position;
        const moved = !(_search ? grown.rows.search : grown.rows.main) ? Row.stayed
            : view().positionOf(grown.rows.message, position) ? Row.came : Row.left;
        ModelChange change;
        if (_tracker.textGrown(at, moved, view().itemsCount(), change))
            tell(change);
    }

    private void tell(const ModelChange change)
    {
        _listeners.tell(change);
    }
}

/// The columns of a document as the tables show them now (the settings may change them): the same array
/// until the columns of the format or their layout change
final class DocumentColumns
{
    private AppSession _session;
    private DocumentId _docId;
    private const(ColumnInfo)[] _infos;
    private Column!LogRow[] _columns;
    private immutable TimeZone _zone;
    private LogColumnLook delegate() _look; // the look and the settings of the columns: they may change
    private LogColumnLook _made; // what the columns were made with

    this(AppSession session, DocumentId docId, LogColumnLook delegate() look)
    {
        _session = session;
        _docId = docId;
        _zone = tableZone();
        _look = look;
    }

    Column!LogRow[] get()
    {
        const now = _session.tableColumns(_session.doc(_docId));
        auto look = _look !is null ? _look() : LogColumnLook.init;
        look.formatId = _session.doc(_docId).formatInfo.id;
        look.ruleColor = &ruleColor; // the same delegate each time: the columns are not made again for it
        if (_columns.length == 0 || now.ptr !is _infos.ptr || now.length != _infos.length || look != _made)
        {
            _infos = now;
            _made = look;
            _columns = documentColumns(now, _zone, look, &matchesOf);
        }
        return _columns;
    }

    // What the chips of the search found in the payload of a row the search found (a row it did not find costs a test), each in the
    // color of its chip (`LogPalette.match`). A method, not a lambda in `get`: a lambda there would make `get`, called at every row,
    // allocate its closure each time
    private void matchesOf(ref const LogRow row, ref Buffer!Fragment into)
    {
        MatchBuffer found;
        const matches = _session.matchesOf(_docId, row.item, found[]);
        if (matches.length == 0)
            return;
        const colors = _session.searchColors(_docId);
        foreach (match; matches)
            into.put(Fragment(match.start, match.end, Extra(match.chip < colors.length ? colors[match.chip] : match.chip)));
    }

    private bool ruleColor(RuleId rule, out Color color)
    {
        return documentRuleColor(_session, _docId, rule, color);
    }
}

// The color of the filter rule `rule` of the document `docId`, for the bar of the rule in its tables (DocumentRows.ruleColor); false: none
private bool documentRuleColor(AppSession session, DocumentId docId, RuleId rule, out Color color)
{
    return ruleColorOf(session.ruleColor(docId, rule), color);
}

/// The model of a view of a document (the main one, or the search results) for a log table, and the rows of the view: they answer
/// what the model does not (which row shows a message)
Tuple!(ColumnarModel!LogRow, "model", DocumentRows, "rows") documentTableModel(AppSession session, DocumentId docId, bool search,
    LogColumnLook delegate() look = null)
{
    auto columns = new DocumentColumns(session, docId, look);
    auto rows = new DocumentRows(session, docId, search);
    auto model = new ColumnarModel!LogRow(rows, &columns.get, (ref const LogRow row) => rowExtraOf(row));
    return typeof(return)(model, rows);
}

version (unittest)
{
    // The style of a column of the log (every one is a text column)
    ref ColumnStyle styleOf(TableColumn column)
    {
        return (cast(TextColumn) column).style;
    }
}

@("logColumns: every column is an object: the anchor, the Index and the level draw by themselves, the others are text")
unittest
{
    const ColumnInfo[] infos = [
        ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];
    auto defs = logColumns(infos);
    assert(cast(AnchorColumn) defs[0] && cast(TextColumn) defs[1] && cast(LevelColumn) defs[3]);
    assert(cast(TextColumn) defs[2] && cast(PayloadColumn) defs[4], "the Payload draws the glyph of a file sent in the log");
    assert(!cast(PayloadColumn) defs[2]);
    assert((cast(PayloadColumn) defs[4]).syntax !is null, "the Payload tells the parts of its text apart");
    LogColumnLook plain;
    plain.settings.payloadSyntax = false;
    assert((cast(PayloadColumn) logColumns(infos, plain)[4]).syntax is null, "unless the look says it does not");
}

@("logColumns: a column colored by the level of its record (an HTTP status) draws its text in the color of the level, styled as the other numbers")
unittest
{
    import std.datetime.timezone : UTC;

    ColumnInfo status = ColumnInfo("status", "Status", ColumnKind.Integer);
    status.byLevel = true;
    const ColumnInfo[] infos = [status, ColumnInfo("bytes", "Bytes", ColumnKind.Integer), ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    auto defs = logColumns(infos);
    assert(cast(LevelInkColumn) defs[2], "the status is colored by the level");
    assert(!cast(LevelInkColumn) defs[3], "a column that does not ask is not");
    assert(styleOf(defs[2]) == styleOf(defs[3]), "a number as the others");
    auto columns = documentColumns(infos, UTC());
    LogRow row;
    row.marks = LogMarks(LogLevel.Error);
    assert(columns[2].extra !is null && marksOf(columns[2].extra(row)).level == LogLevel.Error, "its cell carries the level of the row");
    assert(columns[3].extra is null);
}

@("logColumns: the anchor and the Index first, the last column of the format takes the rest")
unittest
{
    const ColumnInfo[] infos = [
        ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];
    auto defs = logColumns(infos);
    assert(defs.length == 5);
    assert(defs[0].def.id == "anchor" && defs[0].def.clickable && !defs[1].def.clickable && !defs[0].def.selectable);
    assert(defs[1].def.id == "index" && defs[1].def.selectable);
    assert(defs[2].def.id == "time" && !defs[2].def.flex);
    assert(defs[2].cellParts.hasHead && defs[2].cellParts.head("2026/11/18 12:34:56.000001"w) == "2026/11/18"
        && defs[2].cellParts.body("2026/11/18 12:34:56.000001"w) == "12:34:56.000001", "the date heads the rows of its day");
    assert(defs[2].cellParts.head("12.345678"w).length == 0, "a time since boot has no date");
    assert(!defs[1].cellParts.hasHead && !defs[3].cellParts.hasHead && !defs[4].cellParts.hasHead);
    assert(defs[4].def.id == "payload" && defs[4].def.flex);
    foreach (column; defs[0 .. 4])
        assert(styleOf(column).cell.keepInViewY && !styleOf(column).cell.keepInViewX, "a cell but the Payload stays in the part of a tall row seen");
    assert(!styleOf(defs[4]).cell.keepInViewY, "the Payload makes the row tall: it is not kept");
}

@("documentColumns: the anchor mark has no text, the Index and the columns of the format write their cell; the anchor, the Index and the level carry the marks of the row")
unittest
{
    import std.datetime.timezone : UTC;
    import log_core.rule_filter : RuleId;

    const ColumnInfo[] infos = [
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];
    auto columns = documentColumns(infos, UTC());
    assert(columns.length == 4 && columns[0].text is null && columns[0].column.def.id == "anchor");
    assert(columns[1].column.def.id == "index" && columns[2].column.def.id == "level" && columns[3].column.def.id == "payload", "the order of logColumns");
    LogRow row;
    row.item.realIndex = 12;
    row.marks = LogMarks(LogLevel.Warn, true, true, RuleId(3));
    auto buffer = Buffer!wchar(mallocAllocator());
    wstring written(size_t i)
    {
        buffer.clear();
        columns[i].text(row, buffer);
        return buffer[].idup;
    }

    assert(written(1) == "12", "the Index; the texts of the format are those of putColumnText (ui/row_cells)");
    assert(columns[2].text !is null && columns[3].column.def.flex);
    assert(columns[2].text.ptr !is columns[3].text.ptr, "each column has a writer of its own, not the last one's");
    foreach (i; 0 .. 4)
        assert(marksOf(columns[i].extra(row)) == row.marks, "the anchor, the Index, the level and the Payload draw by the marks of the row");
}

@("documentColumns: the Payload of a record of a file sent in the log shows its label; of another record, its text")
unittest
{
    import log_core.log_format : TransferKind, TransferMessage;
    import std.datetime.timezone : UTC;

    const ColumnInfo[] infos = [ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    auto payload = documentColumns(infos, UTC())[$ - 1];
    assert(payload.shownText !is null);
    wchar[64] scratch;
    LogRow row;
    assert(payload.shownText(row, "a text"w, scratch[]) is null, "a usual record: what it shows is its text");
    TransferMessage start;
    start.kind = TransferKind.start;
    start.hasSerial = true;
    start.name = "a.bin";
    start.size = 2048;
    start.date = "today";
    row.item.takeTransfer(start, 0);
    assert(payload.shownText(row, "FLST 7 a.bin ..."w, scratch[]) == "FLST a.bin, 2.0KB, today"w);
}

@("logMarksOf: the marks of a row are those of its record and the rule it matches")
unittest
{
    import log_core.rule_filter : RuleId;

    DocumentItem item;
    item.found = true;
    item.anchored = true;
    const marks = logMarksOf(item, RuleId(7));
    assert(marks == LogMarks(item.message.level, true, true, RuleId(7)));
    item.found = item.anchored = false;
    assert(logMarksOf(item, RuleId.init) == LogMarks(item.message.level, false, false, RuleId.init));
}

@("logMarksOf: a record of a file sent in the log has the glyph of its kind: a packet its own, the others a file")
unittest
{
    import log_core.log_format : TransferKind, TransferMessage;
    import log_core.rule_filter : RuleId;

    DocumentItem item;
    assert(logMarksOf(item, RuleId.init).transfer == TransferGlyph.none);
    foreach (kind; [TransferKind.start, TransferKind.end, TransferKind.error, TransferKind.data])
    {
        TransferMessage m;
        m.kind = kind;
        item.takeTransfer(m, 0);
        assert(logMarksOf(item, RuleId.init).transfer == (kind == TransferKind.data ? TransferGlyph.packet : TransferGlyph.file));
    }
}

@("documentColumns: the Payload, the last column, gives the fragments it is told of; no other column does")
unittest
{
    import std.datetime.timezone : UTC;

    const ColumnInfo[] infos = [
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];
    auto columns = documentColumns(infos, UTC(), LogColumnLook.init,
        (ref const LogRow row, ref Buffer!Fragment into) { into.put(Fragment(2, 5, Extra(3))); });
    LogRow row;
    auto into = Buffer!Fragment(mallocAllocator());
    assert(columns[0].fragments is null && columns[1].fragments is null && columns[2].fragments is null);
    columns[3].fragments(row, into);
    assert(into[] == [Fragment(2, 5, Extra(3))]);
    assert(documentColumns(infos, UTC())[3].fragments is null, "none told: none");
}

@("documentColumns: a column of time writes its date in the order of the look")
unittest
{
    import std.datetime.timezone : UTC;
    import log_core.log_message : LogMessage, TimeKind;

    const ColumnInfo[] infos = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    LogColumnLook look;
    look.settings.dateOrder = DateOrder.dmy;
    auto columns = documentColumns(infos, UTC(), look);
    LogRow row;
    auto msg = cast(LogMessage!wchar*)&row.item.message(); // the item fills its own record from a document only
    msg.beginRecord();
    msg.timeNs = 1_795_017_016_873_000_000L;
    msg.timeKind = TimeKind.Local;
    auto into = Buffer!wchar(mallocAllocator());
    columns[2].text(row, into);
    assert(into[] == "18/11/2026 15:50:16.873000"w);
}

@("timeParts: the date that putTime writes heads the rows of its day, the rest is the body; a time of no date has no head")
unittest
{
    import log_core.log_message : TimeKind;
    import std.datetime.timezone : UTC;
    import ui.row_cells : putTime;

    auto buffer = Buffer!wchar(mallocAllocator());
    const(wchar)[] written(TimeKind kind)
    {
        buffer.clear();
        // 2026-11-18 15:50:16.873000 UTC; a date with no year is stored in 2000
        putTime(buffer, kind == TimeKind.LocalNoYear ? 974562616_873_000_123L : 1_795_017_016_873_000_123L, kind, UTC());
        return buffer[];
    }

    foreach (kind; [TimeKind.Absolute, TimeKind.Local])
        assert(timeParts.head(written(kind)) == "2026/11/18" && timeParts.body(written(kind)) == "15:50:16.873000");
    assert(timeParts.head(written(TimeKind.LocalNoYear)) == "11/18" && timeParts.body(written(TimeKind.LocalNoYear)) == "15:50:16.873000");
    foreach (kind; [TimeKind.SinceBoot, TimeKind.LocalNoDate, TimeKind.None])
        assert(timeParts.head(written(kind)).length == 0 && timeParts.body(written(kind)) == written(kind), "no date");
}

@("logColumns: the least widths come from the look: its own for a column, else the default one, else those of the code")
unittest
{
    const ColumnInfo[] infos = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    LogColumnLook look;
    look.formatId = "dlt";
    look.minWidths = ["default": 30.0, "anchor": 20.0, "dlt-time": 77.0, "payload": 60.0];
    auto defs = logColumns(infos, look);
    assert(defs[0].def.minWidth == 20 && defs[1].def.minWidth == 30 && defs[2].def.minWidth == 77 && defs[3].def.minWidth == 30 && defs[4].def.minWidth == 60,
        "the anchor, the Index (the default one), the time of the DLT, the level (the default one), the Payload");
    look.formatId = "logcat";
    assert(logColumns(infos, look)[2].def.minWidth == 30, "the width of the time of another format is not the DLT's");
    auto plain = logColumns(infos, LogColumnLook.init);
    assert(plain[0].def.minWidth == anchorMinWidth && plain[1].def.minWidth == indexMinWidth && plain[2].def.minWidth == columnMinWidth
        && plain[4].def.minWidth == payloadMinWidth, "none given");
}

@("logColumns: the Payload text starts where the style says, the other columns leave it to the geometry")
unittest
{
    const ColumnInfo[] infos = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    auto defs = logColumns(infos, LogColumnLook(5.33, 7, TableSettings(wrapPayload: false)));
    assert(styleOf(defs[1]).cell.padLeft < 0 && styleOf(defs[2]).cell.padLeft < 0 && styleOf(defs[3]).cell.padLeft == 5.33 && styleOf(defs[3]).header.padLeft == 5.33 && defs[3].def.flex && !styleOf(defs[3]).wrap && styleOf(defs[2]).wrap);
    assert(styleOf(defs[1]).cell.padRight < 0 && styleOf(defs[2]).cell.padRight < 0 && styleOf(defs[3]).cell.padRight == 7 && styleOf(defs[3]).header.padRight == 7,
        "the Payload text ends where the style says, the other columns leave it to the geometry");
}

@("logColumns: the cells of every column stand in the middle of their row, with the room above and under the text the look says; none: the geometry's")
unittest
{
    const ColumnInfo[] infos = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    LogColumnLook look;
    look.rowPadTop = 2;
    look.rowPadBottom = 3;
    foreach (column; logColumns(infos, look))
    {
        assert(styleOf(column).cell.padTop == 2 && styleOf(column).cell.padBottom == 3 && styleOf(column).header.padTop < 0,
            "every cell, the anchor and the Index too; the header keeps its own");
        assert(styleOf(column).cell.valign == Valign.middle && styleOf(column).header.valign == Valign.inherit,
            "in a tall row every value is in its middle; the titles stay in the middle of the header");
    }
    foreach (column; logColumns(infos))
        assert(styleOf(column).cell.padTop < 0 && styleOf(column).cell.padBottom < 0);
}

@("logColumns: the auxiliary columns are in the muted ink and, as the level, in a font smaller than the titles'; the level and the Payload set their own")
unittest
{
    import ui.log_table.log_look : logFonts;

    ColumnInfo status = ColumnInfo("status", "Status", ColumnKind.Integer);
    status.byLevel = true;
    const ColumnInfo[] infos = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("level", "Level", ColumnKind.Level), status,
        ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    auto defs = logColumns(infos);
    auto index = defs[1], time = defs[2], level = defs[3], byLevel = defs[4], payload = defs[5];
    foreach (column; [index, time, byLevel])
        assert(styleOf(column).cell.font == LogFont.aux && styleOf(column).cell.ink == LogColor.aux, column.def.id);
    foreach (column; [level, payload])
        assert(styleOf(column).cell.font != LogFont.aux && styleOf(column).cell.ink != LogColor.aux, column.def.id);
    const palette = defaultLogLook().palette;
    assert(palette.auxInk != palette.ink, "muted: not the main ink");
    assert(logFonts[LogFont.aux].sizePt < logFonts[LogFont.header].sizePt
        && logFonts[LogFont.level].sizePt < logFonts[LogFont.header].sizePt, "smaller than the titles");
}
