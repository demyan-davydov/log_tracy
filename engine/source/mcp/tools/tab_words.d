//! The filters, the markers and the search of a tab of the user written in words, as a person reads
//! them (list_tabs): a condition its column, its check and its value (`level is "error"`, `payload
//! contains "crash" (any case)`, `ts from 1.5 s to 2 s`), the conditions of a rule joined by "and", the
//! rules of a kind by "or", the records hidden apart. Only the rules the window applies (switched on,
//! their set too, none failing). The model reads them; a program that filters as the tab does writes
//! its own predicate.
module mcp.tools.tab_words;

import log_core.log_format : ColumnInfo, ColumnKind;
import log_core.rule_filter : Condition, FilterRule, FilterSet;
import log_core.search_filter : ChipKind, SearchChip, chipGroups;

//! @returns the rules of `sets` that filter a log of `columns` in words, in one of three forms:
//!   "records where …" (include rules only), "records where …, except those where …" (both),
//!   "every record, except those where …" (exclude rules only); null if none works. Markers don't
//!   filter: markersText
string rulesText(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
{
    import log_core.rule_filter : RuleKind;

    const(Condition)[][] includes, excludes;
    foreach (ref rule; workingRules(columns, sets))
        if (rule.kind != RuleKind.Marker)
            (rule.kind == RuleKind.Include ? includes : excludes) ~= rule.conditions;
    if (includes.length == 0 && excludes.length == 0)
        return null;
    const shown = includes.length ? "records where " ~ groupsText(wordsOf(columns, includes)) : "every record";
    return excludes.length ? shown ~ ", except those where " ~ groupsText(wordsOf(columns, excludes)) : shown;
}

//! A marker rule of a tab in words
struct MarkerText
{
    string name;
    string color;
    string conditions; //!< its conditions in words, joined by "and"
}

//! @returns the marker rules of `sets` that work, in words
MarkerText[] markersText(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
{
    import log_core.rule_filter : RuleKind;

    MarkerText[] markers;
    foreach (ref rule; workingRules(columns, sets))
        if (rule.kind == RuleKind.Marker)
            markers ~= MarkerText(rule.name, rule.rowColor, groupsText(wordsOf(columns, [rule.conditions])));
    return markers;
}

//! @returns the chips of a search of the window in words, as conditions on the payload column:
//!   "records where …". Chips joined by "&" form a group, all of whose chips must be found
//!   (chipGroups); a record is found by any group. Null if there is no chip
string chipsText(const(ColumnInfo)[] columns, const(SearchChip)[] chips)
{
    import log_core.column_lookup : firstPayloadColumn;
    import log_core.rule_filter : Check;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.format : format;

    const payload = firstPayloadColumn(columns);
    const column = payload >= 0 ? columns[payload].id : "payload";
    // A chip as a condition of the rules, a like one in words of its own: no rule has it
    string chipText(const ref SearchChip chip)
    {
        if (chip.kind == ChipKind.like)
            return format!"%s is like %(%s%) (the numbers may be others)"(column, [chip.text]);
        const check = chip.kind == ChipKind.regex ? Check.Regex : Check.Contains;
        const condition = Condition(column, check, chip.text, 0, 0, chip.ignoreCase);
        return conditionText(columns, condition);
    }

    string[][] groups;
    foreach (group; chipGroups(chips))
        groups ~= group.map!(i => chipText(chips[i])).array;
    return groups.length ? "records where " ~ groupsText(groups) : null;
}

//! @returns `condition` in words: `app is "PLAY"`, `payload contains "crash" (any case)`, `payload matches
//!   regex "err\d"`, `level from fatal to warn`, `ts from 1.5 to 2 s` (a duration in seconds)
private string conditionText(const(ColumnInfo)[] columns, const ref Condition condition)
{
    import log_core.column_lookup : columnIndex;
    import log_core.rule_filter : Check, levelNames;
    import mcp.log_texts : decimalText;
    import std.conv : to, ConvException;
    import std.format : format;

    const index = columnIndex(columns, condition.columnId);
    const kind = index < 0 ? ColumnKind.Text : columns[index].kind;
    const duration = kind == ColumnKind.Duration;
    const units = index >= 0 && columns[index].unitsPerSecond > 0 ? columns[index].unitsPerSecond : 1;

    // A number of the column as a person reads it: a level by name, a duration in seconds
    string number(long value)
    {
        if (kind == ColumnKind.Level && value >= 0 && value < levelNames.length)
            return levelNames[value];
        if (!duration)
            return value.to!string;
        return decimalText(value, units) ~ " s";
    }

    const anyCase = condition.ignoreCase && condition.check != Check.Range ? " (any case)" : "";
    final switch (condition.check)
    {
    case Check.Equals:
        string value = format!"%(%s%)"([condition.text]);
        if (duration)
        {
            try
                value = number(condition.text.to!long);
            catch (ConvException) // a rule the window doesn't apply either: as it is
            {
            }
        }
        return format!"%s is %s%s"(condition.columnId, value, anyCase);
    case Check.Contains:
        return format!"%s contains %(%s%)%s"(condition.columnId, [condition.text], anyCase);
    case Check.Regex:
        return format!"%s matches regex %(%s%)%s"(condition.columnId, [condition.text], anyCase);
    case Check.OneOf:
    case Check.NoneOf:
        import std.algorithm.searching : canFind;
        import std.array : join;

        string[] values;
        foreach (value; condition.values)
            if (value.length)
                values ~= format!"%(%s%)"([value]);
        if (condition.values.canFind(""))
            values ~= "no value";
        return format!"%s is %s%s"(condition.columnId, condition.check == Check.OneOf ? "one of " : "none of ", values.join(", "));
    case Check.Range:
        return format!"%s from %s to %s"(condition.columnId, number(condition.min), number(condition.max));
    }
}

// The conditions of each group in words
private string[][] wordsOf(const(ColumnInfo)[] columns, const(Condition)[][] groups)
{
    import std.algorithm.iteration : map;
    import std.array : array;

    return groups.map!(group => group.map!((ref const c) => conditionText(columns, c)).array).array;
}

// Groups of conditions, each in words, joined: the conditions of a group by "and", the groups by "or", a group of several
// in brackets when there are more groups
private string groupsText(const(string[])[] groups)
{
    import std.array : join;

    string[] texts;
    foreach (group; groups)
    {
        const text = group.join(" and ");
        texts ~= groups.length > 1 && group.length > 1 ? "(" ~ text ~ ")" : text;
    }
    return texts.join(" or ");
}

// The rules of `sets` the window applies: switched on, their set too, none failing
private const(FilterRule)[] workingRules(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
{
    import log_core.rule_filter : ruleError;

    const(FilterRule)[] rules;
    foreach (ref set; sets)
        if (set.enabled)
            foreach (ref rule; set.rules)
                if (rule.enabled && rule.conditions.length && ruleError(columns, rule).empty)
                    rules ~= rule;
    return rules;
}

version (unittest)
{
    import log_core.log_message : TimeKind;

    private const ColumnInfo[] columns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 0, TimeKind.None, 10_000),
        ColumnInfo("app", "AppId", ColumnKind.Text, 1),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("id", "Id", ColumnKind.Hex, 2),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];
}

@("conditionText: every kind of condition as a person reads it")
unittest
{
    string text(Condition c) => conditionText(columns, c);
    assert(text(Condition("app", Check.Equals, "PLAY", 0, 0, false)) == `app is "PLAY"`);
    assert(text(Condition("payload", Check.Contains, "time out", 0, 0, true)) == `payload contains "time out" (any case)`);
    assert(text(Condition("payload", Check.Regex, `err\d+`, 0, 0, false)) == `payload matches regex "err\\d+"`);
    assert(text(Condition("level", Check.Range, null, 1, 3, true)) == "level from fatal to warn");
    assert(text(Condition("level", Check.Range, null, 0, 3, true)) == "level from none to warn");
    assert(text(Condition("level", Check.Equals, "error", 0, 0, true)) == `level is "error" (any case)`);
    assert(text(Condition("ts", Check.Range, null, 15_000, 20_000, true)) == "ts from 1.5 s to 2 s");
    assert(text(Condition("ts", Check.Equals, "12345", 0, 0, false)) == "ts is 1.2345 s");
    assert(text(Condition("id", Check.Range, null, 16, 32, true)) == "id from 16 to 32");
    assert(text(Condition("app", Check.OneOf, values: ["", "PLAY", "NAV"])) == `app is one of "PLAY", "NAV", no value`);
    assert(text(Condition("app", Check.NoneOf, values: ["PLAY"])) == `app is none of "PLAY"`);
}

version (unittest)
{
    import log_core.rule_filter : Check, RuleId, RuleKind;

    private Condition play() => Condition("app", Check.Equals, "PLAY", 0, 0, false);
    private Condition crash() => Condition("payload", Check.Contains, "crash", 0, 0, true);
}

@("rulesText: the rules that work in words, the records hidden apart; markers don't filter; none: null")
unittest
{
    auto error = Condition("level", Check.Equals, "error", 0, 0, false);
    auto bad = Condition("nope", Check.Equals, "x", 0, 0, true); // no such column: the window doesn't apply it
    const sets = [
        FilterSet("a", "", true, [FilterRule("plays", RuleKind.Include, true, "", [play, error]),
            FilterRule("crashes", RuleKind.Include, true, "", [crash]),
            FilterRule("off", RuleKind.Include, false, "", [crash]),
            FilterRule("broken", RuleKind.Exclude, true, "", [bad]),
            FilterRule("mark", RuleKind.Marker, true, "#ff0000", [crash])]),
        FilterSet("b", "", false, [FilterRule("set off", RuleKind.Exclude, true, "", [crash])]),
        FilterSet("c", "", true, [FilterRule("drop", RuleKind.Exclude, true, "", [play])]),
    ];
    assert(rulesText(columns, sets) == `records where (app is "PLAY" and level is "error") or payload contains "crash"`
        ~ ` (any case), except those where app is "PLAY"`, rulesText(columns, sets));
    assert(rulesText(columns, sets[0 .. 1]) == `records where (app is "PLAY" and level is "error") or payload contains`
        ~ ` "crash" (any case)`, "the broken rule and the marker left out");
    assert(rulesText(columns, [sets[2]]) == `every record, except those where app is "PLAY"`);
    assert(rulesText(columns, [sets[1]]) is null && rulesText(columns, null) is null);
}

@("rulesText: a duration has all its digits")
unittest
{
    import std.algorithm.searching : canFind;

    auto rule = FilterRule("late", RuleKind.Include, true, "", [Condition("ts", Check.Range, null, 123_456_789,
        123_459_999, false)]);
    const words = rulesText([ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 0, TimeKind.None, 10_000)],
        [FilterSet("a", "", true, [rule])]);
    assert(words.canFind("12345.6789 s") && words.canFind("12345.9999 s"), words);
}

@("markersText: the marker rules that work, with their name and color; the rest left out")
unittest
{
    const sets = [
        FilterSet("a", "", true, [FilterRule("mark", RuleKind.Marker, true, "#ff0000", [crash, play]),
            FilterRule("off", RuleKind.Marker, false, "#00ff00", [crash]),
            FilterRule("plays", RuleKind.Include, true, "", [play]),
            FilterRule("dim", RuleKind.Marker, true, "#00ff00", [play], RuleId.init, false)]),
        FilterSet("b", "", false, [FilterRule("set off", RuleKind.Marker, true, "#0000ff", [crash])]),
    ];
    assert(markersText(columns, sets) == [MarkerText("mark", "#ff0000",
        `payload contains "crash" (any case) and app is "PLAY"`), MarkerText("dim", "", `app is "PLAY"`)]);
    assert(markersText(columns, null).length == 0);
}

@("chipsText: the chips on the payload, those joined by \"&\" all to be found, any group; none: null")
unittest
{
    // (connect & fail) | timeout, the empty chip inside the join joined with both sides
    const chips = [SearchChip("connect", ChipKind.text, true), SearchChip("", ChipKind.text, false, true),
        SearchChip("fail", ChipKind.text, true, true), SearchChip(`time\w+`, ChipKind.regex, false)];
    assert(chipsText(columns, chips) == `records where (payload contains "connect" (any case) and payload contains `
        ~ `"fail" (any case)) or payload matches regex "time\\w+"`, chipsText(columns, chips));
    const like = [SearchChip("Retry 3 of 5", ChipKind.like), SearchChip("5", ChipKind.text, false, true)];
    assert(chipsText(columns, like) == `records where payload is like "Retry 3 of 5" (the numbers may be others) and `
        ~ `payload contains "5"`, chipsText(columns, like));
    assert(chipsText(columns, null) is null && chipsText(columns, [SearchChip("")]) is null);
}
