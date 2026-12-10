//! The values saved before, as a run reads them back (saved(name)): a structure of arrays and objects as it was
//! returned, each set and record of it on its log as it is now (rebound), numbers, times, tables, windows and texts
//! as they were; a set kept with its query read as the records kept and those of the query written since, one set for
//! the run however many times it is read (KeptQueries)
module log_script.script_saved;

import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.record_node : RecordNode;
import log_algebra.table : Table;
import log_algebra.value : Moment, RecordRef;
import log_algebra.value : EngineValue = Value;
import log_algebra.core_error : badArgument;
import log_script.script_api : guarded, plain, plainNull, records, ScriptRun, stringOf;
import log_script.script_kinds : JsMoment, JsWindows, record, table;
import log_script.script_result : ScriptResult;
import quickjs_ng : Context, Value;
import std.typecons : Rebindable;

//! The sets kept as queries a run read by saved(name), each read once: a memo both ways between a query kept (by
//! identity: two saved() of one name give one) and the set of the run it was read as. A query cut by a slice is
//! read as itself: its set is the query, and queryOf gives it back for itself. A set the run returns is kept with the
//! queries it is built on (queryOf), not with their sets of this run
package struct KeptQueries
{
    //! The steps reading a query adds to it (a union with its numbers kept and the start of what came since):
    //! a set of a run that read one may be as much deeper than run.limits.setDepth
    enum steps = 2;

    private Rebindable!(const RecordNode)[const(RecordNode)] _sets; // by the query kept
    private Rebindable!(const RecordNode)[const(RecordNode)] _queries; // by the set of the run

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

// The value kept under a name, as this run reads it: a structure of arrays and objects as it was
// returned, each set and record in it from the log it is of now (rebound), numbers, times, tables of
// values, windows and texts as they were
package Value savedFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "saved", (ref ScriptRun run) {
        const name = stringOf(run, args, 0, 1, "saved", `saved("errors")`);
        if (run.saved is null)
            throw badArgument("saved", "no value is kept: this run has none to read", `saved("name") reads what was kept as name`);
        const kept = run.saved(name);
        return keptNode(context, run, kept);
    });
}

// A node of a kept structure as a value of this run
private Value keptNode(ref Context context, ref ScriptRun run, ref const ScriptResult node)
{
    import quickjs_ng;

    if (run.faults.failed || run.stop.requested)
        return context.make(null); // the run ends by its fault
    // Those of a string, true or false, an array and an object; a value of the engine carries its own
    if (node.kind != ScriptResult.Kind.value)
        run.tally.caveats = run.tally.caveats.join(node.value.caveats);
    final switch (node.kind)
    {
    case ScriptResult.Kind.value:
        if (node.follows)
            return keptQuery(context, run, node);
        return keptValue(context, run, node.value);
    case ScriptResult.Kind.text:
        return context.make(node.text);
    case ScriptResult.Kind.flag:
        return context.make(cast(bool) node.flag);
    case ScriptResult.Kind.array:
        auto array = context.newArray();
        foreach (i, ref item; node.items)
            array[i] = keptNode(context, run, item);
        return array;
    case ScriptResult.Kind.object:
        auto object = context.newObject();
        foreach (i, ref item; node.items)
        {
            auto value = keptNode(context, run, item);
            // Defined, not set: a field named __proto__ is a field
            const name = node.names[i];
            const atom = JS_NewAtomLen(context.handle, name.ptr, name.length);
            if (atom == 0)
                throw internalError();
            scope (exit)
                JS_FreeAtom(context.handle, atom);
            JS_DefinePropertyValue(context.handle, object.raw, atom, JS_DupValue(context.handle, value.raw),
                JS_PROP_C_W_E);
        }
        return object;
    }
}

private Exception internalError()
{
    import log_algebra.core_error : internalFault;

    return internalFault("saved", "no memory for the name of a field");
}

// A set kept with its query, as a set of this run: the records kept, as the log is now, and those of the query written
// since; a query cut by a slice is found anew (positions move as the log grows). One set for the run however many
// times it is read
private Value keptQuery(ref Context context, ref ScriptRun run, ref const ScriptResult kept)
{
    import log_algebra.operations : rebound;
    import std.sumtype : match;

    const query = kept.query.get;
    if (auto made = run.queries.setOf(query))
        return records(context, run, made);
    const set = kept.value.value.match!((const ComputedRecords s) => s, (_) => ComputedRecords.init);
    // its log as it was: a log read anew since is an error, as for a set kept as a list. The caveats
    // kept are of all its program asked: the query gives its own, of the records it reads now
    auto now = rebound(run.logs, Caveated!ComputedRecords(set, Caveats.init), "saved");
    Rebindable!(const RecordNode) node = query; // a query cut by a slice is found anew as it is
    if (!query.sliced)
    {
        // decided by the query: what came since is read. Its numbers are of the values kept, not made for the run:
        // a set of the run copies them (computed whole: records) and is held then
        now.caveats.undecided = false;
        node = RecordNode.unite(RecordNode.of(now.value, now.caveats),
            RecordNode.tailOf(query, set.reading.snapshot));
    }
    run.queries.note(query, node);
    return records(context, run, node);
}

// A value of the engine kept, as a value of this run
private Value keptValue(ref Context context, ref ScriptRun run, ref const EngineValue stored)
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
        (const ComputedRecords set) => records(context, run, rebound(run.logs,
            Caveated!ComputedRecords(set, stored.caveats), "saved")),
        (const Scalar scalar) => scalar.match!((const Number n) => plain(context, run, cast(double) n.value,
            stored.caveats), (const Real r) => plain(context, run, r.value, stored.caveats),
            (const Moment m) => run.classes.moment.wrap(context, JsMoment(Caveated!Moment(m, stored.caveats))),
            (const RecordRef r) => record(context, run, reboundRecord(run.logs,
                Caveated!RecordRef(r, stored.caveats), "saved")),
            (const NoValue _) => plainNull(context, run, stored.caveats),
            (_) => context.make(null)),
        (const Table t) => table(context, run, rebound(run.logs, Caveated!Table(t, stored.caveats), "saved")),
        (const SpanSet s) => spans(context, run, rebound(run.logs, Caveated!SpanSet(s, stored.caveats), "saved")),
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
    import log_algebra.value : Datum, Number, Scalar;
    import log_script.script_run : ScriptHost;

    // What a program of the test logs found: a set of log 1, the Net records 0 and 1
    private EngineValue keptNet()
    {
        return run(`return logs(1).records().where(col("tag").eq("Net"));`).value;
    }

    // A program run with the values kept given by `kept` (a name that is none is a wrong argument)
    private ScriptOutcome runSaved(string code, EngineValue[string] kept, ScriptLimits limits = ScriptLimits.init)
    {
        import log_algebra.core_error : badArgument;

        return run(code, limits, 10.seconds, null, (string name) {
            if (auto found = name in kept)
                return ScriptResult.of(*found);
            throw badArgument("saved", "nothing is kept as " ~ name, "name it first");
        });
    }
}

@("saved: a value kept, read by a program: a set as the log is now, narrowed, counted, sliced")
unittest
{
    auto kept = ["errors": keptNet()];
    assert(recordsOf(runSaved(`return saved("errors");`, kept)) == [0, 1], "no logs(1).records() in this program");
    assert(numberOf(runSaved(`return saved("errors").count();`, kept)) == 2);
    assert(recordsOf(runSaved(`return saved("errors").where(col("level").eq("warn"));`, kept)) == [1]);
    assert(recordsOf(runSaved(`return saved("errors").slice(1, 5);`, kept)) == [1]);
    assert(recordsOf(runSaved(`return saved("errors").where(text(re("retry")));`, kept)) == [1]);
}

@("saved: a set kept joined with a set of this program")
unittest
{
    auto kept = ["net": keptNet()];
    enum disk = `logs(1).records().where(col("tag").eq("Disk"))`;
    assert(recordsOf(runSaved(`return saved("net").union(` ~ disk ~ `);`, kept)) == [0, 1, 2, 3]);
    assert(recordsOf(runSaved(`return logs(1).records().difference(saved("net"));`, kept)) == [2, 3]);
    assert(recordsOf(runSaved(`return saved("net").intersection(logs(1).records().after(0));`, kept)) == [1]);
}

@("saved: a number, its caveats kept with the answer")
unittest
{
    const trimmed = Caveats(null, false, [DocumentId(2)]);
    auto kept = ["n": EngineValue(Datum(Scalar(Number(42))), trimmed)];
    const answer = runSaved(`return saved("n") + 1;`, kept);
    assert(numberOf(answer) == 43 && answer.value.caveats.trimmed == [DocumentId(2)]);
}

@("saved: an array and an object give their caveats back")
unittest
{
    const trimmed = Caveats(null, false, [DocumentId(2)]);
    ScriptResult object = ScriptResult.objectOf(["any"], [ScriptResult.of(true)]);
    ScriptResult array = ScriptResult.arrayOf([object]);
    object.value.caveats = trimmed;
    array.value.caveats = trimmed;
    foreach (kept; [object, array])
    {
        const outcome = run(`return saved("x");`, ScriptLimits.init, 10.seconds, null, (string) => kept);
        assert(outcome.ok && outcome.result.value.caveats.trimmed == [DocumentId(2)], outcome.error.message);
    }
}

@("saved: the log of a set is asked of the evaluation of the run, once; a program may read two values")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto t = TestEvaluation(testStores());
    auto kept = keptNet();
    const outcome = runScript(`return saved("a").count() + saved("b").count();`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(kept)));
    assert(numberOf(outcome) == 4 && t.logs.opened[DocumentId(1)] == 1);
}

@("saved: a name nothing is kept under, or none given, is a wrong argument the program may catch")
unittest
{
    assert(numberOf(runSaved(`try { saved("nope"); } catch (e) { return e.where === "saved" && e.hint ? 1 : 0; } return 2;`,
        null)) == 1);
    const missing = errorOf(runSaved(`return saved("nope");`, null));
    assert(missing.kind == ScriptErrorKind.badArgument && missing.where == "saved" && missing.hint == "name it first");
    foreach (code; [`return saved();`, `return saved(1);`, `return saved("a", "b");`, `return saved("a".repeat(5000));`])
    {
        const error = errorOf(runSaved(code, ["a": keptNet()]));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "saved", code ~ ": " ~ error.message);
    }
    const none = errorOf(run(`return saved("errors");`));
    assert(none.kind == ScriptErrorKind.badArgument && none.where == "saved", "a run given no values: " ~ none.message);
}

@("saved: a set of a log read anew since it was kept is a log closed, whatever the program catches")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    auto kept = keptNet();
    const stale = errorOf(runScript(`try { saved("errors"); } catch (e) {} return 1;`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(kept))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "saved" && stale.hint.length, stale.message);
}

@("saved: a fault of the lookup ends the program past every catch")
unittest
{
    auto fault = run(`try { saved("a"); } catch (e) {} return 1;`, ScriptLimits.init, 10.seconds, null,
        delegate ScriptResult(string name) { throw internalFault("saved", "broken"); });
    const error = errorOf(fault);
    assert(error.kind == ScriptErrorKind.internal && error.message == "broken", error.message);
}

@("saved: the sets it gives count in the memory of values")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64;
    const error = errorOf(runSaved(`for (;;) saved("errors");`, ["errors": keptNet()], limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("saved: a time, a fraction, a table as they were kept, with their caveats")
unittest
{
    const trimmed = Caveats(null, false, [DocumentId(2)]);
    auto kept = ["t": EngineValue(Datum(Scalar(Moment(logcatTime(120)))), trimmed),
        "f": run(`return 2.5;`).value, "rows": run(`return logs(1).records().materialize(["tag"]);`).value];
    const elapsed = runSaved(`return logs(1).records().lastTimeUtc() - saved("t");`, kept);
    assert(numberOf(elapsed) == 3 && elapsed.value.caveats.trimmed == [DocumentId(2)]);
    assert(scalarOf!Moment(runSaved(`return saved("t");`, kept)).ns == logcatTime(120));
    assert(fractionOf(runSaved(`return saved("f") * 2;`, kept)) == 5);
    assert(tableOf(runSaved(`return saved("rows").slice(1, 1);`, kept)).rowCount == 1);
}

@("saved: a table of sets as the log is now: its groups read; read anew is a log closed")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto kept = ["groups": run(`return logs(1).records().groupBy("tag");`).value];
    assert(recordsOf(runSaved(`return saved("groups").at(1).records;`, kept)) == [2, 3]);
    assert(recordsOf(runSaved(`return saved("groups").at(0).records.where(col("level").eq("warn"));`, kept)) == [1]);
    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    auto groups = kept["groups"];
    const stale = errorOf(runScript(`try { saved("groups"); } catch (e) {} return 1;`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(groups))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "saved", stale.message);
}

@("saved: a record as the log is now: read anew is a log closed; gone from the head of a stream, null and marked")
unittest
{
    import log_algebra.evaluation : TestEvaluation;

    auto kept = ["r": run(`return logs(1).records().at(2);`).value];
    assert(scalarOf!RecordRef(runSaved(`return saved("r");`, kept)).record == 2);
    auto t = TestEvaluation(testStores());
    t.logs.readAnew(DocumentId(1));
    const stale = errorOf(runScript(`try { saved("r"); } catch (e) {} return 1;`,
        ScriptHost(t.evaluation, new ScriptStop(10.seconds), 0, (string name) => ScriptResult.of(kept["r"]))));
    assert(stale.kind == ScriptErrorKind.logClosed && stale.where == "saved", stale.message);

    const stream = scalarOf!RecordRef(run(`return logs(2).records().at(0);`));
    auto gone = ["g": EngineValue(Datum(Scalar(RecordRef(stream.log, stream.record - 1))))];
    const none = runSaved(`return saved("g");`, gone);
    assert(isNone(none) && none.value.caveats.trimmed == [DocumentId(2)]);
}
