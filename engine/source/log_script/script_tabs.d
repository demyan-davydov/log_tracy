//! The tabs of the user in a program: tab(id) is the tab of the log `id` (the id list_tabs gives it). filter() is the
//! filter of its rules as a predicate (log_algebra/predicate, PredicateKind.rules: the records the tab shows);
//! selected() and anchored() the records the user selected and anchored there as pairs [from, to), a limited number
//! of them (hasMore: there are more), read once a run (a snapshot: what the user changes after does not show in that
//! run); active() is the record of the row picked last. It and filter() are read anew at each call, so active() may
//! be of a selection later than the snapshot. selectedIndexes, anchorIndexes, activeIndex and {first, end} objects
//! until 2026-12-20: the names of the window, and a shape no other range had (docs/stories/top-messages-pages.md). Numbers only: the log is not taken; its records are
//! openLogById(id).recordsAt(intervals) (script_logs). The host reads the tabs (TabHost); log_script knows no MCP.
module log_script.script_tabs;

import domain.document_id : DocumentId;
import log_core.rule_filter : FilterSet;
import log_script.script_api : guarded, JsPredicate, ScriptRun;
import quickjs_ng;
import utils.interval_set : Interval;

//! The records selected or anchored in a tab, as TabHost gives them: so many intervals at most
struct TabPart
{
    const(Interval)[] intervals; //!< ascending, neither overlapping nor adjacent
    bool hasMore; //!< records after them are selected (anchored) too: not given
    size_t count; //!< of the records selected (anchored), those not given too (rows of the window not walked each one)
}

//! The tabs of the user, as the host reads them; the log of a tab is not taken. Called on the thread of the script;
//! each may throw a CoreException: badArgument for tabs not shared, or no tab of the log `tab`
interface TabHost
{
    //! @returns the filter sets the tab of the log `tab` is filtered by, one of its quick filters too; those switched off
    //!   and the markers, which filter nothing, are among them
    const(FilterSet)[] rules(DocumentId tab);

    //! @returns the records selected in the tab of the log `tab`
    TabPart selection(DocumentId tab);

    //! @returns the records anchored in the tab of the log `tab`
    TabPart anchors(DocumentId tab);

    //! @returns true with the record of the current row of the tab of the log `tab` (the one the user picked last)
    bool current(DocumentId tab, out size_t record);
}

//! A tab of a program: tab(id)
package struct JsTab
{
    DocumentId log;
}

package Value tabFunction(Context context, Value, scope Value[] args)
{
    import log_algebra.core_error : badArgument;
    import log_script.script_logs : logOf;

    return guarded(context, "tab", (ref ScriptRun run) {
        enum usage = "tab(7): the tab of the log 7, as list_tabs gives it";
        if (run.host.tabs is null)
            throw badArgument("tab", "this run reads no tabs of the user", usage);
        if (args.length != 1)
            throw badArgument("tab", "it takes the id of the log of one tab", usage);
        return run.classes.tab.wrap(context, JsTab(logOf(args[0], "tab", usage)));
    });
}

package Value tabFilterMethod(Context context, ref JsTab self, scope Value[] args)
{
    import log_algebra.predicate : Predicate;
    import log_script.script_api : predicate;

    return guarded(context, "filter", (ref ScriptRun run) {
        noArguments(args, "filter");
        return predicate(context, run, JsPredicate(Predicate.rules(run.host.tabs.rules(self.log), "tab " ~ self.log.toString),
            nodes: 1, depth: 1), "filter"); // the rules: one node
    });
}

// The intervals of the records selected in a tab, pairs [from, to): an array with `hasMore` (more are selected than
// it gives) and `count` (the records selected). Read once a run
package Value tabSelectedMethod(Context context, ref JsTab self, scope Value[] args)
{
    return guarded(context, "selected", (ref ScriptRun run) {
        noArguments(args, "selected");
        if (auto known = self.log in run.tabSelections)
            return intervalsValue(context, *known);
        const part = run.host.tabs.selection(self.log);
        run.tabSelections[self.log] = part;
        return intervalsValue(context, part);
    });
}

// The intervals of the records anchored in a tab, as selected gives those selected. Read once a run
package Value tabAnchoredMethod(Context context, ref JsTab self, scope Value[] args)
{
    return guarded(context, "anchored", (ref ScriptRun run) {
        noArguments(args, "anchored");
        if (auto known = self.log in run.tabAnchors)
            return intervalsValue(context, *known);
        const part = run.host.tabs.anchors(self.log);
        run.tabAnchors[self.log] = part;
        return intervalsValue(context, part);
    });
}

// The record of the row the user picked last in the tab (its tables follow one another's), null if none
package Value tabActiveMethod(Context context, ref JsTab self, scope Value[] args)
{
    return guarded(context, "active", (ref ScriptRun run) {
        noArguments(args, "active");
        size_t record;
        return run.host.tabs.current(self.log, record) ? context.make(cast(double) record) : context.make(null);
    });
}

package Value tabToJsonMethod(Context context, ref JsTab self, scope Value[] args)
{
    import log_algebra.core_error : badArgument;

    return guarded(context, "toJSON", (ref ScriptRun run) {
        throw badArgument("toJSON", "a tab is not written out as JSON", "return its numbers: tab(7).selected()");
        return Value.init;
    });
}

// `part` as a program gets it: an array of pairs [from, to), with hasMore and count
private Value intervalsValue(ref Context context, const TabPart part)
{
    auto all = context.newArray();
    foreach (i, interval; part.intervals)
    {
        auto item = context.newArray();
        item[0] = context.make(cast(double) interval.first);
        item[1] = context.make(cast(double) interval.last + 1);
        all[i] = item;
    }
    all["hasMore"] = context.make(cast(bool) part.hasMore); // not const: make takes a bool
    all["count"] = context.make(cast(double) part.count);
    return all;
}

private void noArguments(scope Value[] args, string op)
{
    import log_algebra.core_error : badArgument;

    if (args.length)
        throw badArgument(op, "it takes no arguments", "tab(7)." ~ op ~ "()");
}

version (unittest)
{
    import log_script.script_run : errorOf, numberOf, recordsOf, runScript, ScriptErrorKind, ScriptOutcome, testHost,
        testStores;

    // The tabs of a test: the tab of log 1 alone, its rules and records as given
    private final class TestTabs : TabHost
    {
        const(FilterSet)[] sets;
        TabPart selected, anchored;
        long current_ = -1; // the record of the current row; -1: none
        size_t read; // the calls that read the selection or the anchors

        const(FilterSet)[] rules(DocumentId tab)
        {
            check(tab);
            return sets;
        }

        TabPart selection(DocumentId tab)
        {
            check(tab);
            ++read;
            return selected;
        }

        TabPart anchors(DocumentId tab)
        {
            check(tab);
            ++read;
            return anchored;
        }

        bool current(DocumentId tab, out size_t record)
        {
            check(tab);
            record = current_ >= 0 ? current_ : 0;
            return current_ >= 0;
        }

        private static void check(DocumentId tab)
        {
            import log_algebra.core_error : badArgument;

            if (tab != DocumentId(1))
                throw badArgument("tab", "no tab of the user has log " ~ tab.toString);
        }
    }

    // `code` run over the test logs with the tabs `tabs` (null: a host that reads none)
    private ScriptOutcome runTabs(string code, TestTabs tabs)
    {
        import core.time : seconds;
        import log_algebra.evaluation : TestEvaluation;
        import log_script.script_stop : ScriptStop;

        auto t = TestEvaluation(testStores());
        auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
        host.tabs = tabs;
        return runScript(code, host);
    }
}

@("tab: filter() keeps the records the tab shows, as where() of its rules, a rule the log can't take refused naming the tab")
unittest
{
    import log_core.rule_filter : Check, Condition, FilterRule, RuleKind;
    import std.algorithm.searching : canFind;

    auto tabs = new TestTabs;
    tabs.sets = [FilterSet("mine", "", true, [FilterRule("net", RuleKind.Include, true, "",
        [Condition("tag", Check.Equals, "Net")])])];
    const asWindow = runTabs(`return openLogById(1).records().where(tab(1).filter());`, tabs);
    const byHand = runTabs(`return openLogById(1).records().where(col("tag").eq("Net"));`, tabs);
    assert(recordsOf(asWindow).length && recordsOf(asWindow) == recordsOf(byHand), asWindow.error.message);

    tabs.sets = [FilterSet("mine", "", true, [FilterRule("by unit", RuleKind.Include, true, "",
        [Condition("ecu", Check.Equals, "ECU1")])])]; // a column of DLT: the test log has none
    const refused = errorOf(runTabs(`return openLogById(1).records().where(tab(1).filter());`, tabs));
    assert(refused.kind == ScriptErrorKind.badArgument && refused.where == "where"
        && refused.message.canFind(`"by unit"`) && refused.message.canFind("tab 1") && refused.hint.canFind("switch it off in the tab"),
        refused.message ~ " / " ~ refused.hint);
}

@("tab: selected() and anchored() give the intervals as pairs [from, to) with hasMore and count, read once a run")
unittest
{
    auto tabs = new TestTabs;
    tabs.selected = TabPart([Interval(0, 0), Interval(2, 3)], true, 40);
    tabs.anchored = TabPart([Interval(1, 1)], false, 1);
    const selected = runTabs(`const s = tab(1).selected(); return JSON.stringify([s.length, s[0][0], `
            ~ `s[0][1], s[1][0], s[1][1], s.hasMore, s.count]);`, tabs);
    assert(selected.ok && selected.result.text == "[2,0,1,2,4,true,40]",
        selected.ok ? selected.result.text : selected.error.message);
    const anchored = runTabs(`const a = tab(1).anchored(); return JSON.stringify([a, a.hasMore, a.count]);`, tabs);
    assert(anchored.ok && anchored.result.text == `[[[1,2]],false,1]`,
        anchored.ok ? anchored.result.text : anchored.error.message);

    tabs.read = 0;
    const twice = runTabs(`const a = tab(1).selected(); const b = tab(1).selected(); `
            ~ `tab(1).anchored(); tab(1).anchored(); return a.length + b.length;`, tabs);
    assert(twice.ok && numberOf(twice) == 4 && tabs.read == 2, "a snapshot: each read once a run");
    tabs.read = 0;
    runTabs(`return tab(1).selected().length;`, tabs);
    assert(tabs.read == 1, "another run reads it anew");

    tabs.selected = TabPart.init;
    const none = runTabs(`const s = tab(1).selected(); return JSON.stringify([s.length, s.hasMore, s.count]);`,
        tabs);
    assert(none.ok && none.result.text == "[0,false,0]", none.ok ? none.result.text : none.error.message);
    assert(errorOf(runTabs(`tab(1).selected(3); return 1;`, tabs)).kind == ScriptErrorKind.badArgument,
        "no arguments");
}

@("tab: the intervals of a tab are records of its log with recordsAt()")
unittest
{
    auto tabs = new TestTabs;
    tabs.selected = TabPart([Interval(0, 0), Interval(2, 3)], true, 30);
    const records = runTabs(`return openLogById(1).recordsAt(tab(1).selected());`, tabs);
    assert(recordsOf(records) == [0, 2, 3], records.ok ? "" : records.error.message);
}

@("tab: active() is the record of the row the user picked last; null if none")
unittest
{
    auto tabs = new TestTabs;
    tabs.current_ = 2;
    const active = runTabs(`return JSON.stringify(tab(1).active());`, tabs);
    assert(active.ok && active.result.text == "2", active.ok ? active.result.text : active.error.message);
    tabs.current_ = -1;
    const none = runTabs(`return JSON.stringify(tab(1).active());`, tabs);
    assert(none.ok && none.result.text == "null", none.ok ? none.result.text : none.error.message);
    assert(errorOf(runTabs(`tab(1).active(1); return 1;`, tabs)).kind == ScriptErrorKind.badArgument);
}

@("tab: a tab of no log, a host that reads no tabs, an argument too many, a method gone are wrong arguments")
unittest
{
    auto tabs = new TestTabs;
    foreach (code; [`tab(2).filter();`, `tab(1).filter(1);`, `tab("1");`, `tab();`, `JSON.stringify(tab(1));`])
    {
        const error = errorOf(runTabs(code ~ " return 1;", tabs));
        assert(error.kind == ScriptErrorKind.badArgument, code ~ ": " ~ error.message);
    }
    const none = errorOf(runTabs(`tab(1).selected(); return 1;`, null));
    assert(none.kind == ScriptErrorKind.badArgument && none.where == "tab", none.message);
    assert(!runTabs(`tab(1).selectedIndexes(); return 1;`, tabs).ok && !runTabs(`tab(1).anchors(); return 1;`, tabs).ok,
        "selectedIndexes() and anchors() are gone");
}
