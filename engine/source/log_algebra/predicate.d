//! The predicates of the record sets: what `where` keeps. A Predicate is a description made
//! by a script, checked when made: a tree of and, or, not over conditions on columns (equals,
//! contains, a range: values as a model writes them) and regular expressions of the portable
//! dialect (the one dialect of the engine: a condition takes no regular expression), or the rules of a tab
//! (PredicateKind.rules: tab(id).filter() of a program), compiled as the window's filter, in its dialect, to keep
//! the records the tab shows: the one exception to the dialect. The columns are known only with a log: compile resolves the description against them into a
//! CompiledPredicate, the filter a scan calls on every record from many threads.
module log_algebra.predicate;

import log_core.condition_values : ModelCondition, ModelValue;
import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;
import log_core.rule_filter : Check, ColumnCondition, FilterSet;
import std.typecons : Nullable, Rebindable;
import utils.portable_regex : PortableRegex;

//! What a node of a predicate is
enum PredicateKind
{
    condition, //!< a check of a column: equals, contains, range
    regex, //!< a regular expression of the portable dialect found in a text column
    and, //!< all the children
    or, //!< any of the children
    not, //!< not its child
    rules, //!< the filter of a tab of the window: its rules as the window applies them (log_core/rule_filter.ColumnFilter)
}

//! @brief A predicate as a script describes it; immutable once made
struct Predicate
{
    PredicateKind kind;
    ModelCondition leaf; //!< condition: the check (Equals, Contains or Range); regex: its column
    PortableRegex regex; //!< regex
    immutable(Predicate)[] children; //!< and, or, not
    immutable(FilterSet)[] sets; //!< rules: the filter sets of the tab
    string origin; //!< rules: where they are from, as an error names it ("tab 7")

    //! @returns the check `check` (Equals or Contains) of the column `column` against `value`; Contains of no
    //! column (null): in the text of the record, as a regular expression of none
    //! @throws CoreException (badArgument) for another check: a regular expression goes by `regex`
    static Predicate condition(string column, Check check, ModelValue value, bool ignoreCase = false)
    {
        import log_algebra.core_error : badArgument;

        if (check != Check.Equals && check != Check.Contains)
            throw badArgument("predicate", "a condition checks equals or contains",
                check == Check.Regex ? "give a regular expression of the portable dialect instead" : "give a range instead");
        Predicate p;
        p.kind = PredicateKind.condition;
        p.leaf = ModelCondition(column, check, ignoreCase, value);
        return p;
    }

    //! @returns the check that the column `column` is from `min` to `max`, both included; a bound open
    //!   (ModelValue.open: ge, le of a program) is none, the least or the most value
    static Predicate range(string column, ModelValue min, ModelValue max)
    {
        Predicate p;
        p.kind = PredicateKind.condition;
        p.leaf = ModelCondition(column, Check.Range, min: min, max: max);
        return p;
    }

    //! @returns the check that `re` is found in the text column `column`; none (null): in the text of the record
    static Predicate matching(string column, PortableRegex re)
    {
        Predicate p;
        p.kind = PredicateKind.regex;
        p.leaf.column = column;
        p.regex = re;
        return p;
    }

    //! @returns the predicate of all of `all`; of none: every record
    static Predicate allOf(const(Predicate)[] all...)
    {
        return Predicate(PredicateKind.and, children: all.idup);
    }

    //! @returns the predicate of any of `any`; of none: no record
    static Predicate anyOf(const(Predicate)[] any...)
    {
        return Predicate(PredicateKind.or, children: any.idup);
    }

    //! @returns the predicate of the records `p` doesn't match
    static Predicate not(const Predicate p)
    {
        return Predicate(PredicateKind.not, children: [p]);
    }

    //! @returns the filter of a tab of the window with the filter sets `sets`: the records any working include rule
    //!   matches (every record if none) and no working exclude rule does, a rule working if it and its set are
    //!   switched on; markers don't filter. Its regular expressions are of the window's dialect, not the portable
    //!   one: the records are those the tab shows
    static Predicate rules(const(FilterSet)[] sets, string origin = "the tab")
    {
        return Predicate(PredicateKind.rules, sets: frozen(sets), origin: origin);
    }
}

//! @returns `p` resolved against the columns `columns` of a log
//! @throws CoreException (badArgument, of the operation `where`) for a column the log hasn't
//!   (its columns in the hint), a check the column doesn't take, a value it can't read
CompiledPredicate compile(const Predicate p, const(ColumnInfo)[] columns, string where = "where")
{
    return new CompiledPredicate(compileNode(p, columns, where));
}

// A node of a predicate resolved against the columns of a log
private struct Node
{
    PredicateKind kind;
    ColumnCondition condition; // condition, regex (an `or` of regexes on one column: one, joined)
    Node[] children; // and, or, not; of `and` the cheapest first
    int cost;
    Rebindable!(immutable LogFilter!wchar) rules; // rules: the window's filter; null: every record

    bool matches(scope ref const(LogMessage!wchar) item) const
    {
        final switch (kind)
        {
        case PredicateKind.condition:
        case PredicateKind.regex:
            return condition.matches(item);
        case PredicateKind.and:
            foreach (ref child; children)
                if (!child.matches(item))
                    return false;
            return true;
        case PredicateKind.or:
            foreach (ref child; children)
                if (child.matches(item))
                    return true;
            return false;
        case PredicateKind.not:
            return !children[0].matches(item);
        case PredicateKind.rules:
            return rules is null || rules.matches(item);
        }
    }

    // Whether `matches` may read the payload of a record: some condition of the tree does
    bool needsPayload() const pure nothrow @nogc
    {
        final switch (kind)
        {
        case PredicateKind.condition:
        case PredicateKind.regex:
            return condition.needsPayload;
        case PredicateKind.and:
        case PredicateKind.or:
        case PredicateKind.not:
            foreach (ref child; children)
                if (child.needsPayload)
                    return true;
            return false;
        case PredicateKind.rules:
            return rules !is null && rules.needsPayload;
        }
    }

    // A copy apart from it: its children are copied too
    Node copy() const pure
    {
        Node c = Node(kind, condition, null, cost, rules);
        foreach (ref child; children)
            c.children ~= child.copy();
        return c;
    }
}

private Node compileNode(const Predicate p, const(ColumnInfo)[] columns, string where)
{
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;

    import log_algebra.core_error : badArgument;

    final switch (p.kind)
    {
    case PredicateKind.condition:
        // The makers check it, a predicate made by hand is checked here: one dialect of regexes
        if (p.leaf.check == Check.Regex)
            throw badArgument(where, "a condition checks equals, contains or a range",
                "give a regular expression of the portable dialect instead");
        return leaf(p.kind, resolved(p, columns, where));
    case PredicateKind.regex:
        return leaf(p.kind, resolved(p, columns, where));
    case PredicateKind.and:
        Node node = Node(PredicateKind.and);
        foreach (ref child; p.children)
            node.children ~= compileNode(child, columns, where);
        // All of them must match: the cheap ones first spare the others
        node.children.sort!((a, b) => a.cost < b.cost, SwapStrategy.stable);
        node.cost = maxCost(node.children);
        return node;
    case PredicateKind.or:
        return anyNode(p.children, columns, where);
    case PredicateKind.not:
        if (p.children.length != 1)
            throw badArgument(where, "not takes one predicate");
        Node node = Node(PredicateKind.not, children: [compileNode(p.children[0], columns, where)]);
        node.cost = node.children[0].cost;
        return node;
    case PredicateKind.rules:
        return rulesNode(p.sets, p.origin, columns, where);
    }
}

// A copy of `sets` that shares nothing with them
private immutable(FilterSet)[] frozen(const(FilterSet)[] sets) pure
{
    FilterSet[] copy;
    foreach (ref set; sets)
        copy ~= set.dup;
    return cast(immutable) copy;
}

// The filter of a tab over a log of `columns`: as the window's, the rules that work taken; a filtering rule switched
// on that the log can't take (a column it hasn't, or another one of the same id in a text log of other lines; of the tab's own log or another) is refused, not left out: the filter would
// be wider than the user wrote it
private Node rulesNode(const(FilterSet)[] sets, string origin, const(ColumnInfo)[] columns, string where)
{
    import log_algebra.core_error : badArgument;
    import log_core.rule_filter : ColumnFilter, RuleKind, ruleError;
    import utils.tr_text : english;

    foreach (ref set; sets)
        if (set.enabled)
            foreach (ref rule; set.rules)
                if (rule.enabled && rule.kind != RuleKind.Marker && rule.conditions.length) // a marker filters nothing
                {
                    const error = ruleError(columns, rule);
                    if (!error.empty)
                        throw badArgument(where, `rule "` ~ rule.name ~ `" of ` ~ origin ~ ` can't filter this log: `
                            ~ english(error), "filter a log with the columns of the tab's; on the tab's own log the rule was "
                            ~ "written for another log: the user may switch it off in the tab; or write the condition "
                            ~ "with col()");
                }
    const filter = ColumnFilter.compile(columns, sets);
    enum int regexCost = 5; // as a regular expression on the text of a record (ColumnCondition.cost)
    Node node = Node(PredicateKind.rules, cost: regexCost);
    if (filter !is null)
        node.rules = filter.idup;
    return node;
}

// An `or`: the regular expressions of one column tried as one (utils/text_regex.RegexSet)
private Node anyNode(const(Predicate)[] children, const(ColumnInfo)[] columns, string where)
{
    import log_core.rule_filter : regexSetCondition;
    import std.algorithm.mutation : SwapStrategy;
    import std.algorithm.sorting : sort;
    import utils.text_regex : RegexSet, TextRegex;

    Node node = Node(PredicateKind.or);
    // The column each regular expression is tried on, resolved: one of no column and one that
    // names the column of the text are of one. null: no regular expression
    auto on = new string[children.length];
    foreach (i, ref child; children)
        if (child.kind == PredicateKind.regex)
            on[i] = textColumn(child.leaf.column, columns, where);
    bool[string] joined;
    foreach (i, column; on)
    {
        if (column is null || column in joined)
            continue;
        TextRegex[] regexes;
        foreach (j; i .. children.length)
            if (on[j] == column)
                regexes ~= TextRegex.of(children[j].regex);
        if (regexes.length < 2)
            continue;
        joined[column] = true;
        node.children ~= leaf(PredicateKind.regex, translated(where,
            () => regexSetCondition(columns, column, RegexSet(regexes))));
    }
    foreach (i, ref child; children)
        if (on[i] is null || on[i] !in joined)
            node.children ~= compileNode(child, columns, where);
    // Any of them may match: the cheap ones first may spare the others
    node.children.sort!((a, b) => a.cost < b.cost, SwapStrategy.stable);
    node.cost = maxCost(node.children);
    return node;
}

private Node leaf(PredicateKind kind, ColumnCondition condition)
{
    return Node(kind, condition, null, condition.cost);
}

private int maxCost(const(Node)[] nodes) pure nothrow @nogc
{
    int cost = 0;
    foreach (ref node; nodes)
        if (node.cost > cost)
            cost = node.cost;
    return cost;
}

// The condition of a leaf, resolved
private ColumnCondition resolved(const Predicate p, const(ColumnInfo)[] columns, string where)
{
    import log_core.condition_values : modelCondition;
    import log_core.rule_filter : compileCondition, regexCondition;
    import utils.text_regex : TextRegex;

    if (p.kind == PredicateKind.regex)
    {
        const column = textColumn(p.leaf.column, columns, where);
        return translated(where, () => regexCondition(columns, column, TextRegex.of(p.regex)));
    }
    ModelCondition leaf = p.leaf;
    if (leaf.column.length == 0 && leaf.check == Check.Contains)
        leaf.column = textColumn(null, columns, where); // text("as it is"): in the text of the record
    knownColumn(leaf.column, columns, where);
    return translated(where, () {
        const condition = modelCondition(columns, leaf);
        return compileCondition(columns, condition);
    });
}

// The column a regular expression or a text of the column `id` is looked for in: of none, the text of the record
private string textColumn(string id, const(ColumnInfo)[] columns, string where)
{
    import log_algebra.core_error : badArgument;
    import log_core.column_lookup : columnIdsText, firstPayloadColumn;

    if (id.length)
    {
        knownColumn(id, columns, where);
        return id;
    }
    const at = firstPayloadColumn(columns);
    if (at >= 0)
        return columns[at].id;
    throw badArgument(where, "the log has no column of the text of a record",
        "name a column: " ~ columnIdsText(columns));
}

//! @throws CoreException (badArgument) if the log has no column `id`, naming those it has
private void knownColumn(string id, const(ColumnInfo)[] columns, string where)
{
    import log_algebra.core_error : badArgument;
    import log_core.column_lookup : columnIdsText, columnIndex;

    if (columnIndex(columns, id) < 0)
        throw badArgument(where, "the log has no column " ~ id, "its columns: " ~ columnIdsText(columns));
}

// What `make` gives; the errors of a condition the log can't take as wrong arguments
private ColumnCondition translated(string where, scope ColumnCondition delegate() make)
{
    import log_algebra.core_error : coreErrorOf, CoreErrorKind, CoreException;
    import log_core.condition_values : ConditionValueError;
    import utils.tr_text : TrTextException;

    try
        return make();
    catch (ConditionValueError e)
        throw new CoreException(coreErrorOf(e, where));
    catch (TrTextException e) // a condition the log's columns can't take
        throw new CoreException(coreErrorOf(e, where, CoreErrorKind.badArgument));
}

//! @brief A predicate resolved against the columns of a log: a filter of records. Checking
//! only reads it, from many threads at once
final class CompiledPredicate : LogFilter!wchar
{
    private Node _root;
    private bool _needsPayload; // a condition of the tree reads it

    private this(Node root) pure
    {
        _root = root;
        _needsPayload = root.needsPayload;
    }

    override bool matches(scope ref const(LogMessage!wchar) item) const
    {
        return _root.matches(item);
    }

    override Nullable!uint matchIndex(scope ref const(LogMessage!wchar) item) const
    {
        return matches(item) ? Nullable!uint(0) : Nullable!uint.init;
    }

    override bool needsPayload() const pure nothrow @nogc => _needsPayload;

    override immutable(LogFilter!wchar) idup() const pure
    {
        return cast(immutable) dup();
    }

    override LogFilter!wchar dup() const pure
    {
        return new CompiledPredicate(_root.copy());
    }
}

version (unittest)
{
    import domain.index.record_store : Records;
    import domain.index.test_store : storeOf, TestSource;
    import formats.logcat : LogcatFormat;
    import log_algebra.core_error : CoreErrorKind, CoreException;

    // Records of logcat: level, tag and text of each
    private immutable string testLog = "11-03 14:22:01.120  1234  1250 I Net: connected id=42\n"
        ~ "11-03 14:22:01.121  1234  1250 W Net: retry 3 of 5\n"
        ~ "11-03 14:22:01.122  1234  1251 E Disk: failed id=٣\n"
        ~ "11-03 14:22:01.123  1234  1251 D Disk: flushed\n";

    private struct TestRecords
    {
        Records records;
        const(ColumnInfo)[] columns;

        static TestRecords make()
        {
            auto store = storeOf(new TestSource(testLog), new LogcatFormat(LogcatFormat.Variant.Threadtime));
            return TestRecords(store.records, store.records.columns);
        }

        // The numbers of the records `p` matches
        size_t[] matched(const Predicate p)
        {
            const filter = compile(p, columns);
            size_t[] found;
            LogMessage!wchar msg;
            foreach (i; 0 .. records.length)
                if (records.decode(i, msg) && filter.matches(msg))
                    found ~= i;
            return found;
        }
    }

    private ModelValue text(string value)
    {
        return ModelValue(value);
    }

    private PortableRegex re(string pattern, string flags = "")
    {
        return PortableRegex.parse(pattern, flags);
    }

    private CoreErrorKind errorOf(lazy void action, out string hint)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        hint = e.error.hint;
        return e.error.kind;
    }
}

@("compile: conditions on columns, values as a model writes them")
unittest
{
    auto t = TestRecords.make();
    assert(t.matched(Predicate.condition("tag", Check.Equals, text("net"), true)) == [0, 1]);
    assert(t.matched(Predicate.condition("payload", Check.Contains, text("id="))) == [0, 2]);
    assert(t.matched(Predicate.range("level", text("error"), text("warn"))) == [1, 2], "levels by name");
}

@("compile: a regular expression of the portable dialect")
unittest
{
    auto t = TestRecords.make();
    assert(t.matched(Predicate.matching("payload", re(`id=\d`))) == [0, 2], "\\d takes the digits of any script");
    assert(t.matched(Predicate.matching("tag", re(`^d`, "i"))) == [2, 3]);
}

@("compile: and, or, not; and of none every record, or of none no record")
unittest
{
    auto t = TestRecords.make();
    const net = Predicate.condition("tag", Check.Equals, text("Net"));
    const failed = Predicate.matching("payload", re(`fail`));
    assert(t.matched(Predicate.anyOf(net, failed)) == [0, 1, 2]);
    assert(t.matched(Predicate.allOf(net, Predicate.matching("payload", re(`retry`)))) == [1]);
    assert(t.matched(Predicate.not(net)) == [2, 3]);
    assert(t.matched(Predicate.allOf()) == [0, 1, 2, 3]);
    assert(t.matched(Predicate.anyOf()) == null);
    assert(t.matched(Predicate.anyOf(Predicate.matching("payload", re(`retry`)), Predicate.matching("payload",
        re(`flushed`)), net)) == [0, 1, 3], "regexes of one column joined, the rest beside them");
    const joined = compile(Predicate.anyOf(Predicate.matching("payload", re(`retry`)), Predicate.matching("payload",
        re(`flushed`)), net), t.columns);
    assert(joined._root.children.length == 2, "one node of the regexes, one of the tag");
}

@("compile: a regular expression of no column is of the text of the record, joined in an or too")
unittest
{
    import std.algorithm.iteration : filter;
    import std.array : array;
    import log_core.log_format : ColumnKind;

    auto t = TestRecords.make();
    assert(t.matched(Predicate.matching(null, re(`retry`))) == [1]);
    const either = Predicate.anyOf(Predicate.matching(null, re(`retry`)), Predicate.matching("payload",
        re(`flushed`)));
    assert(t.matched(either) == [1, 3]);
    assert(compile(either, t.columns)._root.children.length == 1, "one node of the two: they are of one column");
    string hint;
    const textless = t.columns.filter!(c => c.kind != ColumnKind.Payload).array;
    assert(errorOf(compile(Predicate.matching(null, re(`x`)), textless), hint) == CoreErrorKind.badArgument,
        "a log without a column of the text");
}

@("Predicate.condition: a regular expression in a condition is refused: it goes by the dialect")
unittest
{
    string hint;
    assert(errorOf(Predicate.condition("tag", Check.Regex, text("x")), hint) == CoreErrorKind.badArgument);
    assert(errorOf(Predicate.condition("tag", Check.Range, text("x")), hint) == CoreErrorKind.badArgument);
}

@("compile: a column the log hasn't, or a value it can't read, is a wrong argument")
unittest
{
    import std.algorithm.searching : canFind;

    auto t = TestRecords.make();
    string hint;
    assert(errorOf(compile(Predicate.condition("nope", Check.Equals, text("x")), t.columns), hint)
        == CoreErrorKind.badArgument);
    assert(hint.canFind("tag") && hint.canFind("payload"), hint);
    assert(errorOf(compile(Predicate.range("level", text("loud"), text("warn")), t.columns), hint)
        == CoreErrorKind.badArgument);
    assert(errorOf(compile(Predicate.matching("pid", re(`1`)), t.columns), hint) == CoreErrorKind.badArgument,
        "a regular expression on a number");
    assert(errorOf(compile(Predicate.anyOf(Predicate.not(Predicate.matching("nope", re(`x`)))), t.columns), hint)
        == CoreErrorKind.badArgument, "deep in the tree too");
}

@("compile: a predicate made by hand past its makers is checked again")
unittest
{
    auto t = TestRecords.make();
    string hint;
    const regexInCondition = Predicate(PredicateKind.condition, ModelCondition("tag", Check.Regex, false, text("a+")));
    assert(errorOf(compile(regexInCondition, t.columns), hint) == CoreErrorKind.badArgument);
    assert(errorOf(compile(Predicate(PredicateKind.not), t.columns), hint) == CoreErrorKind.badArgument,
        "not of nothing");
}

@("compile: the cheap checks first, in and and in or alike")
unittest
{
    auto t = TestRecords.make();
    const regex = Predicate.matching("payload", re(`retry`));
    const level = Predicate.range("level", text("warn"), text("warn"));
    foreach (node; [compile(Predicate.allOf(regex, level), t.columns)._root,
            compile(Predicate.anyOf(regex, level), t.columns)._root])
        assert(node.children[0].kind == PredicateKind.condition && node.children[1].kind == PredicateKind.regex,
            "the level before the regex");
}

@("compile: the rules of a tab filter as the window's filter does: any include, all if none, no exclude; markers and rules switched off don't")
unittest
{
    import log_core.rule_filter : ColumnFilter, Condition, FilterRule, FilterSet, RuleKind;

    auto t = TestRecords.make();
    auto include = FilterRule("net", RuleKind.Include, true, "", [Condition("tag", Check.Equals, "Net")]);
    auto disk = FilterRule("disk", RuleKind.Include, true, "", [Condition("tag", Check.Equals, "Disk")]);
    auto retry = FilterRule("retry", RuleKind.Exclude, true, "", [Condition("payload", Check.Contains, "retry")]);
    auto marker = FilterRule("mark", RuleKind.Marker, true, "", [Condition("tag", Check.Equals, "Disk")]);
    auto off = disk;
    off.enabled = false;

    const sets = [FilterSet("a", "", true, [include, retry, marker, off]), FilterSet("b", "", false, [disk])];
    assert(t.matched(Predicate.rules(sets)) == [0], "Net and not retry; the marker, the rule and the set off don't");
    const window = ColumnFilter.compile(t.columns, sets);
    LogMessage!wchar msg;
    foreach (i; 0 .. t.records.length)
        if (t.records.decode(i, msg))
            assert(window.matches(msg) == (i == 0), "the same as the window");
    assert(t.matched(Predicate.rules([FilterSet("x", "", true, [retry])])) == [0, 2, 3], "exclude only: all but those");
    assert(t.matched(Predicate.rules(null)) == [0, 1, 2, 3], "no rules: every record");
    assert(t.matched(Predicate.allOf(Predicate.rules(sets), Predicate.matching("payload", re(`id`)))) == [0],
        "narrowed further");
}

@("compile: the rules of a tab take the window's regular expressions, lookbehind too")
unittest
{
    import log_core.rule_filter : Condition, FilterRule, FilterSet, RuleKind;

    auto t = TestRecords.make();
    auto rule = FilterRule("ids", RuleKind.Include, true, "", [Condition("payload", Check.Regex, `(?<=id=)\d`)]);
    assert(t.matched(Predicate.rules([FilterSet("a", "", true, [rule])])) == [0, 2]);
}

@("compile: a rule of a tab the log can't take is a wrong argument naming it")
unittest
{
    import log_core.rule_filter : Condition, FilterRule, FilterSet, RuleKind;
    import std.algorithm.searching : canFind;
    import std.exception : collectException;

    auto t = TestRecords.make();
    auto rule = FilterRule("ecu", RuleKind.Include, true, "", [Condition("app", Check.Equals, "ECU")]);
    auto e = collectException!CoreException(compile(Predicate.rules([FilterSet("a", "", true, [rule])]), t.columns));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.message.canFind(`rule "ecu"`), e.msg);
    auto off = rule;
    off.enabled = false;
    assert(t.matched(Predicate.rules([FilterSet("a", "", true, [off])])) == [0, 1, 2, 3], "one switched off: not asked");
    auto marker = rule;
    marker.kind = RuleKind.Marker;
    assert(t.matched(Predicate.rules([FilterSet("a", "", true, [marker])])) == [0, 1, 2, 3],
        "a marker filters nothing: not asked either");
}

@("CompiledPredicate: needs the payload if a condition of it, however deep, reads it")
unittest
{
    import log_core.rule_filter : Condition, FilterRule, FilterSet, RuleKind;

    auto t = TestRecords.make();
    bool needs(const Predicate p) => compile(p, t.columns).needsPayload;

    const tag = Predicate.condition("tag", Check.Equals, text("Net"));
    const tagRegex = Predicate.matching("tag", re(`^N`));
    const level = Predicate.range("level", text("error"), text("warn"));
    const inText = Predicate.condition("payload", Check.Contains, text("id="));
    foreach (p; [tag, tagRegex, level, Predicate.not(tag), Predicate.allOf(tag, level), Predicate.anyOf(tagRegex,
            Predicate.matching("tag", re(`k$`)), level), Predicate.allOf(), Predicate.anyOf()])
        assert(!needs(p));
    foreach (p; [inText, Predicate.condition(null, Check.Contains, text("id=")), Predicate.matching(null, re(`id`)),
            Predicate.matching("payload", re(`id`)), Predicate.not(inText), Predicate.allOf(tag, inText),
            Predicate.anyOf(level, Predicate.not(Predicate.allOf(tag, inText))),
            Predicate.anyOf(Predicate.matching(null, re(`a`)), Predicate.matching(null, re(`b`)))])
        assert(needs(p));

    Predicate rules(string column, string value)
    {
        auto rule = FilterRule("r", RuleKind.Exclude, true, "", [Condition(column, Check.Equals, value)]);
        return Predicate.rules([FilterSet("a", "", true, [rule])]);
    }

    assert(!needs(rules("tag", "Net")) && needs(rules("payload", "x")));
    assert(!needs(Predicate.rules(null)), "a tab of no rules reads nothing");
    assert(!compile(tag, t.columns).dup.needsPayload && compile(inText, t.columns).dup.needsPayload);
}
