//! The operations of a program over spans (log_algebra/span_operations): the blocks of the log of
//! a set between its openings and closings (blocks), its runs of records by gaps of time
//! (gapRuns), and the methods of a set of spans: count, at, slice, the spans by status and depth
//! (unclosed, orphans, overLimit, atDepth), their first and last records (starts, ends), a table of
//! them (durations), the spans by time against others of any log (overlapping, containing,
//! during), their windows of time (windows); and the records of a set within spans of its log
//! (withinSpans, the branch of within).
module log_script.script_spans;

import log_algebra.caveats : Caveated;
import log_algebra.core_error : badArgument;
import log_algebra.key : Key;
import log_algebra.spans : SpanSet;
import log_script.script_api : force, guarded, JsRecords, optionsOf, plain, plainNull, position, predicateOfValue, ScriptRun;
import log_script.script_kinds : durationOf, JsSpans, keyOf, spans;
import quickjs_ng;

package Value blocksMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.span_operations : blocks, noMaxSpan;

    return guarded(context, "blocks", (ref ScriptRun run) {
        enum op = "blocks", usage = `set.blocks(text(re("session start")), text(re("session end")), `
            ~ `{key: "session", maxSpanMs: 60000}): the blocks of the log of the set from an opening record to a `
            ~ `closing one, paired by the key; key: a column, an array of columns, or re(...) with group and column`;
        if (args.length < 2 || args.length > 3)
            throw badArgument(op, "it takes the conditions of the opening and the closing records and may take "
                ~ "{key, group, column, maxSpanMs}", usage);
        auto open = predicateOfValue(run, args[0], op);
        auto close = predicateOfValue(run, args[1], op);
        if (open.isNull || close.isNull)
            throw badArgument(op, "the opening and the closing records are conditions, as where takes", usage);
        auto key = Key.none;
        auto maxSpan = noMaxSpan;
        if (args.length == 3)
        {
            auto options = optionsOf(args[2], "{key, group, column, maxSpanMs}", op, usage);
            key = optionalKey(context, run, self, options, op, usage);
            auto limit = options["maxSpanMs"];
            if (!limit.isUndefined)
                maxSpan = durationOf(limit, op, usage);
        }
        return spans(context, run, blocks(run.host.logs, force(run, self.node, op), open.get.predicate, close.get.predicate, key,
            maxSpan));
    });
}

package Value gapRunsMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.span_operations : gapRuns;

    return guarded(context, "gapRuns", (ref ScriptRun run) {
        enum op = "gapRuns", usage = `set.gapRuns(2000, {key: "app"}): the runs of the records of the set with `
            ~ `at most 2 s between neighbours, of each app apart; key: a column, an array of columns, or re(...) `
            ~ `with group and column`;
        if (args.length < 1 || args.length > 2)
            throw badArgument(op, "it takes the milliseconds of a gap and may take {key, group, column}", usage);
        const gap = durationOf(args[0], op, usage);
        auto key = Key.none;
        if (args.length == 2)
            key = optionalKey(context, run, self, optionsOf(args[1], "{key, group, column}", op, usage), op, usage);
        return spans(context, run, gapRuns(run.host.logs, force(run, self.node, op), gap, key));
    });
}

package Value spansCountMethod(Context context, ref JsSpans self, scope Value[] args)
{
    return guarded(context, "count", (ref ScriptRun run) {
        if (args.length != 0)
            throw badArgument("count", "it takes no arguments", "spans.count()");
        return plain(context, run, cast(double) self.spans.value.spans.length, self.spans.caveats);
    });
}

package Value spansAtMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.clock : minus;
    import log_algebra.value : Moment;
    import log_script.script_kinds : JsMoment;
    import std.conv : to;

    return guarded(context, "at", (ref ScriptRun run) {
        import log_script.script_api : atIndex, atPosition;

        enum usage = "spans.at(0): the first span, {from, to, startTime, durationMs, status, depth}; spans.at(-1): "
            ~ "the last";
        if (args.length != 1)
            throw badArgument("at", "it takes a position", usage);
        const all = self.spans.value.spans;
        const index = atIndex(atPosition(args[0], usage), all.length);
        if (index.isNull)
            return plainNull(context, run, self.spans.caveats);
        const k = index.get;
        const span = all[k];
        auto found = context.newObject();
        // its records [from, to), as every range of a program (first, length until 2026-12-20)
        found["from"] = context.make(cast(double) span.from);
        found["to"] = context.make(cast(double) span.to);
        if (span.time.known)
        {
            // Its start by the clock the run reads its log by (LogClock.valueTime): on the common
            // axis, a Time; of a log whose time is since boot alone, milliseconds since boot (as
            // firstBootMs)
            const clock = run.host.logs.of(span.log, "at").reading.clock;
            const start = clock.valueTime(span.time.start);
            if (clock.bootTimeOnly)
                found["startTime"] = context.make(start / 1e6);
            else
                found["startTime"] = run.classes.moment.wrap(context, JsMoment(Caveated!Moment(Moment(start),
                    self.spans.caveats)));
            found["durationMs"] = context.make(minus(span.time.end, span.time.start) / 1e6);
        }
        else
        {
            found["startTime"] = context.null_;
            found["durationMs"] = context.null_;
        }
        found["status"] = context.make(span.block.status.to!string);
        found["depth"] = context.make(cast(double) span.block.depth);
        return found;
    });
}

package Value spansSliceMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : slice;

    return guarded(context, "slice", (ref ScriptRun run) {
        import log_script.script_api : sliceEnds;

        enum usage = "spans.slice(0, 100): the first 100 spans; spans.slice(-10): the last 10";
        const window = sliceEnds(args, usage).within(self.spans.value.spans.length);
        return spans(context, run, slice(self.spans, window.from, window.to));
    });
}

package Value unclosedMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : unclosed;

    return picked!unclosed(context, self, args, "unclosed", "spans.unclosed(): the blocks not closed to the end "
        ~ "of their log");
}

package Value orphansMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : orphans;

    return picked!orphans(context, self, args, "orphans", "spans.orphans(): the closing records with no opening");
}

package Value overLimitMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : overLimit;

    return picked!overLimit(context, self, args, "overLimit", "spans.overLimit(): the blocks longer than their "
        ~ "maxSpanMs");
}

package Value atDepthMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : atDepth;

    return guarded(context, "atDepth", (ref ScriptRun run) {
        enum op = "atDepth", usage = "spans.atDepth(0, 0): the outer blocks, nested in none; spans.atDepth(1, 9): "
            ~ "the ones nested in another";
        if (args.length != 2)
            throw badArgument(op, "it takes the least and the most depth", usage);
        const min = position(args[0], op, "a depth", usage), max = position(args[1], op, "a depth", usage);
        if (min > max)
            throw badArgument(op, "the least depth is above the most", usage);
        // No block is as deep as uint.max: a bound past it is it
        static uint bound(size_t depth) => depth < uint.max ? cast(uint) depth : uint.max;
        return spans(context, run, atDepth(self.spans, bound(min), bound(max)));
    });
}

package Value startsMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : starts;

    return bounds!starts(context, self, args, "starts", "spans.starts(): the first records of the spans");
}

package Value endsMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : ends;

    return bounds!ends(context, self, args, "ends", "spans.ends(): the last records of the spans");
}

package Value durationsMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : durations;
    import log_script.script_kinds : table;
    import std.format : format;

    return guarded(context, "durations", (ref ScriptRun run) {
        enum op = "durations";
        const usage = "spans.durations(): a table of the spans: log, from, to, startTime, durationMs, status, depth, "
            ~ "the fields of their key (row.values)";
        if (args.length != 0)
            throw badArgument(op, "it takes no arguments", usage);
        const count = self.spans.value.spans.length, rows = run.limits.tableRows;
        if (count > rows)
            throw badArgument(op, format!"there are %s spans: a table takes %s at most"(count, rows),
                format!"durations of a part of them: spans.slice(0, %s).durations()"(rows));
        return table(context, run, durations(run.host.logs, self.spans));
    });
}

package Value overlappingMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : overlapping;

    return relatedSpans!overlapping(context, self, args, "overlapping", "s.overlapping(t): the spans of s that "
        ~ "share a time with a span of t, of any log");
}

package Value containingMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : containing;

    return relatedSpans!containing(context, self, args, "containing", "s.containing(t): the spans of s within "
        ~ "which a span of t lies, of any log");
}

package Value duringMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : during;

    return relatedSpans!during(context, self, args, "during", "s.during(t): the spans of s that lie within a "
        ~ "span of t, of any log");
}

package Value spanWindowsMethod(Context context, ref JsSpans self, scope Value[] args)
{
    import log_algebra.span_operations : spanWindows;
    import log_script.script_kinds : windows;

    return guarded(context, "windows", (ref ScriptRun run) {
        if (args.length != 0)
            throw badArgument("windows", "it takes no arguments", "other.records().within(spans.windows()): the records "
                ~ "of log 2 in the time of any of the spans");
        return windows(context, run, spanWindows(run.host.logs, self.spans));
    });
}

//! @returns the records of `set` within the spans `given` of its log, by their numbers
//! @throws CoreException: badArgument for spans of another log
package Value withinSpans(ref Context context, ref ScriptRun run, ref JsRecords set, ref JsSpans given,
    string usage)
{
    import log_algebra.operations : within;
    import log_script.script_api : records;

    const log = set.node.log.log;
    foreach (ref reading; given.spans.value.readings)
        if (reading.log.log != log)
            throw badArgument("within", "the spans are of another log: records are within spans of their own log",
                "other.records().within(spans.windows()): the records of another log in the time of the spans; " ~ usage);
    return records(context, run, within(force(run, set.node, "within"), given.spans));
}

// The spans of `self` the engine's `relation` keeps against the spans of the argument
private Value relatedSpans(alias relation)(ref Context context, ref JsSpans self, scope Value[] args, string op,
    string usage)
{
    return guarded(context, op, (ref ScriptRun run) {
        if (args.length == 1)
        {
            auto other = run.classes.spans.tryUnwrap(args[0]);
            if (!other.isNull)
                return spans(context, run, relation(run.host.logs, self.spans, other.get.spans));
        }
        throw badArgument(op, "it takes a set of spans", usage);
    });
}

// The spans of `self` the engine's `pick` keeps
private Value picked(alias pick)(ref Context context, ref JsSpans self, scope Value[] args, string op, string usage)
{
    return guarded(context, op, (ref ScriptRun run) {
        if (args.length != 0)
            throw badArgument(op, "it takes no arguments", usage);
        return spans(context, run, pick(self.spans));
    });
}

// The first or the last records of the spans of `self` by the engine's `bound`: of their log
// (SpanSet.onlyLog: a set of spans of a program is of one log, of no spans too)
private Value bounds(alias bound)(ref Context context, ref JsSpans self, scope Value[] args, string op,
    string usage)
{
    import log_script.script_api : records;

    return guarded(context, op, (ref ScriptRun run) {
        if (args.length != 0)
            throw badArgument(op, "it takes no arguments", usage);
        return records(context, run, bound(run.host.logs, self.spans, self.spans.value.onlyLog(op)));
    });
}

// The key of the options {key, group, column}: none without key
private Key optionalKey(ref Context context, ref ScriptRun run, ref JsRecords self, Value options, string op,
    string usage)
{
    auto key = options["key"], group = options["group"], column = options["column"];
    if (key.isUndefined)
    {
        if (!group.isUndefined || !column.isUndefined)
            throw badArgument(op, "a group and a column go with a key of a regular expression", usage);
        return Key.none;
    }
    return keyOf(run, self, key, group, column, op, usage);
}

version (unittest)
{
    import log_script.script_investigation : investigationOf;
    import core.time : seconds;
    import domain.document_id : DocumentId;
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : storeOf, TestSource;
    import formats.can.candump : CandumpFormat;
    import formats.dmesg : DmesgFormat;
    import log_algebra.evaluation : TestEvaluation;
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_limits : ScriptLimits;
    import log_script.script_run;
    import log_script.script_stop : ScriptStop;
    import std.algorithm.searching : canFind, countUntil;
    import std.sumtype : match;
    import utils.interval_set : Interval;

    enum second = 1_000_000_000L;

    // A log of candump frames "seconds channel data", 123 their id
    RecordStore frames(string[] lines)
    {
        import std.array : split;
        import std.format : format;

        string text;
        foreach (line; lines)
        {
            const parts = line.split(" ");
            text ~= format!"(%s.000000) %s 123#%s\n"(parts[0], parts[1], parts[2]);
        }
        return storeOf(new TestSource(text), new CandumpFormat());
    }

    // Log 1: blocks of AA to BB nested, a closing alone; log 2: a text log of keys
    RecordStore[DocumentId] logs()
    {
        return [DocumentId(1): frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "4 can0 BB", "5 can0 BB"]),
            DocumentId(2): storeOf(new TestSource("end 9\nstart 1\nstart 2\nend 2\nend 1\n"))];
    }

    // A run of `code` over the logs `stores`
    ScriptOutcome runOver(RecordStore[DocumentId] stores, string code, ScriptLimits limits = ScriptLimits.init)
    {
        auto t = TestEvaluation(stores);
        return runScript(code, testHost(t.evaluation, new ScriptStop(10.seconds, null), 0), limits);
    }

    // The records of the spans the program returned
    Interval[] spansOf(const ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        Interval[] found;
        o.value.value.match!((const SpanSet s) {
            foreach (ref span; s.spans)
                found ~= span.records;
        }, (_) { assert(false, "no spans"); });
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

@("blocks: from an opening to a closing record, nested deeper, a closing alone")
unittest
{
    assert(spansOf(runOver(logs, `return openLogById(1).records().blocks(text(re("AA")), text(re("BB")));`))
        == [Interval(0, 3), Interval(1, 2), Interval(4, 4)]);
    assert(spansOf(runOver(logs, `return openLogById(1).records().blocks(re("AA"), /BB/);`))
        == [Interval(0, 3), Interval(1, 2), Interval(4, 4)], "regular expressions as the predicates of the text");
}

@("blocks: by a column key, a closing closes the last opening of its key")
unittest
{
    auto stores = [DocumentId(1): frames(["1 can0 AA", "2 can1 AA", "3 can0 BB", "4 can1 BB"])];
    assert(spansOf(runOver(stores, `return openLogById(1).records().blocks(text(re("AA")), text(re("BB")), {key: "channel"});`))
        == [Interval(0, 2), Interval(1, 3)]);
    assert(spansOf(runOver(stores, `return openLogById(1).records().blocks(text(re("AA")), text(re("BB")), {key: ["channel"]});`))
        == [Interval(0, 2), Interval(1, 3)], "an array of columns");
}

@("blocks: by a regular expression and its group, looked for in the opening and the closing record alike")
unittest
{
    const code = `return openLogById(2).records().blocks(text(re("start")), text(re("end")), {key: re("(start|end) (\\d+)"), group: %s});`;
    import std.format : format;

    assert(spansOf(runOver(logs, format!code("2"))) == [Interval(0, 0), Interval(1, 4), Interval(2, 3)]);
    assert(spansOf(runOver(logs, `return openLogById(2).records().blocks(text(re("start")), text(re("end")), `
        ~ `{key: re("(start|end) (?<id>\\d+)"), group: "id"});`)) == [Interval(0, 0), Interval(1, 4), Interval(2, 3)],
        "a group by its name");
}

@("blocks: longer than maxSpanMs, over the limit")
unittest
{
    assert(numberOf(runOver(logs, `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB")), {maxSpanMs: 2000}); `
        ~ `return s.at(0).status == "overLimit" && s.at(1).status == "closed" ? 1 : 0;`)) == 1);
}

@("blocks: refuses wrong arguments with a hint of how to call it")
unittest
{
    foreach (args; [``, `text(re("AA"))`, `"AA", "BB"`, `text(re("AA")), text(re("BB")), 5`,
            `text(re("AA")), text(re("BB")), {key: 5}`, `text(re("AA")), text(re("BB")), {key: re("(a)")}`,
            `text(re("AA")), text(re("BB")), {key: "channel", group: 1}`,
            `text(re("AA")), text(re("BB")), {group: 1}`, `text(re("AA")), text(re("BB")), {maxSpanMs: -1}`,
            `text(re("AA")), text(re("BB")), {maxSpanMs: "1"}`])
        refusedWithHint(logs, `return openLogById(1).records().blocks(` ~ args ~ `);`, "blocks");
}

@("gapRuns: the runs of records with at most a gap between neighbours, by a key apart")
unittest
{
    auto stores = [DocumentId(1): frames(["1 can0 AA", "2 can1 AA", "3 can0 AA", "10 can1 AA", "11 can0 AA"])];
    assert(spansOf(runOver(stores, `return openLogById(1).records().gapRuns(5000);`)) == [Interval(0, 2), Interval(3, 4)]);
    assert(spansOf(runOver(stores, `return openLogById(1).records().gapRuns(5000, {key: "channel"});`))
        == [Interval(0, 2), Interval(1, 1), Interval(3, 3), Interval(4, 4)]);
    foreach (args; [``, `"5000"`, `-1`, `5000, 1`, `5000, {group: 1}`])
        refusedWithHint(stores, `return openLogById(1).records().gapRuns(` ~ args ~ `);`, "gapRuns");
}

@("SpanSet: count, slice and at, a span as an object of its records, start, duration, status and depth")
unittest
{
    enum blocks = `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB"))); `;
    assert(numberOf(runOver(logs, blocks ~ `return s.count();`)) == 3);
    assert(spansOf(runOver(logs, blocks ~ `return s.slice(1, 6);`)) == [Interval(1, 2), Interval(4, 4)]);
    assert(numberOf(runOver(logs, blocks ~ `const b = s.at(1); return b.from == 1 && b.to == 3 && b.first === undefined `
        ~ `&& b.durationMs == 1000 && b.status == "closed" && b.depth == 1 && b.startTime.valueOf() == 2000 ? 1 : 0;`)) == 1);
    assert(numberOf(runOver(logs, blocks ~ `return s.at(2).status == "orphanClose" && s.at(3) === null ? 1 : 0;`))
        == 1);
    assert(numberOf(runOver(logs, `const b = openLogById(2).records().blocks(text(re("start")), text(re("end"))).at(0); `
        ~ `return b.startTime === null && b.durationMs === null ? 1 : 0;`)) == 1, "a log without time: none");
    auto boot = [DocumentId(1): storeOf(new TestSource("[    1.500000] usb 1-1: new device\n[    2.250000] eth0: link up\n"),
        new DmesgFormat(DmesgFormat.Variant.Monotonic))];
    assert(numberOf(runOver(boot, `const b = openLogById(1).records().gapRuns(5000).at(0); return b.startTime == 1500 && b.durationMs == 750 `
        ~ `? 1 : 0;`)) == 1, "since boot: milliseconds since boot");
    assert(numberOf(runOver(logs, blocks ~ `return s.at(-1).status == s.at(s.count() - 1).status && s.at(-9) === null`
        ~ ` ? 1 : 0;`)) == 1, "below 0 from the end");
    foreach (code; [`s.at()`, `s.at("a")`, `s.slice()`, `s.count(1)`])
        refusedWithHint(logs, blocks ~ `return ` ~ code ~ `;`, code[2 .. code.countUntil('(')]);
}

@("SpanSet: unclosed, orphans, overLimit and atDepth pick spans by status and depth")
unittest
{
    auto stores = [DocumentId(1): frames(["1 can0 AA", "2 can0 AA", "3 can0 BB", "9 can0 BB", "10 can0 BB",
        "11 can0 AA"])];
    enum blocks = `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB")), {maxSpanMs: 5000}); `;
    assert(spansOf(runOver(stores, blocks ~ `return s.unclosed();`)) == [Interval(5, 5)]);
    assert(spansOf(runOver(stores, blocks ~ `return s.orphans();`)) == [Interval(4, 4)]);
    assert(spansOf(runOver(stores, blocks ~ `return s.overLimit();`)) == [Interval(0, 3)]);
    assert(spansOf(runOver(stores, blocks ~ `return s.atDepth(1, 1);`)) == [Interval(1, 2)]);
    assert(spansOf(runOver(stores, blocks ~ `return s.atDepth(1, 2 ** 32);`)) == [Interval(1, 2)], "a bound past any depth");
    assert(spansOf(runOver(stores, blocks ~ `return s.atDepth(2 ** 32, 2 ** 32 + 1);`)) == []);
    assert(spansOf(runOver(stores, blocks ~ `return s.atDepth(0, 0).unclosed();`)) == [Interval(5, 5)]);
    foreach (code; [`s.unclosed(1)`, `s.orphans(1)`, `s.overLimit(1)`, `s.atDepth(0)`, `s.atDepth(1, 0)`,
            `s.atDepth(-1, 2)`])
        refusedWithHint(stores, blocks ~ `return ` ~ code ~ `;`, code[2 .. code.countUntil('(')]);
}

@("SpanSet: starts and ends, the first and the last records of the spans, of an empty set too")
unittest
{
    enum blocks = `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB"))); `;
    assert(recordsOf(runOver(logs, blocks ~ `return s.starts();`)) == [0, 1, 4]);
    assert(recordsOf(runOver(logs, blocks ~ `return s.ends();`)) == [2, 3, 4]);
    assert(recordsOf(runOver(logs, blocks ~ `return s.unclosed().starts();`)).length == 0, "of no spans: none");
    assert(numberOf(runOver(logs, blocks ~ `return openLogById(1).records().intersection(s.unclosed().starts()).count();`)) == 0,
        "of no spans, still a set of their log");
    foreach (code; [`s.starts(1)`, `s.ends(1)`])
        refusedWithHint(logs, blocks ~ `return ` ~ code ~ `;`, code[2 .. code.countUntil('(')]);
}

@("SpanSet: durations, a table of the spans, refused above the rows of a table with a hint to a part")
unittest
{
    import log_algebra.table : Table;

    enum blocks = `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB"))); `;
    const o = runOver(logs, blocks ~ `return s.durations();`);
    assert(o.ok, o.error.message);
    o.value.value.match!((const Table t) { assert(t.rowCount == 3 && t.fields[4].name == "durationMs"); },
        (_) { assert(false, "no table"); });
    assert(numberOf(runOver(logs, blocks ~ `const t = s.durations(); return t.at(1).durationMs == 1000 ? 1 : 0;`))
        == 1);
    ScriptLimits limits;
    limits.tableRows = 2;
    assert(runOver(logs, blocks ~ `return s.slice(0, 2).durations();`, limits).ok, "within the rows");
    const error = errorOf(runOver(logs, blocks ~ `return s.durations();`, limits));
    assert(error.kind == ScriptErrorKind.badArgument && error.hint.canFind("spans.slice(0, 2).durations()"),
        error.message ~ " | " ~ error.hint);
    refusedWithHint(logs, blocks ~ `return s.durations(1);`, "durations");
}

@("SpanSet: overlapping, containing and during, by time against spans of any log")
unittest
{
    auto stores = logs();
    stores[DocumentId(3)] = frames(["2 can0 CC", "3 can0 CC", "5 can0 CC", "6 can0 CC"]);
    enum both = `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB"))); const runs = openLogById(3).records().gapRuns(1500); `;
    assert(spansOf(runOver(stores, both ~ `return s.overlapping(runs);`))
        == [Interval(0, 3), Interval(1, 2), Interval(4, 4)]);
    assert(spansOf(runOver(stores, both ~ `return s.containing(runs);`)) == [Interval(0, 3), Interval(1, 2)]);
    assert(spansOf(runOver(stores, both ~ `return s.during(runs);`)) == [Interval(1, 2), Interval(4, 4)]);
    foreach (code; [`s.overlapping()`, `s.containing(openLogById(3).records())`, `s.during(runs, runs)`])
        refusedWithHint(stores, both ~ `return ` ~ code ~ `;`, code[2 .. code.countUntil('(')]);
}

@("SpanSet: within(spans), the records of a set within spans of its log; of another log refused with a hint to windows")
unittest
{
    enum blocks = `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB"))); `;
    assert(recordsOf(runOver(logs, blocks ~ `return openLogById(1).records().within(s.atDepth(1, 1));`)) == [1, 2]);
    const error = errorOf(runOver(logs, blocks ~ `return openLogById(2).records().within(s);`));
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "within" && error.hint.canFind("windows()"),
        error.message ~ " | " ~ error.hint);
}

@("SpanSet: windows, the windows of time of the spans, those that overlap joined")
unittest
{
    auto stores = logs();
    stores[DocumentId(3)] = frames(["2 can0 CC", "3 can0 CC", "5 can0 CC", "6 can0 CC"]);
    enum blocks = `const s = openLogById(1).records().blocks(text(re("AA")), text(re("BB"))); `;
    assert(numberOf(runOver(stores, blocks ~ `return s.windows().count();`)) == 2, "1 to 4 s and 5 s");
    assert(recordsOf(runOver(stores, blocks ~ `return openLogById(3).records().within(s.windows());`)) == [0, 1, 2]);
    refusedWithHint(stores, blocks ~ `return s.windows(1);`, "windows");
}

@("keptNode: spans kept, read by a program as their log is now")
unittest
{
    auto kept = runOver(logs, `return openLogById(1).records().blocks(text(re("AA")), text(re("BB")));`).value;
    ScriptOutcome runKept(string code)
    {
        auto t = TestEvaluation(logs);
        return runScript(code, testHost(t.evaluation, new ScriptStop(10.seconds, null), 0, investigationOf(["b": ScriptResult.of(kept)])));
    }

    assert(numberOf(runKept(`const s = investigation.b; return s.count() == 3 && s.orphans().count() == 1 ? 1 : 0;`)) == 1);
    assert(recordsOf(runKept(`return investigation.b.starts();`)) == [0, 1, 4]);
    assert(spansOf(runKept(`return investigation.b;`)) == [Interval(0, 3), Interval(1, 2), Interval(4, 4)]);
}
