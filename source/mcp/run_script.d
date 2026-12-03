//! The tool run_script: a program of the record sets (log_script) over the logs of the session,
//! run while the call waits, under a time of its own counted from its turn of the agent scans
//! (mcp/agent_scans), which it holds to its answer; its logs opened as it names them
//! (mcp/script_logs), its answer written before they are let go (mcp/script_answer). Not a job
//! of mcp/jobs: a program answers whole or not at all (docs/stories/scripts.md, stage 2).
module mcp.run_script;

import core.time : Duration, minutes, seconds;
import log_script.script_limits : ScriptLimits;
import mcp.agent_scans : AgentScans;
import mcp.logs : SessionLogs;
import mcp.record_text : answerBudget;
import mcp.session : Tool, ToolResult;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;

//! What the programs of a server run under; the numbers are first guesses
struct ScriptSettings
{
    Duration time = 10.minutes; //!< of a program, from its turn of the agent scans: against one without end
    Duration queue = 30.seconds; //!< the longest a call waits for that turn
    ScriptLimits limits; //!< of memory, stack, strings, predicates
    size_t rows = 20; //!< of a record set shown, unless the call says
    size_t budget = answerBudget; //!< characters of the rows of an answer, as of a search
}

//! The most bytes of a program
enum size_t maxScriptBytes = 64 << 10;

//! The most rows of a record set a call may ask for
enum size_t maxRows = 200;

//! @returns the tool run_script over the logs of `logs`, its programs taking turns with the scans
//!   of `scans`, times written in `zone`
Tool runScriptTool(SessionLogs logs, AgentScans scans, immutable TimeZone zone, ScriptSettings settings)
{
    import mcp.session : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    auto runner = new ScriptRunner(logs, scans, zone, settings);
    Tool tool = {
        name: "run_script", title: "Run a program over logs",
        description: description(settings.time),
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "script": {"type": "string", "description": "The body of a function of JavaScript, ending with return"},
            "partial": {"type": "boolean", "default": false,
                "description": "Read a log still loading as far as it is loaded"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 20,
                "description": "The most records of a set to show"}},
            "required": ["script"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "kind": {"type": "string", "enum": ["records", "number", "null", "loading", "error"]},
            "log": {"type": "integer"}, "count": {"type": "integer"}, "first": {"type": "integer"},
            "last": {"type": "integer"}, "firstTime": {"type": "string"}, "lastTime": {"type": "string"},
            "records": {"type": "array", "items": {"type": "object"}}, "shown": {"type": "integer"},
            "more": {"type": "integer"}, "value": {"type": "integer"}, "loading": {"type": "boolean"},
            "partial": {"type": "boolean"}, "goneBefore": {"type": "integer"}, "renumbered": {"type": "boolean"},
            "trimmed": {"type": "array", "items": {"type": "integer"}},
            "unaligned": {"type": "array", "items": {"type": "integer"}}, "undecided": {"type": "boolean"},
            "error": {"type": "object", "properties": {"kind": {"type": "string"}, "message": {"type": "string"},
                "where": {"type": "string"}, "hint": {"type": "string"}, "line": {"type": "integer"},
                "column": {"type": "integer"}, "code": {"type": "string"}}},
            "notes": {"type": "array", "items": {"type": "string"}}}}`),
        annotations: ToolAnnotations(true),
        run: (const JSONValue arguments, CallContext context) => runner.call(arguments, () => context.cancelled),
    };
    return tool;
}

// What the model is told of the tool: its calls, with the time a program has
private string description(Duration time)
{
    import std.format : format;

    return "Run a short JavaScript program over the logs open in this session and get one answer. The program "
        ~ "is the body of a function: it ends with `return` of one record set, a whole number or null. Calls are "
        ~ "synchronous, no await; no files, network or console. "
        ~ format!"It runs for %s at most, one at a time with the searches of all agents.\n"(timeText(time))
        ~ "  logs(n)                    every record of log n (the id open_log and list_logs give)\n"
        ~ "  set.where(predicate)       the records of a set a predicate matches\n"
        ~ "  set.count()                how many records a set has: a plain number\n"
        ~ "  col(\"id\")                  a column (get_columns tells the ids), with\n"
        ~ "    .eq(v, {ignoreCase}), .contains(v, {ignoreCase}), .range(min, max), .matches(re(...))\n"
        ~ "  text(re(...))              a regular expression in the text of the record\n"
        ~ "  re(\"pattern\", \"flags\")     a regular expression of the portable dialect; flags i, s, m\n"
        ~ "  p.and(q), p.or(q), p.not() predicates joined\n"
        ~ "A record set has no length or index: count() it, narrow it with where(). The answer of a set is its "
        ~ "count, its first and last records and the first `limit` of them. Examples:\n"
        ~ "  return logs(1).where(col(\"level\").eq(\"error\").and(text(re(\"timeout\", \"i\"))));\n"
        ~ "  const net = logs(1).where(col(\"tag\").eq(\"Net\")); return net.where(text(re(\"retry\"))).count();\n"
        ~ "A log still loading stops the program unless partial is passed. A program over a stream may stop "
        ~ "because the stream needs the room of the records it reads: run it again, narrower. A wrong argument "
        ~ "throws an error the program may catch (e.name === \"BadArgument\", e.where, e.hint); other errors end it.";
}

// A time as the description says it: "10 minutes", "30 s"
private string timeText(Duration time)
{
    import std.format : format;

    const whole = time.total!"seconds";
    return whole >= 60 && whole % 60 == 0 ? format!"%s minute%s"(whole / 60, whole == 60 ? "" : "s")
        : format!"%s s"(whole);
}

// The programs of run_script: what each runs over
package final class ScriptRunner
{
    import std.parallelism : TaskPool;

    private SessionLogs _logs;
    private AgentScans _scans;
    private immutable TimeZone _zone;
    private ScriptSettings _settings;

    this(SessionLogs logs, AgentScans scans, immutable TimeZone zone, ScriptSettings settings)
    {
        _logs = logs;
        _scans = scans;
        _zone = zone;
        _settings = settings;
    }

    // The answer of run_script; `cancelled`: of the call
    ToolResult call(const JSONValue arguments, bool delegate() cancelled)
    {
        import core.time : MonoTime;
        import mcp.arguments : Arguments;
        import mcp.session : ToolError;
        import std.format : format;

        auto args = Arguments(arguments, ["script", "partial", "limit"]);
        const script = args.text("script");
        if (script.length > maxScriptBytes)
            throw new ToolError(format!"the program is too long: %,d bytes, at most %,d"(script.length,
                maxScriptBytes));
        const rows = cast(size_t) args.capped("limit", _settings.rows, 1, maxRows);
        const partial = args.flag("partial", false);

        const queueEnd = MonoTime.currTime + _settings.queue;
        ToolResult result;
        const ran = _scans.run((TaskPool pool) { result = runOnTurn(pool, script, partial, rows, cancelled); },
            () => cancelled() || MonoTime.currTime >= queueEnd);
        if (ran)
            return result;
        if (cancelled())
            throw new ToolError("the call was cancelled");
        throw new ToolError(format!"the scans of AI agents were busy for %s: run the program again in a moment"(
            timeText(_settings.queue)));
    }

    // The program `script` run on the turn of the agent scans, its logs and its evaluation let go
    // once its answer is written
    private ToolResult runOnTurn(TaskPool pool, string script, bool partial, size_t rows, bool delegate() cancelled)
    {
        import log_algebra.evaluation : Evaluation;
        import log_algebra.leased_log : ScanResources;
        import log_script.script_error : ScriptErrorKind;
        import log_script.script_run : runScript, ScriptHost;
        import log_script.script_stop : ScriptStop;
        import mcp.script_answer : AnswerShape, errorAnswer, loadingAnswer, valueAnswer;
        import mcp.script_logs : ScriptLogs;
        import mcp.session : ToolError;

        // Its time from now: the turn is taken
        auto stop = new ScriptStop(_settings.time, () => cancelled() || _scans.finishing);
        auto scriptLogs = new ScriptLogs(_logs, partial, () => stop.requested);
        scope (exit)
            scriptLogs.close();
        // No counter of the records read: nothing tells the progress of a program
        auto evaluation = new Evaluation(&scriptLogs.open, ScanResources(pool, null, () => stop.requested));
        scope (exit)
            evaluation.close(); // first: the leases of the evaluation, then those of the answer
        const outcome = runScript(script, ScriptHost(evaluation, stop, pool.priority), _settings.limits);
        if (!scriptLogs.stoppedByLoad.isNull)
            return loadingAnswer(scriptLogs.stoppedByLoad.get);
        if (!outcome.ok && outcome.error.kind == ScriptErrorKind.cancelled && _scans.finishing)
            throw new ToolError("the server is stopping: the program was cancelled");
        const shape = AnswerShape(rows, AnswerShape.init.maxChars, _settings.budget, _zone);
        auto result = outcome.ok ? valueAnswer(outcome.value, scriptLogs, shape, stop)
            : errorAnswer(outcome.error, script);
        scriptLogs.mark(result, !result.isError);
        return result;
    }
}

version (unittest)
{
    import core.time : msecs;
    import mcp.tool_testing : errorOf, notesOf, ToolFixture, TurnHeld;
    import std.algorithm.searching : canFind, startsWith;
    import std.conv : to;
    import std.datetime.timezone : UTC;

    private struct Fixture
    {
        ToolFixture base;
        alias base this;
        ScriptSettings settings;

        static Fixture make(string name)
        {
            Fixture f;
            f.base = ToolFixture.make("run_script_" ~ name);
            return f;
        }

        ToolResult call(string arguments, bool delegate() cancelled = null)
        {
            import std.json : parseJSON;

            return new ScriptRunner(logs, scans, UTC(), settings).call(parseJSON(arguments),
                cancelled !is null ? cancelled : delegate() => false);
        }

        // The arguments of the program `script` (JSON written in a string of JSON), and others
        static string program(string script, string others = null)
        {
            import std.json : JSONValue;

            return `{"script": ` ~ JSONValue(script).toString ~ (others.length ? ", " ~ others : "") ~ `}`;
        }
    }
}

@("run_script: a count over a log of the session is a number")
unittest
{
    auto f = Fixture.make("count");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const result = f.call(Fixture.program(`return logs(` ~ id ~ `).where(text(re("line 1[0-2] "))).count();`));
    assert(!result.isError && result.text == "3", result.text);
    assert(result.structured["kind"].str == "number" && result.structured["value"].integer == 3);
}

@("run_script: a record set answers its count and first rows, as many as asked")
unittest
{
    auto f = Fixture.make("set");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const result = f.call(Fixture.program(`return logs(` ~ id ~ `).where(text(re("line [5-7] ")));`, `"limit": 2`));
    assert(!result.isError, result.text);
    assert(result.text.startsWith("3 records of log " ~ id ~ ": #5 … #7"), result.text);
    assert(result.text.canFind("\n#5 | line 5 of the test log") && result.text.canFind("1 more"), result.text);
    assert(result.structured["shown"].integer == 2 && result.structured["more"].integer == 1);
}

@("run_script: an error of the program says where, with the line of the program")
unittest
{
    auto f = Fixture.make("errors");
    scope (exit)
        f.close();
    const id = f.openText(10);
    const syntax = f.call(Fixture.program("return 1 +;"));
    assert(syntax.isError && syntax.structured["error"]["kind"].str == "script"
        && syntax.structured["error"]["line"].integer == 1 && syntax.structured["error"]["code"].str == "return 1 +;",
        syntax.text);
    const column = f.call(Fixture.program("const all = logs(" ~ id ~ ");\nreturn all.where(col(\"nope\").eq(\"x\"));"));
    const error = column.structured["error"];
    assert(column.isError && error["kind"].str == "badArgument" && error["where"].str == "where"
        && error["line"].integer == 2 && error["hint"].str.canFind("payload"), column.text);
    assert(column.text.canFind("\n  return all.where("), column.text);
}

@("run_script: a program past its time ends with that error")
unittest
{
    auto f = Fixture.make("time");
    scope (exit)
        f.close();
    f.settings.time = 100.msecs;
    const result = f.call(Fixture.program("for (;;);"));
    assert(result.isError && result.structured["error"]["kind"].str == "timeout", result.text);
}

@("run_script: a program cancelled with its call stops")
unittest
{
    import core.time : MonoTime;

    auto f = Fixture.make("cancel");
    scope (exit)
        f.close();
    const stream = f.openStream(10);
    const started = MonoTime.currTime;
    const result = f.call(Fixture.program("logs(" ~ stream ~ ").count(); for (;;);"),
        () => MonoTime.currTime - started > 50.msecs);
    assert(result.isError && result.structured["error"]["kind"].str == "cancelled", result.text);
    assert(f.trimStream(stream, 5) == 5, "its leases let go");
}

@("run_script: a program the server stops is an error of the call, not of the program")
unittest
{
    import core.thread : Thread;
    import mcp.tool_testing : errorOf;

    auto f = Fixture.make("finish");
    scope (exit)
        f.close();
    import core.atomic : atomicLoad, atomicStore;

    string error;
    shared bool running; // the stop of the program asks the call: it runs
    auto call = new Thread({
        error = errorOf({
            f.call(Fixture.program("for (;;);"), () { atomicStore(running, true); return false; });
        });
    });
    call.start();
    while (!atomicLoad(running))
        Thread.sleep(1.msecs);
    f.scans.finish(); // waits for the program
    call.join();
    assert(error == "the server is stopping: the program was cancelled", error);
}

@("run_script: a call waits for the turn of the scans as long as it may, or till it is cancelled")
unittest
{
    auto f = Fixture.make("queue");
    scope (exit)
        f.close();
    f.settings.queue = 50.msecs;
    auto held = new TurnHeld(f.scans);
    scope (exit)
        held.release();
    assert(errorOf({ f.call(Fixture.program("return 1;")); }).canFind("busy"));
    f.settings.queue = 30.seconds;
    assert(errorOf({ f.call(Fixture.program("return 1;"), () => true); }) == "the call was cancelled");
}

@("run_script: a log loading stops the program unless partial; with it, the answer says how far it read")
unittest
{
    auto f = Fixture.make("loading");
    scope (exit)
        f.close();
    const id = f.openLoading(20);
    const program = Fixture.program(`return logs(` ~ id ~ `).count();`);
    const loading = f.call(program);
    assert(!loading.isError && loading.structured["kind"].str == "loading"
        && loading.text.startsWith("Log " ~ id ~ " is loading"), loading.text);
    const partial = f.call(Fixture.program(`return logs(` ~ id ~ `).count();`, `"partial": true`));
    assert(partial.text.startsWith("20\nOnly the 20 records of log " ~ id ~ " loaded so far were read"), partial.text);
    assert(partial.structured["partial"].boolean);
}

@("run_script: a stream that goes on is said with the answer")
unittest
{
    auto f = Fixture.make("stream");
    scope (exit)
        f.close();
    const id = f.openStream(5);
    const result = f.call(Fixture.program(`return logs(` ~ id ~ `).count();`));
    assert(result.text == "5\nLog " ~ id ~ " is a stream: its records up to #4 were read, more may have come",
        result.text);
}

@("run_script: a program too long, a wrong limit, an unknown argument are refused before it runs")
unittest
{
    import std.array : replicate;

    auto f = Fixture.make("arguments");
    scope (exit)
        f.close();
    assert(errorOf({ f.call(Fixture.program("//" ~ "x".replicate(maxScriptBytes))); }).canFind("too long"));
    assert(errorOf({ f.call(Fixture.program("return 1;", `"limit": 0`)); }) !is null);
    assert(errorOf({ f.call(`{"script": "return 1;", "name": "a"}`); }).canFind("unknown argument"));
    assert(errorOf({ f.call(`{}`); }) !is null, "no script");
}

@("runScriptTool: its description says the time a program has")
unittest
{
    auto f = Fixture.make("description");
    scope (exit)
        f.close();
    assert(runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init).description.canFind("10 minutes at most"));
}
