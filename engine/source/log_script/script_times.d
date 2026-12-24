//! The operations of a program by time across logs (log_algebra/time_operations): windows of
//! time around the records of a set (around) or given (timeWindow), the records of a set within
//! windows or within spans of its log (within; spans: log_script/script_spans), the neighbours in time of the records of a set among those of a set of any
//! log (precededBy, followedBy, notPrecededBy, notFollowedBy; {undecided: true}: those a growing
//! log hasn't decided yet), the offsets of the clocks of the logs of two sets (clockOffsets); and
//! the methods of windows (count, at, slice).
module log_script.script_times;

import log_algebra.caveats : Caveated;
import log_algebra.core_error : badArgument;
import log_algebra.time_operations : Verdict;
import log_algebra.value : Elapsed;
import log_script.script_api : flagOf, force, guarded, JsRecords, optionsOf, plain, plainNull, position, records, ScriptRun;
import log_script.script_kinds : durationOf, JsWindows, momentOf, table, timeValue, windows;
import log_script.script_spans : withinSpans;
import quickjs_ng;

package Value aroundMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : around;

    return guarded(context, "around", (ref ScriptRun run) {
        enum op = "around", usage = "set.around(5000, 5000): windows of time from 5 s before to 5 s after each "
            ~ "record of the set; other.records().within(windows): the records of another log in them";
        if (args.length != 2)
            throw badArgument(op, "it takes the milliseconds before and after each record", usage);
        const before = durationOf(args[0], op, usage), after = durationOf(args[1], op, usage);
        if (before.ns == 0 && after.ns == 0)
            throw badArgument(op, "a window of no time: [t - 0, t + 0)",
                "set.around(0, 0.001): the records of the time of each, as far as a microsecond");
        return windows(context, run, around(run.host.logs, force(run, self.node, op), before, after));
    });
}

package Value timeWindowFunction(Context context, Value, scope Value[] args)
{
    import log_algebra.time_operations : window;

    return guarded(context, "timeWindow", (ref ScriptRun run) {
        enum op = "timeWindow", usage = `timeWindow(new Date("2025-11-03T14:22:00Z"), t + 5000): a window of time `
            ~ `from a time to a time (a Time, milliseconds UTC or a Date), [from, to): to excluded`;
        if (args.length != 2)
            throw badArgument(op, "it takes a time from and a time to", usage);
        const from = momentOf(run, args[0], op, usage), to = momentOf(run, args[1], op, usage);
        if (from.value.ns >= to.value.ns)
            throw badArgument(op, "to is not after from: [from, to), to excluded",
                "timeWindow(t, +t + 0.001): the window of the time t, as far as a microsecond");
        auto made = window(from.value, to.value);
        return windows(context, run, Caveated!(typeof(made.value))(made.value,
            made.caveats.join(from.caveats).join(to.caveats)));
    });
}

package Value withinMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : within;

    return guarded(context, "within", (ref ScriptRun run) {
        enum op = "within", usage = `other.records().within(log.records().where(text(re("restart"))).around(5000, 5000)): the `
            ~ `records of log 2 within 5 s of a restart in log 1`;
        if (args.length == 1)
        {
            auto given = run.classes.windows.tryUnwrap(args[0]);
            if (!given.isNull)
                return records(context, run, within(run.host.logs, force(run, self.node, op), given.get.windows));
            auto spans = run.classes.spans.tryUnwrap(args[0]);
            if (!spans.isNull)
                return withinSpans(context, run, self, spans.get, usage);
        }
        throw badArgument(op, "it takes windows of time (set.around(before, after), timeWindow(from, to), "
            ~ "spans.windows()) or spans of the log of the set", usage);
    });
}

package Value precededByMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : precededBy;

    return neighbours!precededBy(context, self, args, "precededBy", "x.precededBy(y, 2000): the records of x with "
        ~ "a record of y at most 2 s before them");
}

package Value followedByMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : followedBy;

    return neighbours!followedBy(context, self, args, "followedBy", "x.followedBy(y, 2000): the records of x with "
        ~ "a record of y at most 2 s after them");
}

package Value notPrecededByMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : notPrecededBy;

    return neighbours!notPrecededBy(context, self, args, "notPrecededBy", "x.notPrecededBy(y, 2000): the records "
        ~ "of x with no record of y at most 2 s before them");
}

package Value notFollowedByMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : notFollowedBy;

    return neighbours!notFollowedBy(context, self, args, "notFollowedBy", "x.notFollowedBy(y, 2000): the records "
        ~ "of x with no record of y at most 2 s after them (a request with no answer)");
}

// The records of `self` by the neighbourhood `kind` of the engine among a set of any log
private Value neighbours(alias kind)(ref Context context, ref JsRecords self, scope Value[] args, string op,
    string what)
{
    return guarded(context, op, (ref ScriptRun run) {
        const usage = what ~ "; {undecided: true}: those a growing log may still decide";
        if (args.length < 2 || args.length > 3)
            throw badArgument(op, "it takes a record set, milliseconds and may take {undecided}", usage);
        auto other = run.classes.records.tryUnwrap(args[0]);
        if (other.isNull)
            throw badArgument(op, "it takes a record set", usage);
        const dt = durationOf(args[1], op, usage);
        auto which = Verdict.yes;
        if (args.length == 3)
        {
            optionsOf(args[2], "{undecided}", op, usage);
            if (flagOf(args[2], "undecided", op, usage))
                which = Verdict.undecided;
        }
        return records(context, run, kind(run.host.logs, force(run, self.node, op), force(run, other.get.node, op), dt,
            which));
    });
}

package Value clockOffsetsMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : clockOffsets;

    return guarded(context, "clockOffsets", (ref ScriptRun run) {
        enum op = "clockOffsets", usage = `a.clockOffsets(b): by an event in both logs (a and b its records), how `
            ~ `far the clock of b is from that of a: pairs, median, q1, q3, min, max in milliseconds`;
        if (args.length == 1)
        {
            auto other = run.classes.records.tryUnwrap(args[0]);
            if (!other.isNull)
                return table(context, run, clockOffsets(run.host.logs, force(run, self.node, op),
                    force(run, other.get.node, op)));
        }
        throw badArgument(op, "it takes a record set", usage);
    });
}

package Value windowsCountMethod(Context context, ref JsWindows self, scope Value[] args)
{
    return guarded(context, "count", (ref ScriptRun run) {
        if (args.length != 0)
            throw badArgument("count", "it takes no arguments", "windows.count()");
        return plain(context, run, cast(double) self.windows.value.intervals.length, self.windows.caveats);
    });
}

package Value windowsAtMethod(Context context, ref JsWindows self, scope Value[] args)
{
    import log_algebra.time_windows : TimeWindows;

    return guarded(context, "at", (ref ScriptRun run) {
        import log_script.script_api : atIndex, atPosition;

        enum usage = "windows.at(0): the first window of time, {from, to}: [from, to), to excluded; windows.at(-1): "
            ~ "the last";
        if (args.length != 1)
            throw badArgument("at", "it takes a position", usage);
        const all = self.windows.value.intervals;
        const index = atIndex(atPosition(args[0], usage), all.length);
        if (index.isNull)
            return plainNull(context, run, self.windows.caveats);
        const k = index.get;
        const sinceBoot = self.windows.value.sinceBoot;
        auto window = context.newObject();
        window["from"] = timeValue(context, run, all[k].first, sinceBoot, self.windows.caveats);
        window["to"] = timeValue(context, run, TimeWindows.endOf(all[k]), sinceBoot, self.windows.caveats);
        return window;
    });
}

package Value windowsSliceMethod(Context context, ref JsWindows self, scope Value[] args)
{
    import log_algebra.time_windows : TimeWindows;
    import log_script.script_kinds : windows;

    return guarded(context, "slice", (ref ScriptRun run) {
        import log_script.script_api : sliceEnds;

        enum usage = "windows.slice(0, 10): the first 10 windows; windows.slice(-1): the last";
        const all = self.windows.value.intervals;
        const part = sliceEnds(args, usage).within(all.length);
        const from = part.from < all.length ? part.from : all.length;
        const end = part.to < all.length ? (part.to > from ? part.to : from) : all.length; // none to `from` or before
        // made anew of the part with every log they were made by: an array of their own (a part kept holds no
        // more), the clocks still checked by within
        return windows(context, run, Caveated!TimeWindows(TimeWindows.of(all[from .. end],
            self.windows.value.sources), self.windows.caveats));
    });
}

version (unittest)
{
    import log_algebra.value : Moment;
    import core.time : seconds;
    import domain.document_id : DocumentId;
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : canLines, canStore, TestSource;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.table : Table;
    import log_algebra.time_windows : TimeWindows;
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_limits : ScriptLimits;
    import log_script.script_run;
    import log_script.script_stop : ScriptStop;
    import std.algorithm.searching : canFind;
    import std.sumtype : match;

    enum second = 1_000_000_000L;

    // Two logs of candump (UTC): 1 at 10, 20 and 30 s, 2 at 8, 19 and 25 s
    RecordStore[DocumentId] twoLogs()
    {
        return [DocumentId(1): canStore([10, 20, 30]), DocumentId(2): canStore([8, 19, 25])];
    }

    // A run of `code` over the logs `stores`
    ScriptOutcome runOver(RecordStore[DocumentId] stores, string code, ScriptLimits limits = ScriptLimits.init)
    {
        auto t = TestEvaluation(stores);
        return runScript(code, testHost(t.evaluation, new ScriptStop(10.seconds, null), 0), limits);
    }

    // The windows the program returned, as pairs of ns [from, end) as a program sees them
    long[2][] windowsOf(const ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        long[2][] found;
        o.value.value.match!((const TimeWindows w) {
            foreach (i; w.intervals)
                found ~= [i.first, TimeWindows.endOf(i)];
        }, (_) { assert(false, "no windows"); });
        return found;
    }

    // The error of `code` over `stores` is a wrong argument of the call `op`, with a hint of how to call it
    void refusedWithHint(RecordStore[DocumentId] stores, string code, string op)
    {
        const error = errorOf(runOver(stores, code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == op && error.hint.canFind(op ~ "("),
            code ~ ": " ~ error.where ~ ": " ~ error.message ~ " | " ~ error.hint);
    }
}

@("windows.slice: the windows from a position to one before another, as an array's slice; below 0 from the end")
unittest
{
    enum three = `const w = openLogById(1).records().around(2000, 1000); `;
    const all = [[8 * second, 11 * second], [18 * second, 21 * second], [28 * second, 31 * second]];
    assert(windowsOf(runOver(twoLogs, three ~ `return w.slice(1);`)) == all[1 .. $]);
    assert(windowsOf(runOver(twoLogs, three ~ `return w.slice(0, 2);`)) == all[0 .. 2]);
    assert(windowsOf(runOver(twoLogs, three ~ `return w.slice(-1);`)) == all[2 .. $]);
    assert(windowsOf(runOver(twoLogs, three ~ `return w.slice(5);`)).length == 0);
    refusedWithHint(twoLogs, three ~ `return w.slice("a");`, "slice");
}

@("windows.slice: a part keeps the clocks the windows were made by: within refuses it once the clock is set anew")
unittest
{
    foreach (part; ["", ".slice(0, 2)"])
    {
        const code = `const w = openLogById(1).records().around(2000, 1000)` ~ part ~ `; openLogById(1).setTimeZone(120); `
            ~ `return openLogById(2).records().within(w);`;
        const error = errorOf(runOver(twoLogs, code));
        assert(error.kind == ScriptErrorKind.logClosed && error.where == "within", part ~ ": " ~ error.message);
    }
}

@("around: a window of time [t - before, t + after) around each record of the set, those that overlap joined")
unittest
{
    assert(windowsOf(runOver(twoLogs, `return openLogById(1).records().around(2000, 1000);`))
        == [[8 * second, 11 * second], [18 * second, 21 * second], [28 * second, 31 * second]]);
    assert(windowsOf(runOver(twoLogs, `return openLogById(1).records().around(6000, 5000);`)) == [[4 * second, 35 * second]],
        "joined");
    assert(windowsOf(runOver(twoLogs, `return openLogById(1).records().around(5000, 5000);`)) == [[5 * second, 35 * second]],
        "windows that touch joined");
    assert(windowsOf(runOver(twoLogs, `return openLogById(1).records().slice(0, 0).around(1, 1);`)).length == 0, "an empty set");
}

@("around: milliseconds of 0 or more before and after")
unittest
{
    foreach (args; [``, `1`, `"1", 1`, `1, null`, `1, 2, 3`, `-1, 0`, `0, -1`, `0, 0`])
        refusedWithHint(twoLogs, `return openLogById(1).records().around(` ~ args ~ `);`, "around");
}

@("timeWindow: one window [from, to); to not after from a wrong argument")
unittest
{
    foreach (from; [`10000`, `new Date(10000)`, `openLogById(1).records().firstTimeUtc()`])
        assert(windowsOf(runOver(twoLogs, `return timeWindow(` ~ from ~ `, 12500);`))
            == [[10 * second, 12 * second + second / 2]], from);
    foreach (args; [``, `1`, `"a", 2`, `2, 1`, `2, 2`])
        refusedWithHint(twoLogs, `return timeWindow(` ~ args ~ `);`, "timeWindow");
}

@("within: the records of a set of any log within windows, by the clock of their log")
unittest
{
    assert(recordsOf(runOver(twoLogs, `return openLogById(2).records().within(openLogById(1).records().around(2000, 0));`)) == [0, 1]);
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().within(timeWindow(15000, 25000));`)) == [1]);
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().within(timeWindow(10000, 20000));`)) == [0], "to excluded");
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().within(openLogById(1).records().slice(0, 1).around(0, 10000));`))
        == [0], "a record as far as after: past the window");
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().within(openLogById(1).records().slice(1, 2).around(10000, 1));`))
        == [0, 1], "a record as far as before: in it");
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().slice(1, 3).within(openLogById(2).records().around(0, 2000));`))
        == [1]);
    foreach (args; [``, `1`, `openLogById(2).records()`, `openLogById(2).records().around(1, 1), 1`])
        refusedWithHint(twoLogs, `return openLogById(1).records().within(` ~ args ~ `);`, "within");
}

@("windows: count, and the window at a position as {from, to} of times, null past the end")
unittest
{
    enum w = `const w = openLogById(1).records().around(2000, 1000);`;
    assert(numberOf(runOver(twoLogs, w ~ `return w.count();`)) == 3);
    assert(scalarOf!Moment(runOver(twoLogs, w ~ `return w.at(1).from;`)) == Moment(18 * second));
    assert(numberOf(runOver(twoLogs, w ~ `return w.at(2).to - w.at(0).from;`)) == 23_000);
    assert(numberOf(runOver(twoLogs, `return +timeWindow(10000, 12500).at(0).to;`)) == 12_500, "the end as given");
    assert(recordsOf(runOver(twoLogs, w ~ `return openLogById(1).records().timeRange(w.at(0).from, w.at(0).to);`)) == [0],
        "its ends given back take the same records");
    assert(recordsOf(runOver(twoLogs, w ~ `return openLogById(1).records().timeRange(+w.at(0).from, +w.at(0).to);`)) == [0],
        "as numbers too");
    auto now = [DocumentId(1): canStore([1_700_000_000.123457, 1_700_000_000.123459])];
    enum near = `const w = openLogById(1).records().slice(0, 1).around(0, 0.002); `;
    assert(recordsOf(runOver(now, near ~ `return openLogById(1).records().timeRange(+w.at(0).from, +w.at(0).to);`)) == [0],
        "a time of these years to the microsecond as a number");
    assert(isNone(runOver(twoLogs, w ~ `return w.at(3);`)));
    assert(numberOf(runOver(twoLogs, w ~ `return +w.at(-1).from === +w.at(w.count() - 1).from ? 1 : 0;`)) == 1,
        "below 0 from the end");
    refusedWithHint(twoLogs, w ~ `return w.at("a");`, "at");
}

@("windows.at: of a log of a time since boot alone from and to in milliseconds since boot, as a span has its start")
unittest
{
    import domain.index.test_store : storeOf, TestSource;
    import formats.dmesg : DmesgFormat;

    auto boot = [DocumentId(1): storeOf(new TestSource("[    1.500000] usb 1-1: new device\n[    2.250000] eth0: link up\n"),
        new DmesgFormat(DmesgFormat.Variant.Monotonic))];
    foreach (w; [`around(500, 100)`, `gapRuns(5000).windows()`])
        assert(numberOf(runOver(boot, `const r = openLogById(1).records(), w = r.` ~ w ~ `.at(0);
            return typeof w.from === "number" && typeof w.to === "number"
                && r.timeRangeBootMs(w.from, w.to).at(0).number === 0 ? 1 : 0;`)) == 1, w);
    assert(numberOf(runOver(boot, `return openLogById(1).records().around(500, 100).at(0).from;`)) == 1000);
}

@("within: a window given laid on two logs of a time since boot: each marked on its own, not as related to the other")
unittest
{
    import domain.index.test_store : storeOf, TestSource;
    import formats.dmesg : DmesgFormat;

    static auto boot() => storeOf(new TestSource("[    1.500000] usb 1-1: new device\n"),
        new DmesgFormat(DmesgFormat.Variant.Monotonic));
    const found = runOver([DocumentId(1): boot(), DocumentId(2): boot()], `const w = timeWindow(1000, 2000);
        return openLogById(1).records().within(w).count() + openLogById(2).records().within(w).count();`);
    assert(numberOf(found) == 2 && found.value.caveats.unaligned.length == 0
        && found.value.caveats.givenSinceBoot == [DocumentId(1), DocumentId(2)]);
}

@("windows: the memory of their times counted in the values of the program")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 1024;
    // one set for all of them: a set of records counts in the memory of values too
    const made = runOver(twoLogs, `const s = openLogById(1).records(); for (let k = 0; k < 100; ++k) s.around(0, 1); return 1;`,
        limits);
    assert(!made.ok && made.error.kind == ScriptErrorKind.memory, "3 windows of 16 bytes, 100 times");
}

@("precededBy: the records with a record of another set at most dt before them")
unittest
{
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().precededBy(openLogById(2).records(), 2000);`)) == [0, 1]);
}

@("notPrecededBy: the records with a time and no record of another set at most dt before them")
unittest
{
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().notPrecededBy(openLogById(2).records(), 2000);`)) == [2]);
}

@("followedBy: the records with a record of another set at most dt after them, a record not its own")
unittest
{
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().followedBy(openLogById(2).records(), 5000);`)) == [1]);
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().followedBy(openLogById(1).records(), 10000);`)) == [0, 1], "not its own");
}

@("notFollowedBy: the records with a time and no record of another set at most dt after them")
unittest
{
    assert(recordsOf(runOver(twoLogs, `return openLogById(1).records().notFollowedBy(openLogById(2).records(), 5000);`)) == [0, 2]);
}

@("neighbours: a set, milliseconds of 0 or more, {undecided} true or false only, in each of the four calls")
unittest
{
    foreach (op; ["precededBy", "followedBy", "notPrecededBy", "notFollowedBy"])
        foreach (args; [``, `openLogById(2).records()`, `1, 1`, `openLogById(2).records(), "1"`, `openLogById(2).records(), -1`, `openLogById(2).records(), 1, 2`,
                `openLogById(2).records(), 1, {undecided: 1}`, `openLogById(2).records(), 1, {}, 2`])
            refusedWithHint(twoLogs, `return openLogById(1).records().` ~ op ~ `(` ~ args ~ `);`, op);
}

@("notFollowedBy: of a growing log, the records not decided yet marked, and given with {undecided: true}")
unittest
{
    RecordStore[DocumentId] growing()
    {
        auto source = new TestSource(canLines([8, 19, 25]));
        auto y = canStore(source);
        source.complete(false); // still written
        return [DocumentId(1): canStore([10, 20, 30]), DocumentId(2): y];
    }

    const decided = runOver(growing, `return openLogById(1).records().notFollowedBy(openLogById(2).records(), 3000);`);
    assert(recordsOf(decided) == [0, 1] && decided.value.caveats.undecided, "30 + 3 is past the last time, 25");
    assert(recordsOf(runOver(growing, `return openLogById(1).records().notFollowedBy(openLogById(2).records(), 3000, {undecided: true});`)) == [2]);
    assert(recordsOf(runOver(growing, `return openLogById(1).records().notFollowedBy(openLogById(2).records(), 3000, {undecided: false});`)) == [0, 1]);
}

@("neighbours: logs of clocks not aligned are related, the result marked")
unittest
{
    const o = run(`return openLogById(1).records().precededBy(openLogById(2).records(), 1000);`); // logcat of no year, candump in UTC
    assert(o.ok && o.value.caveats.unaligned == [DocumentId(1), DocumentId(2)], o.error.message);
}

@("clockOffsets: by the nearest records, how far the clock of the other log is: a table of one row, in ms")
unittest
{
    auto stores = [DocumentId(1): canStore([10, 20, 30]), DocumentId(2): canStore([13, 23, 33.5])];
    const t = tableOf(runOver(stores, `return openLogById(1).records().clockOffsets(openLogById(2).records());`));
    assert(t.rowCount == 1 && t.fields.length == 6 && t.fields[0].name == "pairs");
    assert(numberOf(runOver(stores, `return openLogById(1).records().clockOffsets(openLogById(2).records()).at(0).median;`)) == 3000);
    assert(numberOf(runOver(stores, `return openLogById(1).records().clockOffsets(openLogById(2).records()).at(0).max;`)) == 3500);
    foreach (args; [``, `1`, `openLogById(2).records(), 1`])
        refusedWithHint(stores, `return openLogById(1).records().clockOffsets(` ~ args ~ `);`, "clockOffsets");
}
