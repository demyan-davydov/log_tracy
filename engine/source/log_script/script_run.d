//! A run of a program of the record sets (runScript): the body of a function of JS run on a
//! thread and a runtime of its own over the logs of an evaluation, under its limits, answering
//! what it returns (ScriptResult) and what it wrote to the fields of its investigation (InvestigationWrites, the host
//! saves them or not), or an error (ScriptOutcome). What a run is given, ScriptHost, is script_api's (the run holds
//! it), re-exported here, so that mcp need not import script_api. docs/stories/scripts.md.
module log_script.script_run;

import core.time : Duration;
import domain.document_id : DocumentId;
import log_algebra.caveats : Caveated, Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.core_error : coreErrorOf;
import log_algebra.clock : LogClock;
import log_algebra.log_source : LogOutline, LogSources;
import log_algebra.node_uses : NodeUses;
import log_algebra.tree_cache : TreeCache;
import log_algebra.value : EngineValue = Value;
import log_script.script_api : badArgumentName, ScriptRun;
public import log_script.script_api : ScriptHost; // what a run is given, beside ScriptRun that holds it
public import log_script.script_result : ScriptResult;
public import log_script.script_error : ScriptError, ScriptErrorKind;
public import log_script.script_limits : ScriptLimits;
public import log_script.script_investigation : InvestigationHost, InvestigationWrite, InvestigationWrites;
import log_script.script_error : stoppedError;
import log_script.script_stop : ScriptStop, StopReason;
import log_script.script_return : ReturnRefused, returnedResult;
import log_script.script_investigation : returnedField, investigationWrites;
import quickjs_ng;
import std.typecons : Nullable;

// What goes before a program: on its first line, so its lines stay, its first columns shift
private enum string prefix = "(function () { ";

version (unittest)
{
    //! @returns the host of a test: every log of `logs` taken by its id as it is (openLogById)
    package ScriptHost testHost(LogSources logs, ScriptStop stop, int priority = 0, InvestigationHost investigation = InvestigationHost.init)
    {
        auto host = ScriptHost(logs, stop, priority, investigation);
        host.openLogById = (DocumentId id) => id;
        return host;
    }
}

//! What a run gives: what the program returned, with the caveats of everything it asked, and what it wrote to its
//! investigation; or an error, and nothing written
struct ScriptOutcome
{
    bool ok;
    ScriptResult result;
    ScriptError error;
    InvestigationWrites writes; //!< of a program that ended well
    string returnedField; //!< the field of the investigation the program returned as it was (`return investigation.errors`); null: none

    //! @returns the value of a program that returned one value of the engine (or a number, or null)
    EngineValue value() const
    {
        assert(!ok || result.kind == ScriptResult.Kind.value, "the program returned no single value");
        EngineValue copy = result.value;
        return copy;
    }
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
    import log_script.script_api : freshCache, install;

    auto runtime = Runtime.create();
    JS_UpdateStackTop(runtime.handle);
    runtime.setMemoryLimit(limits.jsMemory);
    runtime.setMaxStackSize(limits.jsStack);
    auto context = runtime.createContext();
    auto run = ScriptRun(host, limits);
    run.uses = new NodeUses;
    run.cache = freshCache(run);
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
        return failed(thrownError(thrown, code));
    }
    if (run.faults.failed) // caught by the program and passed over
        return failed(run.faults.fault);
    if (host.stop.reason != StopReason.none) // ditto: a promise rejects with the interrupt
        return failed(stoppedError(host.stop));
    // The sets returned, and those written to the investigation, are computed now: under the limits of the program, an
    // error of one of the run
    ScriptResult returned;
    InvestigationWrites writes;
    string field;
    try
    {
        returned = returnedResult(context, run, result);
        writes = investigationWrites(context, run);
        field = returnedField(context, run, result);
    }
    catch (Exception e)
    {
        auto refused = cast(ReturnRefused) e;
        auto js = cast(JSException) e; // a getter of the result threw
        if (run.faults.failed)
            return failed(run.faults.fault);
        if (host.stop.reason != StopReason.none)
            return failed(stoppedError(host.stop));
        if (refused !is null)
            return failed(refused.error);
        if (js is null)
            throw e;
        return failed(thrownError(Thrown(js), code));
    }
    if (run.faults.failed)
        return failed(run.faults.fault);
    if (host.stop.reason != StopReason.none)
        return failed(stoppedError(host.stop));
    host.stop.endProgram();
    return ScriptOutcome(true, returned, ScriptError.init, writes, field);
}

private extern (C) int interrupted(JSContext* context, void* opaque) nothrow
{
    auto run = cast(ScriptRun*) opaque;
    bool stop = true;
    try
        stop = run.faults.failed || run.host.stop.requested;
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
    return ScriptOutcome(false, ScriptResult.init, error);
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

// An error JS threw out of the program `code`: its own, or one of an argument it didn't catch
private ScriptError thrownError(const Thrown what, string code)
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
    aimAtCall(error, code);
    if (error.kind == ScriptErrorKind.script && thrown.jsName == "TypeError")
        error.hint = renamedHint(code, offsetOf(code, error.line, error.column));
    return error;
}

// The hint of a call of a set's method by its old name (script_sets.renamedSetMethods) at `place` of `code`: the
// method whose name the place is on, or the one whose arguments it is in (QuickJS places a failed call where its
// arguments begin, or on the last call among them); null for none, or a place of -1. The text of the error is not
// read: it is the engine's. Strings and comments of JS are not told apart, as in aimAtCall
private string renamedHint(string code, ptrdiff_t place)
{
    import log_script.script_sets : renamedSetMethods;

    if (place < 0)
        return null;
    foreach (called; [methodNamedAt(code, place), methodAround(code, place)])
        foreach (renamed; renamedSetMethods)
            if (called.length && renamed.old == called)
                return renamed.hint;
    return null;
}

// A character of a name of JS (ASCII only, as the methods of the engine)
private bool namePart(char c) => imported!"std.ascii".isAlphaNum(c) || c == '_' || c == '$';

// The name of a method `.name` that `place` of `code` is on (its `.` or its name), followed by `(`; null if it is on
// none
private string methodNamedAt(string code, size_t place)
{
    import std.ascii : isWhite;

    if (place < code.length && code[place] == '.')
        ++place;
    size_t start = place, end = place;
    while (start > 0 && namePart(code[start - 1]))
        --start;
    while (end < code.length && namePart(code[end]))
        ++end;
    size_t next = end;
    while (next < code.length && isWhite(code[next]))
        ++next;
    return start > 0 && start < end && code[start - 1] == '.' && next < code.length && code[next] == '('
        ? code[start .. end] : null;
}

// The name of the method `.name(` whose arguments `place` of `code` is in: back to the first `(` not closed; null if
// there is none or it follows no `.name`
private string methodAround(string code, size_t place)
{
    import std.ascii : isWhite;

    size_t depth;
    for (size_t i = place; i > 0; --i)
    {
        const c = code[i - 1];
        if (c == ')')
            ++depth;
        else if (c == '(' && depth > 0)
            --depth;
        else if (c == '(')
        {
            size_t end = i - 1;
            while (end > 0 && isWhite(code[end - 1]))
                --end;
            size_t start = end;
            while (start > 0 && namePart(code[start - 1]))
                --start;
            return start > 0 && start < end && code[start - 1] == '.' ? code[start .. end] : null;
        }
    }
    return null;
}

// Moves the place of an error of the operation `error.where` to its call: QuickJS places a call
// where its arguments begin, and a call among them places it anew. From that place back, over
// lines, the first `(` not closed after a name that is `where`; strings and comments of JS not
// told apart (a guess: no such call, the place stays). Columns in bytes, as QuickJS counts them
private void aimAtCall(ref ScriptError error, string code)
{
    import std.ascii : isWhite;

    if (error.where.length == 0)
        return;
    const place = offsetOf(code, error.line, error.column);
    if (place < 0)
        return;
    size_t depth;
    for (size_t i = place; i > 0; --i)
    {
        const c = code[i - 1];
        if (c == ')')
            ++depth;
        else if (c == '(' && depth > 0)
            --depth;
        else if (c == '(')
        {
            size_t end = i - 1; // past the name: spaces between it and `(`
            while (end > 0 && isWhite(code[end - 1]))
                --end;
            size_t start = end;
            while (start > 0 && namePart(code[start - 1]))
                --start;
            if (code[start .. end] != error.where)
                continue;
            const call = placeOf(code, start);
            error.line = call.line;
            error.column = call.column;
            return;
        }
    }
}

// The offset in `code` of the line `line` and the column `column` (from 1, in bytes); -1 past its
// end or for a place before its start
private ptrdiff_t offsetOf(string code, int line, int column)
{
    if (line < 1 || column < 1)
        return -1;
    size_t at; // the start of the line
    foreach (_; 1 .. line)
    {
        while (at < code.length && code[at] != '\n')
            ++at;
        if (at == code.length)
            return -1;
        ++at;
    }
    return at + column - 1 <= code.length ? at + column - 1 : -1;
}

// The line and the column (from 1, in bytes) of the offset `offset` in `code`
private auto placeOf(string code, size_t offset)
{
    import std.typecons : tuple;

    int line = 1, column = 1;
    foreach (c; code[0 .. offset])
    {
        if (c == '\n')
        {
            ++line;
            column = 1;
        }
        else
            ++column;
    }
    return tuple!("line", "column")(line, column);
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

version (unittest)
{
    import log_script.script_investigation : investigationOf;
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
        bool delegate() cancelled = null, InvestigationHost investigation = InvestigationHost.init)
    {
        auto stop = new ScriptStop(time, cancelled, null, limits);
        auto t = TestEvaluation(testStores(), () => stop.requested, &stop.grown);
        return runScript(code, testHost(t.evaluation, stop, 0, investigation), limits);
    }

    // A DLT log of 4 records: the time of storage of each 1000 s + n, the time since its ECU started
    // (timestamp, 1/10 000 s) 1.5 s on record 1, 2.25 s on record 2, none on records 0 and 3
    ScriptOutcome runOnDlt(string code, bool storage = true, ScriptLimits limits = ScriptLimits.init)
    {
        return runOnDlt(code, [0, 15_000, 22_500, 0], storage, limits);
    }

    // A DLT log of a record of each time since its ECU started of `ticks` (1/10 000 s; 0: none)
    ScriptOutcome runOnDlt(string code, const uint[] ticks, bool storage = true, ScriptLimits limits = ScriptLimits.init)
    {
        import core.time : seconds;
        import domain.index.test_store : storeOf, TestSource;
        import formats.dlt.format : DltFormat;
        import formats.dlt.testing_utils : BuildV1;
        import log_algebra.evaluation : TestEvaluation;
        import log_script.script_stop : ScriptStop;

        ubyte[] bytes;
        foreach (i, ts; ticks)
        {
            BuildV1 r;
            r.storage = storage;
            r.storageSeconds = cast(uint)(1000 + i);
            r.withTimestamp = ts > 0;
            r.timestamp = ts;
            bytes ~= r.bytes();
        }
        auto t = TestEvaluation([DocumentId(1): storeOf(new TestSource(cast(string) bytes), new DltFormat(storage))]);
        return runScript(code, testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits)), limits);
    }

    long numberOf(const ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((Number n) => n.value, _ => long.min),
            _ => long.min);
    }

    size_t[] recordsOf(const ScriptOutcome o)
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
    T scalarOf(T)(const ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((const T x) => cast(T) x,
            (_) => assert(false, "another scalar")), (_) => assert(false, "no scalar"));
    }

    // The number the program returned, a fraction or a whole one
    double fractionOf(const ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((const Real r) => r.value,
            (const Number n) => cast(double) n.value, (_) => double.nan), (_) => double.nan);
    }

    // True if the program returned null
    bool isNone(const ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Scalar s) => s.match!((NoValue _) => true, _ => false), _ => false);
    }

    // The table the program returned
    Table tableOf(const ScriptOutcome o)
    {
        assert(o.ok, o.error.message);
        return o.value.value.match!((const Table t) => cast(Table) t, (_) => assert(false, "no table"));
    }

    ScriptError errorOf(const ScriptOutcome o)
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

        override LogOutline outline(DocumentId, string)
        {
            throw fault;
        }

        override void release()
        {
        }

        override void reclock(DocumentId, LogClock, string)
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
    foreach (code; ["const x = 1;", "return Promise.resolve(1);", "return () => 1;",
            "return new Date(0);", "return new Map();", "return col('tag');"])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.script && error.hint.length, code ~ ": " ~ error.message);
    }
}

@("runScript: any structure of arrays and objects is an answer, the values of the engine in it themselves")
unittest
{
    import log_algebra.value : RecordRef;

    const outcome = run(`const all = openLogById(1).records();
        return {total: all.count(), found: [all.at(2), {set: all.slice(0, 2), name: "x", ok: true, no: null}]};`);
    assert(outcome.ok, outcome.error.message);
    const result = outcome.result;
    assert(result.kind == ScriptResult.Kind.object && result.names == ["total", "found"]);
    assert(result.field("total").value.value.match!((const Scalar s) => s.match!((const Number n) => n.value,
        (_) => -1L), (_) => -1L) > 0);
    const found = result.field("found");
    assert(found.kind == ScriptResult.Kind.array && found.items.length == 2);
    assert(found.items[0].value.value.match!((const Scalar s) => s.match!((const RecordRef r) => r.record == 2,
        (_) => false), (_) => false), "a record in an array is a record");
    const inner = found.items[1];
    assert(inner.field("set").value.value.match!((const ComputedRecords set) => set.numbers.length == 2,
        (_) => false), "a set deep inside is computed");
    assert(inner.field("name").text == "x" && inner.field("ok").flag);
}

@("runScript: a string, true or an array alone is an answer")
unittest
{
    assert(run("return 'text';").result.text == "text");
    assert(run("return true;").result.flag);
    assert(run("return [1, [2]];").result.items.length == 2);
    assert(run("return {};").result.kind == ScriptResult.Kind.object);
}

@("runScript: what can't be returned is refused with the path to it, a cycle too")
unittest
{
    import log_script.script_return : maxResultDepth;
    import std.array : replicate;
    import std.conv : to;

    const function_ = errorOf(run(`return {a: [1, {b: () => 1}]};`));
    assert(function_.message.canFind("return.a[1].b"), function_.message);
    // the cycle found where it closes, not followed to the depth limit
    const cycle = errorOf(run(`const a = {list: []}; a.list.push(a); return a;`));
    assert(cycle.message.canFind("return.list[0]") && !cycle.message.canFind("return.list[0].list"), cycle.message);
    const deep = errorOf(run(`let a = []; for (let i = 0; i < 1000; ++i) a = [a]; return a;`));
    // The path is cut at the depth limit, and the limit is named
    assert(deep.message.canFind("return" ~ "[0]".replicate(maxResultDepth) ~ " ")
        && deep.message.canFind(" " ~ maxResultDepth.to!string ~ " "), deep.message);
    const set = errorOf(run(`return {bad: openLogById(1).records().where(col("nope").eq("1"))};`));
    assert(set.kind == ScriptErrorKind.badArgument, set.message);
    const getter = errorOf(run(`return {get a() { throw new Error("boom"); }};`));
    assert(getter.message.canFind("boom"), getter.message);
    const endless = run(`return {get a() { for (;;) {} }};`, ScriptLimits.init, 200.msecs);
    assert(!endless.ok && endless.error.kind == ScriptErrorKind.timeout, endless.error.message);
    // The same object twice is no cycle
    assert(run(`const one = [1]; return [one, one];`).ok);
}

@("runScript: only a Date is told to return its toISOString(); a column or a predicate is told of where")
unittest
{
    assert(errorOf(run(`return {d: new Date()};`)).message.canFind("toISOString"));
    foreach (code; [`return {m: new Set()};`, `return {m: new Map()};`, `return [() => 1];`])
        assert(!errorOf(run(code)).message.canFind("toISOString"), code);
    foreach (code; [`return col("tag").eq("Net");`, `return {c: col("tag")};`])
        assert(errorOf(run(code)).message.canFind("set.where("), errorOf(run(code)).message);
}

@("runScript: a function returned is told to be called, as a method a model leaves uncalled: t.count for t.count()")
unittest
{
    foreach (code, path; [`return {n: openLogById(1).records().count};`: "return.n", `return [() => 1];`: "return[0]"])
    {
        const error = errorOf(run(code));
        assert(error.kind == ScriptErrorKind.script && error.message.canFind(path)
            && error.message.canFind("count()") && error.message.canFind("row.first"), error.message);
    }
}

@("runScript: a structure that grows by sharing itself stops at the memory of the program")
unittest
{
    auto limits = ScriptLimits.init;
    limits.valueBytes = 1 << 20;
    const error = errorOf(run(`let a = ["x"]; for (let i = 0; i < 60; ++i) a = [a, a]; return a;`, limits));
    assert(error.kind == ScriptErrorKind.memory, error.message);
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

@("runScript: a wrong argument is placed on its call, not on a call in its arguments")
unittest
{
    // QuickJS places a call where its arguments begin; a call among them places it anew
    const global = errorOf(run(`return timeWindow(new Date(2), new Date(1));`));
    assert(global.where == "timeWindow" && global.line == 1 && global.column == 8,
        format!"%s:%s"(global.line, global.column));
    const method = errorOf(run("const s = openLogById(1).records();\nreturn s.slice(s.count(), \"x\");"));
    assert(method.where == "slice" && method.line == 2 && method.column == 10,
        format!"%s:%s"(method.line, method.column));
    const lines = errorOf(run("return timeWindow(\n  new Date(2),\n  new Date(1));"));
    assert(lines.line == 1 && lines.column == 8, format!"%s:%s"(lines.line, lines.column));
    const nested = errorOf(run(`return openLogById(1).records().slice(openLogById(1).records().slice(0, 1).count(), "x");`));
    assert(nested.line == 1 && nested.column == 33, format!"the outer one: %s:%s"(nested.line, nested.column));
}

@("offsetOf: the offset of a line and a column of a program, in bytes; -1 outside it")
unittest
{
    assert(offsetOf("ab\ncd", 1, 1) == 0 && offsetOf("ab\ncd", 2, 2) == 4);
    assert(offsetOf("ab\ncd", 2, 3) == 5, "the end of the program is a place");
    assert(offsetOf("ab\ncd", 2, 4) == -1 && offsetOf("ab\ncd", 3, 1) == -1);
    assert(offsetOf("ab", 0, 1) == -1 && offsetOf("ab", 1, 0) == -1);
}

@("placeOf: the line and the column of an offset of a program, in bytes")
unittest
{
    assert(placeOf("ab\ncd", 0).line == 1 && placeOf("ab\ncd", 0).column == 1);
    const second = placeOf("ab\ncd", 4);
    assert(second.line == 2 && second.column == 2);
    assert(placeOf("é\n", 2).column == 3, "bytes, not characters");
    foreach (offset; 0 .. 6)
    {
        const p = placeOf("ab\ncd", offset);
        assert(offsetOf("ab\ncd", p.line, p.column) == offset, "one the reverse of the other");
    }
}

@("runScript: a call of another name that ends with the name of the operation is not its call")
unittest
{
    const other = errorOf(run("const mytimeWindow = timeWindow;\nreturn mytimeWindow(new Date(2), new Date(1));"));
    // A guard: the place QuickJS gives (the last call among its arguments, `Date`) kept; never the
    // name inside `mytimeWindow`
    assert(other.where == "timeWindow" && other.line == 2 && other.column == 38,
        format!"%s:%s"(other.line, other.column));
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
    assert(runScript("return 1;", testHost(t.evaluation, stop)).ok);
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
            throw new Exception("read");
        }

        override LogOutline outline(DocumentId, string)
        {
            seen = Thread.getThis.priority;
            throw new Exception("seen");
        }

        override void release()
        {
        }

        override void reclock(DocumentId, LogClock, string)
        {
        }
    };
    runScript("openLogById(1).records();", testHost(logs, new ScriptStop(10.seconds), Thread.PRIORITY_MIN));
    assert(seen == Thread.PRIORITY_MIN || Thread.PRIORITY_MIN == 0, format!"%s"(seen));
    const refused = errorOf(runScript("return 1;", testHost(logs, new ScriptStop(10.seconds), int.max)));
    assert(refused.kind == ScriptErrorKind.internal, refused.message);
}

@("runScript: a description of a log's records reads nothing; its first value takes the snapshot")
unittest
{
    foreach (code; ["openLogById(1);", `const s = openLogById(1).records().where(text(re("a"))).slice(0, 2);`,
            "openLogById(1).columns(); openLogById(1).timeKind(); openLogById(1).records(0, 2);"])
    {
        auto t = TestEvaluation(testStores());
        const outcome = runScript(code ~ " return 1;", testHost(t.evaluation, new ScriptStop(5.seconds)));
        assert(outcome.ok, code ~ ": " ~ outcome.error.message);
        assert(t.logs.opened.length == 0, code);
    }
    auto t = TestEvaluation(testStores());
    assert(runScript("return openLogById(1).records().count();", testHost(t.evaluation, new ScriptStop(5.seconds))).ok);
    assert(t.logs.opened == [DocumentId(1): size_t(1)]);
}

@("runScript: after a wait the program sees the log as it is by then; what it had stays")
unittest
{
    import domain.index.test_store : numberedLines, scanRest, storeOf, TestSource;
    import std.typecons : Nullable;

    auto source = new TestSource(numberedLines(0, 20));
    auto store = storeOf(source);
    auto t = TestEvaluation([DocumentId(1): store]);
    auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
    host.waitLog = (DocumentId, Nullable!size_t, Duration) {
        source.write(numberedLines(20, 50));
        scanRest(store);
        return true;
    };
    // had: 3 of 20; now: 8 of 50, the set counted before the wait read anew
    const outcome = runScript(`const log = openLogById(1), s = log.records().where(text(re("seven")));
        const had = s.count(), all = log.count();
        log.waitRecords(50);
        return had * 1000000 + s.count() * 10000 + all * 100 + log.count();`, host);
    assert(outcome.ok, outcome.error.message);
    assert(numberOf(outcome) == 3_082_050, format!"%s"(numberOf(outcome)));
}

@("runScript: a wait gives back the memory of the sets it dropped, not of those snapshot() keeps")
unittest
{
    import domain.index.test_store : storeOf;
    import std.typecons : Nullable;

    ScriptOutcome waiting(string body_)
    {
        auto t = TestEvaluation([DocumentId(1): storeOf(10_000)]);
        ScriptLimits limits;
        limits.valueBytes = 40_000; // the 1,714 records of the set take 6,856 bytes: five times, not ten
        auto host = testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits));
        host.waitLog = (DocumentId, Nullable!size_t, Duration) => true;
        return runScript(`const log = openLogById(1), s = log.records().where(text(re("[05]$"))), kept = [];
            for (let i = 0; i < 10; i++) { ` ~ body_ ~ ` log.waitRecords(1); }
            return kept.length;`, host, limits);
    }

    const counted = waiting("s.count();");
    assert(counted.ok, "counted and dropped by each wait: " ~ counted.error.message);
    const kept = waiting("kept.push(s.snapshot());");
    assert(!kept.ok && kept.error.kind == ScriptErrorKind.memory, "ten sets kept: " ~ kept.error.message);
}

@("runScript: a snapshot of a set kept already takes nothing more of the memory a wait gives back")
unittest
{
    import domain.index.test_store : storeOf;
    import std.typecons : Nullable;

    auto t = TestEvaluation([DocumentId(1): storeOf(10_000)]);
    ScriptLimits limits;
    limits.valueBytes = 40_000;
    auto host = testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits));
    host.waitLog = (DocumentId, Nullable!size_t, Duration) => true;
    const outcome = runScript(`const log = openLogById(1), s = log.records().where(text(re("[05]$")));
        const other = log.records().where(text(re("[16]$"))), old = s.snapshot();
        log.waitRecords(1);
        for (let i = 0; i < 10; i++) { old.snapshot(); other.indexOf(1); log.waitRecords(1); }
        return old.count();`, host, limits);
    assert(outcome.ok, outcome.error.message);
}

@("runScript: a piece of a set kept across a wait does not keep the whole set in memory")
unittest
{
    import core.memory : GC;
    import domain.index.test_store : storeOf;
    import std.typecons : Nullable;

    // `s` is some 20 000 records, 80 KB: whole again after each wait, a few of them kept
    foreach (piece; [`s.before(50)`, `s.slice(0, 8)`, `s.records(0, 50)`])
    {
        auto t = TestEvaluation([DocumentId(1): storeOf(100_000)]);
        ScriptLimits limits;
        limits.valueBytes = 200_000;
        auto host = testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits));
        size_t[] used; // of the heap, at each wait
        host.waitLog = (DocumentId, Nullable!size_t, Duration) {
            GC.collect();
            used ~= GC.stats.usedSize;
            return true;
        };
        const outcome = runScript(`const s = openLogById(1).records().where(text(re("[05]$"))), kept = [];
            s.count();
            for (let i = 0; i < 24; i++) {
                s.at(0); s.at(1);
                kept.push(` ~ piece ~ `.snapshot());
                openLogById(1).waitRecords(1);
            }
            return kept.length;`, host, limits);
        assert(outcome.ok && numberOf(outcome) == 24, piece ~ ": " ~ outcome.error.message);
        // kept whole, the 20 sets of between would be 1.6 MB
        assert(used[$ - 1] < used[3] + 600_000, format!"%s: %s bytes more"(piece, used[$ - 1] - used[3]));
    }
}

version (unittest)
{
    // A log of `lines` numbered lines that grows by `write`, read by the runs of `run`; what a run returns is kept
    // under its name for the runs after it
    private struct Growing
    {
        import domain.index.record_store : RecordStore;
        import domain.index.test_store : TestSource;

        TestSource source;
        RecordStore store;
        TestEvaluation t;
        size_t written;
        ScriptResult[string] kept;

        static Growing of(size_t lines)
        {
            import domain.index.test_store : numberedLines, storeOf;

            Growing g;
            g.source = new TestSource(numberedLines(0, lines));
            g.store = storeOf(g.source);
            g.t = TestEvaluation([DocumentId(1): g.store]);
            g.written = lines;
            return g;
        }

        void write(size_t to)
        {
            import domain.index.test_store : numberedLines, scanRest;

            source.write(numberedLines(written, to));
            written = to;
            scanRest(store);
        }

        // A log of `text` read by ContinuedLines, more of it to come: its last record is read while it may still grow
        static Growing ofContinued(string text)
        {
            import domain.index.test_store : ContinuedLines;

            Growing g;
            g.source = new TestSource;
            g.source.complete(false);
            g.store = new RecordStore(g.source, new ContinuedLines);
            g.t = TestEvaluation([DocumentId(1): g.store]);
            g.write(text);
            return g;
        }

        void write(string text)
        {
            import domain.index.test_store : scanRest;

            source.write(text);
            scanRest(store, false);
        }

        // Runs `code`, keeping its value as `name` if one is given; how many records its run read in `read`
        ScriptOutcome run(string code, string name = null)
        {
            auto outcome = attempt(code);
            assert(outcome.ok, code ~ ": " ~ outcome.error.message);
            if (name.length)
                kept[name] = outcome.result;
            return outcome;
        }

        // Runs `code` within `limits`, whatever comes of it; a wait of it writes `grows` lines more first, or `comes`,
        // and gives `recordsCome`
        ScriptOutcome attempt(string code, ScriptLimits limits = ScriptLimits.init)
        {
            import log_algebra.core_error : badArgument;
            import std.typecons : Nullable;

            t.evaluation.release(); // a program reads the logs as they are when it starts
            const before = t.progress.positions;
            auto host = testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits), 0, investigationOf(kept.dup));
            host.waitLog = (DocumentId, Nullable!size_t, Duration time) {
                import core.thread : Thread;

                if (comes.length)
                    write(comes);
                else
                    write(written + grows);
                comes = null;
                if (!recordsCome)
                    Thread.sleep(time); // false before the time is out would say that the log won't grow
                return recordsCome;
            };
            auto outcome = runScript(code, host, limits);
            read = t.progress.positions - before;
            return outcome;
        }

        size_t read;
        size_t grows;
        string comes; // by the next wait, once
        bool recordsCome = true;
    }

    // Sets of a log of ContinuedLines by a word of the text, each as it is returned: those that go on with the log, those
    // that can't, a list
    private immutable string[string] byWord;

    shared static this()
    {
        enum log = `openLogById(1).records()`, fault = `.where(text(re("fault")))`;
        byWord = [
            "has": log ~ fault,
            "lacks": log ~ `.difference(` ~ log ~ fault ~ `)`,
            "last": log ~ `.lastWhere(text(re("fault")), 1)`,
            "frozen": log ~ `.snapshot()` ~ fault,
            "frozenLacks": log ~ `.snapshot().difference(` ~ log ~ fault ~ `)`,
            "frozenLast": log ~ `.snapshot().lastWhere(text(re("fault")), 1)`,
            "bounded": `openLogById(1).records(0, 2)` ~ fault,
            "list": log ~ fault ~ `.snapshot()`,
        ];
    }
}

@("runScript: a field of the investigation: a set kept with its query has its last record chosen again by the text that came to it")
unittest
{
    foreach (more; [false, true]) // the text alone, or records after it
    {
        auto g = Growing.ofContinued("10:00 a fault\n10:01 b\n");
        foreach (name, code; byWord)
            g.run(`return ` ~ code ~ `;`, name);
        assert(recordsOf(g.run(`return investigation.has;`)) == [0] && recordsOf(g.run(`return investigation.lacks;`)) == [1]);
        g.write(more ? " fault\n10:02 c fault\n10:03 d\n" : " fault\n");
        size_t[] of(string name) => recordsOf(g.run(`return investigation.` ~ name ~ `;`));
        assert(of("has") == (more ? [0, 1, 2] : [0, 1]), "it began to match");
        assert(of("lacks") == (more ? [size_t(3)] : []), "it is of the set no more");
        assert(of("last") == (more ? [2] : [1]));
        assert(of("frozen") == [0, 1] && of("frozenLacks") == [] && of("frozenLast") == [1], "of the records of then");
        assert(of("bounded") == [0, 1]);
        assert(of("list") == [0], "a list is the records it had");
    }
}

@("runScript: a field of the investigation: a set read before its last record got more text, kept again after it, is of the text of now")
unittest
{
    import std.format : format;

    foreach (more; [false, true])
        foreach (name, code; byWord)
        {
            auto g = Growing.ofContinued("10:00 a fault\n10:01 b\n");
            g.run(`return ` ~ code ~ `;`, name);
            g.comes = more ? " fault\n10:02 c\n" : " fault\n";
            g.run(format!`const s = investigation.%s; s.count(); openLogById(1).waitRecords(3); return s;`(name), "again");
            const found = recordsOf(g.run(`return investigation.again;`));
            const expected = name == "list" ? [size_t(0)] : recordsOf(g.run(`return ` ~ code ~ `;`));
            // cut to the records of then: what the code asked now would take of those written since is not of it
            const now = name == "frozenLacks" ? [] : expected;
            assert(found == now, format!"%s: %s, not %s"(name, found, now));
        }
}

@("runScript: a field of the investigation: a set asked before and after a wait is of the text of now, as the same set written in the program")
unittest
{
    import std.format : format;

    foreach (more; [false, true])
        foreach (name, code; byWord)
        {
            auto g = Growing.ofContinued("10:00 a fault\n10:01 b\n");
            g.run(`return ` ~ code ~ `;`, name);
            enum around = `const s = %s; s.count(); openLogById(1).waitRecords(3); return %s;`;
            foreach (again; ["s", `investigation.` ~ name]) // the set held, and the field read again
            {
                const comes = more ? " fault\n10:02 c\n" : " fault\n";
                auto written = Growing.ofContinued("10:00 a fault\n10:01 b\n");
                written.comes = comes;
                const expected = name == "list" ? [size_t(0)] : recordsOf(written.run(format!around(code, "s")));
                auto read = Growing.ofContinued("10:00 a fault\n10:01 b\n");
                read.kept = g.kept;
                read.comes = comes;
                const found = recordsOf(read.run(format!around(`investigation.` ~ name, again)));
                // snapshot() asked anew in a program is of the records it found then: so is the set kept
                assert(found == expected, format!"%s, %s: %s, not %s"(name, again, found, expected));
            }
        }
}

@("runScript: a field of the investigation: a set of records whose last one got more text is not searched anew: that record alone is read")
unittest
{
    import std.array : replicate;

    auto g = Growing.ofContinued(replicate("10:00 a fault\n", 5000));
    foreach (name; ["has", "frozen", "bounded"])
        g.run(`return ` ~ byWord[name] ~ `;`, name);
    g.write(" more\n10:01 b\n");
    const decoded = *g.t.decodes;
    foreach (name; ["has", "frozen", "bounded"])
        g.run(`return investigation.` ~ name ~ `.count();`);
    assert(*g.t.decodes - decoded <= 10, format!"%s decoded"(*g.t.decodes - decoded));
}

@("runScript: a field of the investigation: a set kept as it was returned goes on with the log: the records written since alone are read")
unittest
{
    auto g = Growing.of(10_000);
    g.run(`return openLogById(1).records().where(text(re("seven")));`, "s"); // 1,429 of 10,000
    g.write(10_100);
    const decoded = *g.t.decodes;
    const now = g.run(`return investigation.s.count();`);
    assert(numberOf(now) == 1443, format!"%s"(numberOf(now)));
    assert(*g.t.decodes - decoded <= 2 * 100, format!"the 100 written since, not the set anew: %s decoded"(
        *g.t.decodes - decoded));
    assert(!now.result.value.caveats.undecided, "found as the log is now: nothing undecided");
    // a snapshot returned is a list of the records it had: it stays so
    g.run(`return openLogById(1).records().where(text(re("seven"))).snapshot();`, "old");
    g.write(10_200);
    const kept = g.run(`return investigation.old.count() * 100000 + openLogById(1).records().where(text(re("seven")))`
        ~ `.difference(investigation.old).count();`);
    assert(numberOf(kept) == 1443 * 100_000 + 15, format!"%s"(numberOf(kept)));
}

@("runScript: a field of the investigation: a set cut by first, last or slice is found anew as the log is now, not gone on with")
unittest
{
    auto g = Growing.of(100);
    g.run(`return openLogById(1).records().lastWhere(text(re("seven")), 2);`, "last");
    g.write(120);
    assert(recordsOf(g.run(`return investigation.last;`)) == [112, 119]);
}

@("runScript: a field of the investigation: a set kept with its query is found anew once the log is decoded another way (descriptions given); a list stays")
unittest
{
    import domain.index.test_store : storeOf, TestSource;
    import formats.dlt.fibex : fibexOf, logFrame, parseFibex, textPdu;
    import formats.dlt.format : DltFormat, withFibex;
    import formats.dlt.testing_utils : BuildV1, bytesOf;
    import std.typecons : Nullable;

    BuildV1 r;
    r.extended = false;
    r.payload = bytesOf(3u);
    const described = r.bytes();
    r.payload = bytesOf(4u);
    auto store = storeOf(new TestSource(cast(string)(described ~ r.bytes() ~ described)), new DltFormat());
    auto t = TestEvaluation([DocumentId(1): store]);
    ScriptResult[string] kept;
    const fibex = parseFibex(fibexOf(textPdu("P_T", "Started"), logFrame("ID_3", "APP1", "CON1", "P_T")));
    ScriptOutcome read(string code)
    {
        t.evaluation.release(); // a program reads the logs as they are when it starts
        auto host = testHost(t.evaluation, new ScriptStop(10.seconds), 0, investigationOf(kept.dup));
        host.waitLog = (DocumentId, Nullable!size_t, Duration) { // the descriptions given meanwhile
            store.replaceFormat(withFibex(store.format, fibex));
            return true;
        };
        auto outcome = runScript(code, host);
        assert(outcome.ok, code ~ ": " ~ outcome.error.message);
        return outcome;
    }

    enum numbered = `openLogById(1).records().where(text(re("^\\[3\\]")))`;
    enum started = `openLogById(1).records().where(text(re("Started")))`;
    kept["numbered"] = read(`return ` ~ numbered ~ `;`).result;
    kept["list"] = read(`return ` ~ numbered ~ `.snapshot();`).result;
    kept["started"] = read(`return ` ~ started ~ `;`).result;
    // Those that can gain no record: cut before one, and found of it by one more condition
    kept["bounded"] = read(`return openLogById(1).records(0, 2).where(text(re("Started")));`).result;
    kept["narrower"] = read(`return investigation.bounded.where(text(re("St")));`).result;
    assert(!kept["bounded"].follows && !kept["narrower"].follows && kept["started"].follows);
    assert(recordsOf(read(`return investigation.bounded;`)) == []);
    assert(recordsOf(read(`return investigation.numbered;`)) == [0, 2] && recordsOf(read(`return investigation.started;`)) == []);

    // Read by the texts of before, kept after they changed: not taken for one of the texts of now
    enum waited = `const s = investigation.%s; s.count(); openLogById(1).waitRecords(3); return s;`;
    kept["overWait"] = read(format!waited("started")).result.compacted;
    kept["overWaitFound"] = read(`return investigation.overWait.where(text(re("St")));`).result;
    assert(recordsOf(read(`return investigation.overWait;`)) == [0, 2]);
    assert(recordsOf(read(`return investigation.overWaitFound;`)) == [0, 2]);

    assert(recordsOf(read(`return investigation.started;`)) == [0, 2], "found by the texts of now");
    assert(recordsOf(read(`return investigation.bounded;`)) == [0] && recordsOf(read(`return investigation.narrower;`)) == [0]);
    assert(recordsOf(read(`return investigation.numbered;`)) == [], "none has the text of before");
    assert(recordsOf(read(`return investigation.list;`)) == [0, 2], "a list is the records it had");

    // Kept again as one program read it: of the decoding of now
    kept["again"] = read(`return investigation.started;`).result.compacted;
    store.replaceFormat(new DltFormat());
    assert(recordsOf(read(`return investigation.again;`)) == [], "the descriptions let go");
}

@("runScript: a field of the investigation: a set read twice by one program is one set: its new records are read once")
unittest
{
    auto g = Growing.of(10_000);
    g.run(`return openLogById(1).records().where(text(re("seven")));`, "s");
    g.write(12_000);
    const both = g.run(`const a = investigation.s, b = investigation.s; return a.count() + b.count();`);
    assert(numberOf(both) == 2 * 1715, format!"%s"(numberOf(both)));
    // the blocks of the log once (of the records kept none decoded: node_scan), not twice
    assert(g.read <= 12_000 + 64, format!"once: %s read"(g.read));
}

@("runScript: a field of the investigation: a set found of a set kept is kept as its own query: no numbers of the earlier one in it")
unittest
{
    import log_algebra.record_node : NodeKind, RecordNode;

    auto g = Growing.of(1000);
    g.run(`return openLogById(1).records().where(text(re("seven")));`, "s");
    g.write(1100);
    const narrower = g.run(`return investigation.s.where(text(re("line 1")));`, "t");
    bool frozen(const RecordNode node) // a set of numbers in it
    {
        import std.algorithm.searching : any;

        return node.kind == NodeKind.numbers || node.sources.any!(s => frozen(s));
    }

    assert(narrower.result.query.node !is null && !frozen(narrower.result.query.node));
    g.write(1200);
    const expected = g.run(`return openLogById(1).records().where(text(re("seven"))).where(text(re("line 1"))).count();`);
    assert(numberOf(g.run(`return investigation.t.count();`)) == numberOf(expected));
    import log_algebra.value : bytesOf;

    assert(narrower.result.bytes > bytesOf(narrower.result.value), "the query weighs too");
}

@("runScript: a field of the investigation: a set kept with its query carries the caveats of the query alone, not of what its program asked on the way")
unittest
{
    auto g = Growing.of(1000);
    g.run(`return openLogById(1).records().snapshot();`, "old");
    g.write(1100);
    // the list read of a log grown since is undecided: the set returned is not
    const found = g.run(`investigation.old.count(); return openLogById(1).records().where(text(re("seven")));`, "s");
    g.write(1200);
    const now = g.run(`return investigation.s.count();`);
    assert(numberOf(now) == 172 && !now.result.value.caveats.undecided, "of the query alone");
}

@("runScript: a field of the investigation: a set kept with its query as deep as a program may build one is read")
unittest
{
    import std.format : format;

    auto g = Growing.of(100);
    // records() is a step of its own
    enum build = `let s = openLogById(1).records(); for (let i = 0; i < %s; ++i) s = s.where(text(re("e"))); return s;`;
    enum deepest = ScriptLimits.init.setDepth - 1;
    assert(!g.attempt(format!build(deepest + 1)).ok, "one step more is refused");
    g.run(format!build(deepest), "deep");
    g.write(120);
    assert(numberOf(g.run(`return investigation.deep.count();`)) == 120);
}

@("runScript: a field of the investigation: a node of its query built on twice is read over the records written since alone")
unittest
{
    auto g = Growing.of(20_000);
    g.run(`const e = openLogById(1).records().where(text(re("line"))); `
        ~ `return e.where(text(re("seven"))).union(e.where(text(re("9$"))));`, "s");
    g.write(20_100);
    const fresh = g.run(`const e = openLogById(1).records().where(text(re("line"))); `
        ~ `return e.where(text(re("seven"))).union(e.where(text(re("9$")))).count();`);
    const now = g.run(`return investigation.s.count();`);
    assert(numberOf(now) == numberOf(fresh));
    // e computed apart over the records written since (100), then the tree over the span of the set (20 100):
    // e is not computed whole for it (40 100)
    assert(g.read <= 20_100 + 100 + 64, format!"%s read"(g.read));
}

version (unittest)
{
    // Keeps the numbers of the sevens of a Growing log twice
    private enum twoSevens = `const seven = () => openLogById(1).records().where(text(re("seven"))).snapshot(); `
        ~ `return [seven(), seven()];`;
}

@("runScript: a field of the investigation: a set kept with its query returned again takes its memory once")
unittest
{
    auto g = Growing.of(100_000);
    g.run(`return openLogById(1).records().where(text(re("seven")));`, "s"); // 14,286 records: 57 KB
    g.write(100_100);
    ScriptLimits limits;
    limits.valueBytes = 100_000; // once, not twice
    const again = g.attempt(`return investigation.s;`, limits);
    assert(again.ok, again.error.message);
    const twice = g.attempt(twoSevens, limits);
    assert(!twice.ok && twice.error.kind == ScriptErrorKind.memory, "no room for two: " ~ twice.error.message);
}

@("runScript: a field of the investigation: a set kept with its query built on many times does not copy its numbers kept")
unittest
{
    auto g = Growing.of(100_000);
    g.run(`return openLogById(1).records().where(text(re("seven")));`, "s"); // 14,286 records: 57 KB
    g.write(100_100);
    ScriptLimits limits;
    // the patterns, the sets and their steps, not the numbers kept copied for the cache
    limits.valueBytes = 50_000;
    const many = g.attempt(`const s = investigation.s; `
        ~ `return [s.where(text(re("99"))).count(), s.where(text(re("98"))).count(), s.where(text(re("97"))).count()];`,
        limits);
    assert(many.ok, many.error.message);
    const twice = g.attempt(twoSevens, limits);
    assert(!twice.ok && twice.error.kind == ScriptErrorKind.memory, "no room for two: " ~ twice.error.message);
}

@("waitFirst: a set kept with its query waits for the records written since")
unittest
{
    auto g = Growing.of(100); // the last seven is 98
    g.run(`return openLogById(1).records().where(text(re("seven")));`, "s");
    g.grows = 10; // 105 comes
    const outcome = g.run(`const r = investigation.s.after(98).waitFirst({timeoutMs: 1000}); `
        ~ `return r === null ? -1 : openLogById(1).records().indexOf(r);`);
    assert(numberOf(outcome) == 105, format!"%s"(numberOf(outcome)));
}

@("runScript: a field of the investigation: a set kept as a query of a log read anew since is a log closed")
unittest
{
    auto g = Growing.of(100);
    g.run(`return openLogById(1).records().where(text(re("seven")));`, "s");
    import log_algebra.evaluation : Evaluation;
    import log_algebra.leased_log : ScanResources;

    g.t.logs.readAnew(DocumentId(1));
    // a program of its own, after the log was read anew
    auto later = new Evaluation(&g.t.logs.open, ScanResources(g.t.pool, g.t.progress), &g.t.logs.describe);
    scope (exit)
        later.close();
    auto host = testHost(later, new ScriptStop(10.seconds), 0, investigationOf(["s": g.kept["s"]]));
    const stale = runScript(`try { investigation.s; } catch (e) {} return 1;`, host);
    assert(!stale.ok && stale.error.kind == ScriptErrorKind.logClosed, stale.error.message);
}

@("runScript: a set found before a wait is the list it was: what came since is not of it, and is of the rest")
unittest
{
    import domain.index.test_store : numberedLines, scanRest, storeOf, TestSource;
    import std.typecons : Nullable;

    auto source = new TestSource(numberedLines(0, 20));
    auto store = storeOf(source);
    auto t = TestEvaluation([DocumentId(1): store]);
    auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
    host.waitLog = (DocumentId, Nullable!size_t, Duration) {
        source.write(numberedLines(20, 30)); // two more sevens: 21 and 28
        scanRest(store);
        return true;
    };
    const outcome = runScript(`const all = openLogById(1).records(), errors = all.where(text(re("seven")));
        const old = errors.snapshot(), rest = all.difference(old);
        openLogById(1).waitRecords(30);
        return errors.difference(old).count() * 1000000 + rest.count() * 10000 + old.count() * 100
            + errors.intersection(old).count();`, host);
    assert(outcome.ok, outcome.error.message);
    assert(numberOf(outcome) == 2_270_303, format!"%s"(numberOf(outcome)));
}

@("waitFirst: the first record of a set at once; else the log waited for, only what was written since looked at")
unittest
{
    import domain.index.test_store : numberedLines, scanRest, storeOf, TestSource;
    import std.typecons : Nullable;

    auto source = new TestSource(numberedLines(0, 6995));
    auto store = storeOf(source);
    auto t = TestEvaluation([DocumentId(1): store]);
    auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
    size_t[] asked; // how many records each wait asked for
    size_t written = 6995;
    host.waitLog = (DocumentId, Nullable!size_t records, Duration) {
        asked ~= records.get;
        const to = asked.length == 1 ? 7000 : 7010; // no seven first, then 7000 and 7007
        source.write(numberedLines(written, to));
        written = to;
        scanRest(store);
        return true;
    };
    // The last seven of 6995 lines is 6993; `s` is built on twice
    const outcome = runScript(`const s = openLogById(1).records().where(text(re("seven"))), head = s.before(7);
        const now = s.waitFirst();
        const next = s.after(6993).waitFirst({timeoutMs: 5000});
        return s.indexOf(next) * 100 + s.indexOf(now) + head.count();`, host);
    assert(outcome.ok, outcome.error.message);
    assert(numberOf(outcome) == 100_001, format!"%s"(numberOf(outcome)));
    assert(asked == [6996, 7001], format!"%s"(asked));
    // The set whole twice before the waits and once after them; between, the 15 lines written. Computed whole at
    // each wait it would be some 35 000
    assert(t.progress.positions < 25_000, format!"%s records read"(t.progress.positions));
}

@("waitFirst: the last record is looked at again for the text that came to it: with a record after it, or once the time is out")
unittest
{
    foreach (more; [false, true])
    {
        auto g = Growing.ofContinued("10:00 a\n10:01 b\n");
        g.comes = more ? " fault\n10:02 c\n" : " fault\n";
        g.recordsCome = more;
        const found = g.run(`const r = openLogById(1).records().where(text(re("fault"))).waitFirst({timeoutMs: 300});
            return r === null ? -1 : openLogById(1).records().indexOf(r);`);
        assert(numberOf(found) == 1, format!"%s"(numberOf(found)));
    }
}

@("waitFirst: the text that comes to the last record alone is seen soon, not once the time is out")
unittest
{
    import core.thread : Thread;
    import std.typecons : Nullable;

    auto g = Growing.ofContinued("10:00 a\n10:01 pan\n");
    auto host = testHost(g.t.evaluation, new ScriptStop(10.seconds));
    size_t waits;
    host.waitLog = (DocumentId, Nullable!size_t, Duration time) {
        assert(++waits == 1 && time < 5.seconds, "a part of the time, once");
        g.write(" ic\n");
        Thread.sleep(time); // no record comes
        return false;
    };
    const found = runScript(`const r = openLogById(1).records().where(text(re("ic"))).waitFirst({timeoutMs: 5000});
        return r === null ? -1 : openLogById(1).records().indexOf(r);`, host);
    assert(found.ok && numberOf(found) == 1);
}

@("waitFirst: the app busy as the last record is looked at again doesn't end the wait, a cancel does")
unittest
{
    import log_algebra.core_error : CoreError, CoreErrorKind, CoreException;
    import log_algebra.evaluation : Evaluation;
    import log_algebra.leased_log : ScanResources;
    import std.typecons : Nullable;

    foreach (cancel; [false, true])
    {
        auto g = Growing.ofContinued("10:00 a\n10:01 pan\n");
        size_t opens, waits;
        bool cancelled;
        auto evaluation = new Evaluation((DocumentId id) {
            if (++opens == 2)
            {
                cancelled = cancel;
                throw new CoreException(CoreError(CoreErrorKind.cancelled, "logs", "the app is busy", "run it again"));
            }
            return g.t.logs.open(id);
        }, ScanResources(g.t.pool, g.t.progress), &g.t.logs.describe);
        scope (exit)
            evaluation.close();
        auto host = testHost(evaluation, new ScriptStop(10.seconds, () => cancelled));
        host.waitLog = (DocumentId, Nullable!size_t, Duration) {
            if (++waits == 2)
                g.write(" ic\n10:02 b\n");
            return true;
        };
        const found = runScript(`const r = openLogById(1).records().where(text(re("ic"))).waitFirst({timeoutMs: 5000});
            return r === null ? -1 : openLogById(1).records().indexOf(r);`, host);
        if (cancel)
            assert(!found.ok && found.error.kind == ScriptErrorKind.cancelled && waits == 1);
        else
            assert(found.ok && numberOf(found) == 1 && waits == 2, found.error.message);
    }
}

@("waitFirst: a set cut before a number waits for the text of its last record too: till a record comes after it, or the time is out")
unittest
{
    import std.format : format;
    import std.typecons : Nullable;

    foreach (more; [false, true])
    {
        auto g = Growing.ofContinued("10:00 a\n10:01 b\n");
        string[] parts = ["10:02 c\n", more ? " fault\n10:03 d\n" : " fault\n"];
        auto host = testHost(g.t.evaluation, new ScriptStop(10.seconds));
        host.waitLog = (DocumentId, Nullable!size_t, Duration time) {
            import core.thread : Thread;

            assert(parts.length, "waited once more than there is to wait for");
            g.write(parts[0]);
            parts = parts[1 .. $];
            if (!parts.length && !more)
                Thread.sleep(time);
            return parts.length || more;
        };
        const found = runScript(`const r = openLogById(1).records(0, 3).where(text(re("fault"))).waitFirst({timeoutMs: 300});
            return r === null ? -1 : openLogById(1).records().indexOf(r);`, host);
        assert(found.ok && numberOf(found) == 2, format!"%s"(found.ok ? numberOf(found) : -2));
    }
    // Nothing found: over once its last record is whole
    auto g = Growing.ofContinued("10:00 a\n10:01 b\n");
    size_t waits;
    auto host = testHost(g.t.evaluation, new ScriptStop(10.seconds));
    host.waitLog = (DocumentId, Nullable!size_t, Duration) {
        g.write(++waits == 1 ? "10:02 c\n" : "10:03 d\n");
        return true;
    };
    const none = runScript(`return openLogById(1).records(0, 3).where(text(re("fault"))).waitFirst() === null ? 1 : 0;`, host);
    assert(none.ok && numberOf(none) == 1 && waits == 2, format!"%s waits"(waits));
}

@("waitFirst: null once the time is out or the log won't grow")
unittest
{
    import domain.index.test_store : storeOf;
    import std.typecons : Nullable;

    auto t = TestEvaluation([DocumentId(1): storeOf(10)]);
    auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
    size_t waits;
    host.waitLog = (DocumentId, Nullable!size_t, Duration) {
        ++waits;
        return false;
    };
    const none = runScript(`return openLogById(1).records().where(text(re("nothing"))).waitFirst() === null ? 1 : 0;`, host);
    assert(none.ok && numberOf(none) == 1 && waits == 1, none.error.message);
    const late = runScript(`return openLogById(1).records().where(text(re("nothing"))).waitFirst({timeoutMs: 0}) === null ? 1 : 0;`,
        host);
    assert(late.ok && numberOf(late) == 1 && waits == 1, "no time to wait");
}

@("waitFirst: a set cut by first, last or slice, and one that can't grow, are refused with a hint")
unittest
{
    foreach (set; [`s.firstWhere(col("tag").eq("Net"))`, `s.lastWhere(col("tag").eq("Net"), 2)`, `s.slice(0, 1)`,
            `s.difference(s.slice(0, 1))`])
    {
        const error = errorOf(run(`const s = openLogById(1).records(); return ` ~ set ~ `.waitFirst();`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "waitFirst"
            && error.hint.canFind("set.where(p).waitFirst()"), set ~ ": " ~ error.message ~ " | " ~ error.hint);
    }
    foreach (set; [`s.snapshot()`, `s.before(2)`, `s.records(0, 3)`, `s.snapshot().where(col("tag").eq("Net"))`])
    {
        const error = errorOf(run(`const s = openLogById(1).records(); return ` ~ set ~ `.waitFirst();`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "waitFirst"
            && error.hint.canFind("log.records()"), set ~ ": " ~ error.message ~ " | " ~ error.hint);
    }
    import log_script.script_wait : longestWait;
    import std.format : format;

    foreach (call; [`waitFirst(100)`, format!`waitFirst({timeoutMs: %s})`(longestWait.total!"msecs" + 1),
            `waitFirst({}, 1)`])
        assert(errorOf(run(`return openLogById(1).records().` ~ call ~ `;`)).kind == ScriptErrorKind.badArgument, call);
}

@("runScript: snapshot() counts the memory of its records once")
unittest
{
    import domain.index.test_store : storeOf;

    auto t = TestEvaluation([DocumentId(1): storeOf(10_000)]);
    ScriptLimits limits;
    limits.valueBytes = 12_000; // its 1,714 records take 6,856 bytes: once, not twice
    const outcome = runScript(`return openLogById(1).records().where(text(re("[05]$"))).snapshot().count();`,
        testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits)), limits);
    assert(outcome.ok && numberOf(outcome) == 1714, outcome.error.message);
}

@("runScript: a set past the room of the memory is not kept: asking of it again does not end the program")
unittest
{
    import domain.index.test_store : storeOf;

    ScriptLimits limits;
    limits.valueBytes = 45_000; // the 17,142 records of the set take 68 KB; the predicates and steps of the program fit
    enum s = `const s = openLogById(1).records().where(text(re("[05]$")));`;
    ScriptOutcome of(string program)
    {
        auto t = TestEvaluation([DocumentId(1): storeOf(100_000)]);
        return runScript(s ~ program, testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits)), limits);
    }

    foreach (program; ["s.count(); return s.count();", "s.at(15_000); s.at(16_000); return s.count();",
            `const a = s.where(text(re("line"))), b = s.where(text(re("seven"))); return s.count();`])
    {
        const outcome = of(program);
        assert(outcome.ok, program ~ ": " ~ outcome.error.message);
        assert(numberOf(outcome) == 17_142, format!"%s: %s"(program, numberOf(outcome)));
    }
    // what the program keeps is still counted
    const kept = of("s.count(); return s.snapshot().count();");
    assert(!kept.ok && kept.error.kind == ScriptErrorKind.memory, "a snapshot past the room: " ~ kept.error.message);
}

@("runScript: the sets counts kept for later make room for a set the program asks for whole")
unittest
{
    import domain.index.test_store : storeOf;

    ScriptLimits limits;
    limits.valueBytes = 40_000; // each count keeps some 860 records, 3,400 bytes: ten fill the room
    // the records decoded by the program, `then` run before it returns
    size_t decoded(string then)
    {
        auto t = TestEvaluation([DocumentId(1): storeOf(10_000)]);
        const outcome = runScript(`const all = openLogById(1).records(), sets = [];
            for (let d = 0; d < 10; d++) sets.push(all.where(text(re(d + "$"))));
            for (const s of sets) s.count();
            const found = all.where(text(re("[05]$")));
            found.count(); ` ~ then ~ ` return found;`,
            testHost(t.evaluation, new ScriptStop(10.seconds, null, null, limits)), limits);
        assert(outcome.ok, "the counts held the room of the set returned: " ~ outcome.error.message);
        assert(recordsOf(outcome).length == 1714);
        return *t.decodes;
    }

    const once = decoded("");
    // The premise, not the result: memory is so short that a set counted is given away and read anew
    assert(decoded(`for (const s of sets) s.count();`) > once, "a set counted was given away: no pressure otherwise");
}

@("runScript: a set two values of the program are built on is read once for both, then only its records")
unittest
{
    import domain.index.test_store : storeOf;
    import std.conv : to;

    enum length = 20_000;
    auto t = TestEvaluation([DocumentId(1): storeOf(length)]);
    const outcome = runScript(`const s = openLogById(1).records().where(text(re("[05]$")));
        const a = s.where(text(re("1"))), b = s.where(text(re("2")));
        a.count(); b.count();
        return s.count();`, testHost(t.evaluation, new ScriptStop(10.seconds)));
    assert(outcome.ok, outcome.error.message);
    const kept = numberOf(outcome);
    // s whole once, then its records for each; with s not shared each chain would read the log: 2 * length
    assert(*t.decodes == length + 2 * kept, (*t.decodes).to!string ~ " of " ~ kept.to!string);
}

@("runScript: a set first() is taken of is built on: a where of it asked next computes it whole")
unittest
{
    import domain.index.test_store : storeOf;
    import std.conv : to;

    enum length = 20_000;
    auto t = TestEvaluation([DocumentId(1): storeOf(length)]);
    const outcome = runScript(`const s = openLogById(1).records().where(text(re("[05]$")));
        const f = s.firstWhere(text(re("1")), 3); // a value on where(s): s is built on by it
        s.where(text(re("2"))).count();
        return s.count();`, testHost(t.evaluation, new ScriptStop(10.seconds)));
    assert(outcome.ok, outcome.error.message);
    const kept = numberOf(outcome);
    // s shared: whole once, then its records for the where; not counted, the chain would read the log once
    assert(*t.decodes == length + kept, (*t.decodes).to!string ~ " of " ~ kept.to!string);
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
    const byTag = errorOf(run(`return openLogById(1).records().groupBy("tag");`, groups));
    assert(byTag.kind == ScriptErrorKind.memory && byTag.where == "groupBy", byTag.message);
    assert(byTag.message.canFind("1 groups") && byTag.hint.length > 0, byTag.message);
    const steps = errorOf(run(`return openLogById(2).records().histogram(1);`, groups));
    assert(steps.kind == ScriptErrorKind.memory && steps.where == "histogram", steps.message);
    const caught = errorOf(run(`try { openLogById(1).records().groupBy("tag"); } catch (e) {} return 1;`, groups));
    assert(caught.kind == ScriptErrorKind.memory, "past every catch");
    ScriptLimits bytes;
    bytes.passBytes = 16;
    const times = errorOf(run(`return openLogById(2).records().around(0, 1);`, bytes));
    assert(times.kind == ScriptErrorKind.memory && times.where == "around", times.message);
    assert(times.message.canFind(" MB"), "the limit of bytes, not of groups: " ~ times.message);

    ScriptLimits aRecord; // below the group of each record of the log: refused before the pass
    aRecord.passBytes = uint.sizeof;
    const records = errorOf(run(`return openLogById(1).records().groupBy("tag");`, aRecord));
    assert(records.kind == ScriptErrorKind.memory && records.where == "groupBy", records.message);
    assert(records.message.canFind(" MB") && records.hint.canFind("distinct()"),
        "the group of each record weighed before the pass: " ~ records.hint);
}

@("runScript: the same passes within their limits run")
unittest
{
    assert(run(`return openLogById(1).records().groupBy("tag");`).ok && run(`return openLogById(2).records().histogram(1);`).ok);
    assert(run(`return openLogById(2).records().around(0, 1);`).ok);
}

@("runScript: a recursion without end is an error of the program, on a thread of enough stack")
unittest
{
    const error = errorOf(run("function f() { return f(); } return f();"));
    assert(error.kind == ScriptErrorKind.script && error.message.canFind("stack"), error.message);
}
