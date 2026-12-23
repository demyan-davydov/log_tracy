//! The values of a condition on a column as a model writes them (the predicates of the record
//! sets, log_algebra/predicate): a bound of a range, a duration in milliseconds, the digits of a hex value, read into
//! the form of the rules (log_core/rule_filter: a level by its number, a duration in the
//! units of its column). Their errors are in English, for the model, not texts of the window.
module log_core.condition_values;

import log_core.log_format : ColumnInfo, ColumnKind;
import log_core.rule_filter : Check, Condition;

//! A value of a condition that can't be read: its message, in English, says why
class ConditionValueError : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! @returns a bound of a range on a number or level column: a level by name (any case) or
//!   number, a number in decimal or in hex with 0x (always hex in a hex column). A duration
//!   is in milliseconds: millisecondsToUnits
//! @throws ConditionValueError if it isn't one
long readBound(ref const(ColumnInfo) column, string text)
{
    import log_core.rule_filter : levelByName, parseNumberText;
    import utils.tr_text : english, trTextOf;

    if (column.kind == ColumnKind.Level)
    {
        const level = levelByName(text);
        if (level >= 0)
            return level;
    }
    try
        return parseNumberText(text, column.kind == ColumnKind.Hex);
    catch (Exception e)
        throw new ConditionValueError(english(trTextOf(e))
            ~ (column.kind == ColumnKind.Level ? "; a level is fatal, error, warn, info, debug, verbose or 1 to 6" : ""));
}

//! @returns `milliseconds`, a number of them as text, in the units of the duration column `column`: a duration as a
//! program reads one (r.values, durations ms). It was seconds until 2026-12-20, while the values of such a column
//! came to a program in milliseconds (docs/stories/top-messages-pages.md)
//! @throws ConditionValueError if it isn't a finite number
long millisecondsToUnits(ref const(ColumnInfo) column, string milliseconds)
{
    import std.conv : ConvException, to;
    import std.math : isFinite;
    import utils.saturated : saturatedRound;

    double value;
    try
        value = milliseconds.to!double;
    catch (ConvException)
        throw new ConditionValueError(`"` ~ milliseconds ~ `" is not a number of milliseconds for ` ~ column.id);
    if (!isFinite(value))
        throw new ConditionValueError(`"` ~ milliseconds ~ `" is not a number of milliseconds for ` ~ column.id);
    const units = column.unitsPerSecond > 0 ? column.unitsPerSecond : 1;
    return saturatedRound(value / 1000 * units);
}

//! @returns the digits of `value` in hex, upper case, without 0x: a value of a hex column
string hexDigits(long value)
{
    import std.format : format;

    return format!"%X"(value);
}

//! A value of a condition as a model gives it: a text, or a number (as JSON writes one: decimal)
struct ModelValue
{
    string text; //!< the value as text, a number too
    bool isNumber; //!< an integer number: `number`
    long number;
    bool open; //!< a bound of a range left open: the least as its min (of a level fatal: a record without one
               //!< is not in it), the most as its max (ge, le); of a range only, other checks don't read it
}

//! A condition on a column as a model writes it
struct ModelCondition
{
    string column; //!< the id of the column
    Check check;
    bool ignoreCase;
    ModelValue value; //!< Equals, Contains, Regex: the value
    ModelValue min, max; //!< Range: its bounds
}

//! @returns the condition a model wrote, its values in the form of the rules: a level by its
//!   number in a range, a duration in the units of its column (the model gives milliseconds), a
//!   number in a hex column decimal and a text there hex. A column the log hasn't is kept: its
//!   rule says it (log_core/rule_filter.ruleError)
//! @throws ConditionValueError for a value that can't be read, saying which part of the condition
Condition modelCondition(const(ColumnInfo)[] columns, in ModelCondition written)
{
    const columnId = written.column, check = written.check, ignoreCase = written.ignoreCase;
    const value = written.value, min = written.min, max = written.max;
    import log_core.column_lookup : columnIndex;
    import log_core.log_level : LogLevel;
    import std.conv : to;

    Condition condition;
    condition.columnId = columnId;
    condition.check = check;
    condition.ignoreCase = ignoreCase;
    const index = columnIndex(columns, columnId);
    const column = index < 0 ? ColumnInfo.init : columns[index];
    const kind = index < 0 ? ColumnKind.Text : column.kind; // an unknown column: its rule names it

    // `name` is for the error
    long bound(in ModelValue v, long whenOpen, string name)
    {
        if (v.open)
            return whenOpen;
        if (kind == ColumnKind.Duration)
            return millisecondsToUnits(column, v.text);
        if (v.isNumber) // a JSON number is decimal, in a hex column too
            return v.number;
        try
            return readBound(column, v.text);
        catch (ConditionValueError e)
            throw new ConditionValueError(`"` ~ name ~ `" of a condition on ` ~ column.id ~ ": " ~ e.msg);
    }

    if (check == Check.Range)
    {
        condition.min = bound(min, kind == ColumnKind.Level ? LogLevel.Fatal : long.min, "min");
        condition.max = bound(max, long.max, "max");
    }
    else if (kind == ColumnKind.Duration)
        condition.text = millisecondsToUnits(column, value.text).to!string;
    else if (kind == ColumnKind.Hex && value.isNumber)
    {
        if (value.number < 0)
            throw new ConditionValueError(`"value" of a condition on ` ~ column.id ~ ` is a number from 0: ` ~ value.text);
        condition.text = "0x" ~ hexDigits(value.number);
    }
    else
        condition.text = value.text;
    return condition;
}

version (unittest)
{
    import log_core.log_message : TimeKind;
    import log_core.rule_filter : levelNames;

    // `e` was thrown, its message names each of `names`
    private void assertNames(const ConditionValueError e, const(string)[] names)
    {
        import std.algorithm.searching : canFind;

        assert(e !is null, "accepted");
        foreach (name; names)
            assert(e.msg.canFind(name), name ~ " is not in: " ~ e.msg);
    }
}

@("readBound: a level by name or number, a number in decimal or hex")
unittest
{
    import std.exception : assertThrown, collectException;

    const level = ColumnInfo("level", "Level", ColumnKind.Level);
    const integer = ColumnInfo("pid", "PID", ColumnKind.Integer, 1);
    const hex = ColumnInfo("id", "ID", ColumnKind.Hex, 2);
    assert(readBound(level, "WARN") == 3);
    assert(readBound(level, "warning") == 3 && readBound(level, "Critical") == 1, "by its other names too");
    assert(readBound(level, "3") == 3);
    assert(readBound(integer, "12") == 12);
    assert(readBound(integer, "0x10") == 16);
    assert(readBound(hex, "ff") == 255);
    // the value, the levels by name, their numbers
    assertNames(collectException!ConditionValueError(readBound(level, "loud")), [`"loud"`] ~ levelNames[1 .. $]
        ~ ["1", "6"]);
    assertNames(collectException!ConditionValueError(readBound(hex, "zz")), [`"zz"`, "hex"]);
}

@("modelCondition: an open bound of a range is the least or the most value, of a duration column too; the least level is fatal, not none")
unittest
{
    import log_core.log_level : LogLevel;
    import log_core.log_message : TimeKind;

    const columns = [ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 1, TimeKind.None, 10_000)];
    auto c = modelCondition(columns, ModelCondition("level", Check.Range, min: ModelValue(open: true),
        max: ModelValue("warn")));
    assert(c.min == LogLevel.Fatal && c.max == LogLevel.Warn, "le: fatal to warn, no record without a level");
    c = modelCondition(columns, ModelCondition("ts", Check.Range, min: ModelValue("1500"), max: ModelValue(open: true)));
    assert(c.min == 15_000 && c.max == long.max, "ge of a duration: no units read of the open bound");
}

@("millisecondsToUnits: milliseconds in the units of a duration column, a finite number only")
unittest
{
    import std.exception : collectException;

    const ts = ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 0, TimeKind.None, 10_000);
    assert(millisecondsToUnits(ts, "1500") == 15_000);
    assert(millisecondsToUnits(ts, "0.04") == 0, "rounded to a unit");
    assert(millisecondsToUnits(ts, "1e30") == long.max && millisecondsToUnits(ts, "-1e30") == long.min, "past a long: its end");
    assertNames(collectException!ConditionValueError(millisecondsToUnits(ts, "x")), [`"x"`, "milliseconds", "ts"]);
    assert(collectException!ConditionValueError(millisecondsToUnits(ts, "inf")) !is null);
}

@("hexDigits: upper case, without 0x")
unittest
{
    assert(hexDigits(255) == "FF");
    assert(hexDigits(0) == "0");
}

version (unittest)
{
    private immutable ColumnInfo[] modelColumns = [
        ColumnInfo("level", "Level", ColumnKind.Level), ColumnInfo("id", "ID", ColumnKind.Hex, 0),
        ColumnInfo("ts", "Timestamp", ColumnKind.Duration, 1, TimeKind.None, 10_000),
        ColumnInfo("tag", "Tag", ColumnKind.Text, 2),
    ];

    private ModelValue text(string value)
    {
        return ModelValue(value);
    }

    private ModelValue number(long value)
    {
        import std.conv : to;

        return ModelValue(value.to!string, true, value);
    }
}

@("modelCondition: values in the form of the rules, by the kind of the column")
unittest
{
    auto c = modelCondition(modelColumns, ModelCondition("id", Check.Equals, true, number(255)));
    assert(c.columnId == "id" && c.check == Check.Equals && c.ignoreCase && c.text == "0xFF", "a JSON number is decimal");
    c = modelCondition(modelColumns, ModelCondition("id", Check.Equals, true, text("255")));
    assert(c.text == "255", "a text in a hex column is hex, read by the rule");
    c = modelCondition(modelColumns, ModelCondition("ts", Check.Equals, false, text("1500")));
    assert(c.text == "15000", "milliseconds in the units of the column");
    c = modelCondition(modelColumns, ModelCondition("level", Check.Range, min: text("WARN"), max: number(1)));
    assert(c.min == 3 && c.max == 1);
    c = modelCondition(modelColumns, ModelCondition("ts", Check.Range, min: number(1000), max: text("2000")));
    assert(c.min == 10_000 && c.max == 20_000);
    c = modelCondition(modelColumns, ModelCondition("tag", Check.Contains, false, text("x")));
    assert(c.text == "x");
    c = modelCondition(modelColumns, ModelCondition("nope", Check.Equals, false, text("x")));
    assert(c.columnId == "nope" && c.text == "x", "an unknown column is kept for its rule to say");
}

@("modelCondition: a value that can't be read says which part of the condition")
unittest
{
    import std.exception : collectException;

    assertNames(collectException!ConditionValueError(modelCondition(modelColumns,
        ModelCondition("level", Check.Range, min: text("loud"), max: number(1)))),
        [`"min"`, "on level", `"loud"`] ~ levelNames[1 .. $]);
    assertNames(collectException!ConditionValueError(modelCondition(modelColumns,
        ModelCondition("id", Check.Equals, false, number(-1)))), [`"value"`, "id", "from 0", "-1"]);
    assertNames(collectException!ConditionValueError(modelCondition(modelColumns,
        ModelCondition("ts", Check.Range, min: text("x"), max: number(1)))), [`"x"`, "milliseconds", "ts"]);
}
