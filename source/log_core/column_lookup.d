//! A column of a log found by its id, and the ids of the columns a log has: for the error
//! of a column it hasn't (whoever reads a column a model or a rule names: the conditions,
//! the time columns, the columns of an answer, the record sets).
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

@("columnIdsText: the ids in order")
unittest
{
    assert(columnIdsText(testColumns) == "time, tag, payload");
    assert(columnIdsText(null) == "");
}
