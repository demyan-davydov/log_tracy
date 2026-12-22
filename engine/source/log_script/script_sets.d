//! The methods of a record set of a program that give a set of the same log: firstWhere and lastWhere of a
//! predicate; union, intersection and difference with another set; the records after or before a
//! record, numbered [from, to), from a time to a time (timeRange, timeRangeBootMs); and the position
//! of a record in a set (indexOf). Their calls go through the adapter of script_api (guarded) like the others.
module log_script.script_sets;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : badArgument;
import log_algebra.value : Moment;
import log_algebra.log_ref : LogRef;
import log_algebra.record_node : RecordNode;
import log_script.script_api : checkPredicate, clockNow, force, functionAsPredicate, guarded, JsRecords, keepNumbers, plain, predicateOfValue,
    plainNull, position, records, ScriptRun;
import log_script.script_kinds : bootColumnOf, bootNsOf, bootRange, momentOf;
import quickjs_ng;

// set.firstWhere(p, n) and lastWhere(p, n): the first or last records p matches. They were first(p, n) and last(p, n),
// while first and last of a set's answer, of a row and of JSON.stringify are record numbers: models wrote
// row.records.first for a number (408 programs of 4652 of the series of Sonnet, 14 of 45 errors of one) and
// first(p) in 87; first and last are the numbers now (setFirstProperty), 2026-12-20, docs/stories/top-messages-pages.md
//! A method of a set by an old name: a call by `old` is a TypeError (old is no function now), told `hint`
struct RenamedMethod
{
    string old; //!< the name a program calls
    string hint; //!< how it is written now
}

//! The methods of a set by their old names, for the hint of a call by one (script_run): first(p) and last(p) are
//! firstWhere and lastWhere since first and last became record numbers
immutable RenamedMethod[] renamedSetMethods = [
    RenamedMethod("first", firstLastHint),
    RenamedMethod("last", firstLastHint),
];

private enum firstLastHint = "set.first and set.last are the numbers of its first and last records; the first records "
    ~ "a condition matches are set.firstWhere(p, n), the last set.lastWhere(p, n)";

package Value firstWhereMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "firstWhere", (ref ScriptRun run) {
        enum usage = `set.firstWhere(col("tag").eq("net"), 3): the first 3 records of the set it matches`;
        auto of = matching(run, args, "firstWhere", usage);
        return records(context, run, RecordNode.sliceByCount(matched(run, self.node, of.predicate, "firstWhere"), 0,
            of.count));
    });
}

package Value lastWhereMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "lastWhere", (ref ScriptRun run) {
        enum usage = `set.lastWhere(col("tag").eq("net"), 3): the last 3 records of the set it matches`;
        auto of = matching(run, args, "lastWhere", usage);
        return records(context, run, RecordNode.sliceByCount(matched(run, self.node, of.predicate, "lastWhere"), 0,
            of.count, true));
    });
}

package Value unionMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return joined!(RecordNode.unite)(context, self, args, "union", "a.union(b): the records of a or b");
}

package Value intersectionMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return joined!(RecordNode.intersect)(context, self, args, "intersection",
        "a.intersection(b): the records of both a and b");
}

package Value differenceMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return joined!(RecordNode.subtract)(context, self, args, "difference",
        "a.difference(b): the records of a not in b");
}

// A set of `self` and another set of its log by the node `join` of the engine
private Value joined(alias join)(ref Context context, ref JsRecords self, scope Value[] args, string op,
    string usage)
{
    return guarded(context, op, (ref ScriptRun run) {
        if (args.length == 1)
        {
            auto other = run.classes.records.tryUnwrap(args[0]);
            if (!other.isNull)
                return records(context, run, join(self.node, other.get.node));
        }
        throw badArgument(op, "it takes a record set", usage);
    });
}

package Value afterMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "after", (ref ScriptRun run) {
        enum usage = "set.after(r): the records of the set after the record r";
        const record = onlyRecord(run, args, self.node, "after", usage);
        return records(context, run, RecordNode.range(self.node, record.value + 1UL, uint.max + 1UL, record.caveats));
    });
}

package Value beforeMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "before", (ref ScriptRun run) {
        enum usage = "set.before(r): the records of the set before the record r";
        const record = onlyRecord(run, args, self.node, "before", usage);
        return records(context, run, RecordNode.range(self.node, 0, record.value, record.caveats));
    });
}

// The one argument of `op`: a record of the log of `node`
private Caveated!uint onlyRecord(ref ScriptRun run, scope Value[] args, const RecordNode node, string op,
    string usage)
{
    if (args.length != 1)
        throw badArgument(op, "it takes a record", usage);
    return recordOf(run, args[0], node.log, op, usage);
}

package Value recordsMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "records", (ref ScriptRun run) {
        enum usage = "set.records(100, 200): the records of the set numbered [100, 200), 200 excluded; "
            ~ "set.records(100): from 100 on; set.records(n, n + 1): the record n; set.records(): the set itself";
        return records(context, run, args.length == 0 ? self.node : numbered(run, self.node, args, usage));
    });
}

//! @returns the records of `node` numbered [from, to), to excluded, by the arguments of records(from, to) of a set
//!   or of a log (script_logs); from alone: to the end, as slice(from) (a model wrote records(300), 1 of 45 errors of
//!   a series, docs/stories/top-messages-pages.md)
//! @throws CoreException (badArgument) for other than one or two numbers or records of its log, `to`
//!   not after `from`
package RecordNode numbered(ref ScriptRun run, const RecordNode node, scope Value[] args, string usage)
{
    if (args.length != 1 && args.length != 2)
        throw badArgument("records", "it takes no arguments, from, or from and to: [from, to), to excluded", usage);
    const from = recordOf(run, args[0], node.log, "records", usage);
    if (args.length == 1)
        return RecordNode.range(node, from.value, uint.max + 1UL, from.caveats); // as after(r): to past every number
    const to = recordOf!ulong(run, args[1], node.log, "records", usage); // up to the end of the last record
    if (to.value <= from.value)
        throw badArgument("records", "to is not after from: [from, to), to excluded", usage);
    return RecordNode.range(node, from.value, to.value, from.caveats.join(to.caveats));
}

package Value snapshotMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "snapshot", (ref ScriptRun run) {
        if (args.length != 0)
            throw badArgument("snapshot", "it takes no arguments",
                "set.snapshot(): the records of the set as they are now, a set of its own");
        const found = force(run, self.node, "snapshot");
        // A slice of the numbers of a bigger set would keep them all once a wait drops that set: a copy, counted
        if (found.value.numbers.isPart)
            return records(context, run, Caveated!ComputedRecords(found.value.compacted, found.caveats));
        // Its numbers are the run's already (TreeCache, or the set it was read of): not counted again
        keepNumbers(run, self.node);
        return records(context, run, RecordNode.of(found.value, found.caveats));
    });
}

// set.indexOf(r), as an array's: -1 if r is not in it. It was rank(r), null if not in it: a set is an array, and
// rank is the place of a message in topMessages (2026-12-20, docs/stories/top-messages-pages.md)
package Value indexOfMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : rank;

    return guarded(context, "indexOf", (ref ScriptRun run) {
        enum usage = "set.indexOf(r): the position of the record r in the set, -1 if it is not in it";
        if (args.length != 1)
            throw badArgument("indexOf", "it takes a record", usage);
        const record = recordOf(run, args[0], self.node.log, "indexOf", usage);
        const found = rank(force(run, self.node, "indexOf"), record.value);
        const caveats = found.caveats.join(record.caveats);
        return plain(context, run, found.value.isNull ? -1.0 : cast(double) found.value.get.value, caveats);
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
        const clock = clockNow(run, self.node.log);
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
        return records(context, run, withCaveats(range(run.host.logs, force(run, self.node, op), from.value, to.value),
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
        const clock = clockNow(run, self.node.log);
        if (clock.reading != TimeKind.SinceBoot)
        {
            // By its column of a time since boot (the timestamp of DLT), if it has one, whatever its axis
            const column = bootColumnOf(run, self.node.log, op);
            if (column is null && clock.reading == TimeKind.None)
                throw badArgument(op, "the log has no time", usage);
            if (column is null)
                throw badArgument(op, "the time of the log is a date, not since boot", `set.timeRange(new Date(`
                    ~ `"2025-11-03T14:22:00Z"), t + 5000): the records from one time to another, UTC`);
            return records(context, run, bootRange(run, self.node, column, from, to, op));
        }
        return records(context, run, range(run.host.logs, force(run, self.node, op), Moment(clock.onAxis(from)),
            Moment(clock.onAxis(to))));
    });
}

// The number of a record of an argument: a record of the log of `set`, or a whole number from 0;
// as an end of records (ulong), the one past the last number too
private Caveated!N recordOf(N = uint)(ref ScriptRun run, ref Value v, const LogRef log, string op, string usage)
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
            if (record.value.log.log != log.log)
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

// The records of `set` the predicate of firstWhere or lastWhere matches
private RecordNode matched(ref ScriptRun run, const RecordNode set, imported!"log_algebra.predicate".Predicate predicate,
    string op)
{
    checkPredicate(run, set, predicate, op);
    return RecordNode.where(set, predicate);
}

// The arguments of firstWhere and lastWhere: a predicate and a count, 1 if left out. Without a predicate they are
// refused: the first or last records by place are slice() and at(), one form for one thing (firstWhere(5) was
// slice(0, 5) of the old first(5); no model wrote it in the runs of 2026-12-20, the review of 97964c4d)
private auto matching(ref ScriptRun run, scope Value[] args, string op, string usage)
{
    import log_algebra.predicate : Predicate;
    import std.typecons : tuple;

    if (args.length == 0 || (args.length == 1 && args[0].isNumber))
        throw badArgument(op, "it takes a predicate: the records it matches",
            "the first or last records of a set by place are set.slice(0, n), set.slice(-n) and set.at(0): " ~ usage);
    if (args.length == 1 || args.length == 2)
    {
        auto found = predicateOfValue(run, args[0], op);
        if (!found.isNull)
        {
            size_t count = args.length == 2 && !args[1].isUndefined ? position(args[1], op, "a count", usage) : 1;
            return tuple!("predicate", "count")(cast(Predicate) found.get.predicate, count);
        }
    }
    if (args.length >= 1 && args[0].isFunction)
        throw functionAsPredicate(op);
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

@("first and last of a set: the numbers of its first and last records, null of none, as its answer and a row have them")
unittest
{
    enum disk = `const d = openLogById(1).records().where(col("tag").eq("Disk")); `;
    assert(numberOf(run(disk ~ `return d.first === 2 && d.last === 3 ? 1 : 0;`)) == 1);
    assert(numberOf(run(`const none = openLogById(1).records().where(col("tag").eq("Usb"));
        return none.first === null && none.last === null ? 1 : 0;`)) == 1);
    assert(numberOf(run(`const t = openLogById(1).records().groupBy("tag");
        return t.rows.every(r => r.records.first === r.first && r.records.last === r.last) ? 1 : 0;`)) == 1);
    foreach (old; [`return openLogById(1).records().first(col("tag").eq("Disk"));`,
            "const s = openLogById(1).records();\nreturn s.last(\n  col(\"tag\").eq(\"Disk\"), 2);", `return openLogById(1).records().first();`])
    {
        const error = errorOf(run(old));
        assert(error.kind == ScriptErrorKind.script && error.hint.canFind("firstWhere"), old ~ ": " ~ error.message
            ~ " / " ~ error.hint);
    }
    foreach (other; [`const o = {first() { return 1; }, g: 2}; o.first(); return o.g();`,
            `const s = openLogById(1).records(); return s.first + s.nothing(1);`])
    {
        const error = errorOf(run(other));
        assert(error.kind == ScriptErrorKind.script && error.hint is null, other ~ ": " ~ error.hint);
    }
}

@("firstWhere: the first records a predicate matches, one by default")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().firstWhere(col("tag").eq("Disk"));`)) == [2]);
    assert(recordsOf(run(`return openLogById(1).records().firstWhere(col("tag").eq("Disk"), 5);`)) == [2, 3], "fewer if fewer match");
    assert(recordsOf(run(`return openLogById(1).records().firstWhere(col("tag").eq("Usb"));`)) == [], "none if none match");
    assert(recordsOf(run(`return openLogById(1).records().firstWhere(col("tag").eq("Disk"), 0);`)) == [], "none of none asked");
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).firstWhere(text(re("id")));`)) == [2], "of a set");
    assert(recordsOf(run(`return openLogById(1).records().firstWhere(col("tag").eq("Disk"), undefined);`)) == [2], "undefined as left out");
}

@("lastWhere: the last records a predicate matches, one by default")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().lastWhere(col("tag").eq("Net"));`)) == [1]);
    assert(recordsOf(run(`return openLogById(1).records().lastWhere(col("tag").eq("Net"), 2);`)) == [0, 1]);
    assert(recordsOf(run(`return openLogById(1).records().lastWhere(col("tag").eq("Net"), 0);`)) == [], "none of none asked");
}

@("matching: the caveats of the set kept by firstWhere and lastWhere")
unittest
{
    foreach (op; ["firstWhere", "lastWhere"])
    {
        const trimmed = run(`return openLogById(2).records().` ~ op ~ `(text(re(".")), 9);`);
        assert(recordsOf(trimmed) == [2, 3] && trimmed.value.caveats.trimmed.length == 1, op);
    }
}

@("matching: firstWhere and lastWhere take a predicate, and a whole count from 0 only")
unittest
{
    foreach (op; ["firstWhere", "lastWhere"])
        foreach (args; [`-1`, `"2"`, `1, 2`, `col("tag").eq("Net"), -1`, `col("tag").eq("Net"), 1.5`,
                `col("tag").eq("Net"), "2"`, `col("tag").eq("Net"), 1, 2`, `col("tag").eq("Net"), null`])
            refusedWithHint("return openLogById(1).records()." ~ op ~ "(" ~ args ~ ");", op);
}

@("firstWhere, lastWhere: a predicate is required; without one the hint is slice and at, which take records by place")
unittest
{
    foreach (op; ["firstWhere", "lastWhere"])
        foreach (args; [``, `2`])
        {
            const error = errorOf(run("return openLogById(1).records()." ~ op ~ "(" ~ args ~ ");"));
            assert(error.kind == ScriptErrorKind.badArgument && error.where == op && error.hint.canFind("slice(")
                && error.hint.canFind("at(0)"), op ~ "(" ~ args ~ "): " ~ error.message ~ " / " ~ error.hint);
        }
}

@("a set as an array of its records, a small one: for...of, spread, map, filter, find, some, reduce, length")
unittest
{
    enum disk = `const d = openLogById(1).records().where(col("tag").eq("Disk"));`; // 2 and 3
    assert(numberOf(run(disk ~ `let n = 0; for (const r of d) n += r.number; return n;`)) == 5, "for...of");
    assert(numberOf(run(disk ~ `return [...d].length + d.length + d.toArray().length;`)) == 6, "spread, length, toArray");
    assert(numberOf(run(disk ~ `return d.map(r => r.number).join() === "2,3" ? 1 : 0;`)) == 1);
    assert(numberOf(run(disk ~ `return d.filter(r => r.number > 2).length;`)) == 1);
    assert(numberOf(run(disk ~ `return d.find(r => r.number > 2).number;`)) == 3);
    assert(numberOf(run(disk ~ `return d.some(r => r.number === 3) && d.every(r => r.number > 1) ? 1 : 0;`)) == 1);
    assert(numberOf(run(disk ~ `return d.reduce((n, r) => n + r.number, 0);`)) == 5);
}

@("a set as an array: one past the rows of a table is refused, the hint to narrow or slice it")
unittest
{
    import log_script.script_limits : ScriptLimits;
    import log_script.script_error : ScriptErrorKind;

    ScriptLimits limits;
    limits.tableRows = 3;
    const error = errorOf(run(`let n = 0; for (const r of openLogById(1).records()) ++n; return n;`, limits));
    assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("4 records") && error.hint.canFind("slice("),
        error.message ~ " / " ~ error.hint);
    assert(numberOf(run(`return openLogById(1).records().length;`, limits)) == 4, "its length is its count, whatever it is");
}

@("a set as an array: the values of its records there, kept: the same object however often a record's are asked")
unittest
{
    // (how many times the log is read for them no counter of the tests tells: the decodes count the trees alone)
    const walk = `const a = openLogById(1).records().toArray(); let n = 0;`
        ~ ` for (const r of a) n += r.values.payload.length + r.values.tag.length + r.row.values.tag.length;`
        ~ ` for (const r of a) n += r.values.tag.length; return n > 0 ? 1 : 0;`;
    assert(numberOf(run(walk)) == 1);
    assert(numberOf(run(`const r = openLogById(1).records().at(2); return r.values.tag + r.values.payload.length`
        ~ ` + r.row.values.tag === "Disk" + r.values.payload.length + "Disk" ? 1 : 0;`)) == 1);
    assert(numberOf(run(`const r = openLogById(1).records().at(2); return r.values === r.values`
        ~ ` && r.row.values === r.values ? 1 : 0;`)) == 1, "the values kept: the same object every time");
    assert(numberOf(run(`const a = openLogById(1).records().toArray(); return a[1].values === a[1].values`
        ~ ` && Object.keys(a[1].values).includes("payload") ? 1 : 0;`)) == 1, "the values of toArray kept");
}

version (unittest)
{
    enum ids = `const ids = openLogById(1).records().where(col("payload").contains("id="));`; // 0 and 2
    enum net = `const net = openLogById(1).records().where(col("tag").eq("Net"));`; // 0 and 1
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
    assert(recordsOf(run(ids ~ `return ids.difference(openLogById(1).records());`)) == []);
}

@("joined: the caveats of the sets kept")
unittest
{
    foreach (op; ["union", "intersection"])
    {
        const trimmed = run(`return openLogById(2).records().slice(0, 1).` ~ op ~ `(openLogById(2).records());`);
        assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1, op ~ ": the head of the stream is gone");
    }
}

@("joined: a record set of the same log only")
unittest
{
    foreach (op; ["union", "intersection", "difference"])
    {
        foreach (args; [``, `1`, `col("tag").eq("Net")`, `openLogById(1).records(), openLogById(1).records()`])
            refusedWithHint("return openLogById(1).records()." ~ op ~ "(" ~ args ~ ");", op);
        refused("return openLogById(1).records()." ~ op ~ "(openLogById(3).records());", op);
    }
}

@("after: the records of a set after a record, by its number or as a record")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().after(1);`)) == [2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().after(openLogById(1).records().at(1));`)) == [2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().after(3);`)) == []);
    assert(recordsOf(run(`return openLogById(1).records().after(4294967295);`)) == [], "past the end");
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Net")).after(0);`)) == [1], "of a set");
    assert(recordsOf(run(`return openLogById(1).records().after(1).firstWhere(col("tag").eq("Disk"));`)) == [2], "chained");
}

@("before: the records of a set before a record, by its number or as a record")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().before(2);`)) == [0, 1]);
    assert(recordsOf(run(`return openLogById(1).records().before(openLogById(1).records().at(2));`)) == [0, 1]);
    assert(recordsOf(run(`return openLogById(1).records().before(0);`)) == []);
    assert(recordsOf(run(`return openLogById(1).records().before(4294967295);`)) == [0, 1, 2, 3]);
}

@("records: the records of a set numbered [from, to), to excluded, in order")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records(1, 3);`)) == [1, 2]);
    assert(recordsOf(run(`return openLogById(1).records(2, 3);`)) == [2], "one record");
    assert(recordsOf(run(`return openLogById(1).records(openLogById(1).records().at(1), 9);`)) == [1, 2, 3], "a record as a bound");
    assert(recordsOf(run(`return openLogById(1).records(0, openLogById(1).records().at(2));`)) == [0, 1], "a record as to: not in");
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).records(0, 3);`)) == [2], "of a set");
    assert(recordsOf(run(`return openLogById(1).records(7, 9);`)) == []);
    assert(recordsOf(run(`return openLogById(1).records(2, 4294967296);`)) == [2, 3], "to past the last number there is");
    assert(recordsOf(run(`return openLogById(1).records(1);`)) == [1, 2, 3], "from alone: to the end, as slice(from)");
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).records(3);`)) == [3]);
    foreach (args; [`1, 2, 3`, `2, 1`, `2, 2`])
        refusedWithHint("return openLogById(1).records(" ~ args ~ ");", "records");
}

@("indexOf: the position of a record in a set, -1 if not in it, as an array's")
unittest
{
    assert(numberOf(run(`return openLogById(1).records().indexOf(2);`)) == 2);
    assert(numberOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).indexOf(openLogById(1).records().at(3));`)) == 1);
    assert(numberOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).indexOf(0);`)) == -1);
    assert(numberOf(run(`return openLogById(1).records().indexOf(4294967295);`)) == -1);
}

@("recordOf: the caveats of the set and of the record kept by after, before, records, indexOf")
unittest
{
    foreach (code; [`return openLogById(2).records().after(2);`, `return openLogById(2).records(0, 9);`, `const r = openLogById(2).records().indexOf(3); return r;`])
    {
        const trimmed = run(code);
        assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1, code);
    }
    const byRecord = run(`const r = openLogById(2).records().at(0); return openLogById(2).records().slice(0, 2).after(r);`);
    assert(byRecord.ok && byRecord.value.caveats.trimmed.length == 1);
}

@("recordOf: a record of the log of the set or its number, a whole number from 0")
unittest
{
    foreach (op; ["after", "before", "indexOf"])
        foreach (args; [``, `-1`, `1.5`, `"1"`, `1, 2`, `4294967296`, `null`, `col("tag").eq("Net")`, `openLogById(3).records().at(0)`])
            refusedWithHint("return openLogById(1).records()." ~ op ~ "(" ~ args ~ ");", op);
    foreach (args; [`-1, 2`, `openLogById(3).records().at(0), 2`, `0, 4294967297`, `4294967296, 4294967297`])
        refusedWithHint("return openLogById(1).records(" ~ args ~ ");", "records");
}

@("timeRange: the records of a set from a time to a time UTC, [from, to): to excluded")
unittest
{
    enum disk = `const disk = openLogById(1).records().where(col("tag").eq("Disk"));`;
    assert(recordsOf(run(disk ~ `return openLogById(1).records().timeRange(disk.firstTimeUtc(), disk.lastTimeUtc());`)) == [2]);
    assert(recordsOf(run(disk ~ `return openLogById(1).records().timeRange(disk.firstTimeUtc(), +disk.lastTimeUtc() + 1);`))
        == [2, 3]);
    enum t = `const t = +openLogById(1).records().firstTimeUtc();`; // record 0
    assert(recordsOf(run(t ~ `return openLogById(1).records().timeRange(t + 1, t + 2);`)) == [1]);
    assert(recordsOf(run(t ~ `return openLogById(1).records().timeRange(t + 1, t + 1.001);`)) == [1], "the records of a time");
    assert(recordsOf(run(t ~ `return openLogById(1).records().timeRange(t + 7, t + 9);`)) == []);
    assert(recordsOf(run(t ~ `return openLogById(1).records().where(col("tag").eq("Net")).timeRange(t + 1, t + 9);`)) == [1], "of a set");
}

@("timeRange: a log given a zone is read in it")
unittest
{
    enum at = `new Date("2025-11-03T12:22:01Z")`; // 14:22:01 of the log at UTC+2
    assert(recordsOf(run(`return openLogById(4).records().timeRange(` ~ at ~ `, +` ~ at ~ ` + 1);`)) == []);
    assert(recordsOf(run(`const log = openLogById(4); log.setTimeZone(120); return log.records().timeRange(` ~ at ~ `, +` ~ at
        ~ ` + 1);`)) == [0]);
}

@("timeRange: a log of a date and a time, two times in order")
unittest
{
    const boot = errorOf(run(`return openLogById(3).records().timeRange(0, 1);`));
    assert(boot.kind == ScriptErrorKind.badArgument && boot.where == "timeRange"
        && boot.hint.canFind("timeRangeBootMs("), boot.message ~ " | " ~ boot.hint);
    foreach (args; [``, `1`, `1, 2, 3`])
        refusedWithHint("return openLogById(1).records().timeRange(" ~ args ~ ");", "timeRange");
    refused("return openLogById(1).records().timeRange(2, 1);", "timeRange");
    const same = errorOf(run(`return openLogById(1).records().timeRange(2, 2);`));
    assert(same.kind == ScriptErrorKind.badArgument && same.where == "timeRange" && same.hint.canFind("+ 0.001"),
        same.message ~ " | " ~ same.hint);
}

@("momentOf: a time of a set, milliseconds UTC or a Date, each bound as it likes")
unittest
{
    enum t = `const t = +openLogById(1).records().firstTimeUtc();`; // record 0
    assert(recordsOf(run(t ~ `return openLogById(1).records().timeRange(t + 1, t + 3);`)) == [1, 2]);
    assert(recordsOf(run(t ~ `return openLogById(1).records().timeRange(openLogById(1).records().firstTimeUtc(), t + 2);`)) == [0, 1]);
    assert(recordsOf(run(t ~ `return openLogById(1).records().timeRange(new Date(t + 2), t + 9);`)) == [2, 3]);
    assert(recordsOf(run(t ~ `return openLogById(1).records().timeRange(t + 0.5, t + 1.5);`)) == [1], "fractions of milliseconds");
    assert(recordsOf(run(`return openLogById(2).records().timeRange(new Date("1970-01-01T00:00:02Z"), 2500);`)) == [2], "UTC");
    foreach (args; [`"1", 2`, `NaN, 1`, `1, Infinity`, `new Date("x"), 1`, `null, 1`, `1e300, 1`, `openLogById(1).records().at(0), 1`,
            `{}, 1`])
        refusedWithHint("return openLogById(1).records().timeRange(" ~ args ~ ");", "timeRange");
}

@("momentOf: the caveats of the set and of the times kept")
unittest
{
    const trimmed = run(`return openLogById(2).records().timeRange(0, 9000);`);
    assert(recordsOf(trimmed) == [2, 3] && trimmed.value.caveats.trimmed.length == 1);
    const byTime = run(`const t = openLogById(2).records().firstTimeUtc(); return openLogById(1).records().timeRange(t, +t + 1);`);
    assert(byTime.ok && byTime.value.caveats.trimmed.length == 1, "the time is of a stream whose head is gone");
}

@("timeRangeBootMs: the records of a set from to milliseconds since boot, [from, to)")
unittest
{
    assert(recordsOf(run(`return openLogById(3).records().timeRangeBootMs(1500, 2000);`)) == [0]);
    assert(recordsOf(run(`return openLogById(3).records().timeRangeBootMs(1500, 2250);`)) == [0], "to excluded");
    assert(recordsOf(run(`return openLogById(3).records().timeRangeBootMs(1500, 2251);`)) == [0, 1]);
    assert(recordsOf(run(`return openLogById(3).records().timeRangeBootMs(1500.5, 2249.5);`)) == []);
    assert(recordsOf(run(`const t = openLogById(3).records().lastBootMs(); return openLogById(3).records().timeRangeBootMs(t, t + 1);`))
        == [1]);
}

@("timeRangeBootMs: of DLT, the records whose timestamp is in the range, [from, to)")
unittest
{
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(1500, 2250);`)) == [1], "to excluded");
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(1500, 2250.1);`)) == [1, 2]);
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(1600, 3000);`)) == [2]);
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(0, 1000);`)).length == 0);
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(2000, 3000);`, false)) == [2], "no storage header");
}

@("timeRangeBootMs: of DLT, a bound between two units of the timestamp takes in no record outside it")
unittest
{
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(1500.04, 2251);`)) == [2]);
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(1500, 2249.96);`)) == [1]);
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(1499.96, 2250.04);`)) == [1, 2]);
    assert(recordsOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(1500.04, 1500.06);`)) == [], "within one unit");
}

@("timeRangeBootMs: a log of a time since boot, two numbers of milliseconds in order")
unittest
{
    const date = errorOf(run(`return openLogById(1).records().timeRangeBootMs(0, 1);`));
    assert(date.kind == ScriptErrorKind.badArgument && date.where == "timeRangeBootMs"
        && date.hint.canFind("timeRange("), date.message ~ " | " ~ date.hint);
    foreach (args; [``, `1`, `"1", 2`, `NaN, 1`, `openLogById(1).records().firstTimeUtc(), 1`, `new Date(0), 1`, `1e300, 1`])
        refusedWithHint("return openLogById(3).records().timeRangeBootMs(" ~ args ~ ");", "timeRangeBootMs");
    refused("return openLogById(3).records().timeRangeBootMs(2, 1);", "timeRangeBootMs");
    refused("return openLogById(3).records().timeRangeBootMs(2, 2);", "timeRangeBootMs");
    foreach (args; [`2000, 1000`, `2000, 2000`])
    {
        const dlt = errorOf(runOnDlt(`return openLogById(1).records().timeRangeBootMs(` ~ args ~ `);`));
        assert(dlt.kind == ScriptErrorKind.badArgument && dlt.where == "timeRangeBootMs" && dlt.hint.canFind("+ 0.001"),
            args ~ ": " ~ dlt.message);
    }
}

@("snapshot: the records of a set as they are now, a set of its own")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).snapshot();`)) == [2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().snapshot().where(col("tag").eq("Net"));`)) == [0, 1], "built on");
    const trimmed = run(`return openLogById(2).records().snapshot();`);
    assert(trimmed.ok && trimmed.value.caveats.trimmed.length == 1);
    refusedWithHint("return openLogById(1).records().snapshot(1);", "snapshot");
}

@("sets: a description run when asked: what is built on first, slice and where finds the same records")
unittest
{
    enum all = `const all = openLogById(1).records(); const ids = all.where(col("payload").contains("id=")); `; // 0, 2
    assert(recordsOf(run(all ~ `return ids.firstWhere(col("tag").eq("Disk"), 5).union(ids.firstWhere(text(re("."))));`)) == [0, 2]);
    assert(recordsOf(run(all ~ `return all.after(0).slice(0, 2).where(col("tag").eq("Net"));`)) == [1]);
    assert(recordsOf(run(all ~ `return all.lastWhere(col("tag").eq("Net"), 2).before(1);`)) == [0]);
    assert(numberOf(run(all ~ `return ids.count() * 10 + ids.at(1).toJSON().number;`)) == 22);
    assert(numberOf(run(all ~ `const x = ids.where(text(re("."))); return x.at(0).toJSON().number + x.at(1).toJSON().number`
        ~ ` + x.count();`)) == 4, "asked for a part, then more");
}

@("sets: a set grown from itself many times is run in the time of its steps")
unittest
{
    assert(recordsOf(run(`let s = openLogById(1).records().where(col("tag").eq("Net")); for (let i = 0; i < 60; ++i) `
        ~ `s = s.union(s.where(text(re(".")))); return s;`)) == [0, 1]);
}

@("sets: a set built of too many steps is a wrong argument that says snapshot()")
unittest
{
    import std.format : format;

    foreach (step; [`where(col("tag").contains("N"))`, `after(0)`, `slice(0, 9)`])
    {
        // a step past the limit: records() is one itself
        const error = errorOf(run(format!`let s = openLogById(1).records(); for (let i = 0; i < %s; ++i) s = s.%s; return s;`(
            ScriptLimits.init.setDepth, step)));
        assert(error.kind == ScriptErrorKind.badArgument && error.hint.canFind("snapshot()"), step ~ ": " ~ error.message);
    }
    assert(recordsOf(run(`let s = openLogById(1).records(); for (let i = 0; i < 1000; ++i) `
        ~ `{ s = s.where(col("tag").eq("Net")); if (i % 100 === 99) s = s.snapshot(); } return s;`)) == [0, 1]);
}
