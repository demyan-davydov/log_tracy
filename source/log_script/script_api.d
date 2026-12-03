//! What a program of the record sets calls: logs, col, re, text and the methods of their
//! values, each one a call of the engine through one adapter (guarded), and the state of a run
//! they share (ScriptRun). Their values are structs in the memory of QuickJS: a program makes
//! none but by these calls.
module log_script.script_api;

import domain.document_id : DocumentId;
import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : badArgument, CoreError;
import log_algebra.log_source : LogSources;
import log_algebra.predicate : Predicate;
import log_core.condition_values : ModelValue;
import log_core.rule_filter : Check;
import log_script.script_error : ScriptError, ScriptErrorKind, ScriptFaults, stoppedError;
import log_script.script_limits : ScriptLimits;
import log_script.script_stop : ScriptStop;
import quickjs_ng;
import utils.portable_regex : PortableRegex, RegexNode = Node;

//! The name of the error a wrong argument is thrown to the program with
package enum badArgumentName = "BadArgument";

//! What a program has computed so far
package struct ScriptTally
{
    Caveats caveats; //!< of everything it got a plain number of
    size_t bytes; //!< of what was made for it outside the memory of JS: sets, predicates, strings
}

//! The classes of the values of a program
package struct ScriptClasses
{
    JSClass!JsRecords records;
    JSClass!JsColumn column;
    JSClass!JsRegex regex;
    JSClass!JsPredicate predicate;
}

//! One run of a program, on the stack of its thread: what its calls share
package struct ScriptRun
{
    LogSources logs;
    ScriptStop stop;
    ScriptLimits limits;
    ScriptFaults faults;
    ScriptTally tally;
    ScriptClasses classes;
}

//! A record set of a program
package struct JsRecords
{
    Caveated!ComputedRecords set;
}

//! A column named: col(id)
package struct JsColumn
{
    string id;
}

//! A regular expression of the portable dialect: re(pattern, flags)
package struct JsRegex
{
    PortableRegex regex;
}

//! A predicate and its size, kept within the limits
package struct JsPredicate
{
    Predicate predicate;
    size_t nodes;
    size_t depth;
}

//! @brief Gives `context` the calls of a program of the run `run`, which must outlive it
package void install(ref Context context, ref ScriptRun run) @system
{
    JS_SetContextOpaque(context.handle, &run);
    run.classes.records = context.defineClass!JsRecords("RecordSet")
        .method!whereMethod("where").method!countMethod("count").build();
    run.classes.column = context.defineClass!JsColumn("Column")
        .method!eqMethod("eq").method!containsMethod("contains").method!rangeMethod("range")
        .method!matchesMethod("matches").build();
    run.classes.regex = context.defineClass!JsRegex("Regex").build();
    run.classes.predicate = context.defineClass!JsPredicate("Predicate")
        .method!andMethod("and").method!orMethod("or").method!notMethod("not").build();
    context.setGlobalFunction!logsFunction("logs");
    context.setGlobalFunction!colFunction("col");
    context.setGlobalFunction!reFunction("re");
    context.setGlobalFunction!textFunction("text");
}

// Every call of a program goes through here. A wrong argument is an error the program may
// catch. Anything else (the stop of the run, a log closed, a fault) is kept as the end of the
// run, thrown past every catch, and every later call refuses
private Value guarded(ref Context context, string op, scope Value delegate(ref ScriptRun run) call)
{
    import log_algebra.core_error : CoreErrorKind, coreErrorOf;

    auto run = cast(ScriptRun*) JS_GetContextOpaque(context.handle);
    if (!run.faults.failed && run.stop.requested)
        run.faults.latch(stoppedError(run.stop.reason, op));
    if (run.faults.failed)
        return halted(context, run.faults.fault.message);
    try
    {
        auto result = call(*run);
        if (run.stop.requested)
            run.faults.latch(stoppedError(run.stop.reason, op));
        return run.faults.failed ? halted(context, run.faults.fault.message) : result;
    }
    catch (JSException e) // of JS itself, called back by a conversion
        throw e;
    catch (Exception e)
    {
        const error = coreErrorOf(e, op);
        if (error.kind == CoreErrorKind.badArgument)
            return refused(context, error);
        run.faults.latch(error, run.stop.reason);
        return halted(context, run.faults.fault.message);
    }
}

// A wrong argument thrown to the program: an Error of its own name that says the operation
// (where) and the hint
private Value refused(ref Context context, in CoreError error)
{
    auto result = context.throwError(error.message);
    auto thrown = context.takeExceptionValue();
    thrown["name"] = badArgumentName;
    thrown["where"] = error.where;
    thrown["hint"] = error.hint;
    JS_Throw(context.handle, JS_DupValue(context.handle, thrown.raw));
    return result;
}

// An error no catch of the program takes
private Value halted(ref Context context, string message)
{
    auto thrown = context.throwError(message);
    JSValue error = JS_GetException(context.handle);
    JS_SetUncatchableError(context.handle, error);
    JS_Throw(context.handle, error);
    // A promise would reject with it and go on: the next check of the interrupt ends that
    JS_RequestInterruptPoll(context.handle);
    return thrown;
}

private Value logsFunction(Context context, Value, scope Value[] args)
{
    import log_algebra.operations : all;

    return guarded(context, "logs", (ref ScriptRun run) {
        enum usage = "give the number of one log: logs(1)";
        long id = 0;
        if (args.length == 1 && args[0].isNumber)
        {
            const number = args[0].to!double;
            if (number >= 1 && number <= uint.max && number == cast(long) number)
                id = cast(long) number;
        }
        if (id == 0)
            throw badArgument("logs", "a log is named by its number, from 1", usage);
        return records(context, run, all(run.logs, DocumentId(cast(uint) id)));
    });
}

private Value colFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "col", (ref ScriptRun run) {
        const id = stringOf(run, args, 0, 1, "col", `col("tag")`);
        if (id.length == 0)
            throw badArgument("col", "the id of a column is empty", `col("tag"); text(re(...)) for the text`);
        return run.classes.column.wrap(context, JsColumn(id));
    });
}

private Value reFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "re", (ref ScriptRun run) {
        const pattern = stringOf(run, args, 0, args.length == 2 ? 2 : 1, "re", `re("time(out)?", "i")`);
        const flags = args.length == 2 ? stringOf(run, args, 1, 2, "re", `re("timeout", "i")`) : "";
        auto regex = PortableRegex.parse(pattern, flags);
        hold(run, pattern.length * RegexNode.sizeof); // its tree, roughly
        return run.classes.regex.wrap(context, JsRegex(regex));
    });
}

private Value textFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "text", (ref ScriptRun run) {
        return predicate(context, run, JsPredicate(Predicate.matching(null, regexOf(run, args, "text")), 1, 1), "text");
    });
}

private Value whereMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.operations : where;

    return guarded(context, "where", (ref ScriptRun run) {
        auto of = predicateOf(run, args, "where");
        return records(context, run, where(run.logs, self.set, of.get.predicate));
    });
}

private Value countMethod(Context context, ref JsRecords self, scope Value[] args)
{
    import log_algebra.aggregates : count;

    return guarded(context, "count", (ref ScriptRun run) {
        const found = count(self.set);
        run.tally.caveats = run.tally.caveats.join(found.caveats);
        return context.make(cast(double) found.value.value);
    });
}

private Value eqMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "eq", (ref ScriptRun run) => checked(context, run, self.id, Check.Equals, args, "eq"));
}

private Value containsMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "contains",
        (ref ScriptRun run) => checked(context, run, self.id, Check.Contains, args, "contains"));
}

private Value rangeMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "range", (ref ScriptRun run) {
        if (args.length != 2)
            throw badArgument("range", "a range has two bounds", `col("level").range("error", "warn")`);
        const p = Predicate.range(self.id, valueOf(run, args[0], "range"), valueOf(run, args[1], "range"));
        return predicate(context, run, JsPredicate(p, 1, 1), "range");
    });
}

private Value matchesMethod(Context context, ref JsColumn self, scope Value[] args)
{
    return guarded(context, "matches", (ref ScriptRun run) {
        const p = Predicate.matching(self.id, regexOf(run, args, "matches"));
        return predicate(context, run, JsPredicate(p, 1, 1), "matches");
    });
}

private Value andMethod(Context context, ref JsPredicate self, scope Value[] args)
{
    return guarded(context, "and", (ref ScriptRun run) => joined!(Predicate.allOf)(context, run, self, args, "and"));
}

private Value orMethod(Context context, ref JsPredicate self, scope Value[] args)
{
    return guarded(context, "or", (ref ScriptRun run) => joined!(Predicate.anyOf)(context, run, self, args, "or"));
}

private Value notMethod(Context context, ref JsPredicate self, scope Value[] args)
{
    return guarded(context, "not", (ref ScriptRun run) => predicate(context, run,
        JsPredicate(Predicate.not(self.predicate), self.nodes + 1, self.depth + 1), "not"));
}

// Counts `bytes` made for the program outside the memory of JS; past the limit the run ends
private void hold(ref ScriptRun run, size_t bytes)
{
    run.tally.bytes += bytes;
    if (run.tally.bytes > run.limits.valueBytes)
        run.faults.latch(ScriptError(ScriptErrorKind.memory, "the values of the program took too much memory", null,
            "narrow the sets: filter before, keep fewer of them"));
}

// The set `set` as a value of the program, its memory counted
private Value records(ref Context context, ref ScriptRun run, Caveated!ComputedRecords set)
{
    hold(run, set.value.numbers.bytes);
    return run.classes.records.wrap(context, JsRecords(set));
}

// The predicate `p` as a value of the program, if within the limits
private Value predicate(ref Context context, ref ScriptRun run, JsPredicate p, string op)
{
    if (p.nodes > run.limits.predicateNodes || p.depth > run.limits.predicateDepth)
        throw badArgument(op, "the predicate is too large",
            "join fewer conditions: one regular expression can take alternatives");
    hold(run, Predicate.sizeof);
    return run.classes.predicate.wrap(context, p);
}

private Value joined(alias join)(ref Context context, ref ScriptRun run, ref JsPredicate self, scope Value[] args,
    string op)
{
    auto other = predicateOf(run, args, op);
    const deeper = self.depth > other.get.depth ? self.depth : other.get.depth;
    return predicate(context, run, JsPredicate(join(self.predicate, other.get.predicate),
        self.nodes + other.get.nodes + 1, deeper + 1), op);
}

// eq and contains: a value, and {ignoreCase: true} after it
private Value checked(ref Context context, ref ScriptRun run, string column, Check check, scope Value[] args,
    string op)
{
    if (args.length < 1 || args.length > 2 || (args.length == 2 && !args[1].isObject))
        throw badArgument(op, "it takes a value and may take options", `col("tag").` ~ op ~ `("net", {ignoreCase: true})`);
    const ignoreCase = args.length == 2 && args[1]["ignoreCase"].to!bool;
    const p = Predicate.condition(column, check, valueOf(run, args[0], op), ignoreCase);
    return predicate(context, run, JsPredicate(p, 1, 1), op);
}

// A value of a condition as a model writes it
private ModelValue valueOf(ref ScriptRun run, ref Value v, string op)
{
    import std.conv : to;

    if (v.isString)
        return ModelValue(textOf(run, v, op));
    if (v.isNumber)
    {
        const number = v.to!double;
        if (number >= -(2.0 ^^ 53) && number <= 2.0 ^^ 53 && number == cast(long) number)
            return ModelValue((cast(long) number).to!string, true, cast(long) number);
        return ModelValue(number.to!string);
    }
    throw badArgument(op, "a value of a condition is a string or a number");
}

// The string at `at` of a call of `count` arguments
private string stringOf(ref ScriptRun run, scope Value[] args, size_t at, size_t count, string op, string usage)
{
    if (args.length != count || !args[at].isString)
        throw badArgument(op, "it takes strings", usage);
    return textOf(run, args[at], op);
}

// A copy of the string `v` of an argument, its length checked before it is copied, its memory counted
private string textOf(ref ScriptRun run, ref Value v, string op)
{
    import std.format : format;

    auto bytes = v.toUTF8(); // in the memory of JS
    if (bytes.length > run.limits.stringBytes)
        throw badArgument(op, format!"the string is too long: at most %s bytes"(run.limits.stringBytes));
    hold(run, bytes.length);
    return bytes.idup;
}

private PortableRegex regexOf(ref ScriptRun run, scope Value[] args, string op)
{
    if (args.length == 1)
    {
        auto found = run.classes.regex.tryUnwrap(args[0]);
        if (!found.isNull)
            return found.get.regex;
    }
    throw badArgument(op, "it takes a regular expression", `re("pattern", "i")`);
}

private auto predicateOf(ref ScriptRun run, scope Value[] args, string op)
{
    if (args.length == 1)
    {
        auto found = run.classes.predicate.tryUnwrap(args[0]);
        if (!found.isNull)
            return found;
    }
    throw badArgument(op, "it takes a predicate", `col("tag").eq("net"), text(re("timeout"))`);
}

version (unittest)
{
    import log_script.script_run;
    import log_script.script_stop : ScriptStop;
    import core.time : seconds;
    import std.algorithm.searching : canFind;
}

@("logs: every record of a log, by its number")
unittest
{
    assert(numberOf(run("return logs(1).count();")) == 4);
    assert(recordsOf(run("return logs(1);")) == [0, 1, 2, 3]);
}

@("where: conditions of a column")
unittest
{
    assert(recordsOf(run(`return logs(1).where(col("tag").eq("Net"));`)) == [0, 1]);
    assert(recordsOf(run(`return logs(1).where(col("tag").eq("net"));`)) == []);
    assert(recordsOf(run(`return logs(1).where(col("tag").eq("net", {ignoreCase: true}));`)) == [0, 1]);
    assert(recordsOf(run(`return logs(1).where(col("payload").contains("id="));`)) == [0, 2]);
    assert(recordsOf(run(`return logs(1).where(col("level").range("error", "warn"));`)) == [1, 2]);
    assert(recordsOf(run(`return logs(1).where(col("pid").eq(1234)).where(col("tid").eq(1251));`)) == [2, 3]);
}

@("where: regular expressions of a column or of the text of a record")
unittest
{
    assert(recordsOf(run(`return logs(1).where(col("tag").matches(re("^d", "i")));`)) == [2, 3]);
    assert(recordsOf(run(`return logs(1).where(text(re("id=\\d")));`)) == [0, 2]);
}

@("where: predicates joined by and, or, not")
unittest
{
    assert(recordsOf(run(`const net = col("tag").eq("Net");
        return logs(1).where(net.and(text(re("retry"))));`)) == [1]);
    assert(recordsOf(run(`return logs(1).where(col("tag").eq("Net").or(text(re("flushed"))));`)) == [0, 1, 3]);
    assert(recordsOf(run(`return logs(1).where(col("tag").eq("Net").not());`)) == [2, 3]);
}

@("count: a plain number, its caveats kept with the answer")
unittest
{
    assert(numberOf(run(`const n = logs(1).where(col("tag").eq("Net")).count(); return n * 10;`)) == 20);
    const trimmed = run(`const n = logs(2).count(); return n > 0 ? 1 : 0;`);
    assert(numberOf(trimmed) == 1 && trimmed.value.caveats.trimmed.length == 1, "the head of the stream is gone");
    assert(run(`return logs(1).count();`).value.caveats.empty);
}

@("guarded: a wrong argument is an error the program may catch, with the operation and a hint")
unittest
{
    assert(numberOf(run(`try { logs(1).where(col("nope").eq("x")); } catch (e) { return 7; } return 0;`)) == 7);
    const column = errorOf(run("const all = logs(1);\nreturn all.where(col(\"nope\").eq(\"x\"));"));
    assert(column.kind == ScriptErrorKind.badArgument && column.where == "where" && column.hint.canFind("payload")
        && column.line == 2, column.message ~ " | " ~ column.hint);
    const regex = errorOf(run(`return re("(a)\\1");`));
    assert(regex.kind == ScriptErrorKind.badArgument && regex.where == "re" && regex.message.canFind("character"),
        regex.message);
    foreach (code; [`return logs("1");`, `return logs(0);`, `return logs(1.5);`, `return logs();`,
            `return logs(1).where(1);`, `return logs(1).where();`, `return col(5);`, `return col("tag").eq({});`,
            `return col("tag").eq("a").and(1);`, `return text("a");`, `return col("tag").matches("a");`,
            `return col("tag").range(1);`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument, code ~ ": " ~ error.message);
    }
}

@("install: its values can't be made but by its calls")
unittest
{
    foreach (code; ["const C = logs(1).constructor; return new C();", `const C = col("a").constructor; C(); return 1;`,
            "const f = logs(1).count; return f.call({});"])
        assert(errorOf(run(code)).kind == ScriptErrorKind.script, code);
}

@("guarded: a log closed stops the program, whatever it catches")
unittest
{
    const closed = errorOf(run(`try { logs(7); } catch (e) {} return 1;`));
    assert(closed.kind == ScriptErrorKind.logClosed, closed.message);
    assert(errorOf(run(`try { logs(7); } catch (e) { for (;;); } return 1;`)).kind == ScriptErrorKind.logClosed,
        "and ends at once");
}

@("guarded: the room of a stream and a fault of the engine stop the program too")
unittest
{
    import log_algebra.core_error : internalFault, roomNeeded;

    ScriptError of(Exception fault)
    {
        import log_algebra.core_error : CoreException;

        auto logs = new FailingLogs(cast(CoreException) fault);
        return errorOf(runScript(`try { logs(1); } catch (e) {} return 1;`,
            ScriptHost(logs, new ScriptStop(10.seconds))));
    }

    assert(of(roomNeeded("all")).kind == ScriptErrorKind.roomNeeded);
    const fault = of(internalFault("all", "broken"));
    assert(fault.kind == ScriptErrorKind.internal && fault.message == "broken" && fault.where == "all");
}

@("guarded: a scan the evaluation cancels stops the program")
unittest
{
    import domain.index.match_scan : ScanProgress;
    import log_algebra.evaluation : Evaluation, TestLogs;
    import log_algebra.leased_log : ScanResources;
    import std.parallelism : TaskPool;

    auto logs = new TestLogs(testStores());
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    auto evaluation = new Evaluation(&logs.open, ScanResources(pool, null, () => true));
    scope (exit)
        evaluation.close();
    const error = errorOf(runScript(`try { logs(1).where(col("tag").eq("Net")); } catch (e) {} return 1;`,
        ScriptHost(evaluation, new ScriptStop(10.seconds))));
    assert(error.kind == ScriptErrorKind.cancelled && error.where == "where", error.message);
}

@("and, or, not: a predicate past its limits is a wrong argument")
unittest
{
    foreach (code; [`let p = col("tag").eq("a"); for (let i = 0; i < 100; ++i) p = p.not(); return 1;`,
            `let p = col("tag").eq("a"); for (let i = 0; i < 40; ++i) p = p.and(p); return 1;`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("predicate"), error.message);
    }
}

@("logs, where: sets past the memory of values stop the program")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64;
    const error = errorOf(run(`const all = logs(1); for (;;) all.where(col("tag").eq("Net"));`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("guarded: a wrong argument is known by what was thrown, not by its text")
unittest
{
    assert(numberOf(run(`try { col(5); } catch (e) { return e.where === "col" && e.hint ? 1 : 0; } return 2;`)) == 1);
    const again = errorOf(run(`try { col(5); } catch (e) { throw e; }`));
    assert(again.kind == ScriptErrorKind.badArgument && again.where == "col" && again.hint.length
        && again.message == "it takes strings", again.message);
    const copied = errorOf(run(`try { col(5); } catch (e) { throw new Error(e.message); }`));
    assert(copied.kind == ScriptErrorKind.script, copied.message);
}

@("guarded: a promise doesn't hold back the end of the run")
unittest
{
    assert(errorOf(run(`new Promise(() => logs(7)); return 1;`)).kind == ScriptErrorKind.logClosed);
    assert(errorOf(run(`for (;;) new Promise(() => logs(7));`)).kind == ScriptErrorKind.logClosed);
}

@("col, re, eq: a string past its limit is a wrong argument")
unittest
{
    foreach (code; [`return col("a".repeat(5000));`, `return re("a".repeat(5000));`, `return re("a", "i".repeat(5000));`,
            `return col("tag").eq("a".repeat(5000));`, `return col("tag").contains("я".repeat(3000));`])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("long"), code ~ ": " ~ error.message);
    }
}

@("col, re, eq: their strings count in the memory of values")
unittest
{
    ScriptLimits limits;
    limits.valueBytes = 64 << 10;
    foreach (code; [`for (;;) col("a".repeat(1000));`, `for (;;) re("abcdefgh");`,
            `const tag = col("tag"); for (;;) tag.eq("a".repeat(1000));`])
    {
        const error = errorOf(run(code, limits));
        assert(error.kind == ScriptErrorKind.memory, code ~ ": " ~ error.message);
    }
}
