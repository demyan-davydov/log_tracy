//! Filter rules of a log of any format: rules made of
//! conditions on the columns of the format, grouped in sets (a set is what one
//! filter file holds), and the filter of the main view compiled from them.
//!
//! A record is shown if it matches an enabled include rule (any record if
//! there is none) and no enabled exclude rule. Marker rules don't change what
//! is shown: they are for highlighting. A rule matches when all its conditions
//! do; a rule without conditions matches every record.
//!
//! One condition compiled alone (ColumnCondition: compileCondition, regexCondition) is open
//! to whoever builds a tree of conditions of its own, the record sets.
module log_core.rule_filter;

import log_core.log_filter;
import log_core.log_format : ColumnInfo, ColumnKind;
import log_core.log_message;
import log_core.value_presence : ValuePresence;

import std.algorithm.searching : countUntil;
import std.format : format;
import utils.text_regex : PlainText, RegexSet, TextRegex;
import std.typecons : Nullable;
import std.uni : icmp, sicmp;
import utils.utf : utf16Of;
import utils.tr_text : english, trText, trTextOf, TrText, TrTextException;

//! What a rule does with the records it matches
enum RuleKind : ubyte
{
    Include, // shown (.dlf: positive)
    Exclude, // hidden (.dlf: negative)
    Marker, // highlighted, doesn't change what is shown
}

//! How a condition checks the value of its column
enum Check : ubyte
{
    Equals, // `text`: the whole text (ignoreCase), a number (in hex for a hex column),
            // a level (name or number), an enum label

    Contains, // text: a substring (ignoreCase)
    Regex, // text: a regular expression found in it (ignoreCase)
    Range, // number or level: min <= value <= max

    // ofControls:
    OneOf, // text or enum: one of `values`, "" among them stands for no value (log_core/value_presence)
    NoneOf, // the records OneOf doesn't take
}

//! The check is made by a control of the interface only (ui/quick_filters): it looks at Condition.values, and is never in
//! a set of the user nor in a file (filter_file has no word for it)
bool ofControls(Check check) pure nothrow @nogc @safe
{
    return check == Check.OneOf || check == Check.NoneOf;
}

//! A condition on one column of the format
struct Condition
{
    string columnId;
    Check check;
    string text; // Equals, Contains, Regex: the value as typed, on any column
    long min, max; // Range on numbers and levels
    bool ignoreCase;
    string lineStart; // ColumnInfo.lineStart of the column it was made on; "": the id alone tells the column
    immutable(string)[] values; // OneOf, NoneOf
}

//! A rule: all its conditions must match
struct FilterRule
{
    string name;
    RuleKind kind;
    bool enabled = true;
    string color; // "#rrggbb" or empty; the rows take rowColor, as it may be switched off
    Condition[] conditions;
    //! Who the rule is in its document while it is open (see RuleId); not
    //! saved, not written to the files
    RuleId id;
    bool colorEnabled = true; // false: the color is kept, the rows don't take it

    //! The color the rows take: `color` if it is switched on and is "#rrggbb", else empty
    string rowColor() const pure nothrow @nogc @safe
    {
        return colorEnabled && isRuleColor(color) ? color : "";
    }

    //! A copy that shares nothing that changes: every field, the conditions of its own
    FilterRule dup() const pure nothrow
    {
        auto copy = cast(FilterRule) this;
        copy.conditions = conditions.dup;
        return copy;
    }
}

//! A group of rules switched on and off together: what one filter file holds
struct FilterSet
{
    string name;
    string source; // the file the rules were loaded from; "" if none
    bool enabled = true;
    FilterRule[] rules;

    //! A copy that shares nothing that changes: every field, the rules of its own with their ids
    FilterSet dup() const pure nothrow
    {
        auto copy = cast(FilterSet) this;
        copy.rules = null;
        foreach (ref rule; rules)
            copy.rules ~= rule.dup;
        return copy;
    }
}

//! @returns why `rule` can't be applied to a log with `columns` (an unknown
//! column, a check the column doesn't take, an invalid regular expression or
//! enum label), empty if it can: a text for the user
TrText ruleError(const(ColumnInfo)[] columns, ref const(FilterRule) rule)
{
    try
    {
        foreach (ref condition; rule.conditions)
            compileCondition(columns, condition);
        return TrText.init;
    }
    catch (Exception e)
        return trTextOf(e);
}

//! @brief A condition resolved against the columns of the format: a check of one column of a
//! record, cheap enough for every row shown and every record a scan goes through. Made by
//! compileCondition, regexCondition or regexSetCondition; checking only reads it, from any thread.
//! A plain value: a filter keeps its conditions immutable, and its copies share them
struct ColumnCondition
{
    ColumnKind kind;
    int field = -1;
    Check check;
    wstring text; // Equals and Regex on texts
    long min, max; // Equals (min) and Range on numbers, levels and enums
    bool ignoreCase;
    //! Contains on texts: found as a text chip of the search is (one case folding for both)
    PlainText substring;
    RegexSet regexes; // Regex: one, or any of several (regexSetCondition)
    ValueMatch values; // OneOf, NoneOf

    //! How much a check costs, roughly: a number, a field, the payload, a
    //! regular expression
    int cost() const pure nothrow @nogc
    {
        if (kind != ColumnKind.Text && kind != ColumnKind.Payload)
            return 0;
        const payload = kind == ColumnKind.Payload ? 1 : 0;
        final switch (check)
        {
        case Check.Equals:
            return 1 + payload;
        case Check.Contains:
            return 2 + payload;
        case Check.Regex:
            return 4 + payload;
        case Check.OneOf:
        case Check.NoneOf:
            return 1;
        case Check.Range:
            return 0; // rejected by compileCondition
        }
    }

    //! Whether `matches` reads the payload of a record (LogFilter.needsPayload)
    bool needsPayload() const pure nothrow @nogc => kind == ColumnKind.Payload;

    bool matches(scope ref const(LogMessage!wchar) item) const
    {
        if (ofControls(check)) // of a record without the field too
            return values.has(item) == (check == Check.OneOf);
        final switch (kind)
        {
        case ColumnKind.Text:
            return item.hasField(field) && matchesText(item.text(field));
        case ColumnKind.Payload:
            return matchesText(item.payloadText);
        case ColumnKind.Level:
            return matchesNumber(item.level);
        case ColumnKind.Integer:
        case ColumnKind.Hex:
        case ColumnKind.Duration:
        case ColumnKind.Enum:
            return item.hasField(field) && matchesNumber(item.number(field));
        case ColumnKind.Time:
            assert(false, "rejected by compileCondition");
        }
    }

    private bool matchesText(const(wchar)[] value) const
    {
        switch (check)
        {
        case Check.Equals:
            // simple case folding, as the engine folds a substring (no ﬁ = fi of full folding)
            return ignoreCase ? sicmp(value, text) == 0 : value == text;
        case Check.Contains:
            return substring.foundIn(value);
        case Check.Regex:
            return regexes.foundIn(value);
        default:
            assert(false, "rejected by compileCondition");
        }
    }

    private bool matchesNumber(long value) const pure nothrow @nogc
    {
        // Equals sets max = min
        return value >= min && value <= max;
    }
}

//! Some values of a text or an enum column, no value among them or not: what Check.OneOf looks for
private struct ValueMatch
{
    private ValuePresence _presence;
    private bool _none; // no value is one of them
    private immutable(wstring)[] _texts; // Text
    private immutable(long)[] _numbers; // Enum: the places of the labels

    bool has(scope ref const(LogMessage!wchar) item) const pure nothrow @nogc
    {
        if (!_presence.of(item))
            return _none;
        if (_presence.kind == ColumnKind.Enum)
        {
            foreach (number; _numbers)
                if (item.number(_presence.field) == number)
                    return true;
            return false;
        }
        const value = item.text(_presence.field);
        foreach (text; _texts)
            if (value == text)
                return true;
        return false;
    }
}

//! @returns true if the log has the column `condition` was made on: one of its id, and after the
//!   same start of a line where each log tells its columns (ColumnInfo.lineStart; a condition with none goes by
//!   the id). If not, the condition can't be applied to
//!   the log, which is no mistake in it
bool hasColumnOf(const(ColumnInfo)[] columns, ref const(Condition) condition)
{
    import log_core.column_lookup : columnIndex;

    const index = columnIndex(columns, condition.columnId);
    return index >= 0 && fitsLineStart(condition, columns[index]);
}

//! @returns true if the column of the log with the id of `condition` is another one: after another start of a line
bool isOnAnotherColumn(const(ColumnInfo)[] columns, ref const(Condition) condition)
{
    import log_core.column_lookup : columnIndex;

    return columnIndex(columns, condition.columnId) >= 0 && !hasColumnOf(columns, condition);
}

private bool fitsLineStart(ref const(Condition) condition, ref const(ColumnInfo) column)
{
    return condition.lineStart.length == 0 || condition.lineStart == column.lineStart;
}

//! @brief Binds the conditions of `rule` with no start of a line, wherever they come from (the editor, a file written
//! by hand), to the columns of this log: from now on they are not applied to another column of the same id. Those
//! that have one, or are on a column the log doesn't have, stay as they are
void bindToLog(const(ColumnInfo)[] columns, ref FilterRule rule)
{
    import log_core.column_lookup : columnIndex;

    foreach (ref condition; rule.conditions)
    {
        const index = columnIndex(columns, condition.columnId);
        if (index >= 0 && condition.lineStart.length == 0)
            condition.lineStart = columns[index].lineStart;
    }
}

//! @returns `condition` resolved against `columns`; a regular expression in the engine's
//!   own syntax (utils/text_regex.TextRegex), as the rules of the window write it
//! @throws TrTextException if the condition can't be applied to the columns: a text for the
//!   user, translated (english(trTextOf(e)) for a model). The values a model writes are read
//!   apart, with English errors: log_core/condition_values
ColumnCondition compileCondition(const(ColumnInfo)[] columns, ref const(Condition) condition)
{
    return compileCondition(columns, condition, Nullable!RegexSet.init);
}

//! @param regexes - Regex: the expressions, compiled; none: one compiled from `condition.text`
private ColumnCondition compileCondition(const(ColumnInfo)[] columns, ref const(Condition) condition,
    Nullable!RegexSet regexes)
{
    import log_core.column_lookup : columnIndex;

    const index = columnIndex(columns, condition.columnId);
    if (index < 0)
        throw new TrTextException(trText("no column \"{column}\" in this log", "column", condition.columnId));
    const column = &columns[index];
    if (!fitsLineStart(condition, *column))
        throw new TrTextException(trText("made for a log with other lines, {column} is another column here",
            "column", column.title));

    ColumnCondition compiled;
    compiled.kind = column.kind;
    compiled.field = column.field;
    compiled.check = condition.check;
    compiled.ignoreCase = condition.ignoreCase;

    // The check is said in words, as the rule editor shows it: one text per check
    Exception unsupported()
    {
        final switch (condition.check)
        {
        case Check.Equals:
            return new TrTextException(trText("{column}: can't be compared to a value", "column", column.title));
        case Check.Contains:
            return new TrTextException(trText("{column}: can't contain a text", "column", column.title));
        case Check.Regex:
            return new TrTextException(trText("{column}: can't match a regular expression", "column", column.title));
        case Check.Range:
            return new TrTextException(trText("{column}: has no range of values", "column", column.title));
        case Check.OneOf:
        case Check.NoneOf:
            return new TrTextException(trText("{column}: can't be compared to a value", "column", column.title));
        }
    }

    long labelOf(string text)
    {
        const label = labelIndex(*column, text);
        if (label < 0)
            throw new TrTextException(trText("{column}: unknown value \"{value}\", expected one of {values}",
                "column", column.title, "value", text, "values", format("%-(%s, %)", column.labels)));
        return label;
    }

    if (ofControls(condition.check))
    {
        if (column.kind != ColumnKind.Text && column.kind != ColumnKind.Enum)
            throw unsupported();
        compiled.values._presence = ValuePresence(*column);
        foreach (value; condition.values)
            if (value.length == 0)
                compiled.values._none = true;
            else if (column.kind == ColumnKind.Enum)
            {
                // A label the format doesn't have (it had it when the choice was saved) is of no record: the others count
                const label = labelIndex(*column, value);
                if (label >= 0)
                    compiled.values._numbers ~= label;
            }
            else
                compiled.values._texts ~= utf16Of(value).idup;
        return compiled;
    }

    final switch (column.kind)
    {
    case ColumnKind.Time:
        throw new TrTextException(trText("{column}: can't be filtered", "column", column.title));
    case ColumnKind.Text:
    case ColumnKind.Payload:
        if (condition.check == Check.Contains)
            compiled.substring = PlainText(utf16Of(condition.text), condition.ignoreCase);
        else
            compiled.text = utf16Of(condition.text);
        if (condition.check == Check.Regex)
            compiled.regexes = regexes.isNull ? RegexSet([TextRegex(compiled.text, condition.ignoreCase)]) // throws
                : regexes.get;
        else if (condition.check == Check.Range)
            throw unsupported();
        break;
    case ColumnKind.Enum:
        if (condition.check != Check.Equals)
            throw unsupported();
        compiled.min = compiled.max = labelOf(condition.text);
        break;
    case ColumnKind.Level:
    case ColumnKind.Integer:
    case ColumnKind.Hex:
    case ColumnKind.Duration:
        if (condition.check == Check.Equals)
            compiled.min = compiled.max = column.kind == ColumnKind.Level
                ? parseLevel(*column, condition.text) : parseNumber(*column, condition.text);
        else if (condition.check == Check.Range)
        {
            if (condition.min > condition.max)
                throw new TrTextException(trText("{column}: the range is empty, its start is above its end",
                    "column", column.title));
            compiled.min = condition.min;
            compiled.max = condition.max;
        }
        else
            throw unsupported();
        break;
    }
    return compiled;
}

//! @returns a condition that `regex`, compiled by the caller in a syntax of its choice
//!   (TextRegex.of for the portable dialect), is found in the text column `columnId`
//! @throws TrTextException if the log has no such column, or it is no text: a text for the
//!   user, as compileCondition
ColumnCondition regexCondition(const(ColumnInfo)[] columns, string columnId, TextRegex regex)
{
    Condition condition;
    condition.columnId = columnId;
    condition.check = Check.Regex;
    auto compiled = compileCondition(columns, condition, Nullable!RegexSet(RegexSet([regex])));
    return compiled;
}

//! @returns a condition that any of `regexes` is found in the text column `columnId`, in one
//!   pass (utils/text_regex.RegexSet): an `or` of regular expressions on one column
//! @throws TrTextException if the log has no such column, or it is no text, as compileCondition
ColumnCondition regexSetCondition(const(ColumnInfo)[] columns, string columnId, RegexSet regexes)
{
    Condition condition;
    condition.columnId = columnId;
    condition.check = Check.Regex;
    auto compiled = compileCondition(columns, condition, Nullable!RegexSet(regexes));
    return compiled;
}

//! @brief A number typed for a number column: in hex for a hex column (with
//! or without 0x), read as the 64 bits of an ID
//! @throws Exception if it isn't one
private long parseNumber(ref const(ColumnInfo) column, string text)
{
    try
        return parseNumberText(text, column.kind == ColumnKind.Hex);
    catch (Exception e)
        throw new TrTextException(trText("{column}: {reason}", "column", column.title, "reason", trTextOf(e)));
}

//! The names of the levels, by their LogLevel value: how filter files and the
//! rule editor write them
immutable string[] levelNames = ["none", "fatal", "error", "warn", "info", "debug", "verbose"];

// Other names of levels taken too, [name, level]: common in logs and taken for granted by those who write
// filters, programs of run_script among them ("warning", "critical": docs/stories/top-messages-pages.md)
private immutable string[2][] levelAliases = [["warning", "warn"], ["critical", "fatal"], ["err", "error"],
    ["trace", "verbose"]];

//! @returns the level (a LogLevel value) the name `text` names, in any case: its name in levelNames, or one of its
//! common other names (warning, critical, err, trace); -1 if it names none
long levelByName(string text) pure @safe
{
    foreach (alias_; levelAliases)
        if (icmp(alias_[0], text) == 0)
            return levelNames.countUntil(alias_[1]);
    return levelNames.countUntil!(name => icmp(name, text) == 0);
}

//! @returns the index of the label of the enum `column` that `text` names, in any case: a label of it, or one of its
//! other names (ColumnInfo.aliases); -1 if it names none
long labelIndex(ref const(ColumnInfo) column, string text) pure @safe
{
    foreach (alias_; column.aliases)
        if (icmp(alias_[0], text) == 0)
            return column.labels.countUntil(alias_[1]);
    return column.labels.countUntil!(label => icmp(label, text) == 0);
}

//! @brief A level typed for the level column: its name or another name of it (levelByName) or its number
//! @throws Exception if it isn't one
private long parseLevel(ref const(ColumnInfo) column, string text)
{
    import std.string : strip;

    const index = levelByName(text.strip);
    if (index >= 0)
        return index;
    try
    {
        const level = parseNumberText(text, false);
        if (level >= 0 && level < levelNames.length)
            return level;
    }
    catch (Exception)
    {
    }
    throw new TrTextException(trText("{column}: \"{value}\" is not a level, expected one of {levels}",
        "column", column.title, "value", text, "levels", format("%-(%s, %)", levelNames[1 .. $])));
}

//! @brief A number typed as text: decimal, or hex with 0x (always hex in a
//! hex column, with or without it), read as the 64 bits of an ID
//! @throws Exception if it isn't one
long parseNumberText(string text, bool hex)
{
    import std.conv : ConvException, to;
    import std.string : strip;

    auto value = text.strip;
    if (value.length >= 2 && (value[0 .. 2] == "0x" || value[0 .. 2] == "0X"))
    {
        value = value[2 .. $];
        hex = true;
    }
    try
    {
        if (value.length == 0)
            throw new ConvException("empty");
        return hex ? cast(long) value.to!ulong(16) : value.to!long;
    }
    catch (ConvException)
        throw new TrTextException(hex ? trText("\"{value}\" is not a hex number", "value", text)
            : trText("\"{value}\" is not a number", "value", text));
}

//! @returns what is wrong with each condition of the rule, "" for the right
//! ones: an unknown column, a check it doesn't take, a value it can't read, an
//! empty range, an invalid regular expression
TrText[] conditionErrors(const(ColumnInfo)[] columns, ref const(FilterRule) rule)
{
    TrText[] errors;
    foreach (ref condition; rule.conditions)
    {
        try
        {
            compileCondition(columns, condition);
            errors ~= TrText.init;
        }
        catch (Exception e)
            errors ~= trTextOf(e);
    }
    return errors;
}

//! A rule that can be applied, resolved against the columns of the format
private struct CompiledRule
{
    immutable(ColumnCondition)[] conditions; // the cheapest first, see ColumnCondition.cost
    RuleKind kind;
    RuleId id;
}

//! @returns the rules of the enabled sets that are enabled, can be applied
//! (see ruleError) and are taken by `take`, in their order, compiled
private CompiledRule[] compileApplicable(alias take)(const(ColumnInfo)[] columns,
    const(FilterSet)[] sets)
{
    import std.algorithm.sorting : sort;
    import std.algorithm.mutation : SwapStrategy;

    CompiledRule[] rules;
    foreach (ref set; sets)
    {
        if (!set.enabled)
            continue;
        foreach (ref rule; set.rules)
        {
            if (!rule.enabled || !take(rule))
                continue;
            ColumnCondition[] conditions;
            try
                foreach (ref condition; rule.conditions)
                    conditions ~= compileCondition(columns, condition);
            catch (Exception)
                continue; // see ruleError
            // All of them must match: the cheap ones first spare the others
            conditions.sort!((a, b) => a.cost < b.cost, SwapStrategy.stable);
            rules ~= CompiledRule(conditions.idup, rule.kind, rule.id);
        }
    }
    return rules;
}

//! @returns true if the record matches all the conditions
private bool allMatch(const(ColumnCondition)[] conditions, scope ref const(LogMessage!wchar) item)
{
    foreach (ref condition; conditions)
        if (!condition.matches(item))
            return false;
    return true;
}

//! The filter of the main view: conditions on any columns of a record, the payload among them (the search looks in the
//! payload alone: SearchFilter). Compiled from the enabled rules of the enabled sets, those of the quick filters too;
//! rules with an error (see ruleError) are skipped. Its rules are immutable: the copies share them
final class ColumnFilter : LogFilter!wchar
{
    private alias Rule = immutable(ColumnCondition)[];

    private immutable(Rule)[] _includes;
    private immutable(Rule)[] _excludes;
    private bool _needsPayload; // a condition of a rule is on the payload

    private this(immutable(Rule)[] includes, immutable(Rule)[] excludes) pure
    {
        import std.algorithm.searching : any;

        _includes = includes;
        _excludes = excludes;
        static bool needs(Rule rule) => rule.any!(c => c.needsPayload);
        _needsPayload = includes.any!needs || excludes.any!needs;
    }

    //! @returns null if there is no enabled include or exclude rule to apply
    static ColumnFilter compile(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
    {
        Rule[] includes, excludes;
        foreach (ref rule; compileApplicable!(r => r.kind != RuleKind.Marker)(columns, sets))
        {
            if (rule.kind == RuleKind.Include)
                includes ~= rule.conditions;
            else
                excludes ~= rule.conditions;
        }
        return includes.length || excludes.length ? new ColumnFilter(includes.idup, excludes.idup) : null;
    }

    override bool matches(scope ref const(LogMessage!wchar) item) const
    {
        return !matchIndex(item).isNull;
    }

    //! @returns the index of the first matching include rule among the
    //! compiled ones, 0 for a record shown with no include rule
    override Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
    {
        Nullable!uint found;
        if (_includes.length == 0)
            found = 0;
        foreach (i, rule; _includes)
            if (allMatch(rule, item))
            {
                found = cast(uint) i;
                break;
            }
        if (found.isNull)
            return found;
        foreach (rule; _excludes)
            if (allMatch(rule, item))
                return Nullable!uint.init;
        return found;
    }

    override bool needsPayload() const pure nothrow @nogc => _needsPayload;

    override immutable(LogFilter!wchar) idup() const pure
    {
        // Cast mutable duplicate to immutable — safe because we own the new object
        return cast(immutable) dup();
    }

    //! A copy that shares the compiled rules
    override LogFilter!wchar dup() const pure
    {
        return new ColumnFilter(_includes, _excludes);
    }
}

//! @returns true if `color` is "#rrggbb"
bool isRuleColor(string color) pure nothrow @nogc @safe
{
    import std.ascii : isHexDigit;

    if (color.length != 7 || color[0] != '#')
        return false;
    foreach (c; color[1 .. $])
        if (!isHexDigit(c))
            return false;
    return true;
}

//! The identity of a rule among the rules of a document while it is open: a
//! row of the table refers to the rule it matches by it. Not saved: a rule
//! gets a new one each time it is loaded.
struct RuleId
{
    private uint _id; // 0: no rule

    this(uint id) pure nothrow @nogc @safe
    {
        _id = id;
    }

    bool isValid() const pure nothrow @nogc @safe
    {
        return _id != 0;
    }

    uint toInt() const pure nothrow @nogc @safe
    {
        return _id;
    }
}

//! Gives the rules of a document their ids, each one new
struct RuleIdGenerator
{
    private uint _last;

    RuleId popId() pure nothrow @nogc
    {
        return RuleId(++_last);
    }
}

//! Finds the rule a record matches, for the table to show it by its color: the first one that matches among the enabled
//! rules of the enabled sets that have a color, of any kind (an excluded
//! record is seen when anchored). Rules with an error (see ruleError) and
//! colors that aren't "#rrggbb" are skipped.
final class RuleMatcher
{
    private CompiledRule[] _rules; // in the order of the sets and their rules

    private this(CompiledRule[] rules) pure
    {
        _rules = rules;
    }

    //! @returns null if there is no rule with a color
    static RuleMatcher compile(const(ColumnInfo)[] columns, const(FilterSet)[] sets)
    {
        auto rules = compileApplicable!(r => r.rowColor.length > 0)(columns, sets);
        return rules.length ? new RuleMatcher(rules) : null;
    }

    //! @returns the id of the first rule with a color the record matches, an
    //! invalid one if none
    RuleId firstMatch(scope ref const(LogMessage!wchar) item) const
    {
        foreach (ref rule; _rules)
            if (allMatch(rule.conditions, item))
                return rule.id;
        return RuleId.init;
    }
}

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    import log_core.log_level : LogLevel;

    private static immutable ColumnInfo[] testColumns = [
        ColumnInfo("time", "Time", ColumnKind.Time),
        ColumnInfo("tag", "Tag", ColumnKind.Text, 0),
        ColumnInfo("pid", "PID", ColumnKind.Integer, 1),
        ColumnInfo("id", "ID", ColumnKind.Hex, 2),
        ColumnInfo("type", "Type", ColumnKind.Enum, 3, TimeKind.None, 0, ["LOG", "CTRL"],
            aliases: [["CONTROL", "CTRL"]]),
        ColumnInfo("level", "Level", ColumnKind.Level),
        ColumnInfo("payload", "Message", ColumnKind.Payload),
    ];

    private struct Record
    {
        string tag = "Tag";
        long pid = 1;
        long id = 2;
        long type = 0;
        LogLevel level = LogLevel.Info;
        string text = "text";
    }

    private void make(ref LogMessage!wchar msg, Record r)
    {
        msg.beginRecord();
        msg.setText(0, r.tag);
        msg.setNumber(1, r.pid);
        msg.setNumber(2, r.id);
        msg.setNumber(3, r.type);
        msg.level = r.level;
        auto builder = msg.payloadBuilder();
        builder.appendUtf8(r.text);
        builder.storePayload();
    }

    private Condition text(string columnId, Check check, string value, bool ignoreCase = false)
    {
        Condition c;
        c.columnId = columnId;
        c.check = check;
        c.text = value;
        c.ignoreCase = ignoreCase;
        return c;
    }

    private Condition number(string columnId, Check check, long min, long max = 0)
    {
        Condition c;
        c.columnId = columnId;
        c.check = check;
        c.min = min;
        c.max = max;
        return c;
    }

    private FilterRule rule(RuleKind kind, Condition[] conditions...)
    {
        FilterRule r;
        r.kind = kind;
        r.conditions = conditions.dup;
        return r;
    }

    private ColumnFilter compileRules(FilterRule[] rules...)
    {
        FilterSet set;
        set.rules = rules.dup;
        return ColumnFilter.compile(testColumns, [set]);
    }

    //! Whether a single include rule of `c` matches the record `r`
    private bool conditionMatches(Condition c, Record r)
    {
        LogMessage!wchar msg;
        make(msg, r);
        auto filter = compileRules(rule(RuleKind.Include, c));
        assert(filter !is null, "the condition compiles");
        return filter.matches(msg);
    }
}

@("ColumnFilter: a text condition: the whole text, a substring or a regex, in any case if asked")
unittest
{
    assert(conditionMatches(text("tag", Check.Equals, "Tag"), Record()));
    assert(!conditionMatches(text("tag", Check.Equals, "Ta"), Record()), "not a substring");
    assert(!conditionMatches(text("tag", Check.Equals, "tag"), Record()));
    assert(conditionMatches(text("tag", Check.Equals, "tag", true), Record()));

    assert(conditionMatches(text("tag", Check.Contains, "a"), Record()));
    assert(!conditionMatches(text("tag", Check.Contains, "TA"), Record()));
    assert(conditionMatches(text("tag", Check.Contains, "TA", true), Record()));

    assert(conditionMatches(text("tag", Check.Regex, "^T.g$"), Record()));
    assert(!conditionMatches(text("tag", Check.Regex, "^t"), Record()));
    assert(conditionMatches(text("tag", Check.Regex, "^t", true), Record()));
}

@("ColumnFilter: one of some values and none of them share the records out, no value being the empty one")
unittest
{
    import log_core.log_message : TimeKind;

    immutable ColumnInfo[] summed = [ColumnInfo("app", "App", ColumnKind.Text, 0, noneText: "-"),
        ColumnInfo("type", "Type", ColumnKind.Enum, 1, TimeKind.None, 0, ["LOG", "CTRL"])];

    bool takes(string column, Check check, immutable(string)[] values, string app, long type)
    {
        LogMessage!wchar msg;
        msg.beginRecord();
        if (app !is null)
            msg.setText(0, app);
        if (type >= 0)
            msg.setNumber(1, type);
        Condition condition;
        condition.columnId = column;
        condition.check = check;
        condition.values = values;
        const one = compileCondition(summed, condition).matches(msg);
        condition.check = check == Check.OneOf ? Check.NoneOf : Check.OneOf;
        assert(compileCondition(summed, condition).matches(msg) != one, "the other check takes the rest");
        return one;
    }

    assert(takes("app", Check.OneOf, ["A", "B"], "B", -1) && !takes("app", Check.OneOf, ["A", "B"], "b", -1));
    assert(takes("type", Check.OneOf, ["CTRL"], null, 1) && !takes("type", Check.OneOf, ["CTRL"], null, 0));
    foreach (none; [null, "", "-"])
        assert(takes("app", Check.OneOf, ["A", ""], none, -1) && !takes("app", Check.OneOf, ["A"], none, -1));
    assert(takes("type", Check.OneOf, [""], null, -1) && takes("type", Check.OneOf, [""], null, 7), "7 has no label");
}

@("ColumnFilter: a record without the field of a condition doesn't match it")
unittest
{
    LogMessage!wchar msg;
    msg.beginRecord(); // no fields
    auto filter = compileRules(rule(RuleKind.Include, text("tag", Check.Contains, "")));
    assert(!filter.matches(msg));
}

@("ColumnFilter: the payload is matched as a text")
unittest
{
    Record r;
    r.text = "Engine started with an error";
    assert(conditionMatches(text("payload", Check.Contains, "with an"), r));
    assert(!conditionMatches(text("payload", Check.Contains, "ERROR"), r));
    assert(conditionMatches(text("payload", Check.Contains, "ERROR", true), r));
    assert(conditionMatches(text("payload", Check.Regex, "st.*err"), r));
    assert(!conditionMatches(text("payload", Check.Equals, "Engine"), r));
}

@("ColumnFilter: number columns take a value or a range, enums a label in any case")
unittest
{
    Record r;
    r.pid = 1234;
    r.id = 0x1F;
    r.type = 1;
    assert(conditionMatches(text("pid", Check.Equals, "1234"), r));
    assert(!conditionMatches(text("pid", Check.Equals, "123"), r));
    assert(conditionMatches(number("pid", Check.Range, 1000, 1234), r), "inclusive");
    assert(!conditionMatches(number("pid", Check.Range, 1235, 2000), r));
    assert(conditionMatches(text("id", Check.Equals, "1F"), r));
    assert(conditionMatches(text("type", Check.Equals, "ctrl"), r));
    assert(!conditionMatches(text("type", Check.Equals, "LOG"), r));
}

@("ColumnFilter: a level and a label of an enum taken by their common other names too (warning, critical; CONTROL)")
unittest
{
    Record r;
    r.type = 1;
    r.level = LogLevel.Warn;
    assert(conditionMatches(text("type", Check.Equals, "control"), r), "an alias of the column's labels, any case");
    assert(conditionMatches(text("level", Check.Equals, "Warning"), r));
    r.level = LogLevel.Fatal;
    assert(conditionMatches(text("level", Check.Equals, "critical"), r));
    r.level = LogLevel.Error;
    assert(conditionMatches(text("level", Check.Equals, "err"), r));
    r.level = LogLevel.Verbose;
    assert(conditionMatches(text("level", Check.Equals, "trace"), r));
}

@("ColumnFilter: a number column takes its value as text too, in hex for a hex column")
unittest
{
    Record r;
    r.pid = 1234;
    r.id = 0x1F;
    assert(conditionMatches(text("pid", Check.Equals, "1234"), r));
    assert(conditionMatches(text("id", Check.Equals, "1F"), r));
    assert(conditionMatches(text("id", Check.Equals, "0x1f"), r));
    assert(!conditionMatches(text("id", Check.Equals, "20"), r));

    FilterRule bad;
    bad.conditions = [text("pid", Check.Equals, "12x")];
    assert(!ruleError(testColumns, bad).empty, "not a number");
    bad.conditions = [text("pid", Check.Equals, "")];
    assert(!ruleError(testColumns, bad).empty, "no number at all");
    bad.conditions = [text("id", Check.Equals, "0x")];
    assert(!ruleError(testColumns, bad).empty, "no hex digits either");
    bad.conditions = [text("level", Check.Equals, "loud")];
    assert(!ruleError(testColumns, bad).empty, "not a level");
}

@("ColumnFilter: a level range, a record without a level is out of any")
unittest
{
    Record r;
    r.level = LogLevel.Warn;
    assert(conditionMatches(number("level", Check.Range, LogLevel.Fatal, LogLevel.Warn), r));
    assert(!conditionMatches(number("level", Check.Range, LogLevel.Info, LogLevel.Verbose), r));
    assert(conditionMatches(text("level", Check.Equals, "warn"), r), "a level by its name");
    assert(conditionMatches(text("level", Check.Equals, "3"), r), "or its number");
    r.level = LogLevel.None;
    assert(!conditionMatches(number("level", Check.Range, LogLevel.Fatal, LogLevel.Verbose), r));
}

@("ruleError: a range that is empty, its minimum above its maximum, says so")
unittest
{
    import std.algorithm.searching : canFind;

    // Its column named; the same range in order is no error: what is wrong is its ends
    FilterRule r;
    r.conditions = [number("level", Check.Range, LogLevel.Verbose, LogLevel.Error)];
    const level = english(ruleError(testColumns, r));
    assert(level.canFind("Level") && level.canFind("empty"), level);
    r.conditions = [number("level", Check.Range, LogLevel.Error, LogLevel.Verbose)];
    assert(ruleError(testColumns, r).empty);
    r.conditions = [number("pid", Check.Range, 10, 5)];
    assert(english(ruleError(testColumns, r)).canFind("PID"));
    r.conditions = [number("pid", Check.Range, 5, 5)];
    assert(ruleError(testColumns, r).empty);
}

@("conditionErrors: what is wrong with each condition, \"\" for the right ones")
unittest
{
    import std.algorithm.searching : canFind;

    FilterRule r;
    r.conditions = [text("tag", Check.Equals, "A"), number("level", Check.Range, LogLevel.Verbose, LogLevel.Error),
        text("payload", Check.Regex, "(unclosed"), text("nope", Check.Equals, "x")];
    const errors = conditionErrors(testColumns, r);
    assert(errors.length == 4);
    assert(errors[0].empty && english(errors[1]).canFind("Level") && !errors[2].empty && english(errors[3]).canFind("nope"));
}

@("parseNumberText: decimal, hex with 0x or in a hex column, nothing else")
unittest
{
    import std.exception : assertThrown;

    assert(parseNumberText("12", false) == 12);
    assert(parseNumberText(" 0x1f ", false) == 0x1F);
    assert(parseNumberText("1F", true) == 0x1F);
    assert(parseNumberText("FFFFFFFFFFFFFFFF", true) == -1, "the 64 bits of an ID");
    assertThrown(parseNumberText("", false));
    assertThrown(parseNumberText("0x", false));
    assertThrown(parseNumberText("1F", false));
}

@("ColumnFilter: a rule needs all its conditions, a rule without any matches every record")
unittest
{
    assert(conditionMatches(text("tag", Check.Equals, "Tag"), Record()));
    LogMessage!wchar msg;
    make(msg, Record());
    auto both = compileRules(rule(RuleKind.Include,
            text("tag", Check.Equals, "Tag"), text("pid", Check.Equals, "1")));
    assert(both.matches(msg));
    auto one = compileRules(rule(RuleKind.Include,
            text("tag", Check.Equals, "Tag"), text("pid", Check.Equals, "2")));
    assert(!one.matches(msg));
    assert(compileRules(rule(RuleKind.Include)).matches(msg));
}

@("ColumnFilter: shown if an include rule matches, or there is none, and no exclude rule does")
unittest
{
    LogMessage!wchar a, b, c;
    make(a, Record("A"));
    make(b, Record("B"));
    make(c, Record("C"));
    auto isA = text("tag", Check.Equals, "A");
    auto isB = text("tag", Check.Equals, "B");

    auto includes = compileRules(rule(RuleKind.Include, isA), rule(RuleKind.Include, isB));
    assert(includes.matches(a) && includes.matches(b) && !includes.matches(c));
    assert(includes.matchIndex(a) == 0 && includes.matchIndex(b) == 1);
    assert(includes.matchIndex(c).isNull);

    auto excludes = compileRules(rule(RuleKind.Exclude, isA));
    assert(!excludes.matches(a) && excludes.matches(b) && excludes.matches(c),
        "no include rule: all but the excluded");

    auto both = compileRules(rule(RuleKind.Include, isA), rule(RuleKind.Include, isB),
        rule(RuleKind.Exclude, isB));
    assert(both.matches(a) && !both.matches(b) && !both.matches(c), "exclude wins");
}

@("ColumnFilter: marker rules, disabled rules and disabled sets don't filter")
unittest
{
    LogMessage!wchar a, b;
    make(a, Record("A"));
    make(b, Record("B"));
    auto isA = text("tag", Check.Equals, "A");

    assert(compileRules(rule(RuleKind.Marker, isA)) is null, "nothing to filter with");

    auto disabled = rule(RuleKind.Include, isA);
    disabled.enabled = false;
    assert(compileRules(disabled) is null);
    auto filter = compileRules(disabled, rule(RuleKind.Exclude, isA));
    assert(!filter.matches(a) && filter.matches(b));

    FilterSet off;
    off.enabled = false;
    off.rules = [rule(RuleKind.Include, isA)];
    FilterSet on;
    on.rules = [rule(RuleKind.Exclude, text("tag", Check.Equals, "B"))];
    filter = ColumnFilter.compile(testColumns, [off, on]);
    assert(filter.matches(a) && !filter.matches(b), "only the rules of enabled sets");
}

@("ColumnFilter: the rules of all enabled sets are applied together")
unittest
{
    LogMessage!wchar a, b, c;
    make(a, Record("A"));
    make(b, Record("B"));
    make(c, Record("C"));
    FilterSet first, second;
    first.rules = [rule(RuleKind.Include, text("tag", Check.Equals, "A"))];
    second.rules = [rule(RuleKind.Include, text("tag", Check.Equals, "B"))];
    auto filter = ColumnFilter.compile(testColumns, [first, second]);
    assert(filter.matches(a) && filter.matches(b) && !filter.matches(c));
}

@("ruleError: names what can't be applied, and such rules are skipped")
unittest
{
    import std.algorithm.searching : canFind;

    string errorOf(FilterRule r)
    {
        return english(ruleError(testColumns, r));
    }

    assert(errorOf(rule(RuleKind.Include, text("tag", Check.Equals, "A"))) == "");
    assert(errorOf(rule(RuleKind.Include)) == "");
    assert(errorOf(rule(RuleKind.Include, text("nope", Check.Equals, "A"))).canFind("nope"));
    assert(errorOf(rule(RuleKind.Include, text("time", Check.Equals, "1"))).length,
        "time can't be filtered");
    assert(errorOf(rule(RuleKind.Include, text("tag", Check.Regex, "(unclosed"))).length);
    assert(errorOf(rule(RuleKind.Include, text("type", Check.Equals, "APP"))).canFind("APP"));
    assert(errorOf(rule(RuleKind.Include, number("tag", Check.Range, 1, 2))).length,
        "no range of texts");
    assert(errorOf(rule(RuleKind.Include, text("pid", Check.Contains, "1"))).length,
        "no substring of numbers");

    LogMessage!wchar a, b;
    make(a, Record("A"));
    make(b, Record("B"));
    auto filter = compileRules(rule(RuleKind.Include, text("tag", Check.Regex, "(unclosed")),
        rule(RuleKind.Exclude, text("tag", Check.Equals, "A")));
    assert(!filter.matches(a) && filter.matches(b), "only the exclude rule is applied");
}

@("ColumnFilter: a copy matches like the original")
unittest
{
    LogMessage!wchar a, b;
    make(a, Record("A"));
    make(b, Record("B"));
    auto filter = compileRules(rule(RuleKind.Include, text("tag", Check.Regex, "^A")));
    assert(filter.dup().matches(a) && !filter.dup().matches(b));
    assert(filter.idup().matches(a) && !filter.idup().matches(b));
}

@("ColumnFilter: a copy shares the compiled rules, their expressions with them")
unittest
{
    auto filter = compileRules(rule(RuleKind.Include, text("tag", Check.Regex, "^A")),
        rule(RuleKind.Exclude, text("payload", Check.Contains, "skip")));
    auto copy = cast(ColumnFilter) filter.dup();
    auto frozen = cast(immutable ColumnFilter) filter.idup();
    foreach (const other; [cast(const ColumnFilter) copy, frozen])
        assert(other._includes.ptr is filter._includes.ptr && other._excludes.ptr is filter._excludes.ptr);
}

@("FilterRule.rowColor: a #rrggbb switched on, else none")
unittest
{
    FilterRule rule;
    rule.color = "#ff0000";
    assert(rule.rowColor == "#ff0000");
    rule.colorEnabled = false;
    assert(rule.rowColor == "");
    rule.colorEnabled = true;
    rule.color = "red";
    assert(rule.rowColor == "");
}

@("FilterRule.dup: every field, the conditions apart")
unittest
{
    auto rule = FilterRule("r", RuleKind.Marker, false, "#ff0000", [Condition("tag", Check.Equals, "A")]);
    rule.id = RuleId(3);
    rule.colorEnabled = false;
    auto copy = (cast(const) rule).dup;
    assert(copy == rule);
    copy.conditions[0].text = "B";
    assert(rule.conditions[0].text == "A");
}

@("isRuleColor: only #rrggbb")
unittest
{
    assert(isRuleColor("#ff0000") && isRuleColor("#00FF7f"));
    assert(!isRuleColor("") && !isRuleColor("red") && !isRuleColor("#f00"));
    assert(!isRuleColor("#ff00000") && !isRuleColor("#ff00g0") && !isRuleColor("#ff0000;"));
}

@("ColumnFilter: a substring beyond ASCII, in any case if asked")
unittest
{
    Record r;
    r.text = "Ошибка: Größe 😀 überschritten";
    assert(conditionMatches(text("payload", Check.Contains, "Größe 😀"), r));
    assert(!conditionMatches(text("payload", Check.Contains, "größe"), r), "the case counts");
    assert(conditionMatches(text("payload", Check.Contains, "ОШИБКА: GRÖ", true), r));
    assert(conditionMatches(text("payload", Check.Contains, "😀 ÜBER", true), r));
    assert(!conditionMatches(text("payload", Check.Contains, "😁", true), r));

    r.text = "temperature 300 \u212A, Hot";
    assert(conditionMatches(text("payload", Check.Contains, "300 k", true), r),
        "the Kelvin sign is a K in lower case");
    assert(conditionMatches(text("payload", Check.Contains, "k, hOT", true), r));
    assert(conditionMatches(text("payload", Check.Contains, "", true), r), "an empty text is in any");
    assert(!conditionMatches(text("payload", Check.Contains, "hot!", true), r), "longer than what is left");
}

@("ColumnFilter: in any case, the first letter is compared as the others")
unittest
{
    Record r;
    r.text = "Id";
    assert(!conditionMatches(text("payload", Check.Contains, "ıd", true), r),
        "the dotless i is I in upper case, but I is i in lower case");
    assert(conditionMatches(text("payload", Check.Contains, "id", true), r));
    r.text = "Sun";
    assert(conditionMatches(text("payload", Check.Contains, "ſun", true), r), "the long s is an s, by case folding");
}

@("ColumnFilter: a substring in any case is found as a text chip of the search finds it")
unittest
{
    import log_core.search_filter : ChipKind, SearchChip, SearchFilter;

    foreach (pair; [["s", "ſ"], ["σ", "ς"], ["i", "İ"], ["k", "\u212A"], ["ошибка", "ОШИБКА"], ["ß", "ẞ"]])
    {
        Record r;
        r.text = pair[1];
        LogMessage!wchar msg;
        make(msg, r);
        const search = SearchFilter.fromChips([SearchChip(pair[0], ChipKind.text, true)]);
        assert(conditionMatches(text("payload", Check.Contains, pair[0], true), r) == search.matches(msg),
            pair[0] ~ " in " ~ pair[1]);
    }
}

@("ColumnFilter: a whole text in any case folds letters as a substring does")
unittest
{
    // the whole text is found as a substring of itself; ﬁ is one letter, the ligature, no fi
    foreach (pair; [["s", "ſ"], ["σ", "ς"], ["i", "İ"], ["k", "\u212A"], ["ß", "ẞ"], ["ж", "Ж"], ["fi", "ﬁ"], ["ﬁ", "FI"]])
    {
        Record r;
        r.tag = pair[1];
        assert(conditionMatches(text("tag", Check.Equals, pair[0], true), r)
            == conditionMatches(text("tag", Check.Contains, pair[0], true), r), pair[0] ~ " is " ~ pair[1]);
    }
    Record r;
    r.tag = "STRASSE";
    assert(!conditionMatches(text("tag", Check.Equals, "straße", true), r), "ß is no SS");
    assert(!conditionMatches(text("tag", Check.Equals, "", true), r), "an empty text is no other");
    r.tag = "ОШИБКА";
    assert(conditionMatches(text("tag", Check.Equals, "ошибка", true), r));
    r.tag = "tag\n";
    assert(!conditionMatches(text("tag", Check.Equals, "tag", true), r), "the whole text, a last line break too");
    r.tag = "abc";
    assert(!conditionMatches(text("tag", Check.Equals, "a.c", true), r), "a plain text, not an expression");
    r.tag = "";
    assert(conditionMatches(text("tag", Check.Equals, "", true), r));
}

@("ColumnFilter: a whole text of any length in any case: a guard, the engine is not called for it")
unittest
{
    import std.array : replicate;

    Record r;
    r.tag = "a".replicate(40_000);
    assert(conditionMatches(text("tag", Check.Equals, "A".replicate(40_000), true), r));
    assert(!conditionMatches(text("tag", Check.Equals, "A".replicate(39_999), true), r));
}

@("ColumnFilter: a substring longer than the engine compiles is found all the same")
unittest
{
    import std.array : replicate;

    Record r;
    r.text = "x" ~ "a".replicate(40_000) ~ "y";
    assert(conditionMatches(text("payload", Check.Contains, "A".replicate(40_000), true), r));
    assert(!conditionMatches(text("payload", Check.Contains, "a".replicate(40_002), false), r));
}

@("ColumnFilter: in any case, beyond the BMP")
unittest
{
    Record r;
    r.text = "word \U00010400 here"; // DESERET CAPITAL LETTER LONG I
    assert(conditionMatches(text("payload", Check.Contains, "\U00010428 HERE", true), r),
        "its small letter, in any case");
    assert(!conditionMatches(text("payload", Check.Contains, "\U00010428", false), r), "the case counts");
}

@("RuleIdGenerator: every id is new and valid; the default one is not")
unittest
{
    RuleIdGenerator ids;
    const a = ids.popId(), b = ids.popId();
    assert(a.isValid() && b.isValid() && a != b);
    assert(!RuleId.init.isValid());
}

@("RuleMatcher: the first matching rule that has a color, of any kind")
unittest
{
    LogMessage!wchar a, b, c;
    make(a, Record("A"));
    make(b, Record("B", 7));
    make(c, Record("C"));
    auto isA = text("tag", Check.Equals, "A");

    auto plainA = rule(RuleKind.Include, isA); // matches first, but without a color
    plainA.id = RuleId(1);
    auto markA = rule(RuleKind.Marker, isA);
    markA.id = RuleId(2);
    markA.color = "#ff0000";
    auto pid7 = rule(RuleKind.Exclude, text("pid", Check.Equals, "7"));
    pid7.id = RuleId(3);
    pid7.color = "#0000ff";
    auto all = rule(RuleKind.Include);
    all.id = RuleId(4);
    all.color = "#00ff00";
    auto invalid = rule(RuleKind.Include, isA);
    invalid.id = RuleId(5);
    invalid.color = "red"; // not #rrggbb: as none

    FilterSet first, second;
    first.rules = [invalid, plainA, markA];
    second.rules = [pid7, all];
    auto matcher = RuleMatcher.compile(testColumns, [first, second]);
    assert(matcher !is null);
    assert(matcher.firstMatch(a) == RuleId(2), "the rules without a color are passed by");
    assert(matcher.firstMatch(b) == RuleId(3), "an exclude rule, across the sets");
    assert(matcher.firstMatch(c) == RuleId(4), "a rule without conditions matches every record");

    markA.colorEnabled = false;
    first.rules = [markA];
    assert(RuleMatcher.compile(testColumns, [first]) is null, "its color switched off");

    second.rules = [pid7];
    matcher = RuleMatcher.compile(testColumns, [first, second]);
    assert(!matcher.firstMatch(c).isValid(), "no rule matches");
}

@("RuleMatcher: disabled rules and sets, rules with an error don't match")
unittest
{
    LogMessage!wchar a;
    make(a, Record("A"));
    FilterRule numbered(uint id, Condition[] conditions...)
    {
        auto r = rule(RuleKind.Marker, conditions);
        r.id = RuleId(id);
        r.color = "#ff0000";
        return r;
    }

    FilterSet set;
    assert(RuleMatcher.compile(testColumns, [set]) is null, "no rules");
    set.rules = [rule(RuleKind.Marker)];
    assert(RuleMatcher.compile(testColumns, [set]) is null, "no rule with a color");

    auto disabled = numbered(1);
    disabled.enabled = false;
    auto withError = numbered(2, text("nope", Check.Equals, "A"));
    set.rules = [disabled, withError];
    assert(RuleMatcher.compile(testColumns, [set]) is null, "no rule can be matched");

    set.rules = [numbered(4)];
    set.enabled = false;
    assert(RuleMatcher.compile(testColumns, [set]) is null, "a disabled set");
    set.enabled = true;
    assert(RuleMatcher.compile(testColumns, [set]).firstMatch(a) == RuleId(4));
}

@("ruleError, conditionErrors: what is wrong is a text for the user, its parameters apart")
unittest
{
    import utils.tr_text : english;

    FilterRule r;
    r.conditions = [Condition("nosuch", Check.Equals, "x")];
    import std.algorithm.searching : canFind;

    const error = ruleError(testColumns, r);
    assert(error.text.canFind("{column}") && !error.text.canFind("nosuch"), "the template, the name apart: " ~ error.text);
    assert(english(error).canFind("nosuch"), english(error));
    assert(conditionErrors(testColumns, r)[0] == error);
}

@("regexCondition: a regular expression compiled by the caller, on a text column")
unittest
{
    import utils.portable_regex : PortableRegex;

    auto digits = TextRegex.of(PortableRegex.parse(`\d+`));
    LogMessage!wchar msg;
    const onTag = regexCondition(testColumns, "tag", digits);
    make(msg, Record("a42"));
    assert(onTag.matches(msg));
    make(msg, Record("٣"));
    assert(onTag.matches(msg), "\\d takes the digits of any script");
    const onPayload = regexCondition(testColumns, "payload", digits);
    make(msg, Record("x", 1, 2, 0, LogLevel.Info, "code 7"));
    assert(onPayload.matches(msg));
}

@("regexCondition: a column that is no text, or that the log hasn't, is an error")
unittest
{
    import std.exception : assertThrown;
    import utils.portable_regex : PortableRegex;

    auto any = TextRegex.of(PortableRegex.parse(`x`));
    assertThrown(regexCondition(testColumns, "pid", any));
    assertThrown(regexCondition(testColumns, "nope", any));
}

@("regexSetCondition: any of several expressions on a text column, in one pass")
unittest
{
    import std.exception : assertThrown;
    import utils.portable_regex : PortableRegex;

    auto set = RegexSet([TextRegex.of(PortableRegex.parse(`^a\d`)), TextRegex.of(PortableRegex.parse(`z$`))]);
    const onTag = regexSetCondition(testColumns, "tag", set);
    LogMessage!wchar msg;
    make(msg, Record("a1x"));
    assert(onTag.matches(msg));
    make(msg, Record("xyz"));
    assert(onTag.matches(msg));
    make(msg, Record("b1y"));
    assert(!onTag.matches(msg));
    assertThrown(regexSetCondition(testColumns, "pid", set));
}

@("compileCondition: a condition on a column told by another log isn't taken for the one of the same id")
unittest
{
    import std.algorithm.searching : canFind;

    ColumnInfo column = ColumnInfo("c2", "C2", ColumnKind.Text, 0);
    column.lineStart = "{time}[{}";
    Condition condition = Condition("c2", Check.Equals, "main");
    FilterRule rule;
    string errorWith(string lineStart)
    {
        condition.lineStart = lineStart;
        rule.conditions = [condition];
        return english(ruleError([column], rule));
    }

    assert(errorWith("{time}[{}") == "");
    assert(errorWith("") == "", "made for no lines in particular: by the id");
    const other = errorWith("{time}{}");
    assert(other.canFind("C2"), other);
    column.lineStart = "";
    assert(errorWith("{time}[{}").length, "a format of its own c2");
}

@("ColumnFilter: needs the payload if a rule reads it")
unittest
{
    assert(!compileRules(rule(RuleKind.Exclude, text("tag", Check.Equals, "A"), number("level", Check.Range, 0, 3)))
            .needsPayload);
    assert(compileRules(rule(RuleKind.Exclude, text("tag", Check.Equals, "A")),
            rule(RuleKind.Exclude, text("tag", Check.Equals, "B"), text("payload", Check.Contains, "x"))).needsPayload);
    assert(compileRules(rule(RuleKind.Include, text("payload", Check.Contains, "x"))).needsPayload);
}
