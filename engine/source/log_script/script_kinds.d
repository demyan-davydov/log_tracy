//! The values of a program that are not record sets nor conditions: a time (Time: UTC as far
//! as its log can tell it, milliseconds in arithmetic), a record (Record: its number and its values),
//! a table (Table), windows of time (TimeWindows) and spans (SpanSet: their methods in script_spans),
//! and the methods of a record set that give some of them (firstTimeUtc, timeExtentUtc,
//! firstBootMs, at, toArray, select); and what an argument is read as: a time (momentOf,
//! bootNsOf), a length of time (durationOf), columns (columnIdsOf: a column as its id or col(id), or an array of
//! them; columnsOf: an array), the key of groupBy, blocks and
//! gapRuns (keyOf, regexKeyOf, extract's too); how its values are written out by JSON.stringify
//! (toJSON: a time as UTC text, a record as its log and number, windows, spans and a table refused; a set is
//! script_api's); the values of
//! the records of a set as objects of the program (valuesOfRows: r.values, toArray) and a cell of a table as a
//! value (cellValue, of the rows of script_tables too);
//! and the time since boot by a column of a log other than its axis (bootColumnOf, bootRange: the
//! timestamp of DLT). Their calls go through the adapter of script_api (guarded) like the others.
module log_script.script_kinds;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.cells : recordNumberField;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : badArgument;
import log_algebra.key : Key;
import log_algebra.spans : SpanSet;
import log_algebra.table : Cell, CellType, NoValue, Table;
import log_algebra.time_windows : TimeWindows;
import log_algebra.value : Elapsed, milliseconds, Moment, RecordRef;
import log_algebra.log_ref : LogRef;
import log_algebra.record_node : RecordNode;
import log_script.script_api : checkPredicate, force, recordAt, clockNow, guarded, hold, holdNodes, lastOf, JsRecords, plain, plainNull, position, regexOfValue,
    positionInSet, ScriptRun, textOf;
import quickjs_ng;
import std.typecons : Nullable;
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

//! A table of a program: set.select(columns)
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
    return guarded(context, "at", (ref ScriptRun run) {
        import log_script.script_api : atPosition, notBelowZeroWhileLoading;

        enum usage = "set.at(0): the first record of the set; set.at(-1): the last";
        if (args.length != 1)
            throw badArgument("at", "it takes a position", usage);
        const k = atPosition(args[0], usage);
        if (k >= 0)
            return record(context, run, recordAt(run, self.node, cast(size_t) k, "at"));
        notBelowZeroWhileLoading(run, self.node, args[0], "at", "a position");
        if (k == -1)
            return record(context, run, recordAt(run, lastOf(run, self), 0, "at"));
        // from the end: the last records, without the count of the set
        holdNodes(run, 1);
        const last = RecordNode.sliceByCount(self.node, cast(size_t) (-k - 1), 1, true);
        return record(context, run, recordAt(run, last, 0, "at"));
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
        const set = force(run, self.node, op);
        if (clockNow(run, self.node.log).bootTimeOnly)
            return plainNull(context, run, set.caveats);
        auto time = edgeTime(run, set, first, op);
        if (time.value.isNull)
            return plainNull(context, run, time.caveats);
        return run.classes.moment.wrap(context, JsMoment(Caveated!Moment(time.value.get, time.caveats)));
    });
}

// The least and the most time of a set, UTC, as {min, max, from, to}: min and max times or null (no record has
// one), from and to the first and the last record of the log read for them (log_algebra/aggregates.MomentExtent:
// not the set's own bounds), null if it had none; null instead of the object for a log whose time is since boot alone
package Value timeExtentUtcMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : timeExtent;

    return guarded(context, "timeExtentUtc", (ref ScriptRun run) {
        enum op = "timeExtentUtc";
        noArguments(args, op);
        const set = force(run, self.node, op);
        if (clockNow(run, self.node.log).bootTimeOnly)
            return plainNull(context, run, set.caveats);
        const found = timeExtent(run.host.logs, set, op);
        Value timeOf(const Nullable!Moment time)
        {
            if (time.isNull)
                return plainNull(context, run, found.caveats);
            return run.classes.moment.wrap(context, JsMoment(Caveated!Moment(time.get, found.caveats)));
        }

        auto extent = context.newObject();
        extent["min"] = timeOf(found.value.min);
        extent["max"] = timeOf(found.value.max);
        const read = found.value; // [from, end): the last record is end - 1
        const any = read.end > read.from;
        // the first and the last record read, both in (from and to until 2026-12-20: to was the last, not after it)
        extent["first"] = any ? plain(context, run, read.from, found.caveats) : plainNull(context, run, found.caveats);
        extent["last"] = any ? plain(context, run, read.end - 1, found.caveats) : plainNull(context, run, found.caveats);
        return extent;
    });
}

// set.firstBootMs() and lastBootMs(): firstBootTimeMs and lastBootTimeMs until 2026-12-20, shorter as the other
// times of a set are named (docs/stories/top-messages-pages.md)
package Value firstBootMsMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return bootTime(context, self, args, "firstBootMs", true);
}

package Value lastBootMsMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return bootTime(context, self, args, "lastBootMs", false);
}

// The time since boot of the first or the last record of a set with one, in milliseconds: on the
// axis of a log whose time is since boot (dmesg), else by its column of a time since boot (the
// timestamp of DLT, log_core/column_lookup.bootDurationColumn); null for a log of neither
private Value bootTime(ref Context context, ref JsRecords self, scope Value[] args, string op, bool first)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_core.log_message : TimeKind;

    return guarded(context, op, (ref ScriptRun run) {
        noArguments(args, op);
        const clock = clockNow(run, self.node.log);
        if (clock.reading == TimeKind.SinceBoot)
        {
            auto time = edgeTime(run, force(run, self.node, op), first, op);
            if (time.value.isNull)
                return plainNull(context, run, time.caveats);
            return plain(context, run, milliseconds(clock.ofAxis(time.value.get.ns)), time.caveats);
        }
        const column = bootColumnOf(run, self.node.log, op);
        if (column is null)
            return plainNull(context, run, force(run, self.node, op).caveats);
        auto edge = bootEdge(run, self.node, column, first, op);
        if (edge.value.isNull)
            return plainNull(context, run, edge.caveats);
        return plain(context, run, milliseconds(edge.value.get), edge.caveats);
    });
}

// The id of the column of the time since boot of the log of `set` other than its axis (the
// timestamp of DLT: a duration since boot); null if it has none
package string bootColumnOf(ref ScriptRun run, const LogRef log, string op)
{
    import log_core.column_lookup : bootDurationColumn;

    const columns = run.host.logs.outline(log.log, op).columns;
    const at = bootDurationColumn(columns);
    return at >= 0 ? columns[at].id : null;
}

// The records of `set` whose time since boot in the column `column` is in [fromNs, toNs)
// nanoseconds: those without one left out. Both bounds go up to whole units of the column, so a
// bound between two units takes in no record outside it
package RecordNode bootRange(ref ScriptRun run, const RecordNode set, string column, long fromNs, long toNs, string op)
{
    import log_algebra.predicate : Predicate;
    import log_core.condition_values : ModelValue;
    import std.algorithm : find;
    import std.format : format;

    const columns = run.host.logs.outline(set.log.log, op).columns;
    const found = columns.find!(c => c.id == column);
    const perSecond = found.length && found[0].unitsPerSecond > 0 ? found[0].unitsPerSecond : 1;
    const unitNs = perSecond >= 1_000_000_000 ? 1 : 1_000_000_000 / perSecond;
    // A bound of a duration is in milliseconds: a whole number of units, written exactly
    static string milliseconds(long units, long unitNs)
    {
        const ns = units * unitNs, size = ns < 0 ? -ns : ns;
        return format!"%s%d.%06d"(ns < 0 ? "-" : "", size / 1_000_000, size % 1_000_000);
    }
    static long upToUnit(long ns, long unitNs) => ns / unitNs + (ns % unitNs > 0 ? 1 : 0);
    const fromUnits = upToUnit(fromNs, unitNs), lastUnits = upToUnit(toNs, unitNs) - 1;
    if (lastUnits < fromUnits) // both within one unit: no record is
        return RecordNode.sliceByCount(set, 0, 0);
    const p = Predicate.range(column, ModelValue(milliseconds(fromUnits, unitNs)),
        ModelValue(milliseconds(lastUnits, unitNs)));
    checkPredicate(run, set, p, op);
    return RecordNode.where(set, p);
}

// The time since boot in the column `column` of the first or the last record of `set` with one,
// in nanoseconds: the record found by a scan, its cell read
private Caveated!(Nullable!long) bootEdge(ref ScriptRun run, const RecordNode set, string column, bool first,
    string op)
{
    import log_algebra.aggregates : materialize;
    import std.sumtype : match;

    enum long most = long.max / 2; // any time since boot
    const end = column ~ (first ? "/first" : "/last");
    auto known = set in run.bootEdges;
    auto tree = known is null ? null : end in *known;
    if (tree is null)
    {
        const made = RecordNode.sliceByCount(bootRange(run, set, column, 0, most, op), 0, 1, !first);
        holdNodes(run, run.uses.addTree(made)); // built on `set` as a value of the program would be
        run.bootEdges.require(set)[end] = made;
        tree = end in run.bootEdges[set];
    }
    const one = force(run, tree.get, op);
    if (one.value.numbers.length == 0)
        return Caveated!(Nullable!long)(Nullable!long.init, one.caveats);
    const row = materialize(run.host.logs, one, [column], 0, 1);
    Nullable!long ns;
    if (row.value.rowCount == 1)
        row.value.cell(0, 1).match!((long units) { ns = units; }, (_) {});
    return Caveated!(Nullable!long)(ns, row.caveats);
}

// The time on the axis of the first or the last record of `set` with one; an error names `op`, the method asked
private auto edgeTime(ref ScriptRun run, const Caveated!ComputedRecords set, bool first, string op)
{
    import log_algebra.aggregates : firstTime, lastTime;

    return first ? firstTime(run.host.logs, set, op) : lastTime(run.host.logs, set, op);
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
    throw badArgument(op, "a time since boot is a number of milliseconds (set.firstBootMs())", usage);
}

// `ms` milliseconds in nanoseconds, the fraction kept. A double holds a time of these years in
// milliseconds to ~0.24 µs only: the microsecond nearer than half its step is the one it stands
// for (a time of a log given back as a number: `+w.at(0).to`), a small number stays exact
package long nsOf(double ms, string op, string usage)
{
    import std.math : abs, floor, isFinite, nextUp, round;

    enum limit = double(long.max / 1_000_000 - 1);
    if (!isFinite(ms) || ms > limit || ms < -limit)
        throw badArgument(op, "a time is a finite number of milliseconds, within 292 years of its zero", usage);
    const whole = floor(ms);
    const ns = cast(long) whole * 1_000_000 + cast(long) round((ms - whole) * 1e6);
    const stepNs = (nextUp(abs(ms)) - abs(ms)) * 1e6;
    const micro = ns - ns % 1000 + (abs(ns % 1000) >= 500 ? (ns < 0 ? -1000 : 1000) : 0);
    return abs(ns - micro) <= stepNs / 2 + 0.5 ? micro : ns; // + the half of the nanosecond rounded
}

@("nsOf: milliseconds in nanoseconds; a time of these years to the microsecond its double stands for")
unittest
{
    foreach (k; 0 .. 2000)
    {
        const us = 1_700_000_000_123_000L + k * 7;
        assert(nsOf(us / 1000.0, "t", "u") == us * 1000, "a time of microseconds given back as a number");
    }
    assert(nsOf(0.000001, "t", "u") == 1, "a small number: to the nanosecond");
    assert(nsOf(1.5, "t", "u") == 1_500_000 && nsOf(-1.5, "t", "u") == -1_500_000);
}

// A time written out by JSON.stringify, and its text (toString: String(t), `${t}`, Date.parse(t)): ISO 8601 UTC, as
// an answer writes it (utils/iso_time); its caveats kept by the run. The text, and the methods of a string over it
// (log_script.script_library), because models read a time as the text an answer shows (t.slice(11, 19)): a time
// without them was a TypeError (docs/experiments/2026-12-18-mcp-assist.md, runs 6 and 7)
package Value timeToJsonMethod(Context context, ref JsMoment self, scope Value[] args)
{
    import utils.iso_time : isoUtcText;

    return guarded(context, "toJSON", (ref ScriptRun run) {
        run.tally.caveats = run.tally.caveats.join(self.time.caveats);
        return context.make(isoUtcText(self.time.value.ns));
    });
}

// r.number of a record (set.at(k)): its number in its log, as an answer shows it
package Value recordNumberProperty(Context context, ref JsRecord self)
{
    return guarded(context, recordNumberField, (ref ScriptRun run) => plain(context, run, cast(double) self.record.value.record,
        self.record.caveats));
}

//! @returns an array of the program of the values of the columns of each record of `set`, an object by the ids of
//! the columns, read at once (one materialize); an empty object for a record that can't be decoded. An array of JS,
//! not of D: the collector of D would free a value of JS behind its runtime's back
package Value valuesOfRows(ref Context context, ref ScriptRun run, const Caveated!ComputedRecords set)
{
    import log_algebra.aggregates : materialize;
    import log_algebra.cells : columnOfField;
    import std.algorithm.searching : countUntil;
    import std.sumtype : match;

    const n = set.value.numbers.length;
    const t = materialize(run.host.logs, set, null, 0, n);
    const numberField = t.value.fields.countUntil!(f => f.name == recordNumberField);
    auto rows = context.newArray();
    size_t k = 0;
    foreach (row; 0 .. t.value.rowCount)
    {
        const number = t.value.cell(row, numberField).match!((long x) => cast(ulong) x, (ref const _) => ulong.max);
        while (k < n && set.value.numbers.at(k) < number) // the records without a row: not decoded
            rows[k++] = context.newObject();
        if (k == n)
            break;
        auto values = context.newObject();
        foreach (i, ref field; t.value.fields)
            if (const column = columnOfField(field.name))
                values[column] = cellValue(context, run, t.value.cell(row, i), field.type, t.caveats);
        rows[k++] = values;
    }
    foreach (rest; k .. n)
        rows[rest] = context.newObject();
    return rows;
}

// A cell of a table of the caveats `caveats` as a value of the program: a number, a string, a time,
// a record set, null; a time since boot (a duration) in milliseconds
package Value cellValue(ref Context context, ref ScriptRun run, ref const Cell cell, CellType type,
    const Caveats caveats)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.value : milliseconds, Moment;
    import std.sumtype : match;

    return cell.match!((NoValue _) => plainNull(context, run, caveats), (long n) {
        final switch (type)
        {
        case CellType.time:
            return run.classes.moment.wrap(context, JsMoment(Caveated!Moment(Moment(n), caveats)));
        case CellType.duration:
            return plain(context, run, milliseconds(n), caveats);
        case CellType.integer:
        case CellType.text:
        case CellType.records:
            return plain(context, run, cast(double) n, caveats);
        }
    }, (string text) {
        run.tally.caveats = run.tally.caveats.join(caveats);
        return context.make(text);
    }, (ref const ComputedRecords set) => run.classes.records.wrap(context, // not through records(): its memory is
        JsRecords(RecordNode.of(set, caveats)))); // counted with the table, and a leaf has no edges for run.uses
}

// r.values of a record (set.at(k)): the values of its columns by their ids, as an answer shows them; read when
// asked, one record (the record keeps them: log_script.script_library; r.row there too)
package Value recordValuesProperty(Context context, ref JsRecord self)
{
    return guarded(context, "values", (ref ScriptRun run) {
        const r = self.record;
        const one = RecordNode.range(RecordNode.all(r.value.log), r.value.record, r.value.record + 1UL, r.caveats);
        return valuesOfRows(context, run, force(run, one, "values"))[0];
    });
}

// A record written out by JSON.stringify: the id of its log and its number, named as in an answer; its caveats kept by the run
package Value recordToJsonMethod(Context context, ref JsRecord self, scope Value[] args)
{
    return guarded(context, "toJSON", (ref ScriptRun run) {
        run.tally.caveats = run.tally.caveats.join(self.record.caveats);
        auto written = context.newObject();
        written["logId"] = context.make(cast(double) self.record.value.log.log.toInt);
        written[recordNumberField] = context.make(cast(double) self.record.value.record);
        return written;
    });
}

// What JSON.stringify of a value of many records (windows, spans, a table; a set is its summary) refuses: written
// out it would be its fields, nothing a program can read
package Value refusedToJsonMethod(T)(Context context, ref T self, scope Value[] args)
{
    return guarded(context, "toJSON", (ref ScriptRun run) {
        throw badArgument("toJSON", "a value of many records is not written out as JSON",
            "return it from the program, or write out its count() or its items: at(k)");
        return Value.init;
    });
}

// A time in arithmetic: its milliseconds since the epoch, its caveats kept by the run
package Value valueOfMethod(Context context, ref JsMoment self, scope Value[] args)
{
    return guarded(context, "valueOf", (ref ScriptRun run) => plain(context, run, milliseconds(self.time.value.ns),
        self.time.caveats));
}

// set.toArray() of the engine: [the records of a small set as records of the program, the values of each], read at
// once; log_script.script_library gives each record its values and the array of records to the program, as a model
// walks a set (for...of, map, filter); no more than a table has rows
package Value toArrayMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import std.format : format;

    return guarded(context, "toArray", (ref ScriptRun run) {
        if (args.length)
            throw badArgument("toArray", "it takes no arguments", "set.toArray()");
        const set = force(run, self.node, "toArray");
        const n = set.value.numbers.length, most = run.limits.tableRows;
        if (n > most)
            throw badArgument("toArray", format!"the set has %s records: it is walked as an array of %s at most"(n,
                most), format!"narrow it with where(), or walk a part: set.slice(0, %s)"(most));
        auto records = context.newArray();
        foreach (k; 0 .. n)
            records[k] = record(context, run, Caveated!(Nullable!RecordRef)(
                Nullable!RecordRef(RecordRef(set.value.reading.log, set.value.numbers.at(k))), set.caveats));
        auto pair = context.newArray();
        pair[0] = records;
        pair[1] = valuesOfRows(context, run, set);
        return pair;
    });
}

// set.select(columns): a table of the records and the values of their columns. It was materialize: a word of how it is
// computed, not of what it gives (2026-12-20, docs/stories/top-messages-pages.md)
package Value selectMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : materialize;

    return guarded(context, "select", (ref ScriptRun run) {
        enum op = "select", usage = `set.select(["time", "payload"]); every column: set.select()`;
        if (args.length > 1 || (args.length == 1 && !args[0].isArray))
            throw badArgument(op, "it takes an array of the ids of columns, or nothing", usage);
        const columns = args.length == 1 ? columnsOf(run, self, args[0], true, op, usage) : null;
        const set = force(run, self.node, op);
        withinTableRows(run, set, op);
        return table(context, run, materialize(run.host.logs, set, columns, 0, run.limits.tableRows));
    });
}

// The ids of the columns of the array `v`, each its id or col(id), no more than the log of `self` has; none only if
// `canBeNone`
package immutable(string)[] columnsOf(ref ScriptRun run, ref JsRecords self, ref Value v, bool canBeNone, string op,
    string usage)
{
    import std.format : format;

    if (!v.isArray)
        throw badArgument(op, "the columns are an array of their ids", usage);
    // Each column named once at most: no more than the log has, checked before they are copied
    const n = v.length;
    const has = run.host.logs.outline(self.node.log.log, op).columns.length;
    if ((n == 0 && !canBeNone) || n > has)
        throw badArgument(op, n == 0 ? "no column named" : format!"%s columns named: the log has %s"(n, has), usage);
    immutable(string)[] ids;
    foreach (i; 0 .. cast(size_t) n)
        ids ~= columnIdOf(run, v[i], op, usage);
    return ids;
}

// The ids of the columns `v` names: one column (its id or col(id)) or an array of them; none (undefined) if
// `canBeNone`. Models wrote groupBy(col("app")) where an id was taken (docs/stories/top-messages-pages.md, the
// errors of a series): a column is taken alike wherever one is
package immutable(string)[] columnIdsOf(ref ScriptRun run, ref JsRecords self, ref Value v, bool canBeNone,
    string op, string usage)
{
    if (canBeNone && v.isUndefined)
        return null;
    if (namesColumn(run, v))
        return [columnIdOf(run, v, op, usage)];
    return columnsOf(run, self, v, canBeNone, op, usage);
}

// Whether `v` names one column: its id or col(id)
private bool namesColumn(ref ScriptRun run, Value v)
{
    return v.isString || !run.classes.column.tryUnwrap(v).isNull;
}

// The id of the column `v` names (namesColumn), refused otherwise
private string columnIdOf(ref ScriptRun run, Value v, string op, string usage)
{
    if (v.isString)
        return textOf(run, v, op);
    auto column = run.classes.column.tryUnwrap(v);
    if (column.isNull)
        throw badArgument(op, `a column is its id or col(id): "app", col("app")`, usage);
    return column.get.id;
}

// The key of `key` (a column, an array of columns, or a regular expression), `group` (of an
// expression: the number or the name of its group) and `column` (of an expression: the column it
// is looked for in; undefined: the text of the record): the key of groupBy, blocks and gapRuns.
// An expression is looked for in the opening and the closing record of a block alike
package Key keyOf(ref ScriptRun run, ref JsRecords self, Value key, Value group, Value column, string op,
    string usage)
{
    if (namesColumn(run, key) || key.isArray)
    {
        if (!group.isUndefined || !column.isUndefined)
            throw badArgument(op, "a group and a column go with a regular expression, not with columns", usage);
        return Key.byColumns(columnIdsOf(run, self, key, false, op, usage));
    }
    auto found = regexOfValue(run, key, op);
    if (found.isNull)
        throw badArgument(op, "a key is a column, an array of columns, or a regular expression and its group", usage);
    return regexKeyOf(run, found.get, group, column, op, usage);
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
        inColumn = columnIdOf(run, column, op, usage);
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

// The time `ns` of a value for the program: a Time; `sinceBoot`: milliseconds since boot, a number (of a log whose time is
// since boot alone, LogClock.bootTimeOnly: it is no date)
package Value timeValue(ref Context context, ref ScriptRun run, long ns, bool sinceBoot, const Caveats caveats)
{
    if (sinceBoot)
        return plain(context, run, ns / 1e6, caveats);
    return run.classes.moment.wrap(context, JsMoment(Caveated!Moment(Moment(ns), caveats)));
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
    assert(scalarOf!Moment(run(`return openLogById(1).records().firstTimeUtc();`)).ns == logcatTime(120));
    assert(scalarOf!Moment(run(`return openLogById(1).records().lastTimeUtc();`)).ns == logcatTime(123));
    assert(scalarOf!Moment(run(`return openLogById(1).records().where(col("tag").eq("Disk")).firstTimeUtc();`)).ns == logcatTime(122));
    assert(numberOf(run(`return openLogById(1).records().lastTimeUtc() - openLogById(1).records().firstTimeUtc();`)) == 3, "milliseconds");
    assert(numberOf(run(`return openLogById(1).records().firstTimeUtc() < openLogById(1).records().lastTimeUtc() ? 1 : 0;`)) == 1);
    assert(numberOf(run(`return +openLogById(1).records().firstTimeUtc();`)) == logcatTime(120) / 1_000_000);
    assert(errorOf(run(`return openLogById(1).records().firstTimeUtc(1);`)).where == "firstTimeUtc");
}

@("firstTimeUtc: null for an empty set, or for a log of no time but since boot")
unittest
{
    assert(isNone(run(`return openLogById(1).records().slice(0, 0).firstTimeUtc();`)));
    assert(isNone(run(`return openLogById(3).records().firstTimeUtc();`)) && isNone(run(`return openLogById(3).records().lastTimeUtc();`)));
}

@("timeExtentUtc: the least and the most time of a set, UTC, and the records of its log read")
unittest
{
    enum extent = `const e = openLogById(1).records().timeExtentUtc(); `;
    assert(numberOf(run(extent ~ `return e.max - e.min;`)) == 3, "milliseconds");
    assert(scalarOf!Moment(run(extent ~ `return e.min;`)).ns == logcatTime(120));
    assert(numberOf(run(extent ~ `return e.first * 10 + e.last + (e.from === undefined ? 0 : 100);`)) == 3,
        "records 0 to 3 of the log, both in");
    assert(numberOf(run(`const e = openLogById(1).records().where(col("tag").eq("Disk")).timeExtentUtc(); `
        ~ `return e.max - e.min;`)) == 1, "of a set");
    const none = run(`const e = openLogById(1).records().slice(0, 0).timeExtentUtc(); `
        ~ `return e.min === null && e.max === null ? e.last : -1;`);
    assert(numberOf(none) == 3, "an empty set: no time, the records of the log read all the same");
    assert(errorOf(run(`return openLogById(1).records().timeExtentUtc(1);`)).where == "timeExtentUtc");
}

@("timeExtentUtc: null for a log of no time but since boot; a stream whose head went tells its first record left")
unittest
{
    assert(isNone(run(`return openLogById(3).records().timeExtentUtc();`)));
    const trimmed = run(`const e = openLogById(2).records().timeExtentUtc(); `
        ~ `return e.first === openLogById(2).firstRecordNumber() ? e.first : -1;`);
    assert(numberOf(trimmed) > 0 && trimmed.value.caveats.trimmed == [DocumentId(2)]);
}

@("firstTimeUtc: its caveats go with the time, or with the run when there is no time")
unittest
{
    assert(run(`return openLogById(2).records().firstTimeUtc();`).value.caveats.trimmed == [DocumentId(2)]);
    const none = run(`const t = openLogById(2).records().slice(9, 10).firstTimeUtc(); return t === null ? 1 : 0;`);
    assert(numberOf(none) == 1 && none.value.caveats.trimmed == [DocumentId(2)], "null tells no caveat: the run keeps it");
    const difference = run(`return openLogById(2).records().lastTimeUtc() - openLogById(2).records().firstTimeUtc();`);
    assert(difference.value.caveats.trimmed == [DocumentId(2)], "a number made of times keeps their caveats");
}

@("toJSON: a time as ISO 8601 UTC, as an answer writes it; its caveats go with the run")
unittest
{
    import utils.iso_time : isoUtcText;

    const json = errorOf(run(`throw new Error(JSON.stringify({t: openLogById(1).records().firstTimeUtc()}));`));
    assert(json.message == `Error: {"t":"` ~ isoUtcText(logcatTime(120)) ~ `"}`, json.message);
    const kept = run(`JSON.stringify(openLogById(2).records().firstTimeUtc()); return 1;`);
    assert(numberOf(kept) == 1 && kept.value.caveats.trimmed == [DocumentId(2)], "the caveat of a time written out");
}

@("toJSON: a record as its log and number")
unittest
{
    const record = errorOf(run(`throw new Error(JSON.stringify(openLogById(1).records().at(1)));`));
    assert(record.message == `Error: {"logId":1,"number":1}`, record.message);
}

@("toJSON: windows, spans or a table is a wrong argument (a set is its count, first and last)")
unittest
{
    foreach (value; [`openLogById(1).records().around(0, 1)`, `openLogById(1).records().gapRuns(0)`, `openLogById(1).records().groupBy("tag")`])
    {
        const error = errorOf(run(`JSON.stringify(` ~ value ~ `); return 1;`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "toJSON" && error.hint.length > 0,
            value ~ ": " ~ error.message);
    }
}

@("firstBootMs: with lastBootMs, the time since boot as milliseconds; null for a log of another time")
unittest
{
    assert(fractionOf(run(`return openLogById(3).records().firstBootMs();`)) == 1500);
    assert(fractionOf(run(`return openLogById(3).records().lastBootMs() - openLogById(3).records().firstBootMs();`)) == 750);
    assert(isNone(run(`return openLogById(1).records().firstBootMs();`)) && isNone(run(`return openLogById(3).records().slice(0, 0).lastBootMs();`)));
    assert(errorOf(run(`return openLogById(3).records().firstBootMs(1);`)).where == "firstBootMs");
}

@("firstBootMs: the trees it keeps for the run count in the memory of values")
unittest
{
    import log_script.script_api : nodeBytes;
    import std.format : format;

    enum sets = 50;
    ScriptLimits limits;
    limits.valueBytes = 2 * sets * nodeBytes; // the sets alone fit; with a tree of two nodes kept for each, they don't
    enum code = `const all = openLogById(1).records(), sets = [];
        for (let i = 0; i < %d; ++i) sets.push(all.slice(0, i + 1));
        %s
        return 1;`;
    assert(numberOf(runOnDlt(format!code(sets, ""), true, limits)) == 1);
    const error = errorOf(runOnDlt(format!code(sets, "for (const s of sets) s.firstBootMs();"), true, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("firstBootMs: of DLT, by its timestamp: the first and the last record with one")
unittest
{
    assert(fractionOf(runOnDlt(`return openLogById(1).records().firstBootMs();`)) == 1500);
    assert(fractionOf(runOnDlt(`return openLogById(1).records().lastBootMs();`)) == 2250);
    assert(isNone(runOnDlt(`return openLogById(1).records().slice(3, 4).firstBootMs();`)), "no record of the set has one");
    assert(scalarOf!Moment(runOnDlt(`return openLogById(1).records().firstTimeUtc();`)).ns == 1000L * 1_000_000_000,
        "its time of storage as before");
    assert(fractionOf(runOnDlt(`return openLogById(1).records().firstBootMs();`, false)) == 1500, "no storage header: no time but it");
}

@("at: below 0 from the end, as an array's at; null before the first")
unittest
{
    assert(scalarOf!RecordRef(run(`return openLogById(1).records().at(-1);`)).record == 3);
    assert(scalarOf!RecordRef(run(`return openLogById(1).records().at(-4);`)).record == 0);
    assert(scalarOf!RecordRef(run(`return openLogById(1).records().where(col("tag").eq("Net")).at(-2);`)).record == 0);
    assert(isNone(run(`return openLogById(1).records().at(-5);`)));
}

@("at: the record of a set at a position; null past its end")
unittest
{
    const record = scalarOf!RecordRef(run(`return openLogById(1).records().where(col("tag").eq("Disk")).at(1);`));
    assert(record.record == 3 && record.log.log == DocumentId(1));
    assert(isNone(run(`return openLogById(1).records().at(4);`)));
    foreach (code; [`return openLogById(1).records().at();`, `return openLogById(1).records().at("a");`, `return openLogById(1).records().at(1.5);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "at", code ~ ": " ~ error.message);
    }
}

@("a record: its number, the values of its columns, and its row as an answer writes it, as a model reads them")
unittest
{
    enum one = `const r = openLogById(1).records().at(1);`;
    assert(numberOf(run(one ~ `return r.number;`)) == 1);
    assert(numberOf(run(one ~ `return r.values.tag === "Net" && r.row.values.tag === "Net" && r.row.number === 1 ? 1 : 0;`)) == 1);
    assert(numberOf(run(one ~ `return Object.keys(r.values).includes("payload") ? 1 : 0;`)) == 1, "the ids of the columns");
    assert(numberOf(run(one ~ `return typeof r.values.time === "string" ? 0 : 1;`)) == 1, "a time an object of time");
}

@("record: the old name of a record's number is an error that says the new one, of a record and of a row")
unittest
{
    enum all = `const s = openLogById(1).records();`;
    foreach (code; [`return s.at(1).record;`, `return s.at(1).row.record;`, `return s.select(["tag"]).at(1).record;`,
            `return s.select(["tag"]).map(r => r.record.number);`, `return s.extract(re("id=(\\d+)"), 1).rows[0].record;`])
    {
        const error = errorOf(run(all ~ code));
        assert(error.message.canFind(".number"), code ~ ": " ~ error.message);
    }
    assert(numberOf(run(all ~ `const r = s.select(["tag"]).at(1);
        return Object.keys(r).join() === "number,values" && !JSON.stringify(r).includes("record") ? 1 : 0;`)) == 1,
        "the old name is not a field of a row");
    assert(numberOf(run(all ~ `return s.groupBy("tag").at(0).record === undefined ? 1 : 0;`)) == 1,
        "a row of no record has none");
}

@("a time: its text the ISO of an answer, and the methods of a string on it, as a model reads a time; arithmetic stays")
unittest
{
    enum t = `const t = openLogById(1).records().at(1).values.time, iso = JSON.stringify(t).slice(1, -1);`;
    assert(numberOf(run(t ~ "return String(t) === iso && `${t}` === iso ? 1 : 0;")) == 1, "its text");
    assert(numberOf(run(t ~ `return t.slice(11, 19) === iso.slice(11, 19) && t.includes("T") && t.startsWith(iso.slice(0, 4))`
        ~ ` && t.replace("T", " ") === iso.replace("T", " ") && t.length === iso.length ? 1 : 0;`)) == 1, "a string's methods");
    assert(numberOf(run(t ~ `return Date.parse(t) === Math.floor(+t) && t - t === 0 ? 1 : 0;`)) == 1, "parsed; arithmetic");
}

@("select: the record and the values of the columns named of each record of a set; all, none named")
unittest
{
    import log_algebra.table : CellType, Field;
    import std.sumtype : match;

    const table = tableOf(run(`return openLogById(1).records().slice(1, 3).select(["tag", "level"]);`));
    assert(table.fields == [Field("number", CellType.integer), Field("values.tag", CellType.text),
        Field("values.level", CellType.text)]);
    assert(table.rowCount == 2 && table.cell(0, 0).match!((long n) => n == 1, _ => false)
        && table.cell(1, 1).match!((string s) => s == "Disk", _ => false));
    import std.algorithm : map;
    import std.array : array;

    const columns = run(`return openLogById(1).columns().map(c => c.id);`).result.items;
    assert(columns.length > 2);
    assert(tableOf(run(`return openLogById(1).records().select();`)).fields.map!(f => f.name).array
        == ["number"] ~ columns.map!(c => "values." ~ c.text).array, "every column");
    foreach (code; [`return openLogById(1).records().select("tag");`, `return openLogById(1).records().select([1]);`,
            `return openLogById(1).records().select(["nope"]);`, `return openLogById(1).records().select(["tag"], 1);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "select", code ~ ": " ~ error.message);
    }
}

@("select: a time since boot is a duration in nanoseconds since the boot")
unittest
{
    import log_algebra.table : CellType, Field;
    import std.sumtype : match;

    const table = tableOf(run(`return openLogById(3).records().select(["time"]);`));
    assert(table.fields == [Field("number", CellType.integer), Field("values.time", CellType.duration)]);
    assert(table.cell(1, 1).match!((long ns) => ns == 2_250_000_000, _ => false));
}

@("select: more columns named than the log has is a wrong argument, whatever the limit of rows")
unittest
{
    ScriptLimits limits;
    limits.tableRows = 1;
    assert(tableOf(run(`return openLogById(1).records().slice(0, 1).select(["tag", "level"]);`, limits)).fields.length == 3);
    const error = errorOf(run(`return openLogById(1).records().select(new Array(100).fill("tag"));`));
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "select" && error.message.canFind("100"),
        "how many were named: " ~ error.message);
}

@("select: a set past the rows of a table is a wrong argument that says to slice it")
unittest
{
    ScriptLimits limits;
    limits.tableRows = 3;
    const error = errorOf(run(`return openLogById(1).records().select(["tag"]);`, limits));
    assert(error.kind == ScriptErrorKind.badArgument && error.hint.canFind("slice("), error.message);
    assert(tableOf(run(`return openLogById(1).records().slice(0, 3).select(["tag"]);`, limits)).rowCount == 3);
}

@("select: its tables count in the memory of values")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64 << 10;
    const error = errorOf(run(`const all = openLogById(1).records(); for (;;) all.select();`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}
