//! The tabs of the user in a program: tab(id) is the tab of the log `id` (the id list_tabs gives it). filter() is the
//! filter of its rules as a predicate (log_algebra/predicate, PredicateKind.rules: the records the tab shows),
//! selected() and anchors() the records the user selected and anchored there, a set of its log, which the task of the
//! run then holds (as openLogById); selectedIndexes(fromRecord) the intervals selected, a part at a time, and
//! activeIndex() the record of the row picked last, numbers only: no log taken. Read when called: a field keeps them
//! as they were then. The host reads the tabs (TabHost); log_script knows no MCP.
module log_script.script_tabs;

import domain.document_id : DocumentId;
import log_core.rule_filter : FilterSet;
import log_script.script_api : guarded, JsPredicate, ScriptRun;
import quickjs_ng;
import utils.interval_set : Interval;

//! Which records of a tab (TabHost.takeRecords)
enum TabRecords : ubyte
{
    selected, //!< those the user selected in its tables
    anchored, //!< those the user anchored
}

//! A part of the records of a tab, as TabHost gives them: of the selection, from a record on, so many intervals at
//! most; the anchors all
struct TabPart
{
    const(Interval)[] intervals; //!< ascending
    bool more; //!< records after them are selected too: the next part is asked from the end of the last
    size_t count; //!< of the records from the one asked on (rows of the window not walked each counted as one)
}

//! The tabs of the user, as the host reads them. Called on the thread of the script; each may throw a CoreException:
//! badArgument for tabs not shared, or no tab of the log `tab`
interface TabHost
{
    //! @returns the filter sets of the tab of the log `tab`, as its window has them
    const(FilterSet)[] rules(DocumentId tab);

    //! @returns the records selected in the tab of the log `tab` from the record `fromRecord` on: a part, the log not
    //!   taken (numbers only)
    TabPart selection(DocumentId tab, size_t fromRecord);

    //! @returns true with the record of the current row of the tab of the log `tab` (the one the user picked last); the
    //!   log not taken
    bool current(DocumentId tab, out size_t record);

    //! @brief Takes the log of the tab `tab` for the task of the run, as openLogById(tab) does, and reads its records
    //!   `which` (rules, selection and current read without taking the log): the records become a set of it
    //! @returns those records: the first part of the selection, the anchors all
    TabPart takeRecords(DocumentId tab, TabRecords which);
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
        if (run.tabs is null)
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
        return predicate(context, run, JsPredicate(Predicate.rules(run.tabs.rules(self.log), "tab " ~ self.log.toString),
            nodes: 1, depth: 1), "filter"); // the rules: one node
    });
}

package Value tabSelectedMethod(Context context, ref JsTab self, scope Value[] args)
{
    return guarded(context, "selected", (ref ScriptRun run) => tabRecords(context, run, self.log, TabRecords.selected,
        args, "selected"));
}

// The intervals of the records selected in a tab, [first, end) each, from the record `from` (its argument) on, a part
// at a time: an array with `from`, `more` (records after them are selected too), `next` (the record to ask the next
// part from) and `count` (the records selected from `from` on). The log is not taken: numbers only
package Value tabSelectedIndexesMethod(Context context, ref JsTab self, scope Value[] args)
{
    import log_algebra.core_error : badArgument;
    import log_script.script_api : position;

    return guarded(context, "selectedIndexes", (ref ScriptRun run) {
        enum usage = "tab(7).selectedIndexes(): the first part of the intervals selected; selectedIndexes(s.next): "
            ~ "the next, while s.more";
        if (args.length > 1)
            throw badArgument("selectedIndexes", "it takes at most the record to begin from", usage);
        const from = args.length ? position(args[0], "selectedIndexes", "the record to begin from", usage) : 0;
        const part = run.tabs.selection(self.log, from);
        auto all = context.newArray();
        foreach (i, interval; part.intervals)
        {
            auto item = context.newObject();
            item["first"] = context.make(cast(double) interval.first);
            item["end"] = context.make(cast(double) interval.last + 1);
            all[i] = item;
        }
        all["from"] = context.make(cast(double) from);
        all["more"] = context.make(cast(bool) part.more); // not const: make takes a bool
        all["next"] = context.make(cast(double) (part.intervals.length ? part.intervals[$ - 1].last + 1 : from));
        all["count"] = context.make(cast(double) part.count);
        return all;
    });
}

// The record of the row the user picked last in the tab (its tables follow one another's), null if none. The log is not
// taken: a number only
package Value tabActiveIndexMethod(Context context, ref JsTab self, scope Value[] args)
{
    return guarded(context, "activeIndex", (ref ScriptRun run) {
        noArguments(args, "activeIndex");
        size_t record;
        return run.tabs.current(self.log, record) ? context.make(cast(double) record) : context.make(null);
    });
}

package Value tabAnchorsMethod(Context context, ref JsTab self, scope Value[] args)
{
    return guarded(context, "anchors", (ref ScriptRun run) => tabRecords(context, run, self.log, TabRecords.anchored,
        args, "anchors"));
}

package Value tabToJsonMethod(Context context, ref JsTab self, scope Value[] args)
{
    import log_algebra.core_error : badArgument;

    return guarded(context, "toJSON", (ref ScriptRun run) {
        throw badArgument("toJSON", "a tab is not written out as JSON", "return its records: tab(7).selected()");
        return Value.init;
    });
}

// The records `which` of the tab of `log` as a set of its log: the union of their intervals, halves joined in turn
private Value tabRecords(ref Context context, ref ScriptRun run, DocumentId log, TabRecords which, scope Value[] args,
    string op)
{
    import log_algebra.caveats : Caveats;
    import log_algebra.log_ref : LogRef;
    import log_algebra.record_node : RecordNode;
    import log_script.script_api : records;

    noArguments(args, op);
    const part = run.tabs.takeRecords(log, which);
    run.logs.outline(log, op); // asked now: a log not taken stops the program here
    const whole = RecordNode.all(LogRef(log, 0));
    // The first part of a selection given in parts says so: its caveat goes with the set
    const caveats = part.more ? Caveats(null, false, null, [log]) : Caveats.init;
    const(RecordNode) joined(const(Interval)[] intervals)
    {
        if (intervals.length == 1)
            return RecordNode.range(whole, intervals[0].first, intervals[0].last + 1, caveats);
        const half = intervals.length / 2;
        return RecordNode.unite(joined(intervals[0 .. half]), joined(intervals[half .. $]));
    }

    return records(context, run, part.intervals.length ? joined(part.intervals) : RecordNode.range(whole, 0, 0, caveats));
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

    // The tabs of a test: the tab of log 1 alone, its rules and records as given, the selection `part` intervals at once
    private final class TestTabs : TabHost
    {
        const(FilterSet)[] sets;
        const(Interval)[] selected, anchored;
        size_t part = size_t.max;
        long current_ = -1; // the record of the current row; -1: none
        size_t taken; // the calls that took the log of the tab

        const(FilterSet)[] rules(DocumentId tab)
        {
            check(tab);
            return sets;
        }

        TabPart selection(DocumentId tab, size_t fromRecord)
        {
            check(tab);
            TabPart found;
            foreach (interval; selected)
            {
                if (interval.last < fromRecord)
                    continue;
                const piece = Interval(interval.first < fromRecord ? fromRecord : interval.first, interval.last);
                found.count += piece.length;
                if (found.intervals.length < part)
                    found.intervals ~= piece;
                else
                    found.more = true;
            }
            return found;
        }

        bool current(DocumentId tab, out size_t record)
        {
            check(tab);
            record = current_ >= 0 ? current_ : 0;
            return current_ >= 0;
        }

        TabPart takeRecords(DocumentId tab, TabRecords which)
        {
            ++taken;
            return which == TabRecords.anchored ? TabPart(anchored, false, anchored.length) : selection(tab, 0);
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

@("tab: filter() keeps the records the tab shows, as where() of its rules, a rule the log can't take refused naming the tab; selected() and anchors() its records as a set")
unittest
{
    import log_core.rule_filter : Check, Condition, FilterRule, RuleKind;
    import std.algorithm.searching : canFind;

    auto tabs = new TestTabs;
    tabs.sets = [FilterSet("mine", "", true, [FilterRule("net", RuleKind.Include, true, "",
        [Condition("tag", Check.Equals, "Net")])])];
    tabs.selected = [Interval(1, 2)];
    tabs.anchored = [Interval(0, 0), Interval(3, 3)];
    const asWindow = runTabs(`return openLogById(1).records().where(tab(1).filter());`, tabs);
    const byHand = runTabs(`return openLogById(1).records().where(col("tag").eq("Net"));`, tabs);
    assert(recordsOf(asWindow).length && recordsOf(asWindow) == recordsOf(byHand), asWindow.error.message);
    assert(recordsOf(runTabs(`return tab(1).selected();`, tabs)) == [1, 2]);
    assert(recordsOf(runTabs(`return tab(1).anchors();`, tabs)) == [0, 3]);
    tabs.anchored = null;
    assert(recordsOf(runTabs(`return tab(1).anchors();`, tabs)).length == 0, "none: an empty set");

    tabs.sets = [FilterSet("mine", "", true, [FilterRule("ecu", RuleKind.Include, true, "",
        [Condition("ecu", Check.Equals, "ECU1")])])]; // a column of DLT: the test log has none
    const refused = errorOf(runTabs(`return openLogById(1).records().where(tab(1).filter());`, tabs));
    assert(refused.kind == ScriptErrorKind.badArgument && refused.message.canFind(`rule "ecu" of tab 1 can't filter`)
        && refused.hint.canFind("switch it off in the tab"), refused.message ~ " / " ~ refused.hint);
}

@("tab: selectedIndexes() gives the intervals selected [first, end) a part at a time; selected() of a part says so")
unittest
{
    import domain.document_id : DocumentId;

    auto tabs = new TestTabs;
    tabs.selected = [Interval(0, 0), Interval(2, 2), Interval(3, 3)]; // the test log has 4 records
    tabs.part = 2;
    const first = runTabs(`const s = tab(1).selectedIndexes(); return JSON.stringify([s.length, s[0].first, s[0].end, `
            ~ `s[1].first, s[1].end, s.from, s.more, s.next, s.count]);`, tabs);
    assert(first.ok && first.result.text == "[2,0,1,2,3,0,true,3,3]", first.ok ? first.result.text : first.error.message);
    const next = runTabs(`const s = tab(1).selectedIndexes(3); let n = 0; for (const r of s) n += r.end - r.first; `
            ~ `return JSON.stringify([s.from, s.more, s.next, n]);`, tabs);
    assert(next.ok && next.result.text == "[3,false,4,1]", next.ok ? next.result.text : next.error.message);
    const all = runTabs(`let n = 0; for (let s = tab(1).selectedIndexes(); ; s = tab(1).selectedIndexes(s.next)) { `
            ~ `for (const r of s) n += r.end - r.first; if (!s.more) break; } return n;`, tabs);
    assert(all.ok && numberOf(all) == 3, "all of them read by parts, each from the end of the one before");
    assert(tabs.taken == 0, "numbers only: the log of the tab not taken");
    const set = runTabs(`return tab(1).selected();`, tabs);
    assert(recordsOf(set) == [0, 2] && set.value.caveats.partGiven == [DocumentId(1)],
        "the first part, and a caveat: more are selected");
    tabs.part = size_t.max;
    const whole = runTabs(`return tab(1).selected();`, tabs);
    assert(recordsOf(whole) == [0, 2, 3] && whole.value.caveats.empty);
    const wrong = errorOf(runTabs(`tab(1).selectedIndexes(-1); return 1;`, tabs));
    assert(wrong.kind == ScriptErrorKind.badArgument, wrong.message);
}

@("tab: activeIndex() is the record of the row the user picked last; null if none")
unittest
{
    auto tabs = new TestTabs;
    tabs.selected = [Interval(0, 2)];
    tabs.current_ = 2;
    const active = runTabs(`return JSON.stringify(tab(1).activeIndex());`, tabs);
    assert(active.ok && active.result.text == "2", active.ok ? active.result.text : active.error.message);
    tabs.current_ = -1;
    const none = runTabs(`return JSON.stringify(tab(1).activeIndex());`, tabs);
    assert(none.ok && none.result.text == "null", none.ok ? none.result.text : none.error.message);
    assert(errorOf(runTabs(`tab(1).activeIndex(1); return 1;`, tabs)).kind == ScriptErrorKind.badArgument);
    assert(tabs.taken == 0, "a number only: the log of the tab not taken");
}

@("tab: a tab of no log, a host that reads no tabs, an argument too many are wrong arguments the program may catch")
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
}
