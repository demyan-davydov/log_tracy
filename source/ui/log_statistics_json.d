//! The records of a log summed up (domain/document LogStatistics) as JSON for the script (the File Info page), free of Sciter: the few
//! values of a column told by name are chosen here (namedValues), the rest are told together.
module ui.log_statistics_json;

import domain.document : ColumnCounts, DocumentState, LogStatistics, ValueCount;
import log_core.log_format : ColumnInfo;
import ui.quick_filters : QuickFilters, quickFiltersToJson;

import std.json : JSONValue;

// The most frequent values of a column told by name: resources/log-statistics.js has a color for each and two more, for those of the filter
private enum size_t mostNamed = 6;

//! @param state - of the same document
//! @param columns - of its log, for the titles
//! @param quick - the quick filters asked of it last: the view may still be filtering by them
//! @returns {"state": a LogStatistics.State by its name,
//!   "counts": {a level by its name, "none" for no level: its records},
//!   "columns": the same records by the values of each column summed up, [{"id", "title", "values": [{"value", "count"}] as
//!     NamedValues.named, then NamedValues.uncounted with a null "count", "noValue", "others"}],
//!   "quick": quickFiltersToJson,
//!   "loadProgress": the share loaded, 0..1, while the log is loaded for the first time, else null};
//!   "null" if nothing is counted (LogStatistics.State.none)
string logStatisticsJson(const LogStatistics statistics, const DocumentState state, const(ColumnInfo)[] columns, QuickFilters quick)
{
    import log_core.rule_filter : levelNames;
    import std.conv : to;

    if (statistics.state == LogStatistics.State.none)
        return "null";
    auto counts = JSONValue.emptyObject;
    foreach (level, count; statistics.records.levels.byLevel)
        counts.object[levelNames[level]] = JSONValue(count);
    auto summed = JSONValue.emptyArray;
    foreach (ref column; statistics.records.columns)
        summed.array ~= columnJson(column, columns, quick);
    return JSONValue(["state": JSONValue(statistics.state.to!string), "counts": counts, "columns": summed,
        "quick": quickFiltersToJson(quick),
        "loadProgress": state.loading ? JSONValue(state.loadShare) : JSONValue(null)]).toString();
}

private JSONValue columnJson(ref const ColumnCounts counts, const(ColumnInfo)[] columns, QuickFilters quick)
{
    import std.algorithm.searching : find;

    const(string)[] filtered;
    foreach (ref chosen; quick.values)
        if (chosen.columnId == counts.columnId)
            filtered = chosen.values;
    const told = namedValues(counts, mostNamed, filtered);
    auto values = JSONValue.emptyArray;
    foreach (ref named; told.named)
        values.array ~= JSONValue(["value": JSONValue(named.value), "count": JSONValue(named.count)]);
    foreach (value; told.uncounted)
        values.array ~= JSONValue(["value": JSONValue(value), "count": JSONValue(null)]);
    const column = columns.find!((ref c) => c.id == counts.columnId);
    return JSONValue(["id": JSONValue(counts.columnId), "title": JSONValue(column.length ? column[0].title : counts.columnId),
        "values": values, "noValue": JSONValue(counts.noValue), "others": JSONValue(told.others)]);
}

//! What is told of the records that have a value
struct NamedValues
{
    ValueCount[] named; //!< the most frequent first; last those asked for that no record has
    ulong others; //!< the records of the values not named: several, or ones whose names are not known (ColumnCounts.unnamed)
    string[] uncounted; //!< asked for and not met while there was room for names: their records, if any, are among `others`
}

//! @param most - so many of the most frequent values are named. If one value is left besides them and those of `also`, it is
//!   named too: "the others" are several
//! @param also - values named however rare, with no records if none are counted (uncounted while some records have no name:
//!   they may be of it); "", no value, is left out
NamedValues namedValues(ref const ColumnCounts counts, size_t most, scope const(string)[] also)
{
    import std.algorithm.searching : canFind;
    import std.algorithm.sorting : sort;

    auto all = counts.values.dup;
    all.sort!((a, b) => a.count != b.count ? a.count > b.count : a.value < b.value);
    auto result = NamedValues(null, counts.unnamed);
    size_t left; // the values not named
    foreach (i, ref counted; all)
        if (i < most || also.canFind(counted.value))
            result.named ~= counted;
        else
        {
            ++left;
            result.others += counted.count;
        }
    if (left == 1 && counts.unnamed == 0)
        result = NamedValues(all);
    foreach (value; also)
    {
        if (value.length == 0 || result.named.canFind!(counted => counted.value == value))
            continue;
        if (counts.unnamed)
            result.uncounted ~= value;
        else
            result.named ~= ValueCount(value, 0);
    }
    return result;
}

@("namedValues: the most frequent from the first, the others together with those of no name; the order they are counted in doesn't matter")
unittest
{
    const counts = ColumnCounts("app", 5, 10,
        [ValueCount("rare", 1), ValueCount("B", 2), ValueCount("A", 3), ValueCount("C", 2)]);
    assert(namedValues(counts, 2, null) == NamedValues([ValueCount("A", 3), ValueCount("B", 2)], 13));
}

@("namedValues: the only value left is named, unless some have no name; values asked for are named however rare, or not counted")
unittest
{
    auto counts = ColumnCounts("app", 0, 0, [ValueCount("A", 3), ValueCount("B", 2), ValueCount("C", 1)]);
    assert(namedValues(counts, 2, null).named.length == 3);
    assert(namedValues(counts, 1, ["C", "gone", ""])
        == NamedValues([ValueCount("A", 3), ValueCount("B", 2), ValueCount("C", 1), ValueCount("gone", 0)]));
    counts.unnamed = 4;
    assert(namedValues(counts, 2, null) == NamedValues([ValueCount("A", 3), ValueCount("B", 2)], 5));
    counts.unnamed = 0;
    counts.values ~= ValueCount("D", 1);
    assert(namedValues(counts, 1, ["C"]) == NamedValues([ValueCount("A", 3), ValueCount("C", 1)], 3));
}

@("namedValues: a value asked for has no known count while some records have no name, it may be theirs")
unittest
{
    auto counts = ColumnCounts("app", 0, 4, [ValueCount("A", 3), ValueCount("B", 2)]);
    assert(namedValues(counts, 6, ["B", "late", ""]) == NamedValues([ValueCount("A", 3), ValueCount("B", 2)], 4, ["late"]));
    counts.unnamed = 0;
    assert(namedValues(counts, 6, ["late"]) == NamedValues([ValueCount("A", 3), ValueCount("B", 2), ValueCount("late", 0)]));
}

@("logStatisticsJson: the levels by their names, the columns with their titles, the filters asked; null with nothing counted")
unittest
{
    import log_core.log_format : ColumnKind;
    import log_core.log_level : LogLevel;
    import std.json : parseJSON;
    import ui.quick_filters : quickFiltersOf;

    const columns = [ColumnInfo("app", "App", ColumnKind.Text, 0, inStatistics: true)];
    DocumentState state;
    state.loaded = true;
    LogStatistics statistics;
    assert(logStatisticsJson(statistics, state, columns, QuickFilters.init) == "null");

    statistics.state = LogStatistics.State.complete;
    statistics.records.levels.byLevel[LogLevel.None] = 3;
    statistics.records.levels.byLevel[LogLevel.Verbose] = 40;
    statistics.records.columns = [ColumnCounts("app", 2, 7, [ValueCount("A", 3)]), ColumnCounts("ecu", 12)];
    const quick = `{"values": {"app": {"hidden": ["", "B"]}, "ecu": {"hidden": ["E"]}}}`;
    const json = parseJSON(logStatisticsJson(statistics, state, columns, quickFiltersOf(parseJSON(quick))));
    assert(json["state"].str == "complete" && json["loadProgress"].isNull && json["quick"] == parseJSON(quick));
    assert(json["counts"]["none"].integer == 3 && json["counts"]["verbose"].integer == 40 && json["counts"]["fatal"].integer == 0);
    assert(json["columns"] == parseJSON(`[
        {"id": "app", "title": "App", "values": [{"value": "A", "count": 3}, {"value": "B", "count": null}], "noValue": 2, "others": 7},
        {"id": "ecu", "title": "ecu", "values": [{"value": "E", "count": 0}], "noValue": 12, "others": 0}]`));
}
