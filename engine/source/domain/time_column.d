//! The time of a record in a time column of a log: the time of a Time column (when the
//! record's is of the column's kind), the number of a Duration column. What reads time from
//! records (the time ranges of the MCP tools, the record sets) finds its column here, and the one a sort by time goes
//! by (timeSortColumnId).
module domain.time_column;

import domain.index.record_store : Records;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage, TimeKind;

//! Why a log has no time column of the one asked
enum NoTimeColumn
{
    none, //!< it has
    noTimeColumn, //!< none was named and the log has no Time column
    unknownColumn, //!< the log has no column of the id named
    notTime, //!< the column named is neither a time nor a duration
}

//! @brief A time column of a log. Read from any thread
struct TimeColumn
{
    private const(ColumnInfo)[] _column; // the one

    //! @param id - a column of `columns`; empty: their first Time column
    //! @returns why there is none, NoTimeColumn.none and the column in `column` if there is
    static NoTimeColumn find(const(ColumnInfo)[] columns, string id, out TimeColumn column)
    {
        import log_core.column_lookup : columnIndex, firstTimeColumn;
        import log_core.log_format : ColumnKind;

        const at = id.length == 0 ? firstTimeColumn(columns) : columnIndex(columns, id);
        if (at < 0)
            return id.length == 0 ? NoTimeColumn.noTimeColumn : NoTimeColumn.unknownColumn;
        if (columns[at].kind != ColumnKind.Time && columns[at].kind != ColumnKind.Duration)
            return NoTimeColumn.notTime;
        column = TimeColumn(columns[at .. at + 1]);
        return NoTimeColumn.none;
    }

    //! @returns the column
    ref const(ColumnInfo) info() const return pure nothrow @nogc
    {
        return _column[0];
    }

    //! @returns true if the column holds a moment (absolute or local), not a time since boot
    //!   or a duration: a time of day means something, binary search may apply
    bool moment() const pure nothrow @nogc
    {
        import log_core.log_format : ColumnKind;

        return info.kind == ColumnKind.Time && (info.timeKind == TimeKind.Absolute || info.timeKind == TimeKind.Local
            || info.timeKind == TimeKind.LocalNoYear || info.timeKind == TimeKind.LocalNoDate);
    }

    //! @returns true and its time in `time` if the record `msg` has one in the column (an unset
    //!   time, timeSet, is none)
    bool timeOf(ref const(LogMessage!wchar) msg, out long time) const pure nothrow @nogc
    {
        import log_core.log_format : ColumnKind;

        if (info.kind == ColumnKind.Time)
        {
            import log_core.log_message : timeSet;

            if (msg.timeKind != info.timeKind || !timeSet(msg.timeNs, msg.timeKind))
                return false;
            time = msg.timeNs;
            return true;
        }
        if (!msg.hasField(info.field))
            return false;
        time = msg.number(info.field);
        return true;
    }

    //! @returns true and the time of the record `record` in `time` if it can be read and has one
    bool timeAt(ref const Records records, size_t record, ref LogMessage!wchar msg, out long time) const
    {
        return records.decode(record, msg) && timeOf(msg, time);
    }
}

//! @brief The id of the column a sort by time goes by: the first Time column of `columns` (the time summary and the
//! order of the records read its times: domain/index/record_store, domain/time_search.TimeOrderReader); empty if there is none
string timeSortColumnId(const(ColumnInfo)[] columns) pure nothrow @nogc @safe
{
    import log_core.column_lookup : firstTimeColumn;

    const at = firstTimeColumn(columns);
    return at < 0 ? "" : columns[at].id;
}

version (unittest)
{
    import log_core.log_format : ColumnKind;

    private const ColumnInfo[] testColumns = [
        ColumnInfo("tag", "Tag", ColumnKind.Text, 0),
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 1, TimeKind.None, 10_000),
        ColumnInfo("local", "Local", ColumnKind.Time, -1, TimeKind.Local),
    ];

    private TimeColumn found(const(ColumnInfo)[] columns, string id)
    {
        TimeColumn column;
        const why = TimeColumn.find(columns, id, column);
        assert(why == NoTimeColumn.none);
        return column;
    }
}

@("TimeColumn.find: a column by its id, or the first Time column; why there is none")
unittest
{
    assert(found(testColumns, "ts").info.id == "ts");
    assert(found(testColumns, "local").info.id == "local");
    assert(found(testColumns, "").info.id == "time", "the first Time column");
    TimeColumn column;
    assert(TimeColumn.find(testColumns[0 .. 1], "", column) == NoTimeColumn.noTimeColumn);
    assert(TimeColumn.find(testColumns, "nope", column) == NoTimeColumn.unknownColumn);
    assert(TimeColumn.find(testColumns, "tag", column) == NoTimeColumn.notTime);
}

@("timeSortColumnId: the id of the first Time column, not a duration; empty without one")
unittest
{
    assert(timeSortColumnId(testColumns) == "time");
    assert(timeSortColumnId(testColumns[2 .. $]) == "local", "a duration is no Time column");
    assert(timeSortColumnId(testColumns[0 .. 1]) == "");
    assert(timeSortColumnId(null) == "");
}

@("TimeColumn.moment: an absolute or local time, not a time since boot or a duration")
unittest
{
    assert(found(testColumns, "time").moment);
    assert(found(testColumns, "local").moment);
    assert(!found(testColumns, "ts").moment);
    const clock = [ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.LocalNoDate)];
    assert(found(clock, "").moment, "a time of day");
    const boot = [ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.SinceBoot)];
    assert(!found(boot, "").moment);
}

@("TimeColumn.timeOf: the time of a record of the column's kind, the number of a duration")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.setText(0, "x");
    msg.setNumber(1, 42);
    msg.timeNs = 100_000;
    msg.timeKind = TimeKind.Absolute;
    long time;
    assert(found(testColumns, "time").timeOf(msg, time) && time == 100_000);
    assert(!found(testColumns, "local").timeOf(msg, time), "a time of another kind is none here");
    assert(found(testColumns, "ts").timeOf(msg, time) && time == 42);
    msg.beginRecord();
    msg.setText(0, "x");
    assert(!found(testColumns, "ts").timeOf(msg, time), "no field, no duration");
}

@("TimeColumn.timeOf: a moment of 0 is no time (timeSet), a duration of 0 is one")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord();
    msg.setText(0, "x");
    msg.setNumber(1, 0);
    msg.timeNs = 0;
    msg.timeKind = TimeKind.Absolute;
    long time;
    assert(!found(testColumns, "time").timeOf(msg, time));
    assert(found(testColumns, "ts").timeOf(msg, time) && time == 0);
}
