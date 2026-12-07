//! The methods of a record set of a program that give a set of the same log: first and last of a
//! predicate; union, intersection and difference with another set; the records after or before a
//! record, numbered [from, to), from a time to a time (timeRange, timeRangeBootMs); and the position
//! of a record in a set (rank). Their calls go through the adapter of script_api (guarded) like the others.
module log_script.script_sets;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : badArgument;
import log_algebra.value : Moment;
import log_script.script_api : clockNow, guarded, JsRecords, plain, plainNull, position, records,
    ScriptRun;
import log_script.script_kinds : bootColumnOf, bootNsOf, bootRange, momentOf;
import quickjs_ng;

package Value firstMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : first;

    return guarded(context, "first", (ref ScriptRun run) {
        enum usage = `set.first(col("tag").eq("net"), 3): the first 3 records of the set it matches`;
        auto of = matching(run, args, "first", usage);
        return records(context, run, first(run.logs, self.set, of.predicate, of.count));
    });
}

package Value lastMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : last;

    return guarded(context, "last", (ref ScriptRun run) {
        enum usage = `set.last(col("tag").eq("net"), 3): the last 3 records of the set it matches`;
        auto of = matching(run, args, "last", usage);
        return records(context, run, last(run.logs, self.set, of.predicate, of.count));
    });
}

package Value unionMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : unite;

    return joined!unite(context, self, args, "union", "a.union(b): the records of a or b");
}

package Value intersectionMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : intersect;

    return joined!intersect(context, self, args, "intersection", "a.intersection(b): the records of both a and b");
}

package Value differenceMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : subtract;

    return joined!subtract(context, self, args, "difference", "a.difference(b): the records of a not in b");
}

// A set of `self` and another set of its log by the operation `join` of the engine
private Value joined(alias join)(ref Context context, ref JsRecords self, scope Value[] args, string op,
    string usage)
{
    return guarded(context, op, (ref ScriptRun run) {
        if (args.length == 1)
        {
            auto other = run.classes.records.tryUnwrap(args[0]);
            if (!other.isNull)
                return records(context, run, join(self.set, other.get.set));
        }
        throw badArgument(op, "it takes a record set", usage);
    });
}

package Value afterMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : after;

    return cut!after(context, self, args, "after", "set.after(r): the records of the set after the record r");
}

package Value beforeMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : before;

    return cut!before(context, self, args, "before", "set.before(r): the records of the set before the record r");
}

// The records of `self` on one side of a record by the operation `side` of the engine
private Value cut(alias side)(ref Context context, ref JsRecords self, scope Value[] args, string op,
    string usage)
{
    return guarded(context, op, (ref ScriptRun run) {
        if (args.length != 1)
            throw badArgument(op, "it takes a record", usage);
        const record = recordOf(run, args[0], self.set.value, op, usage);
        return records(context, run, withCaveats(side(self.set, record.value), record.caveats));
    });
}

package Value recordsMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "records", (ref ScriptRun run) {
        enum usage = "set.records(100, 200): the records of the set numbered [100, 200), 200 excluded; "
            ~ "set.records(n, n + 1): the record n; set.records(): the set itself";
        return records(context, run, args.length == 0 ? self.set : numbered(run, self.set, args, usage));
    });
}

//! @returns the records of `set` numbered [from, to), to excluded, by the two arguments of
//!   records(from, to) of a set or of a log (script_logs)
//! @throws CoreException (badArgument) for other than two numbers or records of its log, `to`
//!   not after `from`
package Caveated!ComputedRecords numbered(ref ScriptRun run, const Caveated!ComputedRecords set, scope Value[] args,
    string usage)
{
    import log_algebra.operations : numbers;

    if (args.length != 2)
        throw badArgument("records", "it takes no arguments, or from and to: [from, to), to excluded", usage);
    const from = recordOf(run, args[0], set.value, "records", usage);
    const to = recordOf!ulong(run, args[1], set.value, "records", usage); // up to the end of the last record
    if (to.value <= from.value)
        throw badArgument("records", "to is not after from: [from, to), to excluded", usage);
    return withCaveats(numbers(set, from.value, to.value), from.caveats.join(to.caveats));
}

package Value rankMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : rank;

    return guarded(context, "rank", (ref ScriptRun run) {
        enum usage = "set.rank(r): the position of the record r in the set, null if it is not in it";
        if (args.length != 1)
            throw badArgument("rank", "it takes a record", usage);
        const record = recordOf(run, args[0], self.set.value, "rank", usage);
        const found = rank(self.set, record.value);
        const caveats = found.caveats.join(record.caveats);
        return found.value.isNull ? plainNull(context, run, caveats)
            : plain(context, run, cast(double) found.value.get.value, caveats);
    });
}

package Value timeRangeMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : range;
    import log_core.log_message : TimeKind;

    return guarded(context, "timeRange", (ref ScriptRun run) {
        enum op = "timeRange", usage = `set.timeRange(new Date("2025-11-03T14:22:00Z"), t + 5000): the records of the `
            ~ "set from one time to another, UTC, [from, to): to excluded; a time is one of a set (set.firstTimeUtc()), "
            ~ "milliseconds since 1970 UTC or a Date";
        if (args.length != 2)
            throw badArgument(op, "it takes two times", usage);
        const clock = clockNow(run, self.set);
        if (clock.reading == TimeKind.None)
            throw badArgument(op, "the log has no time", usage);
        if (clock.bootTimeOnly)
            throw badArgument(op, "the log has a time since boot alone",
                "set.timeRangeBootMs(1500, 2250): the records from 1500 to 2250 milliseconds since boot");
        const from = momentOf(run, args[0], op, usage);
        const to = momentOf(run, args[1], op, usage);
        if (from.value.ns >= to.value.ns)
            throw badArgument(op, "to is not after from: [from, to), to excluded",
                "set.timeRange(t, +t + 0.001): the records of the time t, as far as a microsecond");
        return records(context, run, withCaveats(range(run.logs, self.set, from.value, to.value),
            from.caveats.join(to.caveats)));
    });
}

package Value timeRangeBootMsMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.time_operations : range;
    import log_core.log_message : TimeKind;

    return guarded(context, "timeRangeBootMs", (ref ScriptRun run) {
        enum op = "timeRangeBootMs", usage = "set.timeRangeBootMs(1500, 2250): the records of the set from 1500 to "
            ~ "2250 milliseconds since boot, [from, to): to excluded";
        if (args.length != 2)
            throw badArgument(op, "it takes two times, milliseconds since boot", usage);
        const from = bootNsOf(args[0], op, usage);
        const to = bootNsOf(args[1], op, usage);
        if (from >= to) // here: the timestamp of DLT goes by its column, not by range
            throw badArgument(op, "to is not after from: [from, to), to excluded",
                "set.timeRangeBootMs(t, t + 0.001): the records of the time t, as far as a microsecond");
        const clock = clockNow(run, self.set);
        if (clock.reading != TimeKind.SinceBoot)
        {
            // By its column of a time since boot (the timestamp of DLT), if it has one, whatever its axis
            const column = bootColumnOf(run, self.set, op);
            if (column is null && clock.reading == TimeKind.None)
                throw badArgument(op, "the log has no time", usage);
            if (column is null)
                throw badArgument(op, "the time of the log is a date, not since boot", `set.timeRange(new Date(`
                    ~ `"2025-11-03T14:22:00Z"), t + 5000): the records from one time to another, UTC`);
            import log_algebra.log_source : noLimit;

            return records(context, run, bootRange(run, self.set, column, from, to, noLimit, false, op));
        }
        return records(context, run, range(run.logs, self.set, Moment(clock.onAxis(from)), Moment(clock.onAxis(to))));
    });
}

// The number of a record of an argument: a record of the log of `set`, or a whole number from 0;
// as an end of records (ulong), the one past the last number too
private Caveated!N recordOf(N = uint)(ref ScriptRun run, ref Value v, const ComputedRecords set, string op, string usage)
{
    import std.math : floor;

    enum double most = is(N == ulong) ? uint.max + 1.0 : uint.max;
    if (v.isNumber)
    {
        const number = v.to!double;
        if (number >= 0 && number <= most && number == floor(number))
            return Caveated!N(cast(N) number, Caveats.init);
    }
    else
    {
        auto found = run.classes.record.tryUnwrap(v);
        if (!found.isNull)
        {
            const record = found.get.record;
            if (record.value.log.log != set.reading.log.log)
                throw badArgument(op, "the record is of another log than the set", usage);
            return Caveated!N(record.value.record, record.caveats);
        }
    }
    throw badArgument(op, "a record is one of the log of the set (set.at(k)) or its number, a whole number from 0",
        usage);
}

// `set` marked by the caveats `caveats` too
private Caveated!ComputedRecords withCaveats(const Caveated!ComputedRecords set, const Caveats caveats)
{
    return Caveated!ComputedRecords(set.value, set.caveats.join(caveats));
}

// The arguments of first and last: a predicate and a count, 1 if left out
private auto matching(ref ScriptRun run, scope Value[] args, string op, string usage)
{
    import log_algebra.predicate : Predicate;
    import std.typecons : tuple;

    if (args.length == 1 || args.length == 2)
    {
        auto found = run.classes.predicate.tryUnwrap(args[0]);
        if (!found.isNull)
        {
            const count = args.length == 2 && !args[1].isUndefined ? position(args[1], op, "a count", usage) : 1;
            return tuple!("predicate", "count")(cast(Predicate) found.get.predicate, count);
        }
    }
    throw badArgument(op, "it takes a predicate and may take a count", usage);
}

version (unittest)
{
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_run;
    import std.algorithm.searching : canFind;

    // The error of `code` is a wrong argument of the call `op`, with a hint of how to call it
    void refusedWithHint(string code, string op)
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == op && error.hint.canFind(op ~ "("),
            code ~ ": " ~ error.where ~ ": " ~ error.message);
    }

    // The error of `code` is a wrong argument of the call `op`, as the engine found it
    void refused(string code, string op)
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == op, code ~ ": " ~ error.where);
    }
}

@("first: the first records a predicate matches, one by default")
unittest
{
    assert(recordsOf(run(`return logs(1).records().first(col("tag").eq("Disk"));`)) == [2]);
    assert(recordsOf(run(`return logs(1).records().first(col("tag").eq("Disk"), 5);`)) == [2, 3], "fewer if fewer match");
    assert(recordsOf(run(`return logs(1).records().first(col("tag").eq("Usb"));`)) == [], "none if none match");
    assert(recordsOf(run(`return logs(1).records().first(col("tag").eq("Disk"), 0);`)) == [], "none of none asked");
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("Disk")).first(text(re("id")));`)) == [2], "of a set");
    assert(recordsOf(run(`return logs(1).records().first(col("tag").eq("Disk"), undefined);`)) == [2], "undefined as left out");
}

@("last: the last records a predicate matches, one by default")
unittest
{
    assert(recordsOf(run(`return logs(1).records().last(col("tag").eq("Net"));`)) == [1]);
    assert(recordsOf(run(`return logs(1).records().last(col("tag").eq("Net"), 2);`)) == [0, 1]);
    assert(recordsOf(run(`return logs(1).records().last(col("tag").eq("Net"), 0);`)) == [], "none of none asked");
}

@("matching: the caveats of the set kept by first and last")
unittest
{
    foreach (op; ["first", "last"])
    {
        const trimmed = run(`return logs(2).records().` ~ op ~ `(text(re(".")), 9);`);
        assert(recordsOf(trimmed) == [2, 3] && trimmed.value.caveats.trimmed.length == 1, op);
    }
}

@("matching: first and last take a predicate and a whole count from 0 only")
unittest
{
    foreach (op; ["first", "last"])
        foreach (args; [``, `1`, `col("tag").eq("Net"), -1`, `col("tag").eq("Net"), 1.5`, `col("tag").eq("Net"), "2"`,
                `col("tag").eq("Net"), 1, 2`, `col("tag").eq("Net"), null`])
            refusedWithHint("return logs(1).records()." ~ op ~ "(" ~ args ~ ");", op);
}

version (unittest)
{
    enum ids = `const ids = logs(1).records().where(col("payload").contains("id="));`; // 0 and 2
    enum net = `const net = logs(1).records().where(col("tag").eq("Net"));`; // 0 and 1
}

@("union: the records of either set")
unittest
{
    assert(recordsOf(run(ids ~ net ~ `return ids.union(net);`)) == [0, 1, 2]);
}

@("intersection: the records of both sets")
unittest
{
    assert(recordsOf(run(ids ~ net ~ `return ids.intersection(net);`)) == [0]);
}

@("difference: the records of one set not in the other")
unittest
{
    assert(recordsOf(run(ids ~ net ~ `return ids.difference(net);`)) == [2]);
    assert(recordsOf(run(ids ~ net ~ `return net.difference(ids);`)) == [1]);
    assert(recordsOf(run(ids ~ `return ids.difference(logs(1).records());`)) == []);
}

@("joined: the caveats of the sets kept")
unittest
{
    foreach (op; ["union", "intersection"])
    {
        const trimmed = run(`return logs(2).records().slice(0, 1).` ~ op ~ `(logs(2).records());`);
        assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1, op ~ ": the head of the stream is gone");
    }
}

@("joined: a record set of the same log only")
unittest
{
    foreach (op; ["union", "intersection", "difference"])
    {
        foreach (args; [``, `1`, `col("tag").eq("Net")`, `logs(1).records(), logs(1).records()`])
            refusedWithHint("return logs(1).records()." ~ op ~ "(" ~ args ~ ");", op);
        refused("return logs(1).records()." ~ op ~ "(logs(3).records());", op);
    }
}

@("after: the records of a set after a record, by its number or as a record")
unittest
{
    assert(recordsOf(run(`return logs(1).records().after(1);`)) == [2, 3]);
    assert(recordsOf(run(`return logs(1).records().after(logs(1).records().at(1));`)) == [2, 3]);
    assert(recordsOf(run(`return logs(1).records().after(3);`)) == []);
    assert(recordsOf(run(`return logs(1).records().after(4294967295);`)) == [], "past the end");
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("Net")).after(0);`)) == [1], "of a set");
    assert(recordsOf(run(`return logs(1).records().after(1).first(col("tag").eq("Disk"));`)) == [2], "chained");
}

@("before: the records of a set before a record, by its number or as a record")
unittest
{
    assert(recordsOf(run(`return logs(1).records().before(2);`)) == [0, 1]);
    assert(recordsOf(run(`return logs(1).records().before(logs(1).records().at(2));`)) == [0, 1]);
    assert(recordsOf(run(`return logs(1).records().before(0);`)) == []);
    assert(recordsOf(run(`return logs(1).records().before(4294967295);`)) == [0, 1, 2, 3]);
}

@("records: the records of a set numbered [from, to), to excluded, in order")
unittest
{
    assert(recordsOf(run(`return logs(1).records(1, 3);`)) == [1, 2]);
    assert(recordsOf(run(`return logs(1).records(2, 3);`)) == [2], "one record");
    assert(recordsOf(run(`return logs(1).records(logs(1).records().at(1), 9);`)) == [1, 2, 3], "a record as a bound");
    assert(recordsOf(run(`return logs(1).records(0, logs(1).records().at(2));`)) == [0, 1], "a record as to: not in");
    assert(recordsOf(run(`return logs(1).records().where(col("tag").eq("Disk")).records(0, 3);`)) == [2], "of a set");
    assert(recordsOf(run(`return logs(1).records(7, 9);`)) == []);
    assert(recordsOf(run(`return logs(1).records(2, 4294967296);`)) == [2, 3], "to past the last number there is");
    foreach (args; [`1`, `1, 2, 3`, `2, 1`, `2, 2`])
        refusedWithHint("return logs(1).records(" ~ args ~ ");", "records");
}

@("rank: the position of a record in a set, null if not in it")
unittest
{
    assert(numberOf(run(`return logs(1).records().rank(2);`)) == 2);
    assert(numberOf(run(`return logs(1).records().where(col("tag").eq("Disk")).rank(logs(1).records().at(3));`)) == 1);
    assert(isNone(run(`return logs(1).records().where(col("tag").eq("Disk")).rank(0);`)));
    assert(isNone(run(`return logs(1).records().rank(4294967295);`)));
}

@("recordOf: the caveats of the set and of the record kept by after, before, records, rank")
unittest
{
    foreach (code; [`return logs(2).records().after(2);`, `return logs(2).records(0, 9);`, `const r = logs(2).records().rank(3); return r;`])
    {
        const trimmed = run(code);
        assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1, code);
    }
    const byRecord = run(`const r = logs(2).records().at(0); return logs(2).records().slice(0, 2).after(r);`);
    assert(byRecord.ok && byRecord.value.caveats.trimmed.length == 1);
}

@("recordOf: a record of the log of the set or its number, a whole number from 0")
unittest
{
    foreach (op; ["after", "before", "rank"])
        foreach (args; [``, `-1`, `1.5`, `"1"`, `1, 2`, `4294967296`, `null`, `col("tag").eq("Net")`, `logs(3).records().at(0)`])
            refusedWithHint("return logs(1).records()." ~ op ~ "(" ~ args ~ ");", op);
    foreach (args; [`-1, 2`, `logs(3).records().at(0), 2`, `0, 4294967297`, `4294967296, 4294967297`])
        refusedWithHint("return logs(1).records(" ~ args ~ ");", "records");
}

@("timeRange: the records of a set from a time to a time UTC, [from, to): to excluded")
unittest
{
    enum disk = `const disk = logs(1).records().where(col("tag").eq("Disk"));`;
    assert(recordsOf(run(disk ~ `return logs(1).records().timeRange(disk.firstTimeUtc(), disk.lastTimeUtc());`)) == [2]);
    assert(recordsOf(run(disk ~ `return logs(1).records().timeRange(disk.firstTimeUtc(), +disk.lastTimeUtc() + 1);`))
        == [2, 3]);
    enum t = `const t = +logs(1).records().firstTimeUtc();`; // record 0
    assert(recordsOf(run(t ~ `return logs(1).records().timeRange(t + 1, t + 2);`)) == [1]);
    assert(recordsOf(run(t ~ `return logs(1).records().timeRange(t + 1, t + 1.001);`)) == [1], "the records of a time");
    assert(recordsOf(run(t ~ `return logs(1).records().timeRange(t + 7, t + 9);`)) == []);
    assert(recordsOf(run(t ~ `return logs(1).records().where(col("tag").eq("Net")).timeRange(t + 1, t + 9);`)) == [1], "of a set");
}

@("timeRange: a log given a zone is read in it")
unittest
{
    enum at = `new Date("2025-11-03T12:22:01Z")`; // 14:22:01 of the log at UTC+2
    assert(recordsOf(run(`return logs(4).records().timeRange(` ~ at ~ `, +` ~ at ~ ` + 1);`)) == []);
    assert(recordsOf(run(`const log = logs(4); log.setTimeZone(120); return log.records().timeRange(` ~ at ~ `, +` ~ at
        ~ ` + 1);`)) == [0]);
}

@("timeRange: a log of a date and a time, two times in order")
unittest
{
    const boot = errorOf(run(`return logs(3).records().timeRange(0, 1);`));
    assert(boot.kind == ScriptErrorKind.badArgument && boot.where == "timeRange"
        && boot.hint.canFind("timeRangeBootMs("), boot.message ~ " | " ~ boot.hint);
    foreach (args; [``, `1`, `1, 2, 3`])
        refusedWithHint("return logs(1).records().timeRange(" ~ args ~ ");", "timeRange");
    refused("return logs(1).records().timeRange(2, 1);", "timeRange");
    const same = errorOf(run(`return logs(1).records().timeRange(2, 2);`));
    assert(same.kind == ScriptErrorKind.badArgument && same.where == "timeRange" && same.hint.canFind("+ 0.001"),
        same.message ~ " | " ~ same.hint);
}

@("momentOf: a time of a set, milliseconds UTC or a Date, each bound as it likes")
unittest
{
    enum t = `const t = +logs(1).records().firstTimeUtc();`; // record 0
    assert(recordsOf(run(t ~ `return logs(1).records().timeRange(t + 1, t + 3);`)) == [1, 2]);
    assert(recordsOf(run(t ~ `return logs(1).records().timeRange(logs(1).records().firstTimeUtc(), t + 2);`)) == [0, 1]);
    assert(recordsOf(run(t ~ `return logs(1).records().timeRange(new Date(t + 2), t + 9);`)) == [2, 3]);
    assert(recordsOf(run(t ~ `return logs(1).records().timeRange(t + 0.5, t + 1.5);`)) == [1], "fractions of milliseconds");
    assert(recordsOf(run(`return logs(2).records().timeRange(new Date("1970-01-01T00:00:02Z"), 2500);`)) == [2], "UTC");
    foreach (args; [`"1", 2`, `NaN, 1`, `1, Infinity`, `new Date("x"), 1`, `null, 1`, `1e300, 1`, `logs(1).records().at(0), 1`,
            `{}, 1`])
        refusedWithHint("return logs(1).records().timeRange(" ~ args ~ ");", "timeRange");
}

@("momentOf: the caveats of the set and of the times kept")
unittest
{
    const trimmed = run(`return logs(2).records().timeRange(0, 9000);`);
    assert(recordsOf(trimmed) == [2, 3] && trimmed.value.caveats.trimmed.length == 1);
    const byTime = run(`const t = logs(2).records().firstTimeUtc(); return logs(1).records().timeRange(t, +t + 1);`);
    assert(byTime.ok && byTime.value.caveats.trimmed.length == 1, "the time is of a stream whose head is gone");
}

@("timeRangeBootMs: the records of a set from to milliseconds since boot, [from, to)")
unittest
{
    assert(recordsOf(run(`return logs(3).records().timeRangeBootMs(1500, 2000);`)) == [0]);
    assert(recordsOf(run(`return logs(3).records().timeRangeBootMs(1500, 2250);`)) == [0], "to excluded");
    assert(recordsOf(run(`return logs(3).records().timeRangeBootMs(1500, 2251);`)) == [0, 1]);
    assert(recordsOf(run(`return logs(3).records().timeRangeBootMs(1500.5, 2249.5);`)) == []);
    assert(recordsOf(run(`const t = logs(3).records().lastBootTimeMs(); return logs(3).records().timeRangeBootMs(t, t + 1);`))
        == [1]);
}

@("timeRangeBootMs: of DLT, the records whose timestamp is in the range, [from, to)")
unittest
{
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(1500, 2250);`)) == [1], "to excluded");
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(1500, 2250.1);`)) == [1, 2]);
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(1600, 3000);`)) == [2]);
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(0, 1000);`)).length == 0);
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(2000, 3000);`, false)) == [2], "no storage header");
}

@("timeRangeBootMs: of DLT, a bound between two units of the timestamp takes in no record outside it")
unittest
{
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(1500.04, 2251);`)) == [2]);
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(1500, 2249.96);`)) == [1]);
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(1499.96, 2250.04);`)) == [1, 2]);
    assert(recordsOf(runOnDlt(`return logs(1).records().timeRangeBootMs(1500.04, 1500.06);`)) == [], "within one unit");
}

@("timeRangeBootMs: a log of a time since boot, two numbers of milliseconds in order")
unittest
{
    const date = errorOf(run(`return logs(1).records().timeRangeBootMs(0, 1);`));
    assert(date.kind == ScriptErrorKind.badArgument && date.where == "timeRangeBootMs"
        && date.hint.canFind("timeRange("), date.message ~ " | " ~ date.hint);
    foreach (args; [``, `1`, `"1", 2`, `NaN, 1`, `logs(1).records().firstTimeUtc(), 1`, `new Date(0), 1`, `1e300, 1`])
        refusedWithHint("return logs(3).records().timeRangeBootMs(" ~ args ~ ");", "timeRangeBootMs");
    refused("return logs(3).records().timeRangeBootMs(2, 1);", "timeRangeBootMs");
    refused("return logs(3).records().timeRangeBootMs(2, 2);", "timeRangeBootMs");
    foreach (args; [`2000, 1000`, `2000, 2000`])
    {
        const dlt = errorOf(runOnDlt(`return logs(1).records().timeRangeBootMs(` ~ args ~ `);`));
        assert(dlt.kind == ScriptErrorKind.badArgument && dlt.where == "timeRangeBootMs" && dlt.hint.canFind("+ 0.001"),
            args ~ ": " ~ dlt.message);
    }
}
