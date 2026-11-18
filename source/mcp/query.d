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
import log_core.search_filter : SearchChip;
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
//!   for each chip (any of them matches), on the payload; null if there is none
JSONValue chipsQuery(const(ColumnInfo)[] columns, const(SearchChip)[] chips)
{
    import log_core.log_format : ColumnKind;
    import log_core.rule_filter : Check;
    import std.algorithm.searching : find;

    const payload = columns.find!(c => c.kind == ColumnKind.Payload);
    const column = payload.length ? payload[0].id : "payload";
    JSONValue[] groups;
    foreach (ref chip; chips)
        if (chip.text.length)
        {
            const condition = Condition(column, chip.isRegex ? Check.Regex : Check.Contains, chip.text, 0, 0,
                chip.ignoreCase);
            groups ~= JSONValue([conditionJson(columns, condition)]);
        }
    return groups.length ? JSONValue(["include": JSONValue(groups)]) : JSONValue(null);
}

//! @returns `condition` as a model writes it: {"column", "check", "value" | "min", "max",
//!   "ignore_case"}, a duration in seconds; compileQuery reads it back the same
JSONValue conditionJson(const(ColumnInfo)[] columns, const ref Condition condition)
{
    import log_core.log_format : ColumnKind;
    import log_core.rule_filter : Check;
    import std.algorithm.searching : countUntil;
    import std.conv : to, ConvException;

    static immutable checkNames = ["equals", "contains", "regex", "range"];
    const index = columns.countUntil!(c => c.id == condition.columnId);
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

// A condition as the model wrote it, its values in the form of the rules: a level by its
// number in a range, a duration in the units of its column
private Condition conditionOf(const(ColumnInfo)[] columns, const JSONValue json)
{
    import log_core.log_format : ColumnKind;
    import log_core.rule_filter : Check, Condition;
    import mcp.arguments : Arguments;
    import mcp.session : ToolError;
    import std.algorithm.searching : countUntil;

    auto args = Arguments(json, ["column", "check", "value", "min", "max", "ignore_case"]);
    Condition condition;
    condition.columnId = args.text("column");
    const check = args.text("check");
    static immutable checkNames = ["equals", "contains", "regex", "range"];
    const at = checkNames.countUntil(check);
    if (at < 0)
        throw new ToolError(`"check" is one of equals, contains, regex, range, not "` ~ check ~ `"`);
    condition.check = cast(Check) at;
    condition.ignoreCase = args.flag("ignore_case", true);

    const index = columns.countUntil!(c => c.id == condition.columnId);
    const kind = index < 0 ? ColumnKind.Text : columns[index].kind; // an unknown column: ruleError names it
    const column = index < 0 ? ColumnInfo.init : columns[index];
    if (condition.check == Check.Range)
    {
        condition.min = boundOf(column, kind, json, "min");
        condition.max = boundOf(column, kind, json, "max");
    }
    else
    {
        const value = valueOf(json, "value");
        if (kind == ColumnKind.Duration)
            condition.text = textOf(unitsOf(column, value));
        else if (kind == ColumnKind.Hex && isNumber(json, "value")) // a JSON number is decimal
        {
            const number = numberOf(json, "value");
            if (number < 0)
                throw new ToolError(`"value" of a condition on ` ~ column.id ~ ` is a number from 0: ` ~ value);
            condition.text = "0x" ~ hexOf(number);
        }
        else
            condition.text = value;
    }
    return condition;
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

// A bound of a range: a level by name or number, a duration in seconds, a number (in hex
// with 0x, or in a hex column)
private long boundOf(const ref ColumnInfo column, ColumnKind kind, const JSONValue json, string name)
{
    import log_core.log_format : ColumnKind;
    import log_core.rule_filter : levelNames, parseNumberText;
    import mcp.session : ToolError;
    import std.algorithm.searching : countUntil;
    import std.uni : sicmp;
    import utils.ui_text : english, uiTextOf;

    const text = valueOf(json, name);
    if (kind == ColumnKind.Duration)
        return unitsOf(column, text);
    if (isNumber(json, name)) // a JSON number is decimal, in a hex column too
        return numberOf(json, name);
    if (kind == ColumnKind.Level)
    {
        const level = levelNames.countUntil!(n => sicmp(n, text) == 0);
        if (level >= 0)
            return level;
    }
    try
        return parseNumberText(text, kind == ColumnKind.Hex);
    catch (Exception e)
        throw new ToolError(`"` ~ name ~ `" of a condition on ` ~ column.id ~ ": " ~ english(uiTextOf(e))
            ~ (kind == ColumnKind.Level ? "; a level is fatal, error, warn, info, debug, verbose or 1 to 6" : ""));
}

// Seconds, as read_records shows a duration, in the units of its column
private long unitsOf(const ref ColumnInfo column, string seconds)
{
    import mcp.session : ToolError;
    import std.conv : ConvException, to;
    import std.math : isFinite, round;

    double value;
    try
        value = seconds.to!double;
    catch (ConvException)
        throw new ToolError(`"` ~ seconds ~ `" is not a number of seconds for ` ~ column.id);
    if (!isFinite(value))
        throw new ToolError(`"` ~ seconds ~ `" is not a number of seconds for ` ~ column.id);
    const units = column.unitsPerSecond > 0 ? column.unitsPerSecond : 1;
    return cast(long) round(value * units);
}

private bool isNumber(const JSONValue json, string name)
{
    import std.json : JSONType;

    const type = json[name].type;
    return type == JSONType.integer || type == JSONType.uinteger;
}

private long numberOf(const JSONValue json, string name)
{
    import std.json : JSONType;

    const value = json[name];
    return value.type == JSONType.integer ? value.integer : cast(long) value.uinteger;
}

private string hexOf(long value)
{
    import std.format : format;

    return format!"%X"(value);
}

private string textOf(long value)
{
    import std.conv : to;

    return value.to!string;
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
