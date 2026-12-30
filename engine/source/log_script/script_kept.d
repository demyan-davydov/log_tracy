//! The values kept before, as a run reads them back (a field of its investigation, script_investigation): a structure
//! of arrays and objects as it was written (one of plain values packed as JSON: parsed, its caveats going to those of
//! the run), each set and record of it on its log as it is now (rebound), numbers, times, tables,
//! windows and texts as they were, a log as a Log of the run (a log let go stops the program as it is read); a set kept
//! with its query read as the records kept and those of the query from the last record of then on (it may have got
//! more text, others may have been written since), or found anew if it is cut by a slice and may have changed, or its log is
//! decoded another way now, or was while the program that kept it waited; one set for the run however many times it is read (KeptQueries)
module log_script.script_kept;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_source : decodingOf, LogSource;
import log_algebra.record_node : RecordNode;
import log_algebra.table : Table;
import log_algebra.value : Moment, RecordRef;
import log_algebra.value : EngineValue = Value;
import log_script.script_api : hold, plain, plainNull, records, ScriptRun;
import log_script.script_kinds : JsMoment, JsWindows, record, table;
import log_script.script_result : ScriptResult;
import quickjs_ng : Context, Value;
import std.typecons : Rebindable;

//! The sets kept as queries a run read (the fields of its investigation), each read once: a memo both ways between a
//! query kept (by identity: one field read twice gives one) and the set of the run it was read as. A query cut by a
//! slice is read as itself: its set is the query, and queryOf gives it back for itself. A set the run returns is kept
//! with the queries it is built on (queryOf), not with their sets of this run
package struct KeptQueries
{
    //! The steps reading a query adds to it (a union with its numbers kept and the start of what came since):
    //! a set of a run that read one may be as much deeper than run.limits.setDepth
    enum steps = 2;

    private Rebindable!(const RecordNode)[const(RecordNode)] _sets; // by the query kept
    private Rebindable!(const RecordNode)[const(RecordNode)] _queries; // by the set of the run
    // By the set of the run made of numbers kept: the decoding they were chosen by (TextsRead.decoding). They are of whole
    // records alone, so no text but by another decoding changes what they are
    private uint[const(RecordNode)] _held;

    //! @returns the set of this run the query kept `query` was read as; null if it was not read yet
    const(RecordNode) setOf(const RecordNode query)
    {
        auto found = query in _sets;
        return found is null ? null : found.get;
    }

    //! Notes `set`, the set of this run the query kept `query` is read as
    void note(const RecordNode query, const RecordNode set)
    {
        _sets[query] = set;
        _queries[set] = query;
    }

    //! Notes that the numbers kept in `set`, a set of this run, are of whole records and were chosen by the decoding `decoding`
    //! of its log
    void noteHeld(const RecordNode set, uint decoding)
    {
        _held[set] = decoding;
    }

    //! @returns whether `node` is built on a set read here whose numbers were chosen by another decoding than that of `now`,
    //!   its log (descriptions given while the program waited for the log): what is kept of it must be found anew, at every
    //!   read until the field is kept again
    bool outdated(const RecordNode node, const LogSource now) const
    {
        bool found;
        bool[const(RecordNode)] seen; // a node of many places looked at once

        void look(const RecordNode n)
        {
            if (found || n in seen)
                return;
            seen[n] = true;
            if (auto held = n in _held)
            {
                found = decodingOf(now) != *held;
                return;
            }
            foreach (source; n.sources)
                look(source);
        }

        if (_held.length)
            look(node);
        return found;
    }

    //! @returns the query kept the set `node` of this run stands for; null if it stands for none
    const(RecordNode) queryOf(const RecordNode node) const
    {
        auto found = node in _queries;
        return found is null ? null : found.get;
    }

    //! @returns whether the run read any
    bool any() const
    {
        return _sets.length > 0;
    }
}

//! @returns a value kept, or a node of a kept structure, as a value of this run; `op` names its errors (a log closed)
package Value keptNode(ref Context context, ref ScriptRun run, ref const ScriptResult node, string op)
{
    import quickjs_ng;

    if (run.faults.failed || run.host.stop.requested)
        return context.make(null); // the run ends by its fault
    // Those of a string, true or false, an array and an object; a value of the engine carries its own
    if (node.kind != ScriptResult.Kind.value)
        run.tally.caveats = run.tally.caveats.join(node.value.caveats);
    final switch (node.kind)
    {
    case ScriptResult.Kind.value:
        if (node.query.node !is null)
            return keptQuery(context, run, node, op);
        return keptValue(context, run, node.value, op);
    case ScriptResult.Kind.text:
        return context.make(node.text);
    case ScriptResult.Kind.flag:
        return context.make(cast(bool) node.flag);
    case ScriptResult.Kind.log:
        import log_script.script_logs : JsLog;

        run.host.logs.outline(node.log, op); // asked now: a log let go stops the program here
        return run.classes.log.wrap(context, JsLog(node.log));
    case ScriptResult.Kind.array:
        auto array = context.newArray();
        foreach (i, ref item; node.items)
            array[i] = keptNode(context, run, item, op);
        return array;
    case ScriptResult.Kind.object:
        auto object = context.newObject();
        foreach (i, ref item; node.items)
        {
            auto value = keptNode(context, run, item, op);
            // Defined, not set: a field named __proto__ is a field
            const name = node.names[i];
            const atom = JS_NewAtomLen(context.handle, name.ptr, name.length);
            if (atom == 0)
                throw internalError(op);
            scope (exit)
                JS_FreeAtom(context.handle, atom);
            JS_DefinePropertyValue(context.handle, object.raw, atom, JS_DupValue(context.handle, value.raw),
                JS_PROP_C_W_E);
        }
        return object;
    case ScriptResult.Kind.packedArray:
    case ScriptResult.Kind.packedObject:
        // JSON.parse defines the fields as its own, in their order: __proto__ is a field
        return context.parseJSON(node.json, op);
    }
}

private Exception internalError(string op)
{
    import log_algebra.core_error : internalFault;

    return internalFault(op, "no memory for the name of a field");
}

// A set kept with its query, as a set of this run: the records kept, as the log is now, if it can gain none and its texts
// are those it was chosen by, for good. Else the records kept before the last one of then, whole since, and those of the
// query from that one on: it may have got more text, or get it while this program waits, and others may have been written
// since. The last record of an unfinished format is never settled, though its file grows no more: such a set is read so by every
// program (the cost is not measured, docs/backlog.md). Found anew by its query if it is cut by a slice (positions move), or if the log is decoded another way since
// (descriptions given or let go: every record kept was chosen by other texts). One set for the run however many times it is read
private Value keptQuery(ref Context context, ref ScriptRun run, ref const ScriptResult kept, string op)
{
    import log_algebra.operations : rebound;
    import std.sumtype : match;

    const query = kept.query.node.get;
    if (auto made = run.queries.setOf(query))
        return records(context, run, made);
    const set = kept.value.value.match!((const ComputedRecords s) => s, (_) => ComputedRecords.init);
    // its log as it was: a log read anew since is an error, as for a set kept as a list (so asked for a set found anew
    // too). The caveats of a set that grows are of all its program asked: the query gives its own, of the records it
    // reads now
    auto now = rebound(run.host.logs, Caveated!ComputedRecords(set, kept.follows ? Caveats.init : kept.value.caveats), op);
    const source = run.host.logs.of(set.reading.log.log, op);
    const snapshot = set.reading.snapshot, texts = source.textsOf(snapshot);
    const mayChange = kept.follows || texts != kept.query.texts || !source.settled(snapshot);
    Rebindable!(const RecordNode) node = query; // found anew as it is
    if (!kept.query.outdated && !mayChange)
    {
        hold(run, now.value.numbers.bytes); // a list, as one kept with no query
        node = RecordNode.of(now.value, now.caveats);
        run.queries.noteHeld(node, texts.decoding);
    }
    else if (!kept.query.outdated && texts.decoding == kept.query.texts.decoding && !query.sliced)
    {
        // The last record is read again whatever its text: one record costs nothing, and it may go on growing while the
        // program waits. Decided by the query if it grows: what came since is read. The numbers are of the values kept, not
        // made for the run: a set of the run copies them (computed whole: records) and is held then
        const last = snapshot > 0 ? snapshot - 1 : 0;
        if (kept.follows)
            now.caveats.undecided = false;
        const whole = ComputedRecords(now.value.reading, now.value.numbers.cut(0, last));
        node = RecordNode.unite(RecordNode.of(whole, now.caveats), RecordNode.tailOf(query, last));
        run.queries.noteHeld(node, texts.decoding);
    }
    run.queries.note(query, node);
    return records(context, run, node);
}

// A value of the engine kept, as a value of this run
private Value keptValue(ref Context context, ref ScriptRun run, ref const EngineValue stored, string op)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.operations : rebound, reboundRecord;
    import log_algebra.spans : SpanSet;
    import log_algebra.time_windows : TimeWindows;
    import log_algebra.table : NoValue;
    import log_algebra.value : Number, Real, Scalar;
    import log_script.script_kinds : spans;
    import std.sumtype : match;

    return stored.value.match!(
        (const ComputedRecords set) => records(context, run, rebound(run.host.logs,
            Caveated!ComputedRecords(set, stored.caveats), op)),
        (const Scalar scalar) => scalar.match!((const Number n) => plain(context, run, cast(double) n.value,
            stored.caveats), (const Real r) => plain(context, run, r.value, stored.caveats),
            (const Moment m) => run.classes.moment.wrap(context, JsMoment(Caveated!Moment(m, stored.caveats))),
            (const RecordRef r) => record(context, run, reboundRecord(run.host.logs,
                Caveated!RecordRef(r, stored.caveats), op)),
            (const NoValue _) => plainNull(context, run, stored.caveats),
            (_) => context.make(null)),
        (const Table t) => table(context, run, rebound(run.host.logs, Caveated!Table(t, stored.caveats), op)),
        (const SpanSet s) => spans(context, run, rebound(run.host.logs, Caveated!SpanSet(s, stored.caveats), op)),
        (const TimeWindows w) => run.classes.windows.wrap(context, JsWindows(Caveated!TimeWindows(w, stored.caveats))));
}

version (unittest)
{
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_limits : ScriptLimits;
    import log_script.script_run;
    import log_script.script_api : logcatTime;
    import log_script.script_stop : ScriptStop;
    import core.time : seconds;
    import std.algorithm.searching : canFind;
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.caveats : Caveats;
    import log_algebra.core_error : internalFault;
    import log_algebra.value : Datum, Number, Real, Scalar;
    import log_script.script_run : testHost;
    import log_script.script_investigation : investigationOf;

    // What a program of the test logs found: a set of log 1, the Net records 0 and 1
    private EngineValue keptNet()
    {
        return run(`return openLogById(1).records().where(col("tag").eq("Net"));`).value;
    }

    // The investigation of the fields `kept`
    private InvestigationHost fieldsOf(EngineValue[string] kept)
    {
        ScriptResult[string] fields;
        foreach (name, value; kept)
            fields[name] = ScriptResult.of(value);
        return investigationOf(fields);
    }

    // A program run in an investigation of the fields `kept`
    private ScriptOutcome runSaved(string code, EngineValue[string] kept, ScriptLimits limits = ScriptLimits.init)
    {
        return run(code, limits, 10.seconds, null, fieldsOf(kept));
    }
}

@("keptNode: a value kept, read by a program: a set as the log is now, narrowed, counted, sliced")
unittest
{
    auto kept = ["errors": keptNet()];
    assert(recordsOf(runSaved(`return investigation.errors;`, kept)) == [0, 1], "no openLogById(1).records() in this program");
    assert(numberOf(runSaved(`return investigation.errors.count();`, kept)) == 2);
    assert(recordsOf(runSaved(`return investigation.errors.where(col("level").eq("warn"));`, kept)) == [1]);
    assert(recordsOf(runSaved(`return investigation.errors.slice(1, 6);`, kept)) == [1]);
    assert(recordsOf(runSaved(`return investigation.errors.where(text(re("retry")));`, kept)) == [1]);
}

@("keptNode: a set kept joined with a set of this program")
unittest
{
    auto kept = ["net": keptNet()];
    enum disk = `openLogById(1).records().where(col("tag").eq("Disk"))`;
    assert(recordsOf(runSaved(`return investigation.net.union(` ~ disk ~ `);`, kept)) == [0, 1, 2, 3]);
    assert(recordsOf(runSaved(`return openLogById(1).records().difference(investigation.net);`, kept)) == [2, 3]);
    assert(recordsOf(runSaved(`return investigation.net.intersection(openLogById(1).records().after(0));`, kept)) == [1]);
}

@("keptNode: a number, its caveats kept with the answer")
unittest
{
    const trimmed = Caveats(trimmed: [DocumentId(2)]);
    auto kept = ["n": EngineValue(Datum(Scalar(Number(42))), trimmed)];
    const answer = runSaved(`return investigation.n + 1;`, kept);
    assert(numberOf(answer) == 43 && answer.value.caveats.trimmed == [DocumentId(2)]);
}

@("keptNode: an array and an object give their caveats back")
unittest
{
    const trimmed = Caveats(trimmed: [DocumentId(2)]);
    ScriptResult object = ScriptResult.objectOf(["any"], [ScriptResult.of(true)]);
    ScriptResult array = ScriptResult.arrayOf([object]);
    object.value.caveats = trimmed;
    array.value.caveats = trimmed;
    foreach (kept; [object, array])
    {
        const outcome = run(`return investigation.x;`, ScriptLimits.init, 10.seconds, null, investigationOf(["x": kept]));
        assert(outcome.ok && outcome.result.value.caveats.trimmed == [DocumentId(2)], outcome.error.message);
    }
}

@("keptNode: a packed field is read as the arrays, objects, numbers and texts written, the names in their order")
unittest
{
    import log_algebra.value : Real;
    import log_algebra.table : NoValue;

    auto number(long n) => ScriptResult.of(EngineValue(Datum(Scalar(Number(n)))));
    auto inner = ScriptResult.objectOf(["b", "a", "__proto__"], [number(1), ScriptResult.of("x\"\n"),
        number(2)]);
    auto kept = ScriptResult.arrayOf([inner, ScriptResult.of(true),
        ScriptResult.of(EngineValue(Datum(Scalar(NoValue())))),
        ScriptResult.of(EngineValue(Datum(Scalar(Real(0.5))))), ScriptResult.arrayOf(null)]).packed;
    assert(kept.kind == ScriptResult.Kind.packedArray);
    const code = `const x = investigation.x; const o = x[0];
        return Object.keys(o).join() === "b,a,__proto__" && o.b === 1 && o.a === "x\"\n" && o.__proto__ === 2
            && Object.getPrototypeOf(o) === Object.prototype && x[1] === true && x[2] === null && x[3] === 0.5
            && Array.isArray(x[4]) && x[4].length === 0 && x.length === 5 ? 1 : 0;`;
    assert(numberOf(run(code, ScriptLimits.init, 10.seconds, null, investigationOf(["x": kept]))) == 1);
    auto object = ScriptResult.objectOf(["n"], [number(3)]).packed;
    assert(numberOf(run(`return investigation.o.n;`, ScriptLimits.init, 10.seconds, null, investigationOf(["o": object]))) == 3);
}

@("keptNode: a packed field gives its caveats back; read alone, it is not written; changed in place, it is")
unittest
{
    const trimmed = Caveats(trimmed: [DocumentId(2)]);
    auto kept = ScriptResult.arrayOf([ScriptResult.of(EngineValue(Datum(Scalar(Number(1))), trimmed))]).packed;
    assert(kept.kind == ScriptResult.Kind.packedArray);
    const read = run(`return investigation.x[0] + 1;`, ScriptLimits.init, 10.seconds, null, investigationOf(["x": kept]));
    assert(numberOf(read) == 2 && read.value.caveats.trimmed == [DocumentId(2)]);
    assert(read.writes.writes.length == 0, "read alone");
    const pushed = run(`investigation.x.push(2); return 0;`, ScriptLimits.init, 10.seconds, null, investigationOf(["x": kept]));
    assert(pushed.ok && pushed.writes.writes.length == 1 && pushed.writes.writes[0].value.items.length == 2);
}

@("keptNode: the numbers of a packed field are the same doubles read back, -0 a zero (a guard of the JSON written)")
unittest
{
    auto fraction(double n) => ScriptResult.of(EngineValue(Datum(Scalar(Real(n)))));
    auto kept = ScriptResult.arrayOf([fraction(0.1), fraction(1.0 / 3), fraction(-2.5e-300), fraction(1e300),
        fraction(1.7976931348623157e308), fraction(double.min_normal), fraction(123456.789)]).packed;
    assert(kept.kind == ScriptResult.Kind.packedArray);
    const code = `const x = investigation.x; return x[0] === 0.1 && x[1] === 1 / 3 && x[2] === -2.5e-300 && x[3] === 1e300
        && x[4] === Number.MAX_VALUE && x[5] === 2.2250738585072014e-308 && x[6] === 123456.789 ? 1 : 0;`;
    assert(numberOf(run(code, ScriptLimits.init, 10.seconds, null, investigationOf(["x": kept]))) == 1, kept.json);
    const zero = run(`investigation.z = [-0]; return 0;`, ScriptLimits.init, 10.seconds, null, investigationOf(null));
    assert(zero.ok && zero.writes.writes[0].value.packed.json == `[0]`);
}

@("keptNode: a field a program writes after reading a log with caveats (a stream trimmed) is packed, its caveats kept")
unittest
{
    const written = run(`investigation.x = [openLogById(2).records().count(), {a: "b"}]; return 0;`, ScriptLimits.init,
        10.seconds, null, investigationOf(null));
    assert(written.ok && written.writes.writes.length == 1, written.error.message);
    const value = written.writes.writes[0].value;
    assert(value.items[0].value.caveats.trimmed.length == 1, "each number has the caveats of the run");
    const packed = value.packed;
    assert(packed.kind == ScriptResult.Kind.packedArray && packed.value.caveats.trimmed.length == 1, packed.json);
}

@("keptNode: a string of a program with a lone surrogate is kept unpacked and read back as it was")
unittest
{
    const written = run(`investigation.x = ["\uD800", "ok"]; return 0;`, ScriptLimits.init, 10.seconds, null, investigationOf(null));
    assert(written.ok, written.error.message);
    auto packed = written.writes.writes[0].value.packed;
    assert(packed.kind == ScriptResult.Kind.array && packed.items[0].kind == ScriptResult.Kind.text, "not UTF-8");
    const read = run(`return investigation.x[0] === "\uD800" && investigation.x[1] === "ok" ? 1 : 0;`, ScriptLimits.init, 10.seconds,
        null, investigationOf(["x": packed]));
    assert(numberOf(read) == 1);
}

@("keptNode: a set kept with its query of records found once and a live filter less another: the same records read")
unittest
{
    foreach (found; [`all.groupBy("tag").at(0).records`, `all.where(col("tag").eq("Net")).snapshot()`,
            `all.where(col("tag").eq("Net"))`])
        foreach (set; [found ~ `.union(all.where(col("level").eq("error"))).difference(all.where(text(re("retry"))))`,
                found ~ `.difference(all.where(text(re("retry")))).union(all.where(col("level").eq("error")))`])
        {
            const written = run(`const all = openLogById(1).records(); investigation.x = ` ~ set ~ `; return investigation.x;`,
                ScriptLimits.init, 10.seconds, null, investigationOf(null));
            assert(recordsOf(written) == [0, 2], set);
            auto fields = ["x": cast() written.writes.writes[0].value];
            assert(recordsOf(run(`return investigation.x;`, ScriptLimits.init, 10.seconds, null, investigationOf(fields)))
                == [0, 2], "read back: " ~ set);
        }
}

@("keptNode: the log of a set is asked of the evaluation of the run, once; a program may read two values")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto t = TestEvaluation(testStores());
    auto kept = keptNet();
    const outcome = runScript(`return investigation.a.count() + investigation.b.count();`,
        testHost(t.evaluation, new ScriptStop(10.seconds), 0, fieldsOf(["a": kept, "b": kept])));
    assert(numberOf(outcome) == 4 && t.logs.opened[DocumentId(1)] == 1);
}

@("keptNode: a field gone since the run began is a wrong argument the program may catch, named by the field")
unittest
{
    import log_algebra.core_error : badArgument;

    auto gone = InvestigationHost(() => ["errors"], delegate ScriptResult(string name) {
        throw badArgument("investigation." ~ name, "the field is gone", "write it again");
    });
    assert(numberOf(run(`try { investigation.errors; } catch (e) { return e.where === "investigation.errors" && e.hint ? 1 : 0; } return 2;`,
        ScriptLimits.init, 10.seconds, null, gone)) == 1);
    const missing = errorOf(run(`return investigation.errors;`, ScriptLimits.init, 10.seconds, null, gone));
    assert(missing.kind == ScriptErrorKind.badArgument && missing.where == "investigation.errors", missing.message);
}

@("keptNode: a set of a log read anew since it was kept is a log closed, whatever the program catches")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    auto kept = keptNet();
    const stale = errorOf(runScript(`try { investigation.errors; } catch (e) {} return 1;`,
        testHost(t.evaluation, new ScriptStop(10.seconds), 0, fieldsOf(["errors": kept]))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "investigation.errors" && stale.hint.length, stale.message);
}

@("keptNode: a fault of the lookup ends the program past every catch")
unittest
{
    auto fault = run(`try { investigation.a; } catch (e) {} return 1;`, ScriptLimits.init, 10.seconds, null,
        InvestigationHost(() => ["a"], delegate ScriptResult(string name) { throw internalFault("investigation.a", "broken"); }));
    const error = errorOf(fault);
    assert(error.kind == ScriptErrorKind.internal && error.message == "broken", error.message);
}

@("keptNode: the sets it gives count in the memory of values")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64;
    const error = errorOf(runSaved(`return [investigation.a, investigation.b, investigation.c, investigation.d].length;`,
        ["a": keptNet(), "b": keptNet(), "c": keptNet(), "d": keptNet()], limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("keptNode: a time, a fraction, a table as they were kept, with their caveats")
unittest
{
    const trimmed = Caveats(trimmed: [DocumentId(2)]);
    auto kept = ["t": EngineValue(Datum(Scalar(Moment(logcatTime(120)))), trimmed),
        "f": run(`return 2.5;`).value, "rows": run(`return openLogById(1).records().select(["tag"]);`).value];
    const elapsed = runSaved(`return openLogById(1).records().lastTimeUtc() - investigation.t;`, kept);
    assert(numberOf(elapsed) == 3 && elapsed.value.caveats.trimmed == [DocumentId(2)]);
    assert(scalarOf!Moment(runSaved(`return investigation.t;`, kept)).ns == logcatTime(120));
    assert(fractionOf(runSaved(`return investigation.f * 2;`, kept)) == 5);
    assert(tableOf(runSaved(`return investigation.rows.slice(1, 2);`, kept)).rowCount == 1);
}

@("keptNode: a table of sets as the log is now: its groups read; read anew is a log closed")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto kept = ["groups": run(`return openLogById(1).records().groupBy("tag");`).value];
    assert(recordsOf(runSaved(`return investigation.groups.at(1).records;`, kept)) == [2, 3]);
    assert(recordsOf(runSaved(`return investigation.groups.at(0).records.where(col("level").eq("warn"));`, kept)) == [1]);
    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    auto groups = kept["groups"];
    const stale = errorOf(runScript(`try { investigation.groups; } catch (e) {} return 1;`,
        testHost(t.evaluation, new ScriptStop(10.seconds), 0, fieldsOf(["groups": groups]))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "investigation.groups", stale.message);
}

@("keptNode: a record as the log is now: read anew is a log closed; gone from the head of a stream, null and marked")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto kept = ["r": run(`return openLogById(1).records().at(2);`).value];
    assert(scalarOf!RecordRef(runSaved(`return investigation.r;`, kept)).record == 2);
    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    const stale = errorOf(runScript(`try { investigation.r; } catch (e) {} return 1;`,
        testHost(t.evaluation, new ScriptStop(10.seconds), 0, fieldsOf(["r": kept["r"]]))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "investigation.r", stale.message);

    const stream = scalarOf!RecordRef(run(`return openLogById(2).records().at(0);`));
    auto gone = ["g": EngineValue(Datum(Scalar(RecordRef(stream.log, stream.record - 1))))];
    const none = runSaved(`return investigation.g;`, gone);
    assert(isNone(none) && none.value.caveats.trimmed == [DocumentId(2)]);
}
