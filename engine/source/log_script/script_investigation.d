//! The investigation of a run (docs/stories/scripts.md, the plan of investigations): the global `investigation` of a
//! program, an object whose fields are those its host keeps between runs (InvestigationHost), and what the program
//! wrote to them by its end (investigationWrites). A field is read when the program first asks for it: an accessor of
//! the object reads it from the host (script_kept), notes what it was (Snapshot) and becomes a plain property; one the
//! program never touches is never read. What the program wrote is told at its end, the host keeping it or not as it
//! decides (log_script knows no store): a field assigned before it was read is written; one read is written if it is no
//! longer what it was (in place too: a push to an array); one deleted, or set to undefined, is deleted; a field the
//! program made is written. A value no field can keep (a function, a cycle) refuses every write of the run, the program
//! still answering; a stop or a fault on the way is the error of the run.
module log_script.script_investigation;

import log_script.script_api : ScriptRun;
import log_script.script_result : ScriptResult;
import log_script.script_return : Snapshot;
import quickjs_ng;

//! What a run reads of the fields of its investigation
struct InvestigationHost
{
    //! The names of the fields of the investigation as the run begins; null: the run has no investigation, its writes
    //! go nowhere. Called once, on the thread of the script
    string[] delegate() names;
    //! The field `name` as it is kept. It throws a CoreException: badArgument for a field gone since the run began.
    //! Called on the thread of the script, once a field at most
    ScriptResult delegate(string name) read;
}

//! What a run writes to a field of its investigation
struct InvestigationWrite
{
    string name;
    bool deleted;
    ScriptResult value; //!< unless deleted
}

//! What a run wrote to the fields of its investigation by its end
struct InvestigationWrites
{
    InvestigationWrite[] writes; //!< in the order of the fields of the object
    string refused; //!< why none of them can be kept (a value no field can keep, with its path); empty: they can
}

// What a run did with a field of its investigation as it began
private enum FieldState : ubyte
{
    untouched, // its accessor is there: not read
    read, // read: a plain property, its snapshot taken
    assigned, // assigned before it was read
}

//! The investigation of a run: its fields, what the run did with each, the object of the program. On the stack of the
//! run, its values of JS let go before the runtime
package struct InvestigationState
{
    string[] names; //!< of the fields as the run began
    private FieldState[] _states; // of each of names
    private Snapshot[] _snapshots; // of each of names read
    private Exception[] _gone; // of each of names gone since the run began: the error of its read, told at every touch
    private Value _object; // the investigation of the program
    private Value _getters; // an array of the getter of each of names: an accessor is told the run's by it
}

//! @brief Gives the program of `run` its global `investigation`, its fields those of the host of the investigation
package void installInvestigation(ref Context context, ref ScriptRun run) @system
{
    auto investigation = &run.investigation;
    if (run.host.investigation.names !is null)
        investigation.names = run.host.investigation.names();
    investigation._states = new FieldState[investigation.names.length];
    investigation._snapshots = new Snapshot[investigation.names.length];
    investigation._gone = new Exception[investigation.names.length];
    investigation._object = context.newObject();
    investigation._getters = context.newArray();
    foreach (i, name; investigation.names)
    {
        const atom = atomOf(context, name);
        scope (exit)
            JS_FreeAtom(context.handle, atom);
        auto getter = getterOf(context, name, i);
        auto setter = setterOf(context, name, i);
        investigation._getters[i] = getter;
        if (JS_DefinePropertyGetSet(context.handle, investigation._object.raw, atom, getter.take(), setter.take(),
                JS_PROP_CONFIGURABLE | JS_PROP_ENUMERABLE) < 0)
            throw context.takeException();
    }
    // The global itself can't be replaced: a program that tries is told why, not ignored (no strict mode)
    auto global = context.globalObject();
    const atom = atomOf(context, "investigation");
    scope (exit)
        JS_FreeAtom(context.handle, atom);
    auto get = context.newFunction!investigationGetter("investigation", 0);
    auto set = context.newFunction!investigationSetter("investigation", 1);
    if (JS_DefinePropertyGetSet(context.handle, global.raw, atom, get.take(), set.take(), 0) < 0)
        throw context.takeException();
}

//! @returns what the program of `run` wrote to the fields of its investigation by its end; none for a run with no
//!   investigation. The fields written are told first, then their values read: a value no field keeps, or a getter or a
//!   setter of the program, refuses them all, the fields written still named (InvestigationWrites.writes, no value
//!   read). Each field counts in the memory of the program
//! @throws ReturnRefused once the run has to stop (its fault latched, its stop asked); JSException of a getter of a
//!   value that threw
package InvestigationWrites investigationWrites(ref Context context, ref ScriptRun run)
{
    import log_script.script_api : hold;
    import log_script.script_return : fieldResult, ReturnRefused, unchanged;

    auto investigation = &run.investigation;
    if (run.host.investigation.names is null)
        return InvestigationWrites.init;
    size_t[string] started; // the place of each field as the run began
    foreach (i, name; investigation.names)
        started[name] = i;
    InvestigationWrites done;
    // of done.writes not deleted, in their order: an array of JS, not of D, whose collector would free a value of JS a
    // second time once the array grew and moved it
    auto values = context.newArray();
    size_t written;
    bool[string] present;
    eachProperty(context, run, (string name, ref Value value, ref Value getter) {
        hold(run, ScriptResult.sizeof + name.length);
        present[name] = true;
        const at = name in started;
        if (!getter.isUndefined || value.isException) // an accessor
        {
            if (at !is null && investigation._states[*at] == FieldState.untouched
                    && getter.raw.u.ptr is investigation._getters[*at].raw.u.ptr)
                return true; // never read
            if (!done.refused.length)
                done.refused = "investigation." ~ name ~ " is a getter or a setter: assign it a value";
            return true; // the fields written still named
        }
        // undefined deletes, whatever was read: a null read and set to undefined is gone
        if (value.isUndefined)
        {
            if (at !is null)
                done.writes ~= InvestigationWrite(name, true);
            return true;
        }
        if (at !is null && investigation._states[*at] == FieldState.read && unchanged(context, run, investigation._snapshots[*at], value))
            return true;
        done.writes ~= InvestigationWrite(name, false);
        values[written++] = value;
        return true;
    });
    foreach (name; investigation.names)
        if (name !in present)
            done.writes ~= InvestigationWrite(name, true);
    if (done.refused.length)
        return done; // no value read
    size_t next;
    foreach (ref write; done.writes)
        if (!write.deleted)
        {
            try
            {
                auto value = values[next++];
                write.value = fieldResult(context, run, value, "investigation." ~ write.name);
            }
            catch (ReturnRefused refused)
            {
                if (run.faults.failed || run.host.stop.requested)
                    throw refused;
                foreach (ref unread; done.writes)
                    unread.value = ScriptResult.init;
                done.refused = refused.error.message;
                return done;
            }
        }
    return done;
}

//! @returns the field of the investigation of `run` whose value `result` is, as the program ends (`return
//!   investigation.errors`); null if it is none: an object of JS alone is told
package string returnedField(ref Context context, ref ScriptRun run, ref Value result)
{
    if (!result.isObject || run.host.investigation.names is null)
        return null;
    string found;
    eachProperty(context, run, (string name, ref Value value, ref Value getter) {
        if (getter.isUndefined && value.isObject && value.raw.u.ptr is result.raw.u.ptr)
            found = name;
        return found is null;
    });
    return found;
}

// Calls `each` with the name, the value and the getter (undefined for a plain property) of every own property of
// the investigation of `run`, in their order, until it returns false; the walk ends once the run has to stop
// @throws ReturnRefused once the run has to stop
private void eachProperty(ref Context context, ref ScriptRun run,
    scope bool delegate(string name, ref Value value, ref Value getter) each)
{
    import log_script.script_error : ScriptError, ScriptErrorKind;
    import log_script.script_return : OwnNames, ownNames, ReturnRefused;

    string[] names;
    if (!ownNames(context, run.investigation._object, names, OwnNames.all))
        throw context.takeException();
    foreach (name; names)
    {
        if (run.faults.failed || run.host.stop.requested)
            throw new ReturnRefused(ScriptError(ScriptErrorKind.internal, "stopped")); // the run says why
        JSPropertyDescriptor descriptor;
        const atom = atomOf(context, name);
        scope (exit)
            JS_FreeAtom(context.handle, atom);
        if (JS_GetOwnProperty(context.handle, &descriptor, run.investigation._object.raw, atom) <= 0)
            continue;
        auto value = Value.adopt(context, descriptor.value);
        auto getter = Value.adopt(context, descriptor.getter);
        auto setter = Value.adopt(context, descriptor.setter);
        if (descriptor.flags & JS_PROP_GETSET && getter.isUndefined)
            getter = setter; // a setter alone: an accessor still
        if (!each(name, value, getter))
            return;
    }
}

// The atom of `name`
private JSAtom atomOf(ref Context context, string name)
{
    const atom = JS_NewAtomLen(context.handle, name.ptr, name.length);
    if (atom == 0)
        throw context.takeException();
    return atom;
}

// The field `at` made a plain property of the investigation holding `value`
private void settle(ref Context context, ref ScriptRun run, size_t at, ref Value value)
{
    const atom = atomOf(context, run.investigation.names[at]);
    scope (exit)
        JS_FreeAtom(context.handle, atom);
    if (JS_DefinePropertyValue(context.handle, run.investigation._object.raw, atom, JS_DupValue(context.handle, value.raw),
            JS_PROP_C_W_E) < 0)
        throw context.takeException();
}

// The getter of the field `at` named `name`. A function of its own: a closure made in a loop would share the
// variables of the loop. It holds the number of the field alone, no value of this context
private Value getterOf(ref Context context, string name, size_t at)
{
    return context.newFunction(name, 0, (Context c, Value, scope Value[]) => readField(c, at));
}

// ditto, the setter
private Value setterOf(ref Context context, string name, size_t at)
{
    return context.newFunction(name, 1, (Context c, Value, scope Value[] args) {
        auto value = args.length ? args[0] : c.undefined();
        return writeField(c, at, value);
    });
}

// The getter of the field `at` of the investigation: reads it from the host once, and it is a plain property from then
// on; a field gone since the run began tells the error of its read at every touch, asked of the host once
private Value readField(ref Context context, size_t at)
{
    import log_algebra.core_error : CoreException;
    import log_script.script_api : guarded;
    import log_script.script_kept : keptNode;
    import log_script.script_return : snapshotOf;

    auto run = cast(ScriptRun*) JS_GetContextOpaque(context.handle);
    const name = run.investigation.names[at];
    return guarded(context, "investigation." ~ name, (ref ScriptRun run) {
        const op = "investigation." ~ name;
        if (auto gone = run.investigation._gone[at])
            throw gone;
        ScriptResult kept;
        try
            kept = run.host.investigation.read(name);
        catch (CoreException gone)
        {
            run.investigation._gone[at] = gone;
            throw gone;
        }
        auto value = keptNode(context, run, kept, op);
        if (run.faults.failed || run.host.stop.requested)
            return value; // the run ends by its fault
        run.investigation._snapshots[at] = snapshotOf(context, run, value);
        run.investigation._states[at] = FieldState.read;
        settle(context, run, at, value);
        return value;
    });
}

// The setter of the field `at` of the investigation: the field is written, not read
private Value writeField(ref Context context, size_t at, ref Value value)
{
    import log_script.script_api : guarded;

    auto run = cast(ScriptRun*) JS_GetContextOpaque(context.handle);
    return guarded(context, "investigation." ~ run.investigation.names[at], (ref ScriptRun run) {
        run.investigation._states[at] = FieldState.assigned;
        settle(context, run, at, value);
        return Value.init;
    });
}

// The global `investigation`
private Value investigationGetter(Context context, Value, scope Value[] args)
{
    auto run = cast(ScriptRun*) JS_GetContextOpaque(context.handle);
    return run.investigation._object;
}

// The global `investigation` assigned: refused
private Value investigationSetter(Context context, Value, scope Value[] args)
{
    import log_algebra.core_error : badArgument;
    import log_script.script_api : guarded;

    return guarded(context, "investigation", (ref ScriptRun run) {
        throw badArgument("investigation", "investigation is the investigation of the run: it can't be replaced",
            "assign its fields: investigation.errors = set; delete investigation.errors");
        return Value.init;
    });
}

version (unittest)
{
    //! @returns the host of an investigation whose fields are `kept`; a field asked that is not there (gone since the
    //!   run began) is a wrong argument
    package InvestigationHost investigationOf(ScriptResult[string] kept)
    {
        import log_algebra.core_error : badArgument;
        import std.algorithm.sorting : sort;
        import std.array : array;

        return InvestigationHost(() => kept.keys.sort.array, (string name) {
            if (auto found = name in kept)
                return *found;
            throw badArgument("investigation." ~ name, "the field " ~ name ~ " is gone", "write it again");
        });
    }
}

version (unittest)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.table : NoValue;
    import log_algebra.value : Number, Scalar;
    import log_script.script_limits : ScriptLimits;
    import log_script.script_run : numberOf, recordsOf, run, ScriptErrorKind, ScriptOutcome, errorOf;
    import core.time : seconds;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.sumtype : match;

    // An investigation whose fields are those `make` returns, the fields it read counted
    private struct Counted
    {
        ScriptResult[string] fields;
        string[] read;

        InvestigationHost host()
        {
            import std.algorithm.sorting : sort;
            import std.array : array;

            return InvestigationHost(() => fields.keys.sort.array, (string name) {
                read ~= name;
                return fields[name];
            });
        }

        ScriptOutcome run(string code)
        {
            return .run(code, ScriptLimits.init, 10.seconds, null, host);
        }
    }

    // The fields of an investigation as a program found them: a set "s" (Net of the test log), a number "n", an array
    // "arr" of numbers, an object "o" of a number
    private Counted counted()
    {
        Counted c;
        c.fields = ["s": run(`return openLogById(1).records().where(col("tag").eq("Net"));`).result,
            "n": run(`return 7;`).result, "arr": run(`return [1, 2];`).result, "o": run(`return {k: 1};`).result];
        return c;
    }

    // The names written of `writes`, deleted ones as "-name"
    private string[] namesOf(in InvestigationWrites writes)
    {
        string[] names;
        foreach (ref write; writes.writes)
            names ~= (write.deleted ? "-" : "") ~ write.name;
        return names;
    }

    private long numberIn(in InvestigationWrite write)
    {
        return write.value.value.value.match!((const Scalar s) => s.match!((const Number n) => n.value, _ => -1L),
            _ => -1L);
    }
}

@("investigation: the values of many fields written are not left in the memory of D, whose collector would free them twice")
unittest
{
    import core.memory : GC;

    foreach (k; 0 .. 20)
    {
        auto c = counted();
        const outcome = c.run(`for (let i = 0; i < 40; ++i) investigation["f" + i] = {i, s: "x".repeat(i)}; return 1;`);
        assert(numberOf(outcome) == 1 && outcome.writes.writes.length >= 40);
        GC.collect();
    }
}

@("investigation: a field is read when the program asks for it, once; one never asked is never read; reading is no write")
unittest
{
    auto c = counted();
    const outcome = c.run(`const a = investigation.s.count(); const b = investigation.s.count(); const n = investigation.n; return a + b + n;`);
    assert(numberOf(outcome) == 11 && c.read == ["s", "n"], c.read.idup.to!string);
    assert(outcome.writes.writes.length == 0 && outcome.writes.refused.length == 0, namesOf(outcome.writes).to!string);
}

@("investigation: a field assigned before it is read is written, never read; one read and given back the same is not written")
unittest
{
    auto c = counted();
    const blind = c.run(`investigation.n = 8; investigation.fresh = "new"; return investigation.n;`);
    assert(numberOf(blind) == 8 && c.read.length == 0 && namesOf(blind.writes) == ["n", "fresh"]);
    assert(numberIn(blind.writes.writes[0]) == 8);
    c.read = null;
    foreach (code; [`investigation.n = investigation.n; return 1;`, `const s = investigation.s; investigation.s = s; return 1;`,
            `investigation.arr = investigation.arr; investigation.o = investigation.o; return 1;`])
        assert(c.run(code).writes.writes.length == 0, code);
}

@("investigation: a field read and changed is written: another value, a set found anew, an array or an object changed in place")
unittest
{
    auto c = counted();
    assert(namesOf(c.run(`investigation.n = investigation.n + 1; return 1;`).writes) == ["n"]);
    const narrowed = c.run(`investigation.s = investigation.s.where(col("level").eq("warn")); return 1;`);
    assert(namesOf(narrowed.writes) == ["s"]);
    narrowed.writes.writes[0].value.value.value.match!((const ComputedRecords r) {
        assert(r.numbers.array == [1]);
    }, (_) { assert(false); });
    assert(namesOf(c.run(`investigation.arr.push(3); return 1;`).writes) == ["arr"]);
    assert(namesOf(c.run(`investigation.arr[0] = 1; return 1;`).writes).length == 0, "the same value again");
    assert(namesOf(c.run(`investigation.o.k = 2; return 1;`).writes) == ["o"]);
    assert(namesOf(c.run(`investigation.o.other = 1; return 1;`).writes) == ["o"]);
    assert(namesOf(c.run(`delete investigation.o.k; return 1;`).writes) == ["o"]);
}

@("investigation: a field deleted, or set to undefined, is deleted; a field made and set to undefined is none; null is kept")
unittest
{
    auto c = counted();
    assert(namesOf(c.run(`delete investigation.n; delete investigation.s; return 1;`).writes) == ["-n", "-s"]);
    assert(c.read.length == 0, "deleted unread");
    assert(namesOf(c.run(`investigation.n = undefined; investigation.made = undefined; return 1;`).writes) == ["-n"]);
    const none = c.run(`investigation.n = null; return 1;`);
    assert(namesOf(none.writes) == ["n"] && none.writes.writes[0].value.value.value.match!(
        (const Scalar s) => s.match!((const NoValue _) => true, _ => false), _ => false));
    c.fields["z"] = run(`return null;`).result;
    assert(namesOf(c.run(`const v = investigation.z; investigation.z = undefined; return 1;`).writes) == ["-z"], "a null read, then undefined");
    assert(namesOf(c.run(`const v = investigation.z; investigation.z = null; return 1;`).writes).length == 0, "null again");
}

@("investigation: Object.keys and `in` tell the fields, with the writes of the run, and read none")
unittest
{
    import log_script.script_run : ScriptResult;

    auto c = counted();
    const outcome = c.run(`investigation.made = 1; delete investigation.n; return Object.keys(investigation).join(",") + ("s" in investigation) + ("n" in investigation);`);
    assert(outcome.ok && outcome.result.text == "arr,o,s,madetruefalse", outcome.result.text);
    assert(c.read.length == 0);
}

@("investigation: a value no field keeps refuses every write, the program answering; the path says which, the fields written named")
unittest
{
    auto c = counted();
    foreach (code, what; ["investigation.n = 1; investigation.helper = () => 1; return 5;": "investigation.helper is a function",
            "const a = []; a.push(a); investigation.c = a; return 5;": "investigation.c[0]",
            "investigation.d = {when: new Date()}; return 5;": "investigation.d.when is a Date",
            `Object.defineProperty(investigation, "g", {get() { return 1; }, enumerable: true}); return 5;`: "investigation.g is a getter"])
    {
        const outcome = c.run(code);
        assert(numberOf(outcome) == 5 && outcome.writes.refused.canFind(what), code ~ ": " ~ outcome.writes.refused);
        // the cycle found where it closes, not followed to the depth limit
        assert(!outcome.writes.refused.canFind("[0][0]"), outcome.writes.refused);
        foreach (ref write; outcome.writes.writes)
            assert(write.value == ScriptResult.init, code ~ ": no value read of " ~ write.name);
    }
    assert(namesOf(c.run("investigation.n = 1; investigation.helper = () => 1; return 5;").writes) == ["n", "helper"]);
    const getter = c.run(`investigation.n = 1; Object.defineProperty(investigation, "g", {get() { return 1; }, enumerable: true});
        investigation.after = 2; delete investigation.o; return 5;`);
    assert(getter.writes.refused.canFind("investigation.g") && namesOf(getter.writes) == ["n", "after", "-o"],
        "a getter refuses too, the fields written still named: " ~ namesOf(getter.writes).to!string);
}

@("investigation: a log is kept as a field and read back as the log; given back the same it is not written")
unittest
{
    import domain.document_id : DocumentId;

    auto c = counted();
    const kept = c.run(`investigation.l = openLogById(2); return 5;`);
    assert(numberOf(kept) == 5 && namesOf(kept.writes) == ["l"] && kept.writes.writes[0].value.kind == ScriptResult.Kind.log
        && kept.writes.writes[0].value.log == DocumentId(2), kept.writes.refused);
    c.fields["l"] = cast() kept.writes.writes[0].value;
    assert(numberOf(c.run(`return investigation.l.id();`)) == 2);
    assert(numberOf(c.run(`return investigation.l.records().count();`)) > 0, "read as the log");
    assert(c.run(`investigation.l = investigation.l; return 1;`).writes.writes.length == 0);
    assert(namesOf(c.run(`investigation.l = openLogById(3); return 1;`).writes) == ["l"], "another log");
}

@("investigation: a field gone since the run began is asked of the host once, its error told at every touch")
unittest
{
    import log_algebra.core_error : badArgument;

    size_t asked;
    auto host = InvestigationHost(() => ["gone"], (string name) {
        ++asked;
        throw badArgument("investigation." ~ name, "the field " ~ name ~ " is gone", "write it again");
        return ScriptResult.init;
    });
    const outcome = .run(`let told = 0; for (let i = 0; i < 3; i++) try { investigation.gone; } catch (e) { told++; } return told;`,
        ScriptLimits.init, 10.seconds, null, host);
    assert(numberOf(outcome) == 3 && asked == 1, asked.to!string);
    assert(outcome.writes.writes.length == 0, "a field gone is not deleted by its run");
}

@("investigation: a program that fails writes nothing; one past its memory as its fields are read is an error of the run")
unittest
{
    auto c = counted();
    const failed = c.run(`investigation.n = 9; throw new Error("no");`);
    assert(!failed.ok && failed.writes.writes.length == 0);
    ScriptLimits limits;
    limits.valueBytes = 4096; // the text of JS costs nothing until it is read as a field
    const big = .run(`investigation.t = "a".repeat(100000); return 1;`, limits, 10.seconds, null, c.host);
    assert(!big.ok && errorOf(big).kind == ScriptErrorKind.memory, "a fault is no refusal: " ~ big.writes.refused);
}

@("investigation: the investigation returned whole reads every field; the global can't be replaced")
unittest
{
    auto c = counted();
    const whole = c.run(`return investigation;`);
    assert(whole.ok && whole.result.names == ["arr", "n", "o", "s"] && c.read.length == 4, whole.error.message);
    const replaced = errorOf(c.run(`investigation = {}; return 1;`));
    assert(replaced.kind == ScriptErrorKind.badArgument && replaced.where == "investigation" && replaced.hint.canFind("investigation."),
        replaced.message);
}

@("investigation: the field returned as it is is told; a value made of it is not")
unittest
{
    auto c = counted();
    assert(c.run(`return investigation.s;`).returnedField == "s");
    assert(c.run(`investigation.mine = investigation.s.where(col("level").eq("warn")); return investigation.mine;`).returnedField == "mine");
    assert(c.run(`return investigation.s.where(col("level").eq("warn"));`).returnedField is null);
    assert(c.run(`return investigation.n;`).returnedField is null, "a number is no object");
}

@("investigation: a run with no investigation has an empty one, and what it writes goes nowhere")
unittest
{
    const outcome = run(`investigation.x = 1; return Object.keys(investigation).length * 10 + investigation.x;`);
    assert(numberOf(outcome) == 11 && outcome.writes.writes.length == 0);
}
