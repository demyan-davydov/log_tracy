//! A run of a program of the record sets (runScript): the body of a function of JS run on a
//! thread and a runtime of its own over the logs of an evaluation, under its limits, answering
//! one value of the engine or an error (ScriptOutcome). docs/stories/scripts.md.
module log_script.script_run;

import domain.document_id : DocumentId;
import log_algebra.caveats : Caveats;
import log_algebra.log_source : LogSources;
import log_algebra.value : EngineValue = Value;
import log_script.script_api : badArgumentName, ScriptRun;
public import log_script.script_error : ScriptError, ScriptErrorKind;
public import log_script.script_limits : ScriptLimits;
import log_script.script_error : stoppedError;
import log_script.script_stop : ScriptStop, StopReason;
import quickjs_ng;
import std.typecons : Nullable;

// What goes before a program: on its first line, so its lines stay, its first columns shift
private enum string prefix = "(function () { ";

//! What a run is given; the evaluation of `logs` is used by the thread of the script until
//! runScript returns
struct ScriptHost
{
    LogSources logs;
    ScriptStop stop;
    int priority; //!< of the thread of the script (core.thread.Thread); 0: as it is made
    //! The value kept under a name, for saved(name); null: none is kept. It throws a CoreException:
    //! badArgument for a name nothing is kept under. It is called on the thread of the script
    EngineValue delegate(string name) saved;
    //! Keeps the zone a program gave a log (set.setTimeZone; null minutes: as the log says) for the
    //! next programs; null: kept by none. It may throw a CoreException (the log gone). It is
    //! called on the thread of the script, before the log reads its times by the zone
    void delegate(DocumentId log, Nullable!int minutes) zoneGiven;
}

//! What a run gives: a value with the caveats of everything it asked, or an error
struct ScriptOutcome
{
    bool ok;
    EngineValue value;
    ScriptError error;
}

//! @brief Runs `code`, the body of a function, on a thread of its own and waits for it
//! @returns its value, or what stopped it: nothing of the program is thrown out
ScriptOutcome runScript(string code, ScriptHost host, ScriptLimits limits = ScriptLimits.init)
{
    import core.thread : Thread;

    ScriptOutcome outcome;
    auto thread = new Thread({
        try
        {
            if (host.priority)
                Thread.getThis.priority = host.priority;
            outcome = runHere(code, host, limits);
        }
        catch (Exception e)
            outcome = failed(ScriptError(ScriptErrorKind.internal, e.msg));
    }, limits.threadStack);
    thread.start();
    thread.join();
    return outcome;
}

// The run on this thread: the runtime and every handle of JS live on its stack
private ScriptOutcome runHere(string code, ref ScriptHost host, in ScriptLimits limits)
{
    import log_script.script_api : install;

    auto runtime = Runtime.create();
    JS_UpdateStackTop(runtime.handle);
    runtime.setMemoryLimit(limits.jsMemory);
    runtime.setMaxStackSize(limits.jsStack);
    auto context = runtime.createContext();
    auto run = ScriptRun(host.logs, host.stop, limits);
    run.saved = host.saved;
    run.zoneGiven = host.zoneGiven;
    JS_SetInterruptHandler(runtime.handle, &interrupted, &run);
    install(context, run);
    auto result = context.tryEval(prefix ~ code ~ "\n})()", "script");
    if (result.isException)
    {
        auto thrown = takeThrown(context); // taken whatever stopped the run
        if (run.faults.failed)
            return failed(run.faults.fault);
        if (host.stop.reason != StopReason.none)
            return failed(stoppedError(host.stop));
        return failed(thrownError(thrown));
    }
    if (run.faults.failed) // caught by the program and passed over
        return failed(run.faults.fault);
    if (host.stop.reason != StopReason.none) // ditto: a promise rejects with the interrupt
        return failed(stoppedError(host.stop));
    host.stop.endDeadline();
    return answer(result, run);
}

private extern (C) int interrupted(JSContext* context, void* opaque) nothrow
{
    auto run = cast(ScriptRun*) opaque;
    bool stop = true;
    try
        stop = run.faults.failed || run.stop.requested;
    catch (Exception)
    {
    }
    // Kept: a promise turns the interrupt of its executor into a rejection and goes on
    if (stop)
        JS_RequestInterruptPoll(context);
    return stop;
}

private ScriptOutcome failed(ScriptError error)
{
    return ScriptOutcome(false, EngineValue.init, error);
}

// What the program threw: the exception of JS, and what a wrong argument carries
private struct Thrown
{
    JSException exception;
    string where;
    string hint;
}

private Thrown takeThrown(ref Context context)
{
    Thrown thrown;
    auto value = context.takeExceptionValue();
    if (value.isError)
    {
        thrown.where = textOf(value, "where");
        thrown.hint = textOf(value, "hint");
    }
    JS_Throw(context.handle, JS_DupValue(context.handle, value.raw));
    thrown.exception = context.takeException();
    return thrown;
}

// The string property `name` of `value`; null if it has none or reading it fails
private string textOf(ref Value value, string name)
{
    try
    {
        auto found = value[name];
        return found.isString ? found.to!string : null;
    }
    catch (JSException)
        return null;
}

// An error JS threw out of the program: its own, or one of an argument it didn't catch
private ScriptError thrownError(const Thrown what)
{
    const thrown = what.exception;
    ScriptError error;
    // With no memory left even for its error QuickJS throws a bare null: a program that throws
    // null itself is told the same
    if ((thrown.jsName == "InternalError" && thrown.msg == "out of memory")
        || (thrown.jsName.length == 0 && thrown.msg == "null"))
        error = ScriptError(ScriptErrorKind.memory, "the program ran out of memory", null,
            "keep less in the program: narrow the sets, don't collect records in arrays");
    else if (thrown.jsName == badArgumentName)
        error = ScriptError(ScriptErrorKind.badArgument, thrown.msg, what.where, what.hint);
    else
        error = ScriptError(ScriptErrorKind.script,
            thrown.jsName.length ? thrown.jsName ~ ": " ~ thrown.msg : thrown.msg);
    locate(error, thrown.jsStack);
    return error;
}

// The line and column of `error` by the first frame of the program in `stack`
private void locate(ref ScriptError error, string stack)
{
    import std.conv : parse;
    import std.string : indexOf;
    import std.ascii : isDigit;

    enum frame = "script:";
    const at = stack.indexOf(frame);
    if (at < 0)
        return;
    auto rest = stack[at + frame.length .. $];
    if (rest.length == 0 || !rest[0].isDigit)
        return;
    error.line = parse!int(rest);
    if (rest.length < 2 || rest[0] != ':' || !rest[1].isDigit)
        return;
    rest = rest[1 .. $];
    error.column = parse!int(rest);
    if (error.line == 1)
        error.column -= cast(int) prefix.length;
}

// What the program returned as a value of the record sets, with the caveats of all it asked
private ScriptOutcome answer(ref Value result, ref ScriptRun run)
{
    import log_algebra.table : NoValue;
    import log_algebra.value : Datum, Number, Real, Scalar;
    import std.math : abs, floor, isFinite;

    static ScriptOutcome of(Datum datum, Caveats caveats)
    {
        return ScriptOutcome(true, EngineValue(datum, caveats));
    }

    if (result.isNull)
        return of(Datum(Scalar(NoValue())), run.tally.caveats);
    if (result.isNumber)
    {
        const number = result.to!double;
        if (number == floor(number) && abs(number) <= 2.0 ^^ 53)
            return of(Datum(Scalar(Number(cast(long) number))), run.tally.caveats);
        if (isFinite(number))
            return of(Datum(Scalar(Real(number))), run.tally.caveats);
    }
    auto records = run.classes.records.tryUnwrap(result);
    if (!records.isNull)
        return of(Datum(records.get.set.value), records.get.set.caveats.join(run.tally.caveats));
    auto time = run.classes.moment.tryUnwrap(result);
    if (!time.isNull)
        return of(Datum(Scalar(time.get.time.value)), time.get.time.caveats.join(run.tally.caveats));
    auto record = run.classes.record.tryUnwrap(result);
    if (!record.isNull)
        return of(Datum(Scalar(record.get.record.value)), record.get.record.caveats.join(run.tally.caveats));
    auto table = run.classes.table.tryUnwrap(result);
    if (!table.isNull)
        return of(Datum(table.get.table.value), table.get.table.caveats.join(run.tally.caveats));
    auto windows = run.classes.windows.tryUnwrap(result);
    if (!windows.isNull)
        return of(Datum(windows.get.windows.value), windows.get.windows.caveats.join(run.tally.caveats));
    auto spans = run.classes.spans.tryUnwrap(result);
    if (!spans.isNull)
        return of(Datum(spans.get.spans.value), spans.get.spans.caveats.join(run.tally.caveats));
    return failed(ScriptError(ScriptErrorKind.script,
        result.isUndefined ? "the program returned nothing" : "what the program returned is no value of the record sets",
        null, "end it with `return` of one record set, a record, a time, a table, windows of time, spans, a number "
        ~ "or null"));
}

version (unittest)
{
    import core.time : Duration, msecs, seconds;
    import domain.document_id : DocumentId;
    import domain.index.record_store : RecordStore;
    import domain.index.test_store : storeOf, TestSource, trimmedCanStore;
    import formats.dmesg : DmesgFormat;
    import formats.logcat : LogcatFormat;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.log_source : LogSource;
    import log_algebra.table : NoValue, Table;
    import log_algebra.value : Number, Real, Scalar;
    import std.algorithm.searching : canFind;
    import std.format : format;
    import std.sumtype : match;

    // Records of logcat: 0 and 1 of Net, 2 and 3 of Disk
    immutable string testLog = "11-03 14:22:01.120  1234  1250 I Net: connected id=42\n"
        ~ "11-03 14:22:01.121  1234  1250 W Net: retry 3 of 5\n"
        ~ "11-03 14:22:01.122  1234  1251 E Disk: failed id=7\n"
        ~ "11-03 14:22:01.123  1234  1251 D Disk: flushed\n";

    RecordStore[DocumentId] testStores()
    {
        auto logcat = storeOf(new TestSource(testLog), new LogcatFormat(LogcatFormat.Variant.Threadtime));
        auto dmesg = storeOf(new TestSource("[    1.500000] usb 1-1: new device\n[    2.250000] eth0: link up\n"),
            new DmesgFormat(DmesgFormat.Variant.Monotonic));
        auto wallClock = storeOf(new TestSource("[Mon Nov  3 14:22:01 2025] usb 1-1: new device\n"
            ~ "[Mon Nov  3 14:22:05 2025] eth0: link up\n"), new DmesgFormat(DmesgFormat.Variant.WallClock));
        return [DocumentId(1): logcat, DocumentId(2): trimmedCanStore([0, 1, 2, 3], 2), DocumentId(3): dmesg,
            DocumentId(4): wallClock];
    }

    // A run over the test logs: 1 of logcat (no year), 2 a candump stream (UTC) with its head gone,
    // 3 of dmesg (since boot), 4 of dmesg -T (a local time with a year)
    // The scans stopped and weighed by the stop of the run, as run_script does
    ScriptOutcome run(string code, ScriptLimits limits = ScriptLimits.init, Duration time = 10.seconds,
        bool delegate() cancelled = null, EngineValue delegate(string) saved = null)
    {
        auto stop = new ScriptStop(time, cancelled, null, limits);
        auto t = TestEvaluation(testStores(), () => stop.requested, &stop.grown);
        return runScript(code, ScriptHost(t.evaluation, stop, 0, saved), limits);
    }

    long numberOf(ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((Number n) => n.value, _ => long.min),
            _ => long.min);
    }

    size_t[] recordsOf(ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        size_t[] found;
        o.value.value.match!((const ComputedRecords r) {
            foreach (n; r.numbers.array)
                found ~= n;
        }, (_) {});
        return found;
    }

    // The scalar of the kind T the program returned, or a fault of the test
    T scalarOf(T)(ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((const T x) => cast(T) x,
            (_) => assert(false, "another scalar")), (_) => assert(false, "no scalar"));
    }

    // The number the program returned, a fraction or a whole one
    double fractionOf(ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((const Real r) => r.value,
            (const Number n) => cast(double) n.value, (_) => double.nan), (_) => double.nan);
    }

    // True if the program returned null
    bool isNone(ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((NoValue _) => true, _ => false), _ => false);
    }

    // The table the program returned
    Table tableOf(ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Table t) => cast(Table) t, (_) => assert(false, "no table"));
    }

    ScriptError errorOf(ScriptOutcome o)
    {
        assert(!o.ok, "no error");
        return o.error;
    }

    // Logs whose every ask fails with `fault`
    final class FailingLogs : LogSources
    {
        import log_algebra.core_error : CoreException;

        CoreException fault;

        this(CoreException fault)
        {
            this.fault = fault;
        }

        override LogSource of(DocumentId, string)
        {
            throw fault;
        }
    }
}

@("runScript: returns a number or null")
unittest
{
    assert(numberOf(run("return 6 * 7;")) == 42);
    const none = run("return null;");
    assert(none.ok && none.value.value.match!((const Scalar s) => s.match!((NoValue _) => true, _ => false),
        _ => false));
}

@("runScript: only a value of the record sets is an answer")
unittest
{
    foreach (code; ["const x = 1;", "return 'text';", "return [1];", "return {a: 1};", "return NaN;",
            "return true;", "return Promise.resolve(1);", "return () => 1;"])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.script && error.hint.length, code ~ ": " ~ error.message);
    }
}

@("runScript: an error of JS says its line and column in the program")
unittest
{
    const syntax = errorOf(run("return 1 +;"));
    assert(syntax.kind == ScriptErrorKind.script && syntax.line == 1 && syntax.column == 11,
        format!"%s at %s:%s"(syntax.message, syntax.line, syntax.column));
    const thrown = errorOf(run("const a = 1;\n  null.x;"));
    assert(thrown.kind == ScriptErrorKind.script && thrown.line == 2, thrown.message);
    assert(errorOf(run("throw new Error('mine');")).message.canFind("mine"));
}

@("runScript: no files, no network, no console")
unittest
{
    assert(numberOf(run(`return [typeof std, typeof os, typeof require, typeof fetch, typeof console]
        .filter(t => t !== "undefined").length;`)) == 0);
}

@("runScript: an endless program stops at its time, whatever it catches")
unittest
{
    assert(errorOf(run("for (;;);", ScriptLimits.init, 100.msecs)).kind == ScriptErrorKind.timeout);
    assert(errorOf(run("try { for (;;); } catch (e) {} return 1;", ScriptLimits.init, 100.msecs)).kind
        == ScriptErrorKind.timeout);
}

@("runScript: no promise keeps a program going past its time")
unittest
{
    foreach (code; ["new Promise(() => { for (;;); }); return 5;",
            "(async () => { for (;;); })(); return 5;",
            "for (;;) new Promise(() => { for (;;); });",
            "for (;;) (async () => { for (;;); })();",
            "for (;;) new Promise(() => { function f() { f(); } try { for (;;); } finally { f(); } });"])
    {
        const outcome = run(code, ScriptLimits.init, 100.msecs);
        assert(!outcome.ok && outcome.error.kind == ScriptErrorKind.timeout,
            format!"%s: ok=%s %s"(code, outcome.ok, outcome.error.message));
    }
}

@("runScript: the time of the program doesn't stop what is done with its answer")
unittest
{
    import core.time : MonoTime;

    MonoTime at = MonoTime.currTime;
    auto t = TestEvaluation(testStores());
    auto stop = new ScriptStop(5.seconds, null, () => at);
    assert(runScript("return 1;", ScriptHost(t.evaluation, stop)).ok);
    at += 10.seconds;
    assert(!stop.requested);
}

@("runScript: the priority of its thread; one the system refuses is an error, not thrown")
unittest
{
    import core.thread : Thread;

    int seen = int.min;
    auto logs = new class LogSources
    {
        override LogSource of(DocumentId, string)
        {
            seen = Thread.getThis.priority;
            throw new Exception("seen");
        }
    };
    runScript("logs(1);", ScriptHost(logs, new ScriptStop(10.seconds), Thread.PRIORITY_MIN));
    assert(seen == Thread.PRIORITY_MIN || Thread.PRIORITY_MIN == 0, format!"%s"(seen));
    const refused = errorOf(runScript("return 1;", ScriptHost(logs, new ScriptStop(10.seconds), int.max)));
    assert(refused.kind == ScriptErrorKind.internal, refused.message);
}

@("runScript: a cancelled program stops")
unittest
{
    assert(errorOf(run("for (;;);", ScriptLimits.init, 10.seconds, () => true)).kind == ScriptErrorKind.cancelled);
}

@("runScript: a program past its memory fails")
unittest
{
    ScriptLimits limits;
    limits.jsMemory = 16 << 20;
    const error = errorOf(run("const a = []; for (;;) a.push(new Array(1000).fill(1.5));", limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
}

@("runScript: a pass of the engine past the groups or the bytes it may build stops the run for memory")
unittest
{
    ScriptLimits groups;
    groups.passGroups = 1;
    const byTag = errorOf(run(`return logs(1).groupBy("tag");`, groups));
    assert(byTag.kind == ScriptErrorKind.memory && byTag.where == "groupBy", byTag.message);
    assert(byTag.message == "more than 1 groups in one pass: the engine stopped it" && byTag.hint.length > 0);
    const steps = errorOf(run(`return logs(2).histogram(1);`, groups));
    assert(steps.kind == ScriptErrorKind.memory && steps.where == "histogram", steps.message);
    const caught = errorOf(run(`try { logs(1).groupBy("tag"); } catch (e) {} return 1;`, groups));
    assert(caught.kind == ScriptErrorKind.memory, "past every catch");
    import std.algorithm.searching : startsWith;

    ScriptLimits bytes;
    bytes.passBytes = 16;
    const times = errorOf(run(`return logs(2).around(0, 0);`, bytes));
    assert(times.kind == ScriptErrorKind.memory && times.where == "around", times.message);
    assert(times.message.startsWith("one pass took more than "), times.message);
}

@("runScript: the same passes within their limits run")
unittest
{
    assert(run(`return logs(1).groupBy("tag");`).ok && run(`return logs(2).histogram(1);`).ok);
    assert(run(`return logs(2).around(0, 0);`).ok);
}

@("runScript: a recursion without end is an error of the program, on a thread of enough stack")
unittest
{
    const error = errorOf(run("function f() { return f(); } return f();"));
    assert(error.kind == ScriptErrorKind.script && error.message.canFind("stack"), error.message);
}
