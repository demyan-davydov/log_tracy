//! A column of a log found by its id, and the ids of the columns a log has: for the error
//! of a column it hasn't (whoever reads a column a model or a rule names: the conditions,
//! the time columns, the columns of an answer, the record sets). The columns a log is read by
//! when none is named: of its time, of its text.
module log_core.column_lookup;

import log_core.log_format : ColumnInfo;

//! @returns the index of the column `id` of `columns`, or -1
ptrdiff_t columnIndex(const(ColumnInfo)[] columns, string id) pure nothrow @nogc @safe
{
    foreach (i, ref column; columns)
        if (column.id == id)
            return i;
    return -1;
}

//! @returns the index of the first Time column of `columns`, or -1: the main time of a log
//!   (what the time summary of its index holds, what a time range reads when none is named)
ptrdiff_t firstTimeColumn(const(ColumnInfo)[] columns) pure nothrow @nogc @safe
{
    import log_core.log_format : ColumnKind;

    foreach (i, ref column; columns)
        if (column.kind == ColumnKind.Time)
            return i;
    return -1;
}

//! @returns the index of the first Payload column of `columns`, or -1: the text of a record
ptrdiff_t firstPayloadColumn(const(ColumnInfo)[] columns) pure nothrow @nogc @safe
{
    import log_core.log_format : ColumnKind;

    foreach (i, ref column; columns)
        if (column.kind == ColumnKind.Payload)
            return i;
    return -1;
}

//! @returns the ids of `columns`, in order, joined by ", ": what an error of an unknown column lists
string columnIdsText(const(ColumnInfo)[] columns) pure @safe
{
    import std.algorithm.iteration : map;
    import std.array : join;

    return columns.map!(c => c.id).join(", ");
}

version (unittest)
{
    import log_core.log_format : ColumnKind;

    private immutable ColumnInfo[] testColumns = [ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("tag", "Tag", ColumnKind.Text, 0), ColumnInfo("payload", "Message", ColumnKind.Payload)];
}

@("columnIndex: a column by its exact id")
unittest
{
    assert(columnIndex(testColumns, "tag") == 1);
    assert(columnIndex(testColumns, "time") == 0);
    assert(columnIndex(testColumns, "Tag") == -1, "ids are exact");
    assert(columnIndex(testColumns, "") == -1);
    assert(columnIndex(null, "tag") == -1);
}

@("firstTimeColumn: the first Time column, not a duration; -1 without one")
unittest
{
    immutable ColumnInfo[] two = [ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 1),
        ColumnInfo("tag", "Tag", ColumnKind.Text, 0), ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("local", "Local", ColumnKind.Time)];
    assert(firstTimeColumn(testColumns) == 0);
    assert(firstTimeColumn(two) == 2, "a duration is no Time column");
    assert(firstTimeColumn(testColumns[1 .. $]) == -1);
    assert(firstTimeColumn(null) == -1);
}

@("firstPayloadColumn: the first column of the text of a record; -1 without one")
unittest
{
    assert(firstPayloadColumn(testColumns) == 2);
    assert(firstPayloadColumn(testColumns[0 .. 2]) == -1);
    assert(firstPayloadColumn(null) == -1);
}

@("columnIdsText: the ids in order")
unittest
{
    assert(columnIdsText(testColumns) == "time, tag, payload");
    assert(columnIdsText(null) == "");
}
