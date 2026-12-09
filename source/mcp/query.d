//! The query of a search as a model writes it, compiled into the rules of the window's filters
//! (log_core/rule_filter): a regular expression on a column, and a filter of include and
//! exclude groups of conditions, `{column, check, value | min, max, ignore_case}`. Values are
//! written as read_records shows them: a level by name, a duration in seconds. Every
//! condition is checked: a wrong one is a ToolError that says why, never a rule skipped.
//! The other way, the rules of a tab of the user and its search are written as such a query
//! (rulesQuery, chipsQuery): the model gives them to search as they are.
module mcp.query;

import log_core.log_format : ColumnInfo, ColumnKind;
import log_core.rule_filter : Condition, FilterRule, FilterSet, RuleFilter;
import log_core.search_filter : SearchChip, chipGroups;
import std.json : JSONValue;

//! @brief Compiles the query of a tool that reads records (a search, a count).
//! @param regex - a regular expression looked for in the column `regexColumn`; empty: none
//! @param filter - `{"include": [group, ...], "exclude": [group, ...]}`, a group an array of
//!   conditions that all must match (a flat array of conditions is one group); null: none.
//!   A record matches if some include group matches (or there is none) and no exclude group
//!   does; the regex must match too
//! @returns the filter; null if the query has no condition: every record
//! @throws ToolError for a wrong condition
RuleFilter compileQuery(const(ColumnInfo)[] columns, string regex, bool ignoreCase, string regexColumn,
    const JSONValue filter)
{
    import log_core.rule_filter : Check, Condition, FilterRule, FilterSet, RuleKind, ruleError;
    import mcp.session : ToolError;
    import std.algorithm.iteration : map;
    import std.algorithm.searching : any, canFind;
    import std.format : format;
    import std.json : JSONType;
    import utils.ui_text : english;

    Condition[][] includes, excludes;
    if (!filter.isNull)
    {
        if (filter.type != JSONType.object)
            throw new ToolError(`the filter is an object with "include" and "exclude" groups of conditions`);
        foreach (key, _; filter.object)
            if (key != "include" && key != "exclude")
                throw new ToolError(`the filter takes "include" and "exclude", not "` ~ key ~ `"`);
        includes = groupsOf(columns, filter, "include");
        excludes = groupsOf(columns, filter, "exclude");
    }
    if (regex.length)
    {
        auto condition = Condition(regexColumn, Check.Regex, regex, 0, 0, ignoreCase);
        if (includes.length == 0)
            includes = [[condition]];
        else
            foreach (ref group; includes)
                group ~= condition;
    }
    if (includes.length == 0 && excludes.length == 0)
        return null; // every record

    FilterRule[] rules;
    void addRules(Condition[][] groups, RuleKind kind, string name)
    {
        foreach (i, group; groups)
        {
            auto rule = FilterRule(format!"%s %s"(name, i + 1), kind, true, "", group);
            const error = ruleError(columns, rule);
            if (!error.empty) // compile would skip the rule: the model is told instead
            {
                // A column the log doesn't have: the model is told those it has
                const unknown = group.any!(c => !columns.canFind!(column => column.id == c.columnId));
                throw new ToolError(format!"%s group %s: %s"(name, i + 1, english(error))
                    ~ (unknown ? format!"; its columns: %-(%s, %)"(columns.map!(c => c.id)) : ""));
            }
            rules ~= rule;
        }
    }

    addRules(includes, RuleKind.Include, "include");
    addRules(excludes, RuleKind.Exclude, "exclude");
    return RuleFilter.compile(columns, [FilterSet("search", "", true, rules)]);
}

//! @returns the rules of `sets` that work on a log of `columns` (switched on, their set too,
//!   none failing) as the filter of a query: {"include": [group, ...], "exclude": [...]},
//!   only the kinds there are; null if none works. Markers don't filter: markersQuery
JSONValue rulesQuery(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
{
    import log_core.rule_filter : RuleKind;

    JSONValue[] includes, excludes;
    foreach (ref rule; workingRules(columns, sets))
        if (rule.kind != RuleKind.Marker)
            (rule.kind == RuleKind.Include ? includes : excludes) ~= groupJson(columns, rule.conditions);
    if (includes.length == 0 && excludes.length == 0)
        return JSONValue(null);
    JSONValue q = JSONValue(string[string].init);
    if (includes.length)
        q["include"] = includes;
    if (excludes.length)
        q["exclude"] = excludes;
    return q;
}

//! @returns the marker rules of `sets` that work: [{"name", "color", "conditions": [...]}]
JSONValue markersQuery(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
{
    import log_core.rule_filter : RuleKind;

    JSONValue[] markers;
    foreach (ref rule; workingRules(columns, sets))
        if (rule.kind == RuleKind.Marker)
        {
            JSONValue m = ["name": rule.name, "color": rule.color];
            m["conditions"] = groupJson(columns, rule.conditions);
            markers ~= m;
        }
    return JSONValue(markers);
}

// The rules of `sets` the window applies: switched on, their set too, none failing
private const(FilterRule)[] workingRules(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
{
    import log_core.rule_filter : FilterRule, ruleError;

    const(FilterRule)[] rules;
    foreach (ref set; sets)
        if (set.enabled)
            foreach (ref rule; set.rules)
                if (rule.enabled && rule.conditions.length && ruleError(columns, rule).empty)
                    rules ~= rule;
    return rules;
}

private JSONValue groupJson(const(ColumnInfo)[] columns, const(Condition)[] conditions)
{
    JSONValue[] group;
    foreach (ref c; conditions)
        group ~= conditionJson(columns, c);
    return JSONValue(group);
}

//! @returns the chips of a search of the window as the filter of a query: one include group
//!   for each group of chips joined by "&" (chipGroups: all of a group, any group), on the
//!   payload; null if there is none
JSONValue chipsQuery(const(ColumnInfo)[] columns, const(SearchChip)[] chips)
{
    import log_core.column_lookup : firstPayloadColumn;
    import log_core.rule_filter : Check;

    const payload = firstPayloadColumn(columns);
    const column = payload >= 0 ? columns[payload].id : "payload";
    JSONValue[] groups;
    foreach (group; chipGroups(chips))
    {
        JSONValue[] conditions;
        foreach (i; group)
        {
            const chip = chips[i];
            const condition = Condition(column, chip.isRegex ? Check.Regex : Check.Contains, chip.text, 0, 0,
                chip.ignoreCase);
            conditions ~= conditionJson(columns, condition);
        }
        groups ~= JSONValue(conditions);
    }
    return groups.length ? JSONValue(["include": JSONValue(groups)]) : JSONValue(null);
}

//! @returns `condition` as a model writes it: {"column", "check", "value" | "min", "max",
//!   "ignore_case"}, a duration in seconds; compileQuery reads it back the same
JSONValue conditionJson(const(ColumnInfo)[] columns, const ref Condition condition)
{
    import log_core.log_format : ColumnKind;
    import log_core.column_lookup : columnIndex;
    import log_core.rule_filter : Check;
    import std.conv : to, ConvException;

    static immutable checkNames = ["equals", "contains", "regex", "range"];
    const index = columnIndex(columns, condition.columnId);
    const column = index < 0 ? ColumnInfo.init : columns[index];
    const duration = index >= 0 && column.kind == ColumnKind.Duration;
    const units = column.unitsPerSecond > 0 ? column.unitsPerSecond : 1;

    // A number of the column in seconds if it is a duration: whole ones stay integers
    JSONValue number(long value)
    {
        if (!duration || value % units == 0)
            return JSONValue(duration ? value / units : value);
        return JSONValue(cast(double) value / units);
    }

    JSONValue j = ["column": condition.columnId, "check": checkNames[condition.check]];
    j["ignore_case"] = condition.ignoreCase;
    if (condition.check == Check.Range)
    {
        j["min"] = number(condition.min);
        j["max"] = number(condition.max);
    }
    else if (duration)
    {
        try
            j["value"] = number(condition.text.to!long).toString;
        catch (ConvException) // a rule the window doesn't apply either: as it is
            j["value"] = condition.text;
    }
    else
        j["value"] = condition.text;
    return j;
}

// The groups of conditions of filter[name]: an array of groups, or a flat array of conditions
// that is one group
private Condition[][] groupsOf(const(ColumnInfo)[] columns, const JSONValue filter, string name)
{
    import log_core.rule_filter : Condition;
    import mcp.session : ToolError;
    import std.json : JSONType;

    const value = name in filter.object;
    if (value is null || value.type == JSONType.null_)
        return null;
    if (value.type != JSONType.array)
        throw new ToolError(`"` ~ name ~ `" is an array of groups, each an array of conditions`);
    if (value.array.length && value.array[0].type == JSONType.object)
        return [conditionsOf(columns, *value, name)];
    Condition[][] groups;
    foreach (ref group; value.array)
    {
        if (group.type != JSONType.array)
            throw new ToolError(`"` ~ name ~ `" is an array of groups, each an array of conditions`);
        groups ~= conditionsOf(columns, group, name);
    }
    return groups;
}

private Condition[] conditionsOf(const(ColumnInfo)[] columns, const JSONValue group, string name)
{
    import mcp.session : ToolError;
    import std.json : JSONType;

    if (group.array.length == 0) // it would match every record: an exclude group would drop them all
        throw new ToolError(`a group of "` ~ name ~ `" has no conditions: give at least one, or leave the group out`);
    Condition[] conditions;
    foreach (ref item; group.array)
    {
        if (item.type != JSONType.object)
            throw new ToolError(`a condition of "` ~ name ~ `" is an object: {"column", "check", "value" or "min" and "max"}`);
        conditions ~= conditionOf(columns, item);
    }
    return conditions;
}

// A condition as the model wrote it, its values in the form of the rules
// (log_core/condition_values.modelCondition)
private Condition conditionOf(const(ColumnInfo)[] columns, const JSONValue json)
{
    import log_core.condition_values : ConditionValueError, ModelCondition, ModelValue, modelCondition;
    import log_core.rule_filter : Check, Condition;
    import mcp.arguments : Arguments;
    import mcp.session : ToolError;
    import std.algorithm.searching : countUntil;

    auto args = Arguments(json, ["column", "check", "value", "min", "max", "ignore_case"]);
    const columnId = args.text("column");
    const checkName = args.text("check");
    static immutable checkNames = ["equals", "contains", "regex", "range"];
    const at = checkNames.countUntil(checkName);
    if (at < 0)
        throw new ToolError(`"check" is one of equals, contains, regex, range, not "` ~ checkName ~ `"`);
    const check = cast(Check) at;
    ModelValue value, min, max;
    if (check == Check.Range)
    {
        min = modelValueOf(json, "min");
        max = modelValueOf(json, "max");
    }
    else
        value = modelValueOf(json, "value");
    try
        return modelCondition(columns, ModelCondition(columnId, check, args.flag("ignore_case", true), value, min, max));
    catch (ConditionValueError e)
        throw new ToolError(e.msg);
}

// The member `name` as a value of a condition: its text, and its number if it is an integer; required
private auto modelValueOf(const JSONValue json, string name)
{
    import log_core.condition_values : ModelValue;
    import std.json : JSONType;

    auto value = ModelValue(valueOf(json, name));
    const type = json[name].type;
    if (type == JSONType.integer || type == JSONType.uinteger)
    {
        value.isNumber = true;
        value.number = type == JSONType.integer ? json[name].integer : cast(long) json[name].uinteger;
    }
    return value;
}

// The text of the member `name` (a string or a number); required
private string valueOf(const JSONValue json, string name)
{
    import mcp.session : ToolError;
    import std.conv : to;
    import std.json : JSONType;

    const value = name in json.object;
    if (value is null || value.type == JSONType.null_)
        throw new ToolError(`a condition needs "` ~ name ~ `"`);
    switch (value.type)
    {
    case JSONType.string:
        return value.str;
    case JSONType.integer:
        return value.integer.to!string;
    case JSONType.uinteger:
        return value.uinteger.to!string;
    case JSONType.float_:
        return value.floating.to!string;
    default:
        throw new ToolError(`"` ~ name ~ `" of a condition is a string or a number`);
    }
}

version (unittest)
{
    import log_core.log_level : LogLevel;
    import log_core.log_message : LogMessage, TimeKind;

    private const ColumnInfo[] columns = [
        ColumnInfo("time", "Time", ColumnKind.Time, -1, TimeKind.Absolute),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 0, TimeKind.None, 10_000),
        ColumnInfo("app", "AppId", ColumnKind.Text, 1),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("id", "Id", ColumnKind.Hex, 2),
        ColumnInfo("payload", "Payload", ColumnKind.Payload),
    ];

    // A record: its timestamp (units), app, level, id and payload
    private bool matches(RuleFilter filter, long ts, string app, LogLevel level, long id, string payload)
    {
        LogMessage!wchar msg;
        msg.beginRecord();
        msg.level = level;
        msg.setNumber(0, ts);
        msg.setText(1, app);
        msg.setNumber(2, id);
        {
            auto builder = msg.payloadBuilder(); // the payload is set once the builder is gone
            builder.appendUtf8(payload);
        }
        return filter.matches(msg);
    }

    private RuleFilter query(string filter, string regex = null, string column = "payload")
    {
        import std.json : parseJSON;

        return compileQuery(columns, regex, true, column, filter is null ? JSONValue(null) : parseJSON(filter));
    }

    private string errorOf(scope void delegate() call)
    {
        import mcp.session : ToolError;
        import std.exception : collectException;

        auto e = collectException!ToolError(call());
        return e is null ? null : e.msg;
    }
}

@("compileQuery: a regex alone, in any case")
unittest
{
    auto q = query(null, "time ?out");
    assert(matches(q, 0, "A", LogLevel.Info, 0, "connection TIMEOUT"));
    assert(!matches(q, 0, "A", LogLevel.Info, 0, "connected"));
}

@("compileQuery: include groups are or-ed, their conditions and-ed, exclude groups drop")
unittest
{
    auto q = query(`{"include": [[{"column": "app", "check": "equals", "value": "PLAY"},
        {"column": "level", "check": "range", "min": "fatal", "max": "warn"}],
        [{"column": "payload", "check": "contains", "value": "crash"}]],
        "exclude": [[{"column": "payload", "check": "contains", "value": "ignored"}]]}`);
    assert(matches(q, 0, "PLAY", LogLevel.Error, 0, "x"));
    assert(!matches(q, 0, "PLAY", LogLevel.Info, 0, "x"), "info is above warn");
    assert(matches(q, 0, "TICC", LogLevel.Info, 0, "a crash"));
    assert(!matches(q, 0, "PLAY", LogLevel.Error, 0, "ignored"));
}

@("compileQuery: a flat include is one group; the regex is and-ed with the filter")
unittest
{
    auto q = query(`{"include": [{"column": "app", "check": "equals", "value": "play"},
        {"column": "level", "check": "equals", "value": "error"}]}`, "lost");
    assert(matches(q, 0, "PLAY", LogLevel.Error, 0, "link lost"));
    assert(!matches(q, 0, "PLAY", LogLevel.Error, 0, "link up"));
    assert(!matches(q, 0, "PLAY", LogLevel.Warn, 0, "link lost"));
    auto onlyExclude = query(`{"exclude": [[{"column": "app", "check": "equals", "value": "PLAY"}]]}`, "lost");
    assert(matches(onlyExclude, 0, "TICC", LogLevel.Info, 0, "lost") && !matches(onlyExclude, 0, "PLAY", LogLevel.Info, 0, "lost"));
}

@("compileQuery: a duration in seconds, a hex id, a regex on another column")
unittest
{
    auto ts = query(`{"include": [{"column": "ts", "check": "range", "min": 1.5, "max": "2"}]}`);
    assert(matches(ts, 15_000, "A", LogLevel.Info, 0, "") && matches(ts, 20_000, "A", LogLevel.Info, 0, ""));
    assert(!matches(ts, 14_999, "A", LogLevel.Info, 0, ""));
    auto exact = query(`{"include": [{"column": "ts", "check": "equals", "value": "1.2345"}]}`);
    assert(matches(exact, 12_345, "A", LogLevel.Info, 0, ""));
    auto id = query(`{"include": [{"column": "id", "check": "range", "min": "0x10", "max": 32}]}`);
    assert(matches(id, 0, "A", LogLevel.Info, 0x10, "") && matches(id, 0, "A", LogLevel.Info, 32, ""));
    assert(!matches(id, 0, "A", LogLevel.Info, 33, ""));
    auto idEquals = query(`{"include": [{"column": "id", "check": "equals", "value": 26}]}`); // decimal, in a hex column
    assert(matches(idEquals, 0, "A", LogLevel.Info, 0x1A, "") && !matches(idEquals, 0, "A", LogLevel.Info, 26 * 16, ""));
    auto idText = query(`{"include": [{"column": "id", "check": "equals", "value": "1A"}]}`); // a text: hex
    assert(matches(idText, 0, "A", LogLevel.Info, 0x1A, ""));
    auto app = query(null, "^PL", "app");
    assert(matches(app, 0, "PLAY", LogLevel.Info, 0, "") && !matches(app, 0, "XPLAY", LogLevel.Info, 0, ""));
}

@("compileQuery: a query without a condition is no filter: every record")
unittest
{
    assert(query(null) is null);
    assert(query(`{"include": []}`) is null);
}

@("compileQuery: a query with a wrong condition says why")
unittest
{
    import std.algorithm.searching : canFind;

    assert(errorOf(() { query(`{"exclude": [[]]}`, "a"); }) == `a group of "exclude" has no conditions: give at least one, or leave the group out`);
    assert(errorOf(() { query(`{"include": [[{"column": "app", "check": "equals", "value": "A"}], []]}`); })
        .canFind(`a group of "include" has no conditions`));
    assert(errorOf(() { query(`{"include": [{"column": "id", "check": "equals", "value": -1}]}`); })
        .canFind("a number from 0"));
    assert(errorOf(() { query(`{"include": [{"column": "ecu", "check": "equals", "value": "A"}]}`); })
        .canFind(`no column "ecu" in this log; its columns: `));
    assert(errorOf(() { query(`{"include": [{"column": "time", "check": "equals", "value": "1"}]}`); })
        .canFind("can't be filtered"));
    assert(errorOf(() { query(`{"include": [{"column": "app", "check": "range", "min": 1, "max": 2}]}`); })
        .canFind("no range"));
    assert(errorOf(() { query(`{"include": [{"column": "app", "check": "like", "value": "A"}]}`); })
        .canFind("equals, contains, regex, range"));
    assert(errorOf(() { query(`{"include": [{"column": "app", "check": "equals"}]}`); }).canFind(`"value"`));
    assert(errorOf(() { query(`{"include": [{"column": "level", "check": "range", "min": "loud", "max": "warn"}]}`); })
        .canFind("loud"));
    assert(errorOf(() { query(`{"include": [{"column": "app", "check": "equals", "value": "A", "case": 1}]}`); })
        .canFind(`unknown argument "case"`));
    assert(errorOf(() { query(`{"other": []}`); }).canFind(`"include" and "exclude"`));
    assert(errorOf(() { query(null, "(unclosed"); }).length);
}

@("conditionJson: every kind of condition read back by compileQuery the same")
unittest
{
    import log_core.rule_filter : Check;
    import std.json : parseJSON;

    const Condition[] all = [
        Condition("app", Check.Equals, "PLAY", 0, 0, false),
        Condition("payload", Check.Contains, "time out", 0, 0, true),
        Condition("payload", Check.Regex, `err\d+`, 0, 0, true),
        Condition("level", Check.Range, null, 1, 3, true),
        Condition("level", Check.Equals, "error", 0, 0, true),
        Condition("ts", Check.Range, null, 15_000, 20_001, true),
        Condition("ts", Check.Equals, "12345", 0, 0, true),
        Condition("id", Check.Range, null, 16, 32, true),
        Condition("id", Check.Equals, "0x1A", 0, 0, true),
    ];
    foreach (ref c; all)
    {
        const json = conditionJson(columns, c);
        assert(!json.isNull, c.columnId);
        assert(conditionOf(columns, json) == c, json.toString);
    }
    assert(conditionJson(columns, all[5])["min"].floating == 1.5, "a duration in seconds");
    assert(conditionJson(columns, all[0]).toString == `{"check":"equals","column":"app","ignore_case":false,"value":"PLAY"}`);
}

@("rulesQuery: the rules that work, as the filter of a query; markers apart; none: null")
unittest
{
    import log_core.rule_filter : Check, FilterRule, RuleKind;

    auto play = Condition("app", Check.Equals, "PLAY", 0, 0, true);
    auto crash = Condition("payload", Check.Contains, "crash", 0, 0, true);
    auto bad = Condition("nope", Check.Equals, "x", 0, 0, true); // no such column: the window doesn't apply it
    const sets = [
        FilterSet("a", "", true, [FilterRule("plays", RuleKind.Include, true, "", [play]),
            FilterRule("off", RuleKind.Include, false, "", [crash]),
            FilterRule("broken", RuleKind.Exclude, true, "", [bad]),
            FilterRule("mark", RuleKind.Marker, true, "#ff0000", [crash])]),
        FilterSet("b", "", false, [FilterRule("set off", RuleKind.Exclude, true, "", [crash])]),
        FilterSet("c", "", true, [FilterRule("drop", RuleKind.Exclude, true, "", [crash])]),
    ];
    const q = rulesQuery(columns, sets);
    assert(q["include"].array.length == 1 && q["include"][0].array.length == 1
        && q["include"][0][0]["value"].str == "PLAY", q.toString);
    assert(q["exclude"].array.length == 1 && q["exclude"][0][0]["value"].str == "crash", q.toString);
    auto compiled = compileQuery(columns, null, true, "payload", q);
    assert(matches(compiled, 0, "PLAY", LogLevel.Info, 0, "x") && !matches(compiled, 0, "PLAY", LogLevel.Info, 0, "crash")
        && !matches(compiled, 0, "TICC", LogLevel.Info, 0, "x"), "the search sees what the window shows");

    const markers = markersQuery(columns, sets);
    assert(markers.array.length == 1 && markers[0]["name"].str == "mark" && markers[0]["color"].str == "#ff0000"
        && markers[0]["conditions"][0]["value"].str == "crash", markers.toString);
    assert(rulesQuery(columns, [sets[1]]).isNull && rulesQuery(columns, null).isNull);
    assert(!("exclude" in rulesQuery(columns, [FilterSet("i", "", true, [FilterRule("p", RuleKind.Include, true, "",
        [play])])]).object), "only the kinds there are");
}

@("chipsQuery: any chip on the payload, as the window searches; none: null")
unittest
{
    const chips = [SearchChip("Timeout", false, true), SearchChip(`err\d`, true, false), SearchChip("")];
    const q = chipsQuery(columns, chips);
    assert(q["include"].array.length == 2, q.toString);
    assert(q["include"][0][0].toString == `{"check":"contains","column":"payload","ignore_case":true,"value":"Timeout"}`);
    assert(q["include"][1][0]["check"].str == "regex" && !q["include"][1][0]["ignore_case"].boolean);
    auto compiled = compileQuery(columns, null, true, "payload", q);
    assert(matches(compiled, 0, "A", LogLevel.Info, 0, "a TIMEOUT") && matches(compiled, 0, "A", LogLevel.Info, 0, "err7")
        && !matches(compiled, 0, "A", LogLevel.Info, 0, "ERR7"));
    assert(chipsQuery(columns, null).isNull && chipsQuery(columns, [SearchChip("")]).isNull);
}

@("chipsQuery: chips joined by \"&\" are one group, all of them to be found, as the window searches")
unittest
{
    // (connect & fail) | timeout, the empty chip inside the join joined with both sides
    const chips = [SearchChip("connect", false, true), SearchChip("", false, false, true),
        SearchChip("fail", false, true, true), SearchChip("timeout", false, true)];
    const q = chipsQuery(columns, chips);
    assert(q["include"].array.length == 2 && q["include"][0].array.length == 2 && q["include"][1].array.length == 1,
        q.toString);
    assert(q["include"][0][1]["value"].str == "fail" && q["include"][1][0]["value"].str == "timeout");
    auto compiled = compileQuery(columns, null, true, "payload", q);
    assert(matches(compiled, 0, "A", LogLevel.Info, 0, "connect failed")
        && matches(compiled, 0, "A", LogLevel.Info, 0, "a timeout")
        && !matches(compiled, 0, "A", LogLevel.Info, 0, "connect refused")
        && !matches(compiled, 0, "A", LogLevel.Info, 0, "send failed"));
}
