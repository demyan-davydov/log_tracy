//! QuickFilters: the filters of a log set by a control of the interface, not by the rules of a filter set: the range of
//! the levels shown (LevelRange). They narrow what the sets show: a record is shown if they and the sets all let it.
//! Kept as what the control says; the rules they filter by are made when the view is filtered (quickSets), and are
//! neither shown nor saved as rules. The settings keep them of a file as an object, a key each.
module ui.quick_filters;

import log_core.column_lookup : firstLevelColumn;
import log_core.log_format : ColumnInfo;
import log_core.log_level : LogLevel;
import log_core.rule_filter : FilterSet;

import std.json : JSONValue;

//! The levels shown, both ends too: `from` the graver one. Records with no level are hidden then. Made by levelRange: a
//! range of every level is the one not set
struct LevelRange
{
    LogLevel from; //!< None: every record is shown, with a level or not
    LogLevel to; //!< ditto

    //! It hides something
    bool isSet() const pure nothrow @nogc @safe
    {
        return from != LogLevel.None;
    }
}

//! The quick filters of a log, a field each; one not set hides nothing
struct QuickFilters
{
    LevelRange levels;

    //! Any of them hides something
    bool any() const pure nothrow @nogc @safe
    {
        return levels.isSet;
    }
}

//! @returns the range of the levels named (rule_filter.levelByName), in any order; not set for every level, and for a
//!   name of none
LevelRange levelRange(string from, string to) pure @safe
{
    import log_core.rule_filter : levelByName;
    import std.algorithm.comparison : max, min;

    const a = levelByName(from), b = levelByName(to);
    if (a <= LogLevel.None || b <= LogLevel.None || (min(a, b) == LogLevel.Fatal && max(a, b) == LogLevel.Verbose))
        return LevelRange.init;
    return LevelRange(cast(LogLevel) min(a, b), cast(LogLevel) max(a, b));
}

//! @returns the sets of rules that filter a log of `columns` as `quick` does, to be compiled with those of the user;
//!   none for a filter the log has no column for
FilterSet[] quickSets(const(ColumnInfo)[] columns, QuickFilters quick)
{
    import log_core.rule_filter : Check, Condition, FilterRule, levelNames, RuleKind;

    const level = firstLevelColumn(columns);
    if (level < 0 || !quick.levels.isSet)
        return null;

    // Rules that hide: the include rules of the sets are joined by "or", one more would show more. The levels past the
    // range and those before it, no level among them
    FilterRule hidden(LogLevel first, LogLevel last)
    {
        FilterRule rule;
        rule.name = "level";
        rule.kind = RuleKind.Exclude;
        rule.conditions = [first == last ? Condition(columns[level].id, Check.Equals, levelNames[first])
            : Condition(columns[level].id, Check.Range, "", first, last)];
        return rule;
    }

    auto set = FilterSet("Levels");
    set.rules ~= hidden(LogLevel.None, cast(LogLevel)(quick.levels.from - 1));
    if (quick.levels.to < LogLevel.max)
        set.rules ~= hidden(cast(LogLevel)(quick.levels.to + 1), LogLevel.max);
    return [set];
}

//! @returns those of `quick` that a log of `columns` is filtered by: one it has no column for is not set
QuickFilters applicable(const(ColumnInfo)[] columns, QuickFilters quick) pure nothrow @nogc @safe
{
    if (firstLevelColumn(columns) < 0)
        quick.levels = LevelRange.init;
    return quick;
}

//! {"levels": {"from", "to"}}: the levels by name; the keys of those not set left out
JSONValue quickFiltersToJson(QuickFilters quick)
{
    auto json = JSONValue.emptyObject;
    if (quick.levels.isSet)
        json.object["levels"] = levelRangeToJson(quick.levels);
    return json;
}

//! {"from", "to"}: the levels by name; null if not set
JSONValue levelRangeToJson(LevelRange range)
{
    import log_core.rule_filter : levelNames;

    return range.isSet ? JSONValue(["from": levelNames[range.from], "to": levelNames[range.to]]) : JSONValue(null);
}

//! quickFiltersToJson read; what can't be read is not set
QuickFilters quickFiltersOf(in JSONValue json)
{
    import std.json : JSONType;

    static const(JSONValue)* member(return ref const(JSONValue) of, string key, JSONType type)
    {
        const value = of.type == JSONType.object ? key in of : null;
        return value !is null && value.type == type ? value : null;
    }

    QuickFilters quick;
    if (const levels = member(json, "levels", JSONType.object))
    {
        const from = member(*levels, "from", JSONType.string), to = member(*levels, "to", JSONType.string);
        if (from !is null && to !is null)
            quick.levels = levelRange(from.str, to.str);
    }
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

@("levelRange: by the names of the levels, in any order; every level or a name of none: not set")
unittest
{
    assert(levelRange("error", "info") == LevelRange(LogLevel.Error, LogLevel.Info));
    assert(levelRange("info", "error") == LevelRange(LogLevel.Error, LogLevel.Info));
    assert(levelRange("warn", "warn") == LevelRange(LogLevel.Warn, LogLevel.Warn));
    assert(!levelRange("fatal", "verbose").isSet);
    assert(!levelRange("loud", "info").isSet && !levelRange("fatal", "").isSet && !levelRange("none", "info").isSet);
}

@("quickSets: the levels of the range are shown, the others and no level hidden")
unittest
{
    with (LogLevel)
    {
        assert(shownBy(QuickFilters(LevelRange(Fatal, Warn))) == [Fatal, Error, Warn]);
        assert(shownBy(QuickFilters(LevelRange(Error, Error))) == [Error]);
        assert(shownBy(QuickFilters(LevelRange(Info, Verbose))) == [Info, Debug, Verbose]);
    }
    assert(quickSets(leveled, QuickFilters.init).length == 0);
}

@("quickSets, applicable: a log with no level is not filtered by levels")
unittest
{
    const grave = QuickFilters(LevelRange(LogLevel.Fatal, LogLevel.Warn));
    assert(applicable(leveled, grave) == grave && !applicable(leveled[1 .. $], grave).any);
    assert(quickSets(leveled[1 .. $], QuickFilters(LevelRange(LogLevel.Fatal, LogLevel.Warn))).length == 0);
}

@("quickFiltersOf: what quickFiltersToJson wrote; what can't be read is not set")
unittest
{
    import std.json : parseJSON;

    const quick = QuickFilters(LevelRange(LogLevel.Fatal, LogLevel.Warn));
    assert(quickFiltersToJson(quick) == parseJSON(`{"levels": {"from": "fatal", "to": "warn"}}`));
    assert(quickFiltersOf(quickFiltersToJson(quick)) == quick);
    assert(quickFiltersToJson(QuickFilters.init) == JSONValue.emptyObject);
    foreach (broken; [`5`, `{}`, `{"levels": 1}`, `{"levels": {"from": "fatal"}}`, `{"levels": {"from": 1, "to": "warn"}}`,
        `{"levels": {"from": "loud", "to": "warn"}}`])
        assert(!quickFiltersOf(parseJSON(broken)).any, broken);
}
