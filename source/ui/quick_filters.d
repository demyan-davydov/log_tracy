//! QuickFilters: the filters of a log set by a control of the interface, not by the rules of a filter set: the levels
//! hidden (LevelSet) and the values chosen of the columns summed up on the File Info page (ColumnValues). They narrow what the sets show: a record is shown if they and the sets all let it.
//! Kept as what the control says; the rules they filter by are made when the view is filtered (quickSets), and are
//! neither shown nor saved as rules. The settings keep them of a file as an object, a key each.
module ui.quick_filters;

import log_core.column_lookup : firstLevelColumn;
import log_core.log_format : ColumnInfo;
import log_core.log_level : LogLevel;
import log_core.rule_filter : FilterSet;

import std.json : JSONValue;

//! Some of the levels; None among them stands for the records with no level. A new one is empty
struct LevelSet
{
    private bool[LogLevel.max + 1] _has;

    this(const(LogLevel)[] levels...) pure nothrow @nogc @safe
    {
        foreach (level; levels)
            _has[level] = true;
    }

    bool opBinaryRight(string op : "in")(LogLevel level) const pure nothrow @nogc @safe
    {
        return _has[level];
    }

    bool empty() const pure nothrow @nogc @safe
    {
        return this == LevelSet.init;
    }
}

//! The values of one column the user chose to hide, or the only ones to show. "" stands for no value
struct ColumnValues
{
    string columnId;
    bool only; //!< the records of `values` are shown and of no others, those of values that come later neither
    immutable(string)[] values; //!< in the order of the texts, each once

    //! Hides something: none shown is a choice too, none hidden is not
    bool any() const pure nothrow @nogc @safe
    {
        return only || values.length;
    }
}

//! The quick filters of a log, a field each; one not set hides nothing
struct QuickFilters
{
    LevelSet hiddenLevels;
    immutable(ColumnValues)[] values; //!< by the ids of the columns, one a column, each of them `any` (valuesOf)

    //! Any of them hides something
    bool any() const pure nothrow @nogc @safe
    {
        return !hiddenLevels.empty || values.length;
    }
}

//! @returns the sets of rules that filter a log of `columns` as `quick` does, to be compiled with those of the user;
//!   none for a filter the log has no column for
FilterSet[] quickSets(const(ColumnInfo)[] columns, QuickFilters quick)
{
    import log_core.rule_filter : Check, Condition, FilterRule, levelNames, RuleKind;

    // The rules of values: one that hides what is not to be shown, for each column
    auto valueSet = FilterSet("Values");
    foreach (ref chosen; applicable(columns, quick).values)
    {
        FilterRule rule;
        rule.name = chosen.columnId;
        rule.kind = RuleKind.Exclude;
        Condition condition;
        condition.columnId = chosen.columnId;
        condition.check = chosen.only ? Check.NoneOf : Check.OneOf;
        condition.values = chosen.values;
        rule.conditions = [condition];
        valueSet.rules ~= rule;
    }
    auto valueSets = valueSet.rules.length ? [valueSet] : null;

    const level = firstLevelColumn(columns);
    if (level < 0)
        return valueSets;

    // Rules that hide: the include rules of the sets are joined by "or", one more would show more. One for each run of
    // levels hidden
    FilterRule hiding(LogLevel first, LogLevel last)
    {
        FilterRule rule;
        rule.name = "level";
        rule.kind = RuleKind.Exclude;
        rule.conditions = [first == last ? Condition(columns[level].id, Check.Equals, levelNames[first])
            : Condition(columns[level].id, Check.Range, "", first, last)];
        return rule;
    }

    auto set = FilterSet("Levels");
    for (int first = LogLevel.min; first <= LogLevel.max; ++first)
    {
        int end = first; // past the run
        while (end <= LogLevel.max && cast(LogLevel) end in quick.hiddenLevels)
            ++end;
        if (end == first)
            continue;
        set.rules ~= hiding(cast(LogLevel) first, cast(LogLevel)(end - 1));
        first = end; // which is shown
    }
    return set.rules.length ? set ~ valueSets : valueSets;
}

//! @returns those of `quick` that a log of `columns` is filtered by: the levels if it has a column of the level, the values of a
//!   column if it has that column and it is one summed up (ColumnInfo.inStatistics); the others are not set
QuickFilters applicable(const(ColumnInfo)[] columns, QuickFilters quick) pure nothrow @safe
{
    import std.algorithm.searching : any;

    if (firstLevelColumn(columns) < 0)
        quick.hiddenLevels = LevelSet.init;
    immutable(ColumnValues)[] values;
    foreach (ref chosen; quick.values)
        if (columns.any!((ref c) => c.inStatistics && c.id == chosen.columnId))
            values ~= chosen;
    quick.values = values;
    return quick;
}

//! @returns those of `quick` a log of these columns can't be filtered by: they are for its format that has their columns
QuickFilters notApplicable(const(ColumnInfo)[] columns, QuickFilters quick) pure nothrow @safe
{
    import std.algorithm.searching : canFind;

    const filtering = applicable(columns, quick);
    if (filtering.hiddenLevels == quick.hiddenLevels)
        quick.hiddenLevels = LevelSet.init;
    immutable(ColumnValues)[] values;
    foreach (ref chosen; quick.values)
        if (!filtering.values.canFind!((ref v) => v.columnId == chosen.columnId))
            values ~= chosen;
    quick.values = values;
    return quick;
}

//! @returns `chosen` in place of those of `before` a log of `columns` is filtered by; the others of `before` stay
//!   (notApplicable)
QuickFilters inPlaceOf(const(ColumnInfo)[] columns, QuickFilters before, QuickFilters chosen) pure nothrow @safe
{
    import std.algorithm.sorting : sort;

    auto kept = notApplicable(columns, before);
    if (!kept.hiddenLevels.empty)
        chosen.hiddenLevels = kept.hiddenLevels;
    ColumnValues[] values = (chosen.values ~ kept.values).dup;
    values.sort!((a, b) => a.columnId < b.columnId);
    chosen.values = values.idup;
    return chosen;
}

//! {"hiddenLevels": [...], "values": {a column by its id: {"hidden": [...]} or {"only": [...]}}}: the levels by name,
//! the values as they are, "" for no value; the keys of those not set left out
JSONValue quickFiltersToJson(QuickFilters quick)
{
    auto json = JSONValue.emptyObject;
    if (!quick.hiddenLevels.empty)
        json.object["hiddenLevels"] = levelsToJson(quick.hiddenLevels);
    if (quick.values.length)
    {
        auto values = JSONValue.emptyObject;
        foreach (ref chosen; quick.values)
            values.object[chosen.columnId] = JSONValue([chosen.only ? "only" : "hidden": JSONValue(chosen.values)]);
        json.object["values"] = values;
    }
    return json;
}

// The names of the levels, the gravest first, "none" for no level before them
private JSONValue levelsToJson(LevelSet levels)
{
    import log_core.rule_filter : levelNames;

    auto names = JSONValue.emptyArray;
    foreach (level; LogLevel.min .. LogLevel.max + 1)
        if (cast(LogLevel) level in levels)
            names.array ~= JSONValue(levelNames[level]);
    return names;
}

// levelsToJson read; what is no name of a level is skipped
private LevelSet levelsOf(in JSONValue json)
{
    import log_core.rule_filter : levelByName;
    import std.json : JSONType;

    LevelSet levels;
    if (json.type == JSONType.array)
        foreach (name; json.array)
            if (name.type == JSONType.string)
            {
                const level = levelByName(name.str);
                if (level >= LogLevel.None)
                    levels._has[level] = true;
            }
    return levels;
}

//! quickFiltersToJson read; what can't be read is not set
QuickFilters quickFiltersOf(in JSONValue json)
{
    import std.json : JSONType;

    QuickFilters quick;
    if (json.type == JSONType.object)
    {
        if (const levels = "hiddenLevels" in json)
            quick.hiddenLevels = levelsOf(*levels);
        if (const values = "values" in json)
            quick.values = valuesOf(*values);
    }
    return quick;
}

// "values" of quickFiltersToJson read: in order, what hides nothing left out
private immutable(ColumnValues)[] valuesOf(in JSONValue json)
{
    import std.algorithm.iteration : uniq;
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.json : JSONType;

    if (json.type != JSONType.object)
        return null;
    ColumnValues[] result;
    foreach (columnId, chosen; json.object)
    {
        if (chosen.type != JSONType.object)
            continue;
        const only = "only" in chosen;
        const list = only ? only : "hidden" in chosen;
        if (list is null || list.type != JSONType.array)
            continue;
        string[] values;
        foreach (value; list.array)
            if (value.type == JSONType.string)
                values ~= value.str;
        const read = ColumnValues(columnId, only !is null, values.sort.uniq.array.idup);
        if (read.any)
            result ~= read;
    }
    result.sort!((a, b) => a.columnId < b.columnId);
    return result.idup;
}

version (unittest)
{
    import log_core.log_format : ColumnKind;
    import log_core.log_message : LogMessage;
    import log_core.rule_filter : ColumnFilter;

    private immutable ColumnInfo[] leveled = [ColumnInfo("severity", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Message", ColumnKind.Payload)];

    //! The levels of the records `quick` shows
    private LogLevel[] shownBy(QuickFilters quick)
    {
        import std.traits : EnumMembers;

        auto filter = ColumnFilter.compile(leveled, quickSets(leveled, quick));
        LogLevel[] shown;
        static foreach (level; EnumMembers!LogLevel)
        {{
            LogMessage!wchar msg;
            msg.level = level;
            if (filter is null || filter.matches(msg))
                shown ~= level;
        }}
        return shown;
    }
}

@("quickSets: the levels hidden and no others, no level is one of them")
unittest
{
    with (LogLevel)
    {
        assert(shownBy(QuickFilters(LevelSet(None, Info, Debug, Verbose))) == [Fatal, Error, Warn]);
        assert(shownBy(QuickFilters(LevelSet(Info))) == [None, Fatal, Error, Warn, Debug, Verbose]);
        assert(shownBy(QuickFilters(LevelSet(Fatal, Warn, Info, Verbose))) == [None, Error, Debug]);
        assert(shownBy(QuickFilters(LevelSet(None, Fatal, Error, Warn, Info, Debug, Verbose))).length == 0);
    }
    assert(quickSets(leveled, QuickFilters.init).length == 0);
}

@("quickSets, applicable: a log with no level is not filtered by levels")
unittest
{
    const calm = QuickFilters(LevelSet(LogLevel.Info, LogLevel.Debug));
    assert(applicable(leveled, calm) == calm && !applicable(leveled[1 .. $], calm).any);
    assert(quickSets(leveled[1 .. $], calm).length == 0);
}

@("quickFiltersOf: what quickFiltersToJson wrote; what can't be read is not set")
unittest
{
    import std.json : parseJSON;

    const quick = QuickFilters(LevelSet(LogLevel.Verbose, LogLevel.None, LogLevel.Info));
    assert(quickFiltersToJson(quick) == parseJSON(`{"hiddenLevels": ["none", "info", "verbose"]}`));
    assert(quickFiltersOf(quickFiltersToJson(quick)) == quick);
    assert(quickFiltersToJson(QuickFilters.init) == JSONValue.emptyObject);
    foreach (broken; [`5`, `{}`, `{"hiddenLevels": 1}`, `{"hiddenLevels": {"from": "fatal"}}`, `{"hiddenLevels": [1, "loud", ""]}`])
        assert(!quickFiltersOf(parseJSON(broken)).any, broken);
    assert(quickFiltersOf(parseJSON(`{"hiddenLevels": ["loud", "warn"]}`)).hiddenLevels == LevelSet(LogLevel.Warn));
}

version (unittest)
{
    import log_core.log_message : TimeKind;

    private immutable ColumnInfo[] summed = [ColumnInfo("app", "App", ColumnKind.Text, 0, inStatistics: true),
        ColumnInfo("type", "Type", ColumnKind.Enum, 1, TimeKind.None, 0, ["LOG", "CTRL"], inStatistics: true),
        ColumnInfo("ctx", "Ctx", ColumnKind.Text, 2), ColumnInfo("payload", "Message", ColumnKind.Payload)];

    private QuickFilters ofJson(string json)
    {
        import std.json : parseJSON;

        return quickFiltersOf(parseJSON(json));
    }

    //! Those of A, B, C and no app, all of the type LOG, `quick` shows
    private string shownApps(QuickFilters quick)
    {
        auto filter = ColumnFilter.compile(summed, quickSets(summed, quick));
        string shown;
        foreach (app; ["A", "B", "C", ""])
        {
            LogMessage!wchar msg;
            msg.beginRecord();
            msg.setText(0, app);
            msg.setNumber(1, 0);
            if (filter is null || filter.matches(msg))
                shown ~= app.length ? app : "-";
        }
        return shown;
    }
}

@("quickSets: the values hidden, or the only ones shown, no value being one; those of each column narrow the others")
unittest
{
    assert(shownApps(ofJson(`{"values": {"app": {"hidden": ["B"]}}}`)) == "AC-");
    assert(shownApps(ofJson(`{"values": {"app": {"hidden": ["", "A"]}}}`)) == "BC");
    assert(shownApps(ofJson(`{"values": {"app": {"only": ["B"]}}}`)) == "B");
    assert(shownApps(ofJson(`{"values": {"app": {"only": ["B", ""]}}}`)) == "B-");
    assert(shownApps(ofJson(`{"values": {"app": {"only": []}}}`)) == "");
    assert(shownApps(ofJson(`{"values": {"app": {"hidden": ["A"]}, "type": {"hidden": ["LOG"]}}}`)) == "");
    assert(shownApps(ofJson(`{"values": {"app": {"hidden": ["A"]}, "type": {"only": ["LOG"]}}}`)) == "BC-");
}

@("quickSets: a label the format doesn't have is passed over, the others are hidden or shown all the same")
unittest
{
    assert(shownApps(ofJson(`{"values": {"type": {"hidden": ["LOG", "GONE"]}}}`)) == "");
    assert(shownApps(ofJson(`{"values": {"type": {"hidden": ["GONE"]}}}`)) == "ABC-");
    assert(shownApps(ofJson(`{"values": {"type": {"only": ["LOG", "GONE"]}}}`)) == "ABC-");
    assert(shownApps(ofJson(`{"values": {"type": {"only": ["GONE"]}}}`)) == "");
}

@("applicable: values of a column the log doesn't have or doesn't sum up are not set")
unittest
{
    const quick = ofJson(`{"values": {"app": {"hidden": ["A"]}, "ctx": {"hidden": ["C"]}, "ecu": {"only": ["E"]}}}`);
    assert(quick.values.length == 3);
    assert(applicable(summed, quick) == ofJson(`{"values": {"app": {"hidden": ["A"]}}}`));
}

@("quickFiltersToJson: the values come back as they were, in one order; what hides nothing or can't be read is not set")
unittest
{
    const text = `{"values": {"type": {"only": ["LOG"]}, "app": {"hidden": ["B", "", "A", "B"]}}}`;
    const quick = ofJson(text);
    assert(quick == ofJson(`{"values": {"app": {"hidden": ["", "A", "B"]}, "type": {"only": ["LOG"]}}}`));
    assert(quickFiltersOf(quickFiltersToJson(quick)) == quick && quick.any);
    foreach (broken; [`{"values": 1}`, `{"values": {"app": 1}}`, `{"values": {"app": {"hidden": []}}}`, `{"values": {"app": {"hidden": 5}}}`])
        assert(ofJson(broken) == QuickFilters.init, broken);
    assert(ofJson(`{"values": {"app": {"only": []}}}`).any, "none is shown");
}

@("inPlaceOf: what the log is filtered by is replaced, what it has no column for stays")
unittest
{
    const before = ofJson(`{"hiddenLevels": ["info"], "values": {"app": {"hidden": ["A"]}, "ecu": {"only": ["E"]}, "type": {"hidden": ["LOG"]}}}`);
    assert(inPlaceOf(summed, before, ofJson(`{"values": {"type": {"only": ["CTRL"]}}}`))
        == ofJson(`{"hiddenLevels": ["info"], "values": {"ecu": {"only": ["E"]}, "type": {"only": ["CTRL"]}}}`));
    assert(inPlaceOf(leveled, before, QuickFilters(LevelSet(LogLevel.Debug)))
        == QuickFilters(LevelSet(LogLevel.Debug), before.values));
}
