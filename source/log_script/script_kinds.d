//! The values of a program that are not record sets nor conditions: a time (Time: UTC as far
//! as its log can tell it, milliseconds in arithmetic), a record (Record), a table (Table),
//! windows of time (TimeWindows) and spans (SpanSet: their methods in script_spans), and the
//! methods of a record set that give some of them (firstTimeUtc, firstBootTimeMs, at,
//! materialize); and what an argument is read as: a time (momentOf, bootNsOf), a length of time
//! (durationOf), columns (columnsOf), the key of groupBy, blocks and gapRuns (keyOf, regexKeyOf,
//! extract's too). Their calls go through the adapter of script_api (guarded) like the others.
module log_script.script_kinds;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : badArgument;
import log_algebra.key : Key;
import log_algebra.spans : SpanSet;
import log_algebra.table : Table;
import log_algebra.time_windows : TimeWindows;
import log_algebra.value : Elapsed, milliseconds, Moment, RecordRef;
import log_script.script_api : clockNow, guarded, hold, JsRecords, plain, plainNull, position,
    ScriptRun, textOf;
import quickjs_ng;
import utils.portable_regex : PortableRegex;

//! A time of a program: UTC, as far as its log can tell it (firstTimeUtc); milliseconds in arithmetic
package struct JsMoment
{
    Caveated!Moment time;
}

//! A record of a program: set.at(k)
package struct JsRecord
{
    Caveated!RecordRef record;
}

//! A table of a program: set.materialize(columns)
package struct JsTable
{
    Caveated!Table table;
}

//! Windows of time of a program: set.around(before, after), timeWindow(from, to)
package struct JsWindows
{
    Caveated!TimeWindows windows;
}

//! A set of spans of a program (log_algebra/spans)
package struct JsSpans
{
    Caveated!SpanSet spans;
}

package Value atMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : at;

    return guarded(context, "at", (ref ScriptRun run) {
        enum usage = "set.at(0): the first record of the set";
        if (args.length != 1)
            throw badArgument("at", "it takes a position", usage);
        return record(context, run, at(self.set, position(args[0], "at", "a position", usage)));
    });
}

package Value firstTimeUtcMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return utcTime(context, self, args, "firstTimeUtc", true);
}

package Value lastTimeUtcMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return utcTime(context, self, args, "lastTimeUtc", false);
}

// The time of the first or the last record of a set with one, UTC as far as its log can tell it:
// null for a log whose time is since boot alone (bootTime)
private Value utcTime(ref Context context, ref JsRecords self, scope Value[] args, string op, bool first)
{
    return guarded(context, op, (ref ScriptRun run) {
        noArguments(args, op);
        if (clockNow(run, self.set).bootTimeOnly)
            return plainNull(context, run, self.set.caveats);
        auto time = edgeTime(run, self.set, first);
        if (time.value.isNull)
            return plainNull(context, run, time.caveats);
        return run.classes.moment.wrap(context, JsMoment(Caveated!Moment(time.value.get, time.caveats)));
    });
}

package Value firstBootTimeMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return bootTime(context, self, args, "firstBootTimeMs", true);
}

package Value lastBootTimeMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return bootTime(context, self, args, "lastBootTimeMs", false);
}

// The time since boot of the first or the last record of a set with one, in milliseconds: null
// for a log whose time is not since boot
private Value bootTime(ref Context context, ref JsRecords self, scope Value[] args, string op, bool first)
{
    import log_core.log_message : TimeKind;

    return guarded(context, op, (ref ScriptRun run) {
        noArguments(args, op);
        const clock = clockNow(run, self.set);
        if (clock.reading != TimeKind.SinceBoot)
            return plainNull(context, run, self.set.caveats);
        auto time = edgeTime(run, self.set, first);
        if (time.value.isNull)
            return plainNull(context, run, time.caveats);
        return plain(context, run, milliseconds(clock.ofAxis(time.value.get.ns)), time.caveats);
    });
}

// The time on the axis of the first or the last record of `set` with one
private auto edgeTime(ref ScriptRun run, const Caveated!ComputedRecords set, bool first)
{
    import log_algebra.aggregates : firstTime, lastTime;

    return first ? firstTime(run.logs, set) : lastTime(run.logs, set);
}

// A time UTC of an argument: a time of a set, milliseconds since 1970 UTC or a Date
package Caveated!Moment momentOf(ref ScriptRun run, ref Value v, string op, string usage)
{
    if (v.isNumber)
        return Caveated!Moment(Moment(nsOf(v.to!double, op, usage)), Caveats.init);
    if (v.isObject)
    {
        auto time = run.classes.moment.tryUnwrap(v);
        if (!time.isNull)
            return time.get.time;
        double ms;
        if (JS_IsDate(v.raw) && v.tryTo(ms)) // as +date in JS
            return Caveated!Moment(Moment(nsOf(ms, op, usage)), Caveats.init);
    }
    throw badArgument(op, "a time is one of a set (set.firstTimeUtc()), milliseconds since 1970 UTC or a Date", usage);
}

// A time since boot of an argument, nanoseconds of the log's own time: a number of milliseconds
package long bootNsOf(ref Value v, string op, string usage)
{
    if (v.isNumber)
        return nsOf(v.to!double, op, usage);
    throw badArgument(op, "a time since boot is a number of milliseconds (set.firstBootTimeMs())", usage);
}

// `ms` milliseconds in nanoseconds, the fraction kept
package long nsOf(double ms, string op, string usage)
{
    import std.math : floor, isFinite, round;

    enum limit = double(long.max / 1_000_000 - 1);
    if (!isFinite(ms) || ms > limit || ms < -limit)
        throw badArgument(op, "a time is a finite number of milliseconds, within 292 years of its zero", usage);
    const whole = floor(ms);
    return cast(long) whole * 1_000_000 + cast(long) round((ms - whole) * 1e6);
}

// A time in arithmetic: its milliseconds since the epoch, its caveats kept by the run
package Value valueOfMethod(Context context, ref JsMoment self, scope Value[] args)
{
    return guarded(context, "valueOf", (ref ScriptRun run) => plain(context, run, milliseconds(self.time.value.ns),
        self.time.caveats));
}

package Value materializeMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : materialize;

    return guarded(context, "materialize", (ref ScriptRun run) {
        enum op = "materialize", usage = `set.materialize(["time", "payload"]); every column: set.materialize()`;
        if (args.length > 1 || (args.length == 1 && !args[0].isArray))
            throw badArgument(op, "it takes an array of the ids of columns, or nothing", usage);
        const columns = args.length == 1 ? columnsOf(run, self, args[0], true, op, usage) : null;
        withinTableRows(run, self.set, op);
        return table(context, run, materialize(run.logs, self.set, columns, 0, run.limits.tableRows));
    });
}

// The ids of columns of the array `v`, no more than the log of `self` has; none only if `canBeNone`
package immutable(string)[] columnsOf(ref ScriptRun run, ref JsRecords self, ref Value v, bool canBeNone, string op,
    string usage)
{
    import std.format : format;

    if (!v.isArray)
        throw badArgument(op, "the columns are an array of their ids", usage);
    // Each column named once at most: no more than the log has, checked before they are copied
    const n = v.length;
    const has = run.logs.of(self.set.value.reading.log.log, op).columns.length;
    if ((n == 0 && !canBeNone) || n > has)
        throw badArgument(op, n == 0 ? "no column named" : format!"%s columns named: the log has %s"(n, has), usage);
    immutable(string)[] ids;
    foreach (i; 0 .. cast(size_t) n)
    {
        auto item = v[i];
        if (!item.isString)
            throw badArgument(op, "the id of a column is a string", usage);
        ids ~= textOf(run, item, op);
    }
    return ids;
}

// The key of `key` (a column, an array of columns, or a regular expression), `group` (of an
// expression: the number or the name of its group) and `column` (of an expression: the column it
// is looked for in; undefined: the text of the record): the key of groupBy, blocks and gapRuns.
// An expression is looked for in the opening and the closing record of a block alike
package Key keyOf(ref ScriptRun run, ref JsRecords self, Value key, Value group, Value column, string op,
    string usage)
{
    if (key.isString || key.isArray)
    {
        if (!group.isUndefined || !column.isUndefined)
            throw badArgument(op, "a group and a column go with a regular expression, not with columns", usage);
        if (key.isString)
            return Key.byColumns([textOf(run, key, op)]);
        return Key.byColumns(columnsOf(run, self, key, false, op, usage));
    }
    auto found = run.classes.regex.tryUnwrap(key);
    if (found.isNull)
        throw badArgument(op, "a key is a column, an array of columns, or a regular expression and its group", usage);
    return regexKeyOf(run, found.get.regex, group, column, op, usage);
}

// The key of the regular expression `re` of a program: its group `group` (a number or a name) in
// the column `column` (undefined: the text of the record), looked for in the opening and the
// closing record alike: of keyOf and extract
package Key regexKeyOf(ref ScriptRun run, PortableRegex re, Value group, Value column, string op, string usage)
{
    if (group.isUndefined)
        throw badArgument(op, "a regular expression takes the number or the name of its group", usage);
    string inColumn;
    if (!column.isUndefined)
    {
        if (!column.isString)
            throw badArgument(op, "the column is the id of a column, a string", usage);
        inColumn = textOf(run, column, op);
    }
    if (group.isString)
        return Key.byExtract(re, re, textOf(run, group, op), inColumn);
    return Key.byExtract(re, re, position(group, op, "a group", usage), inColumn);
}

// Refuses a set of more records than a table of `op` takes, with the hint to take a part of it
package void withinTableRows(ref ScriptRun run, const Caveated!ComputedRecords set, string op)
{
    import std.format : format;

    const count = set.value.numbers.length;
    if (count > run.limits.tableRows)
        throw badArgument(op, format!"the set has %s records: a table takes %s at most"(count, run.limits.tableRows),
            format!"%s a part of it: set.slice(0, %s).%s(...)"(op, run.limits.tableRows, op));
}

// No arguments for `op`
private void noArguments(scope Value[] args, string op)
{
    if (args.length)
        throw badArgument(op, "it takes no arguments", "set." ~ op ~ "()");
}

// A record as a value of the program; null, its caveats kept by the run, if there is none
package Value record(ref Context context, ref ScriptRun run, const Caveated!(imported!"std.typecons".Nullable!RecordRef) found)
{
    if (found.value.isNull)
        return plainNull(context, run, found.caveats);
    return run.classes.record.wrap(context, JsRecord(Caveated!RecordRef(found.value.get, found.caveats)));
}

// The table `t` as a value of the program, its memory counted
package Value table(ref Context context, ref ScriptRun run, Caveated!Table t)
{
    hold(run, t.value.bytes);
    return run.classes.table.wrap(context, JsTable(t));
}

// The windows of time `w` as a value of the program, the memory of their times counted
package Value windows(ref Context context, ref ScriptRun run, Caveated!TimeWindows w)
{
    import domain.time_search : TimeInterval;

    hold(run, w.value.intervals.length * TimeInterval.sizeof);
    return run.classes.windows.wrap(context, JsWindows(w));
}

// A length of time of an argument: milliseconds, a fraction kept
package Elapsed durationOf(ref Value v, string op, string usage)
{
    if (!v.isNumber)
        throw badArgument(op, "a length of time is a number of milliseconds", usage);
    if (v.to!double < 0)
        throw badArgument(op, "a negative length of time", usage);
    return Elapsed(nsOf(v.to!double, op, usage));
}

// The spans `s` as a value of the program: their array counted
package Value spans(ref Context context, ref ScriptRun run, Caveated!SpanSet s)
{
    import log_algebra.spans : Span;

    hold(run, s.value.spans.length * Span.sizeof);
    return run.classes.spans.wrap(context, JsSpans(s));
}

// The table `t` of the rows of another table (sorted, sliced) as a value of the program: only its
// new array of rows counted, its rows and their cells are shared
package Value tableOfRows(ref Context context, ref ScriptRun run, Caveated!Table t)
{
    import log_algebra.table : Cell;

    hold(run, t.value.rowCount * (immutable(Cell)[]).sizeof);
    return run.classes.table.wrap(context, JsTable(t));
}


version (unittest)
{
    import domain.document_id : DocumentId;
    import log_script.script_api : logcatTime;
    import std.algorithm.searching : canFind;
    import log_script.script_run;
}

@("firstTimeUtc: with lastTimeUtc, the time of the first and the last record of a set, as milliseconds in arithmetic")
unittest
{
    assert(scalarOf!Moment(run(`return logs(1).firstTimeUtc();`)).ns == logcatTime(120));
    assert(scalarOf!Moment(run(`return logs(1).lastTimeUtc();`)).ns == logcatTime(123));
    assert(scalarOf!Moment(run(`return logs(1).where(col("tag").eq("Disk")).firstTimeUtc();`)).ns == logcatTime(122));
    assert(numberOf(run(`return logs(1).lastTimeUtc() - logs(1).firstTimeUtc();`)) == 3, "milliseconds");
    assert(numberOf(run(`return logs(1).firstTimeUtc() < logs(1).lastTimeUtc() ? 1 : 0;`)) == 1);
    assert(numberOf(run(`return +logs(1).firstTimeUtc();`)) == logcatTime(120) / 1_000_000);
    assert(errorOf(run(`return logs(1).firstTimeUtc(1);`)).where == "firstTimeUtc");
}

@("firstTimeUtc: null for an empty set, or for a log of no time but since boot")
unittest
{
    assert(isNone(run(`return logs(1).slice(0, 0).firstTimeUtc();`)));
    assert(isNone(run(`return logs(3).firstTimeUtc();`)) && isNone(run(`return logs(3).lastTimeUtc();`)));
}

@("firstTimeUtc: its caveats go with the time, or with the run when there is no time")
unittest
{
    assert(run(`return logs(2).firstTimeUtc();`).value.caveats.trimmed == [DocumentId(2)]);
    const none = run(`const t = logs(2).slice(9, 1).firstTimeUtc(); return t === null ? 1 : 0;`);
    assert(numberOf(none) == 1 && none.value.caveats.trimmed == [DocumentId(2)], "null tells no caveat: the run keeps it");
    const difference = run(`return logs(2).lastTimeUtc() - logs(2).firstTimeUtc();`);
    assert(difference.value.caveats.trimmed == [DocumentId(2)], "a number made of times keeps their caveats");
}

@("firstBootTimeMs: with lastBootTimeMs, the time since boot as milliseconds; null for a log of another time")
unittest
{
    assert(fractionOf(run(`return logs(3).firstBootTimeMs();`)) == 1500);
    assert(fractionOf(run(`return logs(3).lastBootTimeMs() - logs(3).firstBootTimeMs();`)) == 750);
    assert(isNone(run(`return logs(1).firstBootTimeMs();`)) && isNone(run(`return logs(3).slice(0, 0).lastBootTimeMs();`)));
    assert(errorOf(run(`return logs(3).firstBootTimeMs(1);`)).where == "firstBootTimeMs");
}

@("at: the record of a set at a position; null past its end")
unittest
{
    const record = scalarOf!RecordRef(run(`return logs(1).where(col("tag").eq("Disk")).at(1);`));
    assert(record.record == 3 && record.log.log == DocumentId(1));
    assert(isNone(run(`return logs(1).at(4);`)));
    foreach (code; [`return logs(1).at();`, `return logs(1).at(-1);`, `return logs(1).at("a");`, `return logs(1).at(1.5);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "at", code ~ ": " ~ error.message);
    }
}

@("materialize: the record and the values of the columns named of each record of a set; all, none named")
unittest
{
    import log_algebra.table : CellType, Field;
    import std.sumtype : match;

    const table = tableOf(run(`return logs(1).slice(1, 2).materialize(["tag", "level"]);`));
    assert(table.fields == [Field("record", CellType.integer), Field("col.tag", CellType.text),
        Field("col.level", CellType.text)]);
    assert(table.rowCount == 2 && table.cell(0, 0).match!((long n) => n == 1, _ => false)
        && table.cell(1, 1).match!((string s) => s == "Disk", _ => false));
    assert(tableOf(run(`return logs(1).materialize();`)).fields.length > 3, "every column");
    foreach (code; [`return logs(1).materialize("tag");`, `return logs(1).materialize([1]);`,
            `return logs(1).materialize(["nope"]);`, `return logs(1).materialize(["tag"], 1);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "materialize", code ~ ": " ~ error.message);
    }
}

@("materialize: a time since boot is a duration in nanoseconds since the boot")
unittest
{
    import log_algebra.table : CellType, Field;
    import std.sumtype : match;

    const table = tableOf(run(`return logs(3).materialize(["time"]);`));
    assert(table.fields == [Field("record", CellType.integer), Field("col.time", CellType.duration)]);
    assert(table.cell(1, 1).match!((long ns) => ns == 2_250_000_000, _ => false));
}

@("materialize: more columns named than the log has is a wrong argument, whatever the limit of rows")
unittest
{
    ScriptLimits limits;
    limits.tableRows = 1;
    assert(tableOf(run(`return logs(1).slice(0, 1).materialize(["tag", "level"]);`, limits)).fields.length == 3);
    const error = errorOf(run(`return logs(1).materialize(new Array(100).fill("tag"));`));
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "materialize" && error.message.canFind("columns"),
        error.message);
}

@("materialize: a set past the rows of a table is a wrong argument that says to slice it")
unittest
{
    ScriptLimits limits;
    limits.tableRows = 3;
    const error = errorOf(run(`return logs(1).materialize(["tag"]);`, limits));
    assert(error.kind == ScriptErrorKind.badArgument && error.hint.canFind("slice("), error.message);
    assert(tableOf(run(`return logs(1).slice(0, 3).materialize(["tag"]);`, limits)).rowCount == 3);
}

@("materialize: its tables count in the memory of values")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64 << 10;
    const error = errorOf(run(`const all = logs(1); for (;;) all.materialize();`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}
