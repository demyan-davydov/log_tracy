//! QuickFilters: the filters of a log set by a control of the interface, not by the rules of a filter set: the levels
//! hidden (LevelSet). They narrow what the sets show: a record is shown if they and the sets all let it.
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

//! The quick filters of a log, a field each; one not set hides nothing
struct QuickFilters
{
    LevelSet hiddenLevels;

    //! Any of them hides something
    bool any() const pure nothrow @nogc @safe
    {
        return !hiddenLevels.empty;
    }
}

//! @returns the sets of rules that filter a log of `columns` as `quick` does, to be compiled with those of the user;
//!   none for a filter the log has no column for
FilterSet[] quickSets(const(ColumnInfo)[] columns, QuickFilters quick)
{
    import log_core.rule_filter : Check, Condition, FilterRule, levelNames, RuleKind;

    const level = firstLevelColumn(columns);
    if (level < 0)
        return null;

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
    return set.rules.length ? [set] : null;
}

//! @returns those of `quick` that a log of `columns` is filtered by: one it has no column for is not set
QuickFilters applicable(const(ColumnInfo)[] columns, QuickFilters quick) pure nothrow @nogc @safe
{
    if (firstLevelColumn(columns) < 0)
        quick.hiddenLevels = LevelSet.init;
    return quick;
}

//! {"hiddenLevels": [...]}: the levels by name; the keys of those not set left out
JSONValue quickFiltersToJson(QuickFilters quick)
{
    auto json = JSONValue.emptyObject;
    if (!quick.hiddenLevels.empty)
        json.object["hiddenLevels"] = levelsToJson(quick.hiddenLevels);
    return json;
}

//! The names of the levels, the gravest first, "none" for no level before them
JSONValue levelsToJson(LevelSet levels)
{
    import log_core.rule_filter : levelNames;

    auto names = JSONValue.emptyArray;
    foreach (level; LogLevel.min .. LogLevel.max + 1)
        if (cast(LogLevel) level in levels)
            names.array ~= JSONValue(levelNames[level]);
    return names;
}

//! levelsToJson read; what is no name of a level is skipped
LevelSet levelsOf(in JSONValue json)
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
        if (const levels = "hiddenLevels" in json)
            quick.hiddenLevels = levelsOf(*levels);
    return quick;
}

version (unittest)
{
    import log_core.log_format : ColumnKind;
    import log_core.log_message : LogMessage;
    import log_core.rule_filter : RuleFilter;

    private immutable ColumnInfo[] leveled = [ColumnInfo("severity", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Message", ColumnKind.Payload)];

    //! The levels of the records `quick` shows
    private LogLevel[] shownBy(QuickFilters quick)
    {
        import std.traits : EnumMembers;

        auto filter = RuleFilter.compile(leveled, quickSets(leveled, quick));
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
