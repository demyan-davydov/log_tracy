//! The columns the log tables show for a document: the columns of its format
//! as the layout of the user arranges them (log_core.column_layout, layoutKey).
//! A row is built with them for every row shown, so they are kept per format
//! and its columns (a variant may have other ones), not arranged again.
module ui.table_columns;

import log_core.column_layout : ColumnState, arrangeColumns, layoutKey;
import log_core.log_format : ColumnInfo, FormatInfo;

//! @brief The arranged columns of the formats seen, until the layouts change
final class TableColumns
{
    private static struct Entry
    {
        string formatId;
        const(ColumnInfo)[] columns; // of the format, as the document has them
        const(ColumnInfo)[] arranged;
    }

    private Entry[] _entries;

    //! @returns `columns` of the format `format` as `layouts` (by layoutKey)
    //! arranges them; the same array while neither changes
    const(ColumnInfo)[] of(const(ColumnInfo)[] columns, const FormatInfo format,
        const(ColumnState[][string]) layouts)
    {
        foreach (ref entry; _entries)
            if (entry.formatId == format.id && entry.columns is columns)
                return entry.arranged;
        const layout = layoutKey(format, columns) in layouts;
        const arranged = arrangeColumns(columns, layout is null ? null : *layout);
        _entries ~= Entry(format.id, columns, arranged);
        return arranged;
    }

    //! Lets go of the columns no document has any more: each log of a format whose columns the log tells has its own
    //! @param used - whether a document open has the columns (that very array)
    void keepOnly(scope bool delegate(const(ColumnInfo)[]) used)
    {
        Entry[] kept;
        foreach (entry; _entries)
            if (used(entry.columns))
                kept ~= entry;
        _entries = kept;
    }

    //! The layouts have changed: every format is arranged again
    void reset()
    {
        _entries = null;
    }
}

version (unittest)
{
    import log_core.log_format : ColumnKind;

    private const(ColumnInfo)[] sampleColumns()
    {
        return [
            ColumnInfo("time", "Time", ColumnKind.Time, 0),
            ColumnInfo("app", "App", ColumnKind.Text, 1),
            ColumnInfo("payload", "Payload", ColumnKind.Payload, -1),
        ];
    }
}

@("TableColumns: arranged by the layout of the format")
unittest
{
    const columns = sampleColumns();
    ColumnState[][string] layouts = ["fmt": [ColumnState("app"), ColumnState("time", false)]];
    auto table = new TableColumns();
    const arranged = table.of(columns, FormatInfo("fmt"), layouts);
    assert(arranged.length == 2, "time is hidden");
    assert(arranged[0].id == "app" && arranged[1].id == "payload");
}

@("TableColumns: two formats are kept side by side")
unittest
{
    const columns = sampleColumns();
    ColumnState[][string] layouts = ["a": [ColumnState("app"), ColumnState("time")]];
    auto table = new TableColumns();
    const a = table.of(columns, FormatInfo("a"), layouts);
    const b = table.of(columns, FormatInfo("b"), layouts);
    assert(a[0].id == "app", "the layout of a");
    assert(b[0].id == "time", "b has no layout: the order of the format");
    assert(table.of(columns, FormatInfo("a"), layouts) is a, "a is not arranged again after b");
    assert(table.of(columns, FormatInfo("b"), layouts) is b);
}

@("TableColumns: another variant of a format, with other columns, is arranged on its own")
unittest
{
    const columns = sampleColumns();
    const(ColumnInfo)[] other = [columns[1], columns[2]]; // another array
    ColumnState[][string] layouts;
    auto table = new TableColumns();
    const first = table.of(columns, FormatInfo("fmt"), layouts);
    const second = table.of(other, FormatInfo("fmt"), layouts);
    assert(first.length == 3 && second.length == 2);
    assert(table.of(columns, FormatInfo("fmt"), layouts) is first);
}

@("TableColumns: a layout made for the columns of one log is not that of a log with other ones of the same ids")
unittest
{
    const(ColumnInfo)[] told(string lineStart)
    {
        auto columns = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("c2", "C2", ColumnKind.Text, 0),
            ColumnInfo("payload", "Message", ColumnKind.Payload)];
        columns[1].lineStart = lineStart;
        return columns;
    }

    enum byLog = FormatInfo("custom-text", columnsByLog: true);
    ColumnState[][string] layouts = ["custom-text {time}[{}": [ColumnState("c2", false)]];
    auto table = new TableColumns();
    assert(table.of(told("{time}[{}"), byLog, layouts).length == 2, "C2 is hidden");
    assert(table.of(told("{time}{}"), byLog, layouts).length == 3);
}

@("TableColumns.keepOnly: the columns no document has are let go, the others stay as arranged")
unittest
{
    const first = sampleColumns(), second = sampleColumns();
    ColumnState[][string] layouts;
    auto table = new TableColumns();
    const arranged = table.of(first, FormatInfo("fmt"), layouts);
    table.of(second, FormatInfo("fmt"), layouts);
    table.keepOnly(columns => columns is first);
    assert(table._entries.length == 1 && table.of(first, FormatInfo("fmt"), layouts) is arranged);
}

@("TableColumns: arranged again once the layouts change")
unittest
{
    const columns = sampleColumns();
    ColumnState[][string] layouts;
    auto table = new TableColumns();
    const before = table.of(columns, FormatInfo("fmt"), layouts);
    assert(before[0].id == "time");
    layouts["fmt"] = [ColumnState("app"), ColumnState("time")];
    table.reset();
    const after = table.of(columns, FormatInfo("fmt"), layouts);
    assert(after[0].id == "app");
}
