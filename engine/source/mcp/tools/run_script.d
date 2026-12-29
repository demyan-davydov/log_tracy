//! The tool run_script: a program of the record sets (log_script) over the logs of the server,
//! run while the call waits, under a time of its own counted from its admission to the agent scans
//! (mcp/agent_scans), its scans taking turns by portions; its logs opened, waited for and read as it
//! names them (mcp/tools/script_logs), its answer written before they are let go (mcp/tools/script_answer). A program
//! answers whole or not at all (docs/stories/scripts.md, the plan of scripts, stage 2). It runs in an investigation
//! (mcp/investigations): its fields read through InvestigationReads, which notes the versions seen; what it wrote to
//! them and the zones it gave its logs are saved at once after an answer with no error, or none
//! (InvestigationFields.commit, save), the answer saying which. A run ends (Investigations.end) out of the queue of the
//! scans: the last run of an investigation closed meanwhile lets the investigation's logs go as it ends, which waits
//! for the store's thread, which a busy window holds, and no other run is to wait so.
//! Its tests also hold that the reference of the API (mcp/tools/script_reference) tells every global and every method
//! a program has: they run programs, which its Fixture does.
module mcp.tools.run_script;

import core.time : Duration, minutes, seconds;
import log_script.script_result : ScriptResult;
import log_script.script_limits : ScriptLimits;
import mcp.tool_texts : filled, toolText;
import mcp.agent_scans : AgentScans;
import mcp.logs : InvestigationLogs;
import mcp.tool : answerBudget;
import log_script.script_run : ScriptOutcome;
import mcp.tools.script_answer : AnswerShape, Saving;
import mcp.log_zones : GivenZone;
import mcp.investigations : quoted, Investigations, InvestigationRun, investigationNameSchema;
import std.typecons : Nullable;
import mcp.investigation_fields : InvestigationFields;
import mcp.mcp_tasks : TaskSettings;
import mcp.caller : Caller;
import mcp.tool : Tool, ToolResult;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
version (unittest) import utils.test_wait : waitUntil;

//! What the programs of a server run under; the numbers are first guesses
struct ScriptSettings
{
    Duration time = 10.minutes; //!< of a program, from its turn of the agent scans: against one without end
    Duration queue = 30.seconds; //!< the longest a call waits for that turn
    ScriptLimits limits; //!< of memory, stack, strings, predicates
    size_t rows = 20; //!< of a record set shown, unless the call says
    size_t budget = answerBudget; //!< characters of the rows of an answer (mcp/tool)
    //! of the stand only (--mcp --headless --goal, mcp-eval run --goal): a call says why it runs, `goal` (goalSchema),
    //! to tell the intent of a model from what its program does; not of the tool users get
    bool askGoal;
}

//! A field of the argument `goal` of a call while ScriptSettings.askGoal (goalFields)
struct GoalField
{
    string name;
    string description; //!< in the schema the model reads, with an example of a goal and of a non-goal
    string usage; //!< in a refusal of a goal
}

//! The fields of `goal`, each a string not blank and all required, so that "looking at the log" is no goal: the one
//! list the schema (goalSchema) and the check of a call are made of. `hypothesis` took the place of `ifNot` (what the
//! model would do if the answer is otherwise) after the probes of 946556ef: `ifNot` came empty of sense ("drill",
//! "x"), the next step is seen in the next call anyway (docs/stories/top-messages-pages.md)
immutable GoalField[] goalFields = [
    GoalField("question", "The one question this program answers, of this log: 'does playerd start again after its "
        ~ "crash at #1200?', not 'look at errors'", "the one question the program answers"),
    GoalField("expect", "The answer you expect, as you will see it: a count, a record, the text of a message ('one "
        ~ `record "playerd started" after #1200'), not 'something interesting'`,
        "the answer you expect (a count, a record, a message)"),
    GoalField("hypothesis", "What you suspect and where, that this answer bears on: 'playerd crashes for want of "
        ~ "memory: warnings of memory before #1200', not 'errors'", "what you suspect and where"),
];

//! @returns the schema of the argument `goal`: an object of goalFields, each a string not empty, all required
JSONValue goalSchema()
{
    JSONValue[string] properties;
    JSONValue[] required;
    foreach (field; goalFields)
    {
        properties[field.name] = JSONValue(["type": JSONValue("string"), "minLength": JSONValue(1),
            "description": JSONValue(field.description)]);
        required ~= JSONValue(field.name);
    }
    return JSONValue(["type": JSONValue("object"), "properties": JSONValue(properties), "required": JSONValue(required),
        "additionalProperties": JSONValue(false)]);
}

// How a goal is written, for a refusal of one: goal: {"question": ..., ...}
private string goalUsage()
{
    import std.algorithm.iteration : map;
    import std.array : join;

    return `goal: {` ~ goalFields.map!(f => `"` ~ f.name ~ `": ` ~ f.usage).join(", ") ~ `}`;
}

//! The most bytes of a program
enum size_t maxScriptBytes = 64 << 10;

//! The most rows of a record set a call may ask for
enum size_t maxRows = 200;

//! The most characters of a text value of a record or a row an answer may be asked to show (max_chars); a program
//! reads one whole by materialize
enum size_t maxValueChars = 20_000;

//! @returns the output schema of run_script: the keys of the data of an answer of any kind (mcp/tools/script_answer), those
//!   ScriptLogs.mark adds to it and those of a log returned (logSchema). Two keys are of two shapes: `records` are the rows
//!   of a set or how many a log has, `error` that of a program or, in words, of a log that failed to load
private JSONValue answerSchema()
{
    import mcp.log_texts : logSchema;
    import std.json : parseJSON;

    auto schema = parseJSON(`{"type": "object", "properties": {
        "kind": {"type": "string", "enum": ["records", "record", "table", "time", "windows", "spans", "number",
            "null", "text", "boolean", "array", "object", "log", "error"]},
        "text": {"type": "string"}, "flag": {"type": "boolean"}, "parts": {}, "truncated": {"type": "boolean"},
        "logId": {"type": "integer"}, "count": {"type": "integer"}, "first": {"type": "integer"},
        "last": {"type": "integer"}, "firstTime": {"type": "string"}, "lastTime": {"type": "string"},
        "records": {"type": ["array", "integer"], "items": {"type": "object"}}, "shown": {"type": "integer"},
        "more": {"type": "integer"}, "value": {"type": "number"},
        "number": {"type": "integer"}, "row": {"type": "object"}, "utc": {"type": "string"},
        "ms": {"type": "number"}, "fields": {"type": "array", "items": {"type": "object"}},
        "rows": {"type": "array", "items": {"type": "object"}}, "total": {"type": "integer"},
        "windows": {"type": "array", "items": {"type": "object"}},
        "spans": {"type": "array", "items": {"type": "object"}},
        "intervals": {"type": "array", "items": {"type": "array", "items": {"type": "integer"}},
            "description": "The records of the set: [from, to), to excluded, as add_finding takes them"},
        "intervalsMore": {"type": "boolean", "description": "The set has more intervals than given"},
        "ranges": {"type": "array", "items": {"type": "object"},
            "description": "The records of each log the program was computed over, not those it found"}, "computedTo": {"type": "integer"},
        "whileLoading": {"type": "array", "items": {"type": "integer"}}, "goneBefore": {"type": "integer"}, "renumbered": {"type": "boolean"},
        "trimmed": {"type": "array", "items": {"type": "integer"}},
        "unaligned": {"type": "array", "items": {"type": "integer"}},
        "givenSinceBoot": {"type": "array", "items": {"type": "integer"}},
        "datesCounted": {"type": "boolean"}, "undecided": {"type": "boolean"},
        "error": {"type": ["object", "string"], "properties": {"kind": {"type": "string"}, "message": {"type": "string"},
            "where": {"type": "string"}, "hint": {"type": "string"}, "line": {"type": "integer"},
            "column": {"type": "integer"}, "code": {"type": "string"}}},
        "saved": {"type": "object", "properties": {"investigation": {"type": "string"},
            "fields": {"type": "array", "items": {"type": "string"}},
            "deleted": {"type": "array", "items": {"type": "string"}},
            "zones": {"type": "array", "items": {"type": "string"}}}},
        "notSaved": {"type": "string"},
        "opened": {"type": "array", "items": {"type": "object"}},
        "notes": {"type": "array", "items": {"type": "string"}}}}`);
    const ofLog = logSchema;
    foreach (key, one; ofLog["properties"].object)
        if (key !in schema["properties"])
            schema["properties"][key] = one;
    return schema;
}

//! @returns the tool run_script over the logs of `logs`, its programs taking turns with the scans
//!   of `scans`, the times of records written in `zone` (a time and a table of a program in UTC),
//!   what its programs keep between calls in `investigations`: the investigations of the server, their fields and zones of files; `home`, the
//!   folder ~/ of a path stands for (openLog, mcp/tools/arguments.resolvePath). A call may become a task of MCP, for the
//!   time of its turn and its program (Tool.taskLimit); its description tells how, by `tasks`: those of the server
Tool runScriptTool(InvestigationLogs logs, AgentScans scans, immutable TimeZone zone, ScriptSettings settings,
    Investigations investigations, string home, TaskSettings tasks)
{
    import mcp.tool : CallContext, ToolAnnotations;
    import std.json : JSONValue, parseJSON;

    auto runner = new ScriptRunner(logs, scans, zone, settings, investigations, home);
    Tool tool = {
        name: "run_script", title: "Run a program over logs",
        description: description(settings.time, tasks),
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "investigation": ` ~ investigationNameSchema("The investigation it runs in (create_investigation); a program reads and writes its fields as `investigation.<name>`")
                ~ `,
            "script": {"type": "string", "description": "The body of a function of JavaScript, ending with return"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 20,
                "description": "The most records of a set to show"},
            "max_chars": {"type": "integer", "minimum": 1, "maximum": 20000, "default": 300,
                "description": "The most characters of a text value of a record or a row shown; the rest is cut"}},
            "required": ["investigation", "script"]}`),
        outputSchema: answerSchema,
        investigationArgument: "investigation",
        codeArgument: "script",
        taskLimit: settings.queue + settings.time,
        annotations: ToolAnnotations(false, false, false),
        run: (const JSONValue arguments, CallContext context) => runner.call(arguments, () => context.cancelled,
            context.caller),
    };
    if (settings.askGoal)
    {
        tool.inputSchema["properties"].object["goal"] = goalSchema();
        tool.inputSchema["required"].array ~= JSONValue("goal");
    }
    return tool;
}

// What the model is told of the tool: its calls, with the time a program has, and how a call that runs long answers
// a client that takes tasks of MCP (`tasks`); the rest of the API by the tools of its reference (mcp/tools/script_reference)
private string description(Duration time, TaskSettings tasks)
{
    return filled(toolText!"run_script", ["time": timeText(time), "taskWithin": timeText(tasks.answerWithin),
        "taskKeep": timeText(tasks.keep)]);
}

// How a run ended, for what its answer says of its logs: an answer that is an error (of the program or of its
// answer), past its time or not
private imported!"mcp.tools.script_logs".RunEnd runEnd(in ToolResult result, in imported!"log_script.script_run".ScriptOutcome outcome)
{
    import log_script.script_error : ScriptErrorKind;
    import mcp.tools.script_logs : RunEnd;

    if (!result.isError)
        return RunEnd.answered;
    return !outcome.ok && outcome.error.kind == ScriptErrorKind.timeout ? RunEnd.timedOut : RunEnd.failed;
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
    import utils.parallel_scan : ScanTurns;

    private InvestigationLogs _logs;
    private AgentScans _scans;
    private immutable TimeZone _zone;
    private ScriptSettings _settings;
    private Investigations _investigations; // of the server, with their fields and zones

    private string _home;

    this(InvestigationLogs logs, AgentScans scans, immutable TimeZone zone, ScriptSettings settings, Investigations investigations,
        string home = null)
    {
        _home = home;
        _logs = logs;
        _scans = scans;
        _zone = zone;
        _settings = settings;
        _investigations = investigations;
    }

    // The goal of a call while askGoal: an object of goalFields, each not blank. Nothing more is judged:
    // a refusal of a goal too vague would cost the model a turn and change what is measured; a vague one is told apart
    // in the reading of the runs
    private static void checkGoal(const JSONValue arguments)
    {
        import mcp.tool_error : ToolError;
        import std.algorithm.searching : canFind;
        import std.json : JSONType;
        import std.string : strip;

        const goal = "goal" in arguments.object;
        if (goal is null || goal.type != JSONType.object)
            throw new ToolError("the call says its goal: " ~ goalUsage);
        foreach (field; goalFields)
        {
            const said = field.name in goal.object;
            if (said is null || said.type != JSONType.string || said.str.strip.length == 0)
                throw new ToolError("the goal says " ~ field.name ~ ": " ~ goalUsage);
        }
        foreach (name, _; goal.object)
            if (!goalFields.canFind!(f => f.name == name))
                throw new ToolError("the goal has no " ~ name ~ ": " ~ goalUsage);
    }

    // The answer of run_script; `cancelled`: of the call; `caller` makes it
    ToolResult call(const JSONValue arguments, bool delegate() cancelled, Caller caller)
    {
        import core.time : MonoTime;
        import mcp.tools.arguments : Arguments;
        import mcp.tool_error : ToolError;
        import std.format : format;

        const plain = ["investigation", "script", "limit", "max_chars"];
        auto args = Arguments(arguments, _settings.askGoal ? plain ~ "goal" : plain);
        if (_settings.askGoal)
            checkGoal(arguments);
        const investigation = args.text("investigation");
        const script = args.text("script");
        if (script.length > maxScriptBytes)
            throw new ToolError(format!"the program is too long: %,d bytes, at most %,d"(script.length,
                maxScriptBytes));
        const rows = cast(size_t) args.capped("limit", _settings.rows, 1, maxRows);
        const maxChars = cast(size_t) args.capped("max_chars", AnswerShape.init.maxChars, 1, maxValueChars);

        _investigations.check(investigation, caller); // a name no investigation has is told at once, not after the queue
        const queueEnd = MonoTime.currTime + _settings.queue;
        ToolResult result;
        // The run ends out of the queue of the scans, once its answer has read its logs: the last run of an
        // investigation closed meanwhile lets the investigation's logs go as it ends (Investigations.end), which waits
        // for the store's thread, which a busy window holds, and no other run waits so. Begun once admitted only: a run
        // not admitted has no end
        Nullable!InvestigationRun begun;
        scope (exit)
            if (!begun.isNull)
                _investigations.end(begun.get);
        const ran = _scans.run((ScanTurns turns) {
            begun = _investigations.begin(investigation); // admitted: an investigation closed while the call waited is none
            result = runAdmitted(turns, begun.get, script, rows, maxChars, cancelled);
        },
            () => cancelled() || MonoTime.currTime >= queueEnd);
        if (ran)
            return result;
        if (cancelled())
            throw new ToolError("the call was cancelled");
        throw new ToolError(format!"the scans of AI agents were busy for %s: run the program again in a moment"(
            timeText(_settings.queue)));
    }

    // The program `script` run as a run of the agent scans (admitted, its scans in portions on `turns`); after an
    // answer with no error what it wrote is saved to its investigation (save: its fields and the zones it gave), the
    // answer telling of it; its logs and its evaluation let go once its answer is written
    private ToolResult runAdmitted(ScanTurns turns, InvestigationRun investigation, string script, size_t rows, size_t maxChars,
        bool delegate() cancelled)
    {
        import log_algebra.evaluation : Evaluation;
        import log_algebra.leased_log : ScanResources;
        import log_script.script_error : ScriptErrorKind;
        import log_script.script_run : runScript, ScriptHost, InvestigationHost;
        import log_script.script_stop : ScriptStop;
        import mcp.tools.script_answer : AnswerShape, errorAnswer, valueAnswer;
        import mcp.tools.script_logs : ScriptLogs;
        import mcp.tool_error : ToolError;

        // Its time from now: it is admitted, the waits for the turns of its scans count
        // The limits of the passes are the stop's: null as `grown` below lifts them (the engine keeps none)
        // Each asks the other: the stop whether the logs need their room, the logs whether to stop a wait
        // It stops as its call is cancelled, the server stops, or the user closes its investigation
        ScriptLogs scriptLogs;
        auto stop = new ScriptStop(_settings.time, () => cancelled() || _scans.finishing || investigation.stopped,
            null, _settings.limits, () => scriptLogs !is null && scriptLogs.yields);
        scriptLogs = new ScriptLogs(_logs, investigation.id, investigation.zones, () => stop.requested, _home, _scans);
        scope (exit)
            scriptLogs.close();
        // No counter of the records read: nothing tells the progress of a program
        auto evaluation = new Evaluation(&scriptLogs.open, ScanResources(null, null, () => stop.requested,
            &stop.grown, turns), &scriptLogs.describe);
        scope (exit)
            evaluation.close(); // first: the leases of the evaluation, then those of the answer
        // The fields of the investigation, read as the program asks; the readings of what it read noted for the ranges
        // of the answer
        auto fields = InvestigationReads(_investigations.fields, investigation, (ref const ScriptResult kept) {
            import log_algebra.value : EngineValue = Value, readingsOf;

            kept.eachFixed((ref const EngineValue one) { scriptLogs.keptRead(readingsOf(one)); });
        });
        auto host = ScriptHost(evaluation, stop, _scans.threadPriority, InvestigationHost(&fields.names, &fields.read));
        host.zoneGiven = &scriptLogs.giveZone;
        host.openLog = &scriptLogs.openPath;
        host.openLogById = &scriptLogs.openById;
        host.tabs = scriptLogs;
        host.attachments = scriptLogs;
        host.loading = &scriptLogs.loading;
        host.waitLog = &scriptLogs.wait;
        host.ranks = investigation.ranks;
        const outcome = runScript(script, host, _settings.limits);
        if (!outcome.ok && outcome.error.kind == ScriptErrorKind.cancelled && _scans.finishing)
            throw new ToolError("the server is stopping: the program was cancelled");
        if (!outcome.ok && outcome.error.kind == ScriptErrorKind.cancelled && investigation.stopped)
        {
            import mcp.investigations : userClosedText;

            throw new ToolError(userClosedText(investigation.name));
        }
        const shape = AnswerShape(rows, maxChars, _settings.budget, _zone);
        if (outcome.ok)
            scriptLogs.leaseAgain(); // those a wait let go, for their records to be printed
        auto result = outcome.ok ? valueAnswer(outcome.result, scriptLogs,
            (log) => evaluation.outline(log, "answer").clock, shape, stop)
            : errorAnswer(outcome.error, script);
        if (outcome.ok && !result.isError)
        {
            import mcp.tools.script_answer : noteRest, noteSaving;

            const saving = save(investigation, fields, outcome, scriptLogs.givenZones);
            if (saving.why.length || saving.written.length || saving.deleted.length || saving.zoned.length)
                noteSaving(result, saving, scriptLogs.whileLoading);
            // The rest of a field returned as it is: of the field kept, unless this run wrote it and it wasn't saved
            if (outcome.returnedField !is null && !(saving.why.length && wrote(outcome, outcome.returnedField)))
                noteRest(result, outcome.returnedField);
        }
        scriptLogs.mark(result, runEnd(result, outcome));
        scriptLogs.noteOpened(result);
        return result;
    }

    // Saves in `investigation` what the program of a run wrote to its fields, against the versions `fields` saw, and
    // the zones it gave the files of logs: all at once or none (InvestigationFields.commit). Zones alone take no
    // versions: a run that wrote no field conflicts with none. Nothing written: nothing saved
    // @returns what came of it, for the answer
    private Saving save(InvestigationRun investigation, ref const InvestigationReads fields, in ScriptOutcome outcome, const GivenZone[] zones)
    {
        import mcp.investigation_fields : FieldsCommit;

        Saving saving = {investigation: investigation.name};
        if (outcome.writes.refused.length)
        {
            saving.why = outcome.writes.refused;
            return saving;
        }
        if (!outcome.writes.writes.length && !zones.length)
            return saving;
        FieldsCommit commit;
        if (outcome.writes.writes.length)
            commit.versions = fields.versions.dup;
        foreach (ref write; outcome.writes.writes)
        {
            commit.writes ~= cast() write; // commit packs and copies it
            if (write.name !in commit.versions)
                commit.versions[write.name] = fields.startVersion(write.name);
            (write.deleted ? saving.deleted : saving.written) ~= write.name;
        }
        const committed = _investigations.fields.commit(investigation.id, commit);
        if (!committed.ok)
        {
            saving.why = committed.why;
            return saving;
        }
        foreach (ref zone; zones)
        {
            investigation.zones.give(zone.fileKey, zone.minutes);
            saving.zoned ~= zone.fileKey;
        }
        return saving;
    }

    // Whether the program of `outcome` wrote the field `name`, or deleted it
    private static bool wrote(in ScriptOutcome outcome, string name)
    {
        foreach (ref write; outcome.writes.writes)
            if (write.name == name)
                return true;
        return false;
    }
}

// The fields of the investigation of a run as its program reads them: the versions it saw, against which what it writes
// is saved (InvestigationFields.commit). On the thread of the script while it runs, of the call after it
private struct InvestigationReads
{
    import mcp.investigation_id : InvestigationId;

    private InvestigationFields _fields;
    private InvestigationId _investigation;
    private string _name;
    private void delegate(ref const ScriptResult) _read; // told each field read
    private ulong[string] _start; // the versions of the fields as the program began
    ulong[string] versions; //!< of the fields read, as read

    this(InvestigationFields fields, InvestigationRun investigation, void delegate(ref const ScriptResult) read)
    {
        _fields = fields;
        _investigation = investigation.id;
        _name = investigation.name;
        _read = read;
    }

    // The names of the fields as the program begins, their versions noted
    string[] names()
    {
        string[] names;
        foreach (field; _fields.names(_investigation))
        {
            names ~= field.name;
            _start[field.name] = field.version_;
        }
        return names;
    }

    // The field `name` as it is kept now, its version noted
    ScriptResult read(string name)
    {
        import log_algebra.core_error : badArgument;
        import mcp.investigation_fields : InvestigationField;
        import std.format : format;
        import std.json : JSONValue;

        InvestigationField field;
        if (_fields.closed(_investigation))
            throw badArgument("investigation." ~ name, format!"investigation %s was closed since this run began"(
                quoted(_name)), "create an investigation with create_investigation and run the program in it");
        if (!_fields.read(_investigation, name, field))
            throw badArgument("investigation." ~ name, format!("the field %s of investigation %s was deleted by another run since this "
                ~ "one began")(name, quoted(_name)), "run the program again");
        versions[name] = field.version_;
        _read(field.value);
        return field.value;
    }

    // The version of the field `name` as the program began (names, called as it began); 0: there was none
    ulong startVersion(string name) const
    {
        if (auto found = name in _start)
            return *found;
        return 0;
    }
}

version (unittest)
{
    import core.time : msecs;
    import log_algebra.value : Datum, EngineValue = Value, Number, Scalar;
    import mcp.store_thread : StoreThread;
    import mcp.tool_testing : errorOf, notesOf, ToolFixture, TurnHeld;
    import std.string : indexOf;
    import mcp.tools.script_reference : apiReference, scriptApiNames;
    import std.algorithm.searching : canFind, startsWith;
    import std.conv : to;
    import std.datetime.timezone : TimeZone, UTC;
    import std.typecons : Rebindable;

    // The value an answer starts with, before its notes
    private string valueLine(in ToolResult result)
    {
        import std.algorithm.searching : findSplitBefore;

        return result.text.findSplitBefore("\n")[0].idup;
    }

    private struct Fixture
    {
        ToolFixture base;
        alias base this;
        ScriptSettings settings;
        InvestigationFields fields;
        Investigations investigations;
        Rebindable!(immutable TimeZone) zone; // of the user: UTC unless set

        // A fixture of the server `name` with the investigation "t", the one of program()
        static Fixture make(string name, StoreThread thread = null)
        {
            Fixture f;
            f.base = ToolFixture.make("run_script_" ~ name, thread);
            f.fields = new InvestigationFields;
            f.investigations = new Investigations(f.fields, &f.logs.release);
            f.investigations.create("t", "the tests", Caller.init);
            return f;
        }

        // The zones of the files of the investigation `investigation`
        imported!"mcp.log_zones".LogZones zonesOf(string investigation = "t")
        {
            auto run = investigations.begin(investigation);
            scope (exit)
                investigations.end(run);
            return run.zones;
        }

        // The names of the fields of the investigation `investigation`
        string[] fieldsOf(string investigation = "t")
        {
            import std.algorithm.iteration : map;
            import std.array : array;

            auto run = investigations.begin(investigation);
            scope (exit)
                investigations.end(run);
            return fields.names(run.id).map!(field => field.name).array;
        }

        ToolResult call(string arguments, bool delegate() cancelled = null)
        {
            import std.json : parseJSON;

            return new ScriptRunner(logs, scans, zone is null ? UTC() : zone.get, settings, investigations).call(parseJSON(arguments),
                cancelled !is null ? cancelled : delegate() => false, Caller.init);
        }

        // The arguments of the program `script` (JSON written in a string of JSON) run in the investigation "t", and
        // others
        static string program(string script, string others = null)
        {
            return programIn("t", script, others);
        }

        // The arguments of the program `script` run in the investigation `investigation`, and others
        static string programIn(string investigation, string script, string others = null)
        {
            import std.json : JSONValue;

            return `{"investigation": ` ~ JSONValue(investigation).toString ~ `, "script": ` ~ JSONValue(script).toString
                ~ (others.length ? ", " ~ others : "") ~ `}`;
        }
    }
}

@("run_script: a count over a log of the server is a number")
unittest
{
    auto f = Fixture.make("count");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().where(text(re("line 1[0-2] "))).count();`));
    assert(!result.isError && valueLine(result) == "3", result.text);
    assert(result.structured["kind"].str == "number" && result.structured["value"].integer == 3);
}

@("run_script: openLog opens a log of the server, kept in it, and the answer names it")
unittest
{
    import std.file : write;
    import std.json : JSONValue;
    import std.path : buildPath;

    auto f = Fixture.make("open_limit");
    scope (exit)
        f.close();
    const path = buildPath(f.folder, "opened.log");
    write(path, "one\ntwo\nthree\n");
    const code = `const log = openLog(` ~ JSONValue(path).toString ~ `); return log.waitLoaded({timeoutMs: 15000}) `
        ~ `? log.records().count() : -1;`;
    const result = whileWaiting(f, Fixture.program(code), () {
        waitUntil(() => f.scans.waitingForLogs == 0, "the end of the wait for the load", () { f.store.dispatchEvents(); });
    });
    assert(!result.isError && result.structured["value"].integer == 3, "loaded while it waited: " ~ result.text);
    const opened = result.structured["opened"].array;
    assert(opened.length == 1 && opened[0]["path"].str == path, result.structured.toString);
    const id = opened[0]["logId"].integer;
    assert(result.text.canFind("Opened log " ~ id.to!string ~ ": " ~ path), result.text);
    assert(f.logs.info(cast(uint) id).path == path, "it stays in the server");
}

@("run_script: openLog of a path that can't be opened may be caught, and is said where it is written")
unittest
{
    auto f = Fixture.make("open_bad");
    scope (exit)
        f.close();
    const caught = f.call(Fixture.program(`try { openLog("/no/such/file.log"); } catch (e) { return 7; } return 0;`));
    assert(!caught.isError && caught.structured["value"].integer == 7, caught.text);
    const refused = f.call(Fixture.program(`openLog("relative.log"); return 0;`));
    assert(refused.isError && refused.structured["error"]["where"].str == "openLog", refused.text);
}

@("run_script: a program opens at most maxOpenedByProgram logs, the same one twice counted once")
unittest
{
    import std.file : write;
    import std.json : JSONValue;
    import std.path : buildPath;

    import mcp.tools.script_reference : apiReference;
    import mcp.tools.script_logs : maxOpenedByProgram;

    auto f = Fixture.make("open_most");
    scope (exit)
        f.close();
    string paths;
    foreach (i; 0 .. maxOpenedByProgram + 1)
    {
        const path = buildPath(f.folder, "n" ~ i.to!string ~ ".log");
        write(path, "line\n");
        paths ~= JSONValue(path).toString ~ ",";
    }
    // As many logs as may be, the first asked for twice before the others
    const most = `const p = [` ~ paths ~ `]; openLog(p[0]); openLog(p[0]); for (let i = 1; i < `
        ~ maxOpenedByProgram.to!string ~ `; i++) openLog(p[i]); `;
    const again = f.call(Fixture.program(most ~ `openLog(p[0]); return 7;`));
    assert(!again.isError && again.structured["opened"].array.length == maxOpenedByProgram,
        "one asked for before is opened however many are: " ~ again.text);
    void refused(string more, string why)
    {
        const result = f.call(Fixture.program(most ~ more ~ `; return 0;`));
        assert(result.isError && result.structured["error"]["kind"].str == "badArgument"
            && result.structured["error"]["where"].str == "openLog"
            && result.structured["error"]["message"].str.canFind(maxOpenedByProgram.to!string ~ " logs"),
            why ~ ": " ~ result.text);
        assert(result.structured["opened"].array.length == maxOpenedByProgram, "those opened are named in an error too");
    }

    refused(`openLog(p[` ~ maxOpenedByProgram.to!string ~ `])`, "one more");
    assert(apiReference(["Log"], 1).canFind(maxOpenedByProgram.to!string ~ " logs a program opens"),
        "the limit the model reads of, api/Log.md");
    refused(`openLog(p[0], "dlt")`, "a file opened in another format is another log");
}

@("run_script: waiting on a loading log: false once the time is out; its records, once as many as asked, are read")
unittest
{
    auto f = Fixture.make("wait");
    scope (exit)
        f.close();
    const id = f.openLoading(20);
    const timed = f.call(Fixture.program(`return openLogById(` ~ id ~ `).waitLoaded({timeoutMs: 100}) ? 1 : 0;`));
    assert(!timed.isError && timed.structured["value"].integer == 0, timed.text);
    const part = f.call(Fixture.program(`return openLogById(` ~ id ~ `).loading() === true ? 1 : 0;`));
    assert(!part.isError && part.structured["value"].integer == 1, part.text);
    const enough = f.call(Fixture.program(`const log = openLogById(` ~ id ~ `); const s = log.records(); `
            ~ `return log.waitRecords(20, {timeoutMs: 1000}) ? s.count() : -1;`));
    assert(!enough.isError && enough.structured["value"].integer == 20, enough.text);
    assert(enough.structured["whileLoading"][0].integer.to!string == id, "read as far as loaded, and said so");
}

@("run_script: a finished file never has more records: waitRecords says so at once")
unittest
{
    import core.time : MonoTime, seconds;

    auto f = Fixture.make("wait_never");
    scope (exit)
        f.close();
    const id = f.openText(10);
    const at = MonoTime.currTime;
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).waitRecords(1000, {timeoutMs: 50000}) ? 1 : 0;`));
    assert(!result.isError && result.structured["value"].integer == 0, result.text);
    assert(MonoTime.currTime - at < 10.seconds);
}

@("run_script: waitRecords of a stream waits for the records to come")
unittest
{
    auto f = Fixture.make("wait_stream");
    scope (exit)
        f.close();
    const id = f.openStream(10);
    const none = f.call(Fixture.program(`return openLogById(` ~ id ~ `).waitRecords(20, {timeoutMs: 100}) ? 1 : 0;`));
    assert(!none.isError && none.structured["value"].integer == 0, none.text);
    const came = whileWaiting(f, Fixture.program(`return openLogById(` ~ id ~ `).waitRecords(20, {timeoutMs: 5000}) ? 1 : 0;`),
        () => f.growStream(id, 10, 20));
    assert(!came.isError && came.structured["value"].integer == 1, "the records came while it waited: " ~ came.text);
}

@("run_script: after a wait the answer prints a record come since, and the range is of the last read")
unittest
{
    auto f = Fixture.make("wait_answer");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "), had = log.count(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); return had === 10 && log.count() === 20 ? log.records().at(15) : 'no';";
    const result = whileWaiting(f, Fixture.program(program), () => growTimed(f, stream));
    assert(!result.isError && result.text.startsWith("Record #15 of log " ~ stream), result.text);
    assert(result.text.canFind("can0"), result.text);
    const ranges = result.structured["ranges"].array;
    assert(ranges.length == 1 && ranges[0]["to"].integer == 20, result.structured.toString);
}

@("run_script: a run that read a field and gave a zone keeps the zone though another run wrote the field meanwhile")
unittest
{
    import mcp.investigation_fields : FieldsCommit, InvestigationWrite, InvestigationField;

    auto f = Fixture.make("wait_zone_field");
    scope (exit)
        f.close();
    f.call(Fixture.program(`investigation.x = 1; return 1;`));
    const stream = timedStream(f);
    const program = "const seen = investigation.x, log = openLogById(" ~ stream ~ "); log.count(); log.setTimeZone(60); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); return seen;";
    const result = whileWaiting(f, Fixture.program(program), () {
        auto run = f.investigations.begin("t");
        scope (exit)
            f.investigations.end(run);
        InvestigationField x;
        f.fields.read(run.id, "x", x);
        assert(f.fields.commit(run.id, FieldsCommit(["x": x.version_], [InvestigationWrite("x", false, x.value)])).ok);
        growTimed(f, stream);
    });
    assert(!result.isError && !result.text.canFind("not saved"), result.text);
    assert(f.zonesOf.of(f.logs.info(stream.to!uint).path).get == 60, "the zone kept: " ~ result.text);
}

@("run_script: a field read after its investigation was closed meanwhile says the investigation was closed")
unittest
{
    auto f = Fixture.make("wait_closed");
    scope (exit)
        f.close();
    f.call(Fixture.program(`investigation.x = 1; return 1;`));
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "); log.count(); log.setTimeZone(60); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); return investigation.x;";
    const result = whileWaiting(f, Fixture.program(program), () {
        assert(f.investigations.close("t").found);
        growTimed(f, stream);
    });
    assert(result.isError && result.text.canFind("closed") && !result.text.canFind("another run"), result.text);
}

@("run_script: a log read before a wait and not after it: the range is of what was read, what it has now said")
unittest
{
    auto f = Fixture.make("wait_unread");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "), had = log.count(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); return had;";
    const result = whileWaiting(f, Fixture.program(program), () => growTimed(f, stream));
    assert(!result.isError && result.structured["value"].integer == 10, result.text);
    const ranges = result.structured["ranges"].array;
    assert(ranges.length == 1 && ranges[0]["to"].integer == 10 && ranges[0]["now"]["to"].integer == 20,
        result.structured.toString);
    assert("beforeWaitTo" !in ranges[0].object, "the range says it already");
}

@("run_script: a log read before a wait and again after it: the answer says up to where it was read before")
unittest
{
    auto f = Fixture.make("wait_before");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "), had = log.count(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); log.firstRecordNumber(); return had;";
    const result = whileWaiting(f, Fixture.program(program), () => growTimed(f, stream));
    assert(!result.isError && result.structured["value"].integer == 10, result.text);
    const range = result.structured["ranges"].array[0];
    assert(range["to"].integer == 20 && "beforeWaitTo" in range.object && range["beforeWaitTo"].integer == 10,
        result.structured.toString);
    assert(result.text.canFind("before it waited") && result.text.canFind("up to #10"), result.text);
}

@("run_script: a program waiting holds nothing of a stream: its ring takes the room, and the answer says what is gone")
unittest
{
    auto f = Fixture.make("wait_room");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "), old = log.records().snapshot(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); return old;";
    const result = whileWaiting(f, Fixture.program(program), () {
        assert(f.trimStream(stream, 5) == 5, "the waiting program holds it");
        growTimed(f, stream);
    });
    assert(!result.isError && result.text.startsWith("5 records of log " ~ stream), result.text);
    assert("goneBefore" in result.structured && result.structured["goneBefore"].integer == 5,
        result.structured.toString);
}

@("run_script: an investigation closed while its program waits keeps its logs for the answer, let go once the run ends, out of the queue of the scans")
unittest
{
    import mcp.investigation_fields : Released;
    import mcp.investigation_id : InvestigationId;

    auto f = Fixture.make("closed_while_running");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); return log.records();";
    bool idle = true;
    size_t admittedAtRelease = size_t.max; // the runs of the scans admitted as the logs went
    f.logs.onChanged = (const(imported!"mcp.logs".HeldLog)[] left) nothrow {
        if (left.length == 0 && admittedAtRelease == size_t.max)
            admittedAtRelease = f.scans.admittedForTest;
    };
    const result = whileWaiting(f, Fixture.program(program), () {
        f.logs.release(ToolFixture.owner, "the fixture"); // the investigation alone holds it
        idle = !f.investigations.close("t").logsAfterRun;
        growTimed(f, stream);
    });
    assert(!idle, "closed while its program ran");
    assert(!result.isError && result.text.startsWith("20 records of log " ~ stream), result.text);
    assert(f.logs.list.length == 0, "let go as the run ended");
    assert(admittedAtRelease == 0, "let go after the run left the queue: a busy window holds no other run up");
}

@("run_script: a record taken before a wait and gone since is said to be gone")
unittest
{
    auto f = Fixture.make("wait_gone_record");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "), first = log.records().at(0); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeoutMs: 5000}); return first;";
    const result = whileWaiting(f, Fixture.program(program), () {
        assert(f.trimStream(stream, 5) == 5);
        growTimed(f, stream);
    });
    assert(!result.isError && result.text.startsWith("Record #0 of log " ~ stream ~ ": gone"), result.text);
    assert("goneBefore" in result.structured && result.structured["goneBefore"].integer == 5,
        result.structured.toString);
}

@("run_script: a record of a log closed while the program waited can't be shown: logClosed, not an empty answer")
unittest
{
    auto f = Fixture.make("wait_closed");
    scope (exit)
        f.close();
    const text = f.openText(5);
    const stream = timedStream(f);
    const program = "const first = openLogById(" ~ text ~ ").records().at(0), log = openLogById(" ~ stream ~ "); "
        ~ "log.setTimeZone(0); log.waitRecords(20, {timeoutMs: 5000}); return first;";
    const result = whileWaiting(f, Fixture.program(program), () {
        f.logs.letGoForTest(text.to!uint);
        growTimed(f, stream);
    });
    assert(result.isError && result.structured["error"]["kind"].str == "logClosed"
            && result.text.canFind("while the program waited"), result.text);
}

@("run_script: spans of a log closed while the program waited can't be shown: logClosed, not an internal error")
unittest
{
    auto f = Fixture.make("wait_closed_spans");
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[]) "(1700000000.000000) can0 123#AA\n(1700000002.500000) can0 123#BB\n")
        .to!string;
    f.call(Fixture.program(`return investigation.b = openLogById(` ~ a ~ `).records().blocks(text(re("AA")), text(re("BB")));`));
    const stream = timedStream(f);
    const program = `const s = investigation.b, log = openLogById(` ~ stream ~ `); log.setTimeZone(0); `
        ~ `log.waitRecords(20, {timeoutMs: 5000}); return s;`;
    const result = whileWaiting(f, Fixture.program(program), () {
        f.logs.letGoForTest(a.to!uint);
        growTimed(f, stream);
    });
    assert(result.isError && result.structured["error"]["kind"].str == "logClosed"
            && result.text.canFind("while the program waited"), result.text);
}

@("run_script: what names records of a log read anew while the program waited can't be shown: logClosed")
unittest
{
    import domain.document_id : DocumentId;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import std.path : buildPath;

    // spans, a table of record sets, a record kept though the log is read again after the wait
    string[] shown;
    foreach (i, returned; ["spans", "table", "(old.records().count(), first)", "[1, {spans}]"])
    {
        auto f = Fixture.make("wait_reread_" ~ i.to!string);
        scope (exit)
            f.close();
        const a = f.open("a.log", cast(const(ubyte)[]) "(1700000000.000000) can0 123#AA\n(1700000002.500000) can0 123#BB\n")
            .to!string;
        const stream = timedStream(f);
        const program = `const old = openLogById(` ~ a ~ `), spans = old.records().blocks(text(re("AA")), text(re("BB"))), `
            ~ `table = old.records().groupBy(re("#(..)"), 1), first = old.records().at(0), log = openLogById(` ~ stream ~ `); `
            ~ `log.setTimeZone(0); log.waitRecords(20, {timeoutMs: 5000}); return ` ~ returned ~ `;`;
        const result = whileWaiting(f, Fixture.program(program), () {
            auto before = f.store.replace(DocumentId(a.to!uint),
                new LogDocument(buildPath(f.folder, "a.log"), FormatChoice.init));
            destroy(before);
            f.waitLoaded(a.to!uint);
            growTimed(f, stream);
        });
        if (!result.isError || result.structured["error"]["kind"].str != "logClosed")
            shown ~= returned ~ ": " ~ result.text;
    }
    assert(shown.length == 0, shown.to!string);
}

@("run_script: waitFirst gives the record that comes while it waits; null if none does in time")
unittest
{
    auto f = Fixture.make("wait_first");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "), s = log.records(), seen = s.at(s.count() - 1); "
        ~ "log.setTimeZone(0); return s.after(seen).waitFirst({timeoutMs: 5000});";
    const came = whileWaiting(f, Fixture.program(program), () => growTimed(f, stream));
    assert(!came.isError && came.text.startsWith("Record #10 of log " ~ stream), came.text);
    assert(came.structured["ranges"].array[0]["to"].integer == 20, came.structured.toString);
    const none = f.call(Fixture.program(`return openLogById(` ~ stream ~ `).records().after(19).waitFirst({timeoutMs: 300});`));
    assert(!none.isError && none.structured["kind"].str == "null", none.structured.toString);
    assert(none.structured["ranges"].array[0]["to"].integer == 20, "looked as far as that");
}

@("run_script: a last record that may still grow is a record of the log: waited for by its number, found by the text that comes to it")
unittest
{
    import domain.index.test_store : ContinuedLines;

    auto f = Fixture.make("wait_continued");
    scope (exit)
        f.close();
    auto bytes(string text) => cast(const(ubyte)[]) text;
    const id = f.openStream(bytes("10:00 a\n10:01 b\n"), 2, new ContinuedLines);
    const came = whileWaiting(f, Fixture.program(`const log = openLogById(` ~ id ~ `); `
        ~ `return log.waitRecords(3, {timeoutMs: 5000}) ? log.count() : -1;`), () => f.growStream(id, bytes("10:02 c\n"), 3));
    assert(!came.isError && came.structured["value"].integer == 3, came.text);
    const grown = whileWaiting(f, Fixture.program(`return openLogById(` ~ id
        ~ `).records().where(text(re("fault"))).waitFirst({timeoutMs: 1000});`), () {
        import core.thread : Thread;
        import core.time : msecs;

        f.growStream(id, bytes(" fault\n"), 3); // no record more: nothing to wait for but the end of the wait
        while (f.scans.waitingForLogs != 0)
        {
            f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    });
    assert(!grown.isError && grown.text.startsWith("Record #2 of log " ~ id), grown.text);
}

@("run_script: waitFirst of a finished file with nothing to find is null at once")
unittest
{
    import core.time : MonoTime, seconds;

    auto f = Fixture.make("wait_first_file");
    scope (exit)
        f.close();
    const id = f.openText(10);
    const at = MonoTime.currTime;
    const result = f.call(Fixture.program(
            `return openLogById(` ~ id ~ `).records().where(text(re("nothing"))).waitFirst({timeoutMs: 50000});`));
    assert(!result.isError && result.structured["kind"].str == "null", result.text);
    assert(MonoTime.currTime - at < 10.seconds);
}

@("run_script: a record set answers its count and first rows, as many as asked")
unittest
{
    auto f = Fixture.make("set");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().where(text(re("line [5-7] ")));`, `"limit": 2`));
    assert(!result.isError, result.text);
    assert(result.text.startsWith("3 records of log " ~ id ~ ": #5 … #7"), result.text);
    assert(result.text.canFind("\n#5 | line 5 of the test log") && result.text.canFind("1 more"), result.text);
    assert(result.structured["shown"].integer == 2 && result.structured["more"].integer == 1);
}

@("run_script: max_chars cuts a text value of a row, AnswerShape's maxChars by default")
unittest
{
    auto f = Fixture.make("chars");
    scope (exit)
        f.close();
    const id = f.openText(10);
    const program = `return openLogById(` ~ id ~ `).records().records(5, 6);`;
    assert(f.call(Fixture.program(program)).text.canFind("line 5 of the test log"));
    const cut = f.call(Fixture.program(program, `"max_chars": 6`));
    assert(!cut.isError && cut.text.canFind("line 5") && !cut.text.canFind("of the test log"), cut.text);
    assert(errorOf({ f.call(Fixture.program("return 1;", `"max_chars": 0`)); }) !is null);

    // Without max_chars, a value longer than the default is cut after as many characters
    import std.array : replicate;

    const shown = "a".replicate(AnswerShape.init.maxChars);
    const longer = f.open("long.log", cast(const(ubyte)[])(shown ~ "b".replicate(20) ~ "\n")).to!string;
    const whole = f.call(Fixture.program(`return openLogById(` ~ longer ~ `).records();`));
    assert(!whole.isError && whole.text.canFind(shown ~ "…") && !whole.text.canFind("ab"), whole.text);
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
    const column = f.call(Fixture.program("const all = openLogById(" ~ id ~ ").records();\nreturn all.where(col(\"nope\").eq(\"x\"));"));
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

@("run_script: a pass past the groups its settings allow ends the program with an error of memory")
unittest
{
    auto f = Fixture.make("pass_limits");
    scope (exit)
        f.close();
    const id = f.openText(100);
    f.settings.limits.passGroups = 17;
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().groupBy(re("line (\\d+)"), 1);`));
    const error = result.structured["error"];
    assert(result.isError && error["kind"].str == "memory" && error["where"].str == "groupBy", result.text);
    assert(error["message"].str.canFind("17"), "the groups a pass may have: " ~ result.text);
    f.settings.limits.passGroups = 100;
    assert(!f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().groupBy(re("line (\\d+)"), 1);`)).isError);
}

@("run_script: a program of an investigation the user closed stops, its call told the user's words")
unittest
{
    import mcp.investigations : ClosedBy, userClosedText;
    import mcp.tool_testing : errorOf;

    auto f = Fixture.make("user_closed");
    scope (exit)
        f.close();
    bool closed;
    const error = errorOf({
        f.call(Fixture.program("for (;;);"), () {
            if (!closed) // asked as the program runs: the user closes its investigation then
                closed = f.investigations.close("t", ClosedBy.user).found;
            return false;
        });
    });
    assert(closed && error == userClosedText("t"), error);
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
    const result = f.call(Fixture.program("openLogById(" ~ stream ~ ").count(); for (;;);"),
        () => MonoTime.currTime - started > 50.msecs);
    assert(result.isError && result.structured["error"]["kind"].str == "cancelled", result.text);
    assert(f.trimStream(stream, 5) == 5, "its leases let go");
}

version (unittest)
{
    // The answer of `program`, run on another thread, the ring of the stream `stream` asking the
    // room of its records before 5 once the program has given the stream a zone; the ring cut
    // after the call. The store of the fixture works on the thread that asks it
    // (DirectStoreThread), and this one asks the room: `program` opens all its logs (openLogById(id))
    // before it gives the zone, which touches no store, so that the two never touch it at once.
    // The zone given is seen by the count of them (script_logs.zonesGiven)
    // A stream of 10 records with a time a zone may be given to (candump)
    private string timedStream(ref Fixture f)
    {
        import domain.index.test_store : canLines;
        import formats.can.candump : CandumpFormat;

        return f.openStream(cast(const(ubyte)[]) canLines([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]), 10, new CandumpFormat());
    }

    // Runs `program` on a thread of its own and does `meanwhile` once it waits, its logs let go
    // (AgentScans.waitingForLogs)
    private ToolResult whileWaiting(ref Fixture f, string program, scope void delegate() meanwhile)
    {
        import core.thread : Thread;

        f.settings.time = 20.seconds;
        ToolResult result;
        auto call = new Thread({ result = f.call(program); });
        call.start();
        while (f.scans.waitingForLogs == 0 && call.isRunning)
            Thread.sleep(1.msecs); // into the wait: its logs let go
        if (call.isRunning)
            meanwhile();
        call.join();
        return result;
    }

    // Writes the records [10, 20) of the stream of timedStream
    private void growTimed(ref Fixture f, string stream)
    {
        import domain.index.test_store : canLines;

        f.growStream(stream, cast(const(ubyte)[]) canLines([11, 12, 13, 14, 15, 16, 17, 18, 19, 20]), 20);
    }

    private ToolResult roomAsked(ref Fixture f, string program, string stream)
    {
        import core.thread : Thread;

        f.settings.time = 10.seconds; // a timeout without the room asked
        import core.atomic : atomicLoad;
        import mcp.tools.script_logs : zonesGiven;

        const before = atomicLoad(zonesGiven);
        ToolResult result;
        auto call = new Thread({ result = f.call(program); });
        call.start();
        while (atomicLoad(zonesGiven) == before && call.isRunning)
            Thread.sleep(1.msecs);
        if (atomicLoad(zonesGiven) == before)
        {
            call.join();
            assert(false, "the program ended before it gave the stream a zone: " ~ result.text);
        }
        f.askStreamRoom(stream, 5, false); // the program lets the stream go at once
        call.join();
        assert(f.trimStream(stream, 5) == 5, "its leases let go");
        return result;
    }
}

@("run_script: a program busy in JS stops once the ring of a stream it read needs the room: roomNeeded")
unittest
{
    auto f = Fixture.make("room_spin");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const s = openLogById(" ~ stream ~ "); s.count(); s.setTimeZone(0); for (;;);";
    const result = roomAsked(f, Fixture.program(program), stream);
    assert(result.isError && result.structured["error"]["kind"].str == "roomNeeded", result.text);
    const hint = result.structured["error"]["hint"].str;
    assert(hint.length && result.text.canFind(hint), "what to do: " ~ result.text);
}

@("run_script: a program scanning another log stops once the ring of a stream it read needs the room")
unittest
{
    auto f = Fixture.make("room_scan");
    scope (exit)
        f.close();
    const text = f.openText(2000);
    const stream = timedStream(f);
    const program = "const t = openLogById(" ~ text ~ "), s = openLogById(" ~ stream ~ "); s.count(); s.setTimeZone(0); "
        ~ `for (;;) t.records().where(text(re("line"))).count();`;
    const result = roomAsked(f, Fixture.program(program), stream);
    assert(result.isError && result.structured["error"]["kind"].str == "roomNeeded", result.text);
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
    assert(error.canFind("server") && error.canFind("stopping"), error);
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
    const cancelled = errorOf({ f.call(Fixture.program("return 1;"), () => true); });
    assert(cancelled.canFind("cancelled") && !cancelled.canFind("busy"), cancelled);
    import core.time : MonoTime, seconds;

    const started = MonoTime.currTime;
    const none = errorOf({ f.call(Fixture.programIn("boot", "return 1;")); });
    assert(none.canFind("no investigation") && MonoTime.currTime - started < 5.seconds, "told at once, not after the queue: " ~ none);
}

@("run_script: a log loading is read as far as loaded, the answer says so and how to cover it all; partial is no argument")
unittest
{
    auto f = Fixture.make("loading");
    scope (exit)
        f.close();
    const id = f.openLoading(20);
    const answer = f.call(Fixture.program(`return openLogById(` ~ id ~ `).count();`));
    assert(!answer.isError && answer.text.startsWith("20\nLog " ~ id ~ ": ") && answer.text.canFind("[#0, #20)")
        && answer.text.canFind("log.waitLoaded()"), answer.text);
    assert(answer.structured["kind"].str == "number" && answer.structured["whileLoading"][0].integer.to!string == id);
    assert(errorOf({ f.call(Fixture.program(`return 1;`, `"partial": true`)); }) !is null, "no such argument");
}

@("run_script: a field written over a log loading is saved, the answer says it was computed while the log loaded")
unittest
{
    auto f = Fixture.make("loading_field");
    scope (exit)
        f.close();
    const id = f.openLoading(20);
    const saved = f.call(Fixture.program(`investigation.n = openLogById(` ~ id ~ `).count(); return investigation.n;`));
    assert(!saved.isError && saved.text.canFind(`Saved in investigation "t": n`) && f.fieldsOf == ["n"], saved.text);
    assert(notesOf(saved).canFind!(n => n.canFind("log " ~ id ~ " ") && n.canFind("[#0, #20)") && n.canFind("saved")),
        "the fields saved may be of the records it had then: " ~ saved.text);
    const loaded = f.openText(5);
    const plain = f.call(Fixture.program(`investigation.m = openLogById(` ~ loaded ~ `).count(); return 1;`));
    assert(!plain.isError && "saved" in plain.structured.object && "whileLoading" !in plain.structured.object, plain.text);
}

@("run_script: a program past its time over a log still loading is told to run again once it is loaded")
unittest
{
    import core.time : msecs;

    auto f = Fixture.make("loading_timeout");
    scope (exit)
        f.close();
    f.settings.time = 300.msecs;
    const id = f.openLoading(20);
    const late = f.call(Fixture.program(`openLogById(` ~ id ~ `).count(); while (true) {}`));
    assert(late.isError && late.structured["error"]["kind"].str == "timeout", late.text);
    assert(late.structured["whileLoading"][0].integer.to!string == id, late.text);
    assert(late.text.canFind("Log " ~ id ~ ": ") && late.text.canFind("run again"), late.text);
}

@("run_script: a stream that goes on is said with the answer")
unittest
{
    auto f = Fixture.make("stream");
    scope (exit)
        f.close();
    const id = f.openStream(5);
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).count();`));
    assert(!result.isError && valueLine(result) == "5" && notesOf(result).length == 1
        && result.text.canFind("Log " ~ id ~ ": ") && result.text.canFind("[#0, #5)") && result.text.canFind("stream"),
        result.text);
    assert(result.structured["ranges"][0]["to"].integer == 5 && "whileLoading" !in result.structured.object,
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
    assert(errorOf({ f.call(`{"script": "return 1;", "nme": "a"}`); }).canFind("unknown argument"));
    const noScript = errorOf({ f.call(`{"investigation": "t"}`); });
    assert(noScript.canFind(`"script"`), "no script: " ~ noScript);
}

@("runScriptTool: its description says the time a program has")
unittest
{
    auto f = Fixture.make("description");
    scope (exit)
        f.close();
    ScriptSettings settings;
    settings.time = 7.minutes;
    const tool = runScriptTool(f.logs, f.scans, UTC(), settings, f.investigations, null, TaskSettings.init);
    assert(tool.description.canFind("7 minutes"), tool.description);
}

@("runScriptTool: a call may become a task of MCP for its turn and its program; the description says how")
unittest
{
    import mcp.mcp_tasks : TaskSettings;

    auto f = Fixture.make("task");
    scope (exit)
        f.close();
    ScriptSettings settings;
    TaskSettings tasks;
    tasks.answerWithin = 17.seconds;
    tasks.keep = 23.minutes;
    const tool = runScriptTool(f.logs, f.scans, UTC(), settings, f.investigations, null, tasks);
    assert(tool.taskLimit == settings.queue + settings.time);
    // The time a call answers within, then how long the result of its task is kept
    const within = tool.description.indexOf("17 s"), kept = tool.description.indexOf("23 minutes");
    assert(within >= 0 && kept > within, tool.description);
}

@("run_script: its investigation an argument of its own, its answer says what is saved")
unittest
{
    auto f = Fixture.make("description_values");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    assert(tool.investigationArgument == "investigation", "its investigation named for the journal of the window");
    assert("investigation" in tool.inputSchema["properties"].object && "name" !in tool.inputSchema["properties"].object
        && "saved" in tool.outputSchema["properties"].object && "notSaved" in tool.outputSchema["properties"].object);
}

@("run_script: goal, of the stand only (askGoal): required then, its question, expect and hypothesis each written; else none")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make("goal");
    scope (exit)
        f.close();
    const plain = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    assert("goal" !in plain.inputSchema["properties"].object);
    assert(errorOf({ f.call(Fixture.program("return 1;", `"goal": {}`)); }).canFind("unknown argument"));

    ScriptSettings asking;
    asking.askGoal = true;
    const tool = runScriptTool(f.logs, f.scans, UTC(), asking, f.investigations, null, TaskSettings.init);
    const goal = tool.inputSchema["properties"]["goal"];
    assert(tool.inputSchema["required"].array.canFind(JSONValue("goal")));
    foreach (field; ["question", "expect", "hypothesis"])
        assert(field in goal["properties"].object && goal["required"].array.canFind(JSONValue(field)), field);
    assert(goal["required"].array.length == 3 && goal["properties"].object.length == 3, "these three and no more");

    f.settings.askGoal = true;
    enum full = `"goal": {"question": "how many records?", "expect": "4 records", "hypothesis": "the log is cut short"}`;
    assert(!f.call(Fixture.program("return 1;", full)).isError);
    foreach (wrong; [``, `"goal": "count"`, `"goal": {"question": "q", "expect": "e"}`,
            `"goal": {"question": "q", "expect": " ", "hypothesis": "h"}`,
            `"goal": {"question": "q", "expect": "e", "ifNot": "n"}`])
        assert(errorOf({ f.call(Fixture.program("return 1;", wrong)); }).canFind("goal"), wrong);
}

@("run_script: a set kept in a field of the investigation by its numbers, read by a later program; its rest by slice")
unittest
{
    auto f = Fixture.make("saved_set");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const first = f.call(Fixture.program(`return investigation.tens = openLogById(` ~ id ~ `).records().where(text(re("line [1-4]. ")));`, `"limit": 2`));
    assert(!first.isError && first.structured["saved"]["fields"].array[0].str == "tens"
        && first.structured["saved"]["investigation"].str == "t" && first.text.canFind(`Saved in investigation "t": tens`), first.text);
    assert(first.text.canFind(`investigation.tens.slice(2, 4)`), "how to read the rest: " ~ first.text);
    assert(f.fieldsOf == ["tens"]);

    const count = f.call(Fixture.program(`return investigation.tens.count();`));
    assert(valueLine(count) == "40" && count.structured["kind"].str == "number" && "saved" !in count.structured.object
        && !count.text.canFind("Saved"), "a run that only reads saves nothing: " ~ count.text);
    const page = f.call(Fixture.program(`return investigation.tens.slice(2, 4);`));
    assert(page.text.canFind("\n#12 | line 12 of the test log") && page.structured["count"].integer == 2
        && page.structured["first"].integer == 12, page.text);
    const rest = f.call(Fixture.program(`return investigation.tens;`, `"limit": 5`));
    assert(rest.text.canFind(`The rest of the set: investigation.tens.slice(5, 10)`) && !rest.text.canFind("Saved"), rest.text);
    const narrower = f.call(Fixture.program(`return investigation.twenties = investigation.tens.where(text(re("line 2.")));`));
    assert(narrower.structured["count"].integer == 10 && f.fieldsOf == ["tens", "twenties"], narrower.text);
    const again = f.call(Fixture.program(`return investigation.tens = openLogById(` ~ id ~ `).records().where(text(re("line 5. ")));`));
    assert(again.text.canFind(`Saved in investigation "t": tens`) && f.fieldsOf == ["tens", "twenties"], again.text);
    assert(valueLine(f.call(Fixture.program(`return investigation.tens.count();`))) == "10", "the new one is read");
    const refused = f.call(Fixture.program(`investigation.f = () => 1; return investigation.more = openLogById(` ~ id ~ `).records();`, `"limit": 2`));
    assert(refused.text.canFind("Fields not saved") && !refused.text.canFind("investigation.more.slice("),
        "no rest of a field not saved: " ~ refused.text);
    const gone = f.call(Fixture.program(`delete investigation.twenties; return 1;`));
    assert(gone.text.canFind(`Saved in investigation "t": deleted twenties`) && f.fieldsOf == ["tens"], gone.text);
}

@("run_script: intervals kept in a field weigh less than their values apart and give the same records to a later program")
unittest
{
    import mcp.investigation_fields : InvestigationField;

    auto f = Fixture.make("packed_field");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const kept = f.call(Fixture.program(`investigation.sel = [0, 10, 20, 30, 40, 50, 60].map(n => [n, n + 3]);
        return openLogById(` ~ id ~ `).recordsAt(investigation.sel).count();`));
    assert(!kept.isError && valueLine(kept) == "21" && kept.text.canFind(`Saved in investigation "t": sel`), kept.text);
    auto run = f.investigations.begin("t");
    InvestigationField sel;
    assert(f.fields.read(run.id, "sel", sel));
    f.investigations.end(run);
    static ScriptResult number(long n) => ScriptResult.of(EngineValue(Datum(Scalar(Number(n)))));
    ScriptResult[] apart;
    foreach (n; 0 .. 7)
        apart ~= ScriptResult.arrayOf([number(n * 10), number(n * 10 + 3)]);
    const unpacked = ScriptResult.arrayOf(apart).bytes;
    assert(sel.bytes < unpacked, "packed: " ~ sel.bytes.to!string ~ " of " ~ unpacked.to!string);
    const again = f.call(Fixture.program(`return openLogById(` ~ id ~ `).recordsAt(investigation.sel).count() === 21
        && investigation.sel[6][1] === 63 ? 1 : 0;`));
    assert(valueLine(again) == "1", again.text);
}

@("run_script: the investigation is asked for: one there is none of says the investigations and how to create one")
unittest
{
    auto f = Fixture.make("investigation_required");
    scope (exit)
        f.close();
    assert(errorOf({ f.call(`{"script": "return 1;"}`); }) !is null, "no investigation");
    const none = errorOf({ f.call(Fixture.programIn("boot", "return 1;")); });
    assert(none.canFind(`"boot"`) && none.canFind(`"t"`) && none.canFind("create_investigation"), none);
}

@("run_script: the fields of one investigation are not those of another")
unittest
{
    auto f = Fixture.make("investigation_apart");
    scope (exit)
        f.close();
    f.investigations.create("other", "another question", Caller.init);
    f.call(Fixture.program(`investigation.n = 1; return 1;`));
    const other = f.call(Fixture.programIn("other", `return Object.keys(investigation).length + (investigation.n === undefined ? 10 : 0);`));
    assert(valueLine(other) == "10", other.text);
    f.call(Fixture.programIn("other", `investigation.n = 2; return 1;`));
    assert(valueLine(f.call(Fixture.program(`return investigation.n;`))) == "1");
}

@("run_script: two runs of an investigation: a field one read written by the other meanwhile, it saves nothing and is told to run again")
unittest
{
    // The program that read n writes it, or another field of what it read
    foreach (i, write; ["investigation.n = n + 1;", "investigation.total = n + 1;"])
    {
        auto f = Fixture.make("investigation_conflict_" ~ i.to!string);
        scope (exit)
            f.close();
        f.call(Fixture.program(`investigation.n = 1; return 1;`));
        const stream = timedStream(f);
        const program = "const n = investigation.n; openLogById(" ~ stream ~ ").waitRecords(20, {timeoutMs: 5000}); "
            ~ write ~ " return n;";
        const result = whileWaiting(f, Fixture.program(program), () {
            const other = f.call(Fixture.program(`investigation.n = 5; return 1;`));
            assert(!other.isError && "saved" in other.structured.object, other.text);
            growTimed(f, stream);
        });
        assert(!result.isError && valueLine(result) == "1", result.text);
        assert("saved" !in result.structured.object && "notSaved" in result.structured.object
            && result.structured["notSaved"].str.canFind("run again"), write ~ " " ~ result.text);
        assert(f.fieldsOf == ["n"] && valueLine(f.call(Fixture.program(`return investigation.n;`))) == "5", write);
    }
}

@("run_script: a set kept goes on with its log: its records and those written since, of the ranges of the log")
unittest
{
    auto f = Fixture.make("range_query");
    scope (exit)
        f.close();
    const id = f.openStream(3);
    f.call(Fixture.program(`return investigation.s = openLogById(` ~ id ~ `).records().where(text(re("line")));`));
    f.growStream(id, 3, 10);
    const count = f.call(Fixture.program(`return investigation.s.count();`));
    assert(valueLine(count) == "10" && count.text.canFind("Log " ~ id ~ ": ") && count.text.canFind("[#0, #10)"),
        count.text);
    const range = count.structured["ranges"][0];
    assert(range["to"].integer == 10 && "now" !in range.object && "undecided" !in count.structured.object,
        count.structured.toString);
}

@("run_script: a value of a snapshot kept before its log grew says the records it was found in, not those of the log")
unittest
{
    auto f = Fixture.make("range_kept");
    scope (exit)
        f.close();
    const id = f.openStream(3);
    f.call(Fixture.program(`return investigation.s = openLogById(` ~ id ~ `).records().snapshot();`));
    f.growStream(id, 3, 10);
    const count = f.call(Fixture.program(`return investigation.s.count();`));
    assert(count.text.canFind("Log " ~ id ~ ": ") && count.text.canFind("[#0, #3)") && count.text.canFind("[#0, #10)"),
        count.text);
    const range = count.structured["ranges"][0];
    assert(range["to"].integer == 3 && range["now"]["to"].integer == 10, count.structured.toString);
    const mixed = f.call(Fixture.program(`return investigation.s.count() + openLogById(` ~ id ~ `).count();`));
    assert(mixed.structured["ranges"][0]["to"].integer == 3 && mixed.text.canFind("[#0, #3)"),
        "the smaller end: " ~ mixed.text);
    f.trimStream(id, 5);
    const gone = f.call(Fixture.program(`return investigation.s.count();`));
    const left = gone.structured["ranges"][0];
    assert(left["from"].integer == 5 && left["to"].integer == 5 && gone.text.canFind("[#5, #5)"),
        "never an end before the start: " ~ gone.text);
}

@("run_script: windows kept are of times: they name no records computed over, nor cut those of a log")
unittest
{
    import std.conv : to;

    auto f = Fixture.make("range_windows");
    scope (exit)
        f.close();
    const timed = f.open("w.log", cast(const(ubyte)[]) "(1700000000.000000) can0 123#00\n(1700000010.000000) can0 124#01\n")
        .to!string;
    const kept = f.call(Fixture.program(`return investigation.w = openLogById(` ~ timed ~ `).records().around(0, 1000);`));
    assert(!kept.isError, kept.text);
    const alone = f.call(Fixture.program(`return investigation.w.count();`));
    assert(!alone.isError && !alone.text.canFind("computed over") && "ranges" !in alone.structured.object, alone.text);
    const other = f.openText(5);
    const mixed = f.call(Fixture.program(`return openLogById(` ~ other ~ `).count() + investigation.w.count();`));
    assert(!mixed.isError && mixed.structured["ranges"].array.length == 1, mixed.text);
}

@("run_script: an error names no records it was computed over; a log read as far as loaded is still said")
unittest
{
    auto f = Fixture.make("range_error");
    scope (exit)
        f.close();
    const id = f.openText(5);
    const failed = f.call(Fixture.program(`openLogById(` ~ id ~ `).count(); throw new Error("no");`));
    assert(failed.isError && !failed.text.canFind("computed over") && "ranges" !in failed.structured.object,
        failed.text);
    const loading = f.openLoading(20);
    const partial = f.call(Fixture.program(`openLogById(` ~ loading ~ `).count(); throw new Error("no");`));
    assert(partial.isError && !partial.text.canFind("computed over") && partial.text.canFind("as far as it was loaded")
        && partial.structured["whileLoading"][0].integer.to!string == loading, partial.text);
}

@("run_script: a string with a half of a surrogate pair is answered, kept and thrown, wherever it is")
unittest
{
    auto f = Fixture.make("surrogate");
    scope (exit)
        f.close();
    enum half = `const h = "ab\u{1F600}".slice(0, 3), long_ = h.repeat(40000);`;
    foreach (returned; [`h`, `long_`, `[h, long_]`, `{t: h}`, `{[h]: 1}`, `{[long_]: long_}`])
    {
        const answer = f.call(Fixture.program(half ~ ` return investigation.k = ` ~ returned ~ `;`));
        assert(!answer.isError, returned ~ ": " ~ answer.text);
        const read = f.call(Fixture.program(`return investigation.k;`));
        assert(!read.isError, returned ~ " read: " ~ read.text);
    }
    const named = f.call(Fixture.program(half ~ ` investigation[h] = 1; return 1;`));
    assert(!named.isError && named.text.canFind("Fields not saved: the name") && named.text.canFind("not allowed"),
        named.text);
    foreach (thrown; [`throw h;`, `throw new Error(long_);`])
    {
        const answer = f.call(Fixture.program(half ~ ` ` ~ thrown));
        assert(answer.isError && !answer.text.canFind("Internal error"), thrown ~ ": " ~ answer.text);
    }
}

@("run_script: a number is kept by its value, null too; an error, a refusal or no write keeps nothing")
unittest
{
    auto f = Fixture.make("saved_scalar");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const number = f.call(Fixture.program(`return investigation.total = openLogById(` ~ id ~ `).count();`));
    assert(number.text.canFind(`Saved in investigation "t": total`), number.text);
    assert(f.call(Fixture.program(`return investigation.total + 1;`)).text == "101");

    const none = f.call(Fixture.program(`investigation.nothing = null; return 1;`));
    assert(!none.isError && f.fieldsOf == ["total", "nothing"], none.text);
    assert(valueLine(f.call(Fixture.program(`return investigation.nothing === null ? 1 : 0;`))) == "1");
    const wrong = f.call(Fixture.program(`return investigation.bad = openLogById(` ~ id ~ `).records().where(col("nope").eq("x"));`));
    assert(wrong.isError && f.fieldsOf == ["total", "nothing"], "an error leaves nothing");
    f.settings.time = 100.msecs;
    const late = f.call(Fixture.program(`investigation.endless = 1; for (;;);`));
    assert(late.isError && f.fieldsOf == ["total", "nothing"], "a program past its time leaves nothing");
    f.settings.time = ScriptSettings.init.time;
    const refused = f.call(Fixture.program(`investigation.more = 1; investigation.helper = () => 1; return 5;`));
    assert(!refused.isError && valueLine(refused) == "5" && refused.text.canFind("Fields not saved: investigation.helper is a function")
        && refused.structured["notSaved"].str.length && f.fieldsOf == ["total", "nothing"], refused.text);
    // The program runs to its end; its answer is the error: a record of a log closed while it waited
    const cut = f.open("cut.log", cast(const(ubyte)[]) "one\ntwo\n").to!string;
    const stream = timedStream(f);
    const program = "investigation.cut = 1; const first = openLogById(" ~ cut ~ ").records().at(0); "
        ~ "openLogById(" ~ stream ~ ").waitRecords(20, {timeoutMs: 5000}); return first;";
    const answerFailed = whileWaiting(f, Fixture.program(program), () {
        f.logs.letGoForTest(cut.to!uint);
        growTimed(f, stream);
    });
    assert(answerFailed.isError && answerFailed.structured["error"]["kind"].str == "logClosed", answerFailed.text);
    assert(f.fieldsOf == ["total", "nothing"], "an answer that is an error saves nothing: " ~ answerFailed.text);
}

@("InvestigationReads: a field deleted by another run since the program began is a wrong argument named by the field")
unittest
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import mcp.investigation_fields : FieldsCommit, InvestigationWrite, InvestigationField;

    auto f = Fixture.make("saved_unknown");
    scope (exit)
        f.close();
    f.call(Fixture.program(`investigation.alpha = 1; return 1;`));
    auto run = f.investigations.begin("t");
    scope (exit)
        f.investigations.end(run);
    size_t told;
    auto reads = InvestigationReads(f.fields, run, (ref const ScriptResult) { ++told; });
    assert(reads.names == ["alpha"] && reads.startVersion("alpha") > 0 && reads.startVersion("beta") == 0);
    InvestigationField alpha;
    f.fields.read(run.id, "alpha", alpha);
    assert(f.fields.commit(run.id, FieldsCommit(["alpha": alpha.version_], [InvestigationWrite("alpha", true)])).ok);
    try
    {
        reads.read("alpha");
        assert(false, "read a field gone");
    }
    catch (CoreException e)
        assert(e.error.kind == CoreErrorKind.badArgument && e.error.where == "investigation.alpha" && e.error.message.canFind("deleted"),
            e.error.message);
    assert(told == 0 && "alpha" !in reads.versions);
}

@("run_script: a set of a log closed or read anew since is a log closed with a hint, whatever the program does")
unittest
{
    import domain.document_id : DocumentId;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import std.path : buildPath;

    auto f = Fixture.make("saved_stale");
    scope (exit)
        f.close();
    const closing = f.openText(10);
    f.call(Fixture.program(`return investigation.gone = openLogById(` ~ closing ~ `).records();`));
    f.logs.letGoForTest(closing.to!uint);
    const closed = f.call(Fixture.program(`try { return investigation.gone; } catch (e) { return 1; }`));
    assert(closed.isError && closed.structured["error"]["kind"].str == "logClosed"
        && closed.structured["error"]["hint"].str.length, closed.text);

    const reread = f.openText(10);
    f.call(Fixture.program(`return investigation.old = openLogById(` ~ reread ~ `).records().where(text(re("line 1")));`));
    auto old = f.store.replace(DocumentId(reread.to!uint), new LogDocument(buildPath(f.folder, "text.log"), FormatChoice.init));
    destroy(old);
    f.waitLoaded(reread.to!uint);
    const anew = f.call(Fixture.program(`return investigation.old.count();`));
    assert(anew.isError && anew.structured["error"]["kind"].str == "logClosed" && anew.text.canFind("read anew"), anew.text);
    assert(f.fieldsOf == ["gone", "old"], "the store drops none by itself");
}

@("run_script: fields past the limit of the server keep nothing more: the answer is whole, a note says why")
unittest
{
    auto f = Fixture.make("saved_full");
    scope (exit)
        f.close();
    f.fields = new InvestigationFields(1);
    f.investigations = new Investigations(f.fields, &f.logs.release);
    f.investigations.create("t", "the tests", Caller.init);
    const first = f.call(Fixture.program("investigation.one = 1; return 1;"));
    assert(first.text.canFind("Saved"), first.text);
    const second = f.call(Fixture.program("investigation.two = 2; return 2;"));
    assert(!second.isError && second.text.startsWith("2\n") && second.structured["value"].integer == 2
        && second.text.canFind("Fields not saved") && second.text.canFind("close_investigation")
        && "saved" !in second.structured.object && f.fieldsOf == ["one"], second.text);
    assert(f.call(Fixture.program("investigation.one = 3; return 3;")).text.canFind("Saved"), "a field there written anew");
}

version (unittest)
{
    // The names the interfaces of `text` declare as their members: a word that begins a member of a body (outside the
    // brackets of its types and parameters), before "(", "<", ":" or "?"; comments left out
    private string[] declaredMembers(string text)
    {
        import std.algorithm.iteration : map;
        import std.algorithm.searching : findSplitBefore;
        import std.array : join;
        import std.ascii : isAlpha, isAlphaNum, isWhite;
        import std.string : indexOf, lineSplitter;

        const code = text.lineSplitter.map!(line => line.findSplitBefore("//")[0]).join("\n");
        string[] names;
        for (auto found = code.indexOf("interface "); found >= 0; found = code.indexOf("interface ", found + 1))
        {
            // Its body after the header, whose type arguments may hold braces: `extends Seq<{from: Time}> {`
            size_t depth, opens = found;
            for (; code[opens] != '{' || depth > 0; ++opens)
                if (code[opens] == '<')
                    ++depth;
                else if (code[opens] == '>')
                    --depth;
            bool begins = true;
            for (size_t i = opens + 1; i < code.length; ++i)
            {
                const c = code[i];
                if (begins && isAlpha(c))
                {
                    size_t end = i;
                    while (end < code.length && isAlphaNum(code[end]))
                        ++end;
                    if (end < code.length && "(<:?".canFind(code[end]))
                        names ~= code[i .. end];
                    begins = false;
                    i = end - 1;
                }
                else if (c == '(' || c == '[' || c == '{' || c == '<')
                    ++depth;
                else if (c == ')' || c == ']' || c == '}' || c == '>')
                {
                    if (depth == 0)
                        break; // the end of the body
                    --depth;
                }
                else if (depth == 0 && (c == ';' || c == ',' || c == '\n'))
                    begins = true;
                else if (!isWhite(c))
                    begins = false;
            }
        }
        return names;
    }
}

@("apiReference: the text of each object declares every method of its class")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make("description_methods");
    scope (exit)
        f.close();
    const id = f.openText(20);
    // The own names of the prototype of each kind of value, as the program sees them
    const listed = f.call(Fixture.program(`const l = openLogById(` ~ id ~ `), r = l.records();
        const own = (o) => Object.getOwnPropertyNames(Object.getPrototypeOf(o));
        return JSON.stringify({set: own(r), log: own(l), table: own(r.groupBy("payload")), spans: own(r.blocks(text(re("1")), text(re("2")))),
            windows: own(timeWindow(0, 1)), column: own(col("payload")), predicate: own(text(re("a"))), regex: own(re("a")),
            tab: own(tab(` ~ id ~ `))});`));
    assert(!listed.isError, listed.text);
    // Not to be told: those of every object or array, the forms of JS (script_library), the refusals of a log of the
    // methods of a set (told with the set), aliases models write (neq, gte, lte)
    bool known(string name) => ["constructor", "toJSON", "toString", "valueOf", "length", "rows", "toArray", "neq", "gte",
        "lte", "map",
        "filter", "find", "findIndex", "some", "every", "reduce", "forEach", "flatMap"].canFind(name);
    // A method added to a class is declared in the text of its object (engine/source/mcp/texts/api/)
    // A log refuses the methods of a set, told with the set ("not a set")
    const objects = ["set": ["RecordSet"], "log": ["Log", "RecordSet"], "table": ["Table"], "spans": ["Spans"],
        "windows": ["Windows"], "column": ["Column"], "predicate": ["Predicate"], "regex": ["Regex", "Predicate"],
        "tab": ["Tab"]];
    foreach (kind, names; parseJSON(valueLine(listed)).object)
    {
        const text = apiReference(objects[kind], 1000);
        const declared = declaredMembers(text); // a comment names methods too: a declaration is asked for
        foreach (name; names.array)
            if (!known(name.str))
                assert(declared.canFind(name.str), kind ~ "." ~ name.str);
    }
}

@("runScriptTool: its description declares each global of a program, taken from its context, a function with the parameters of its text in describe_script_api, none narrower")
unittest
{
    import quickjs_ng : Runtime;
    import std.algorithm.searching : findSplitAfter;
    import std.json : parseJSON;
    import std.string : strip;

    // The parameters of `declare function name(…)` in `text` as written ("o?: {per?: Col}"), split at the commas
    // outside braces, brackets and angle brackets
    static string[] parametersOf(string text, string name)
    {
        auto after = text.findSplitAfter("declare function " ~ name ~ "(");
        assert(after, name ~ " not declared");
        string[] parts;
        string part;
        size_t depth;
        foreach (c; after[1])
        {
            if (depth == 0 && c == ')')
                break;
            if (c == '{' || c == '[' || c == '<')
                ++depth;
            else if (c == '}' || c == ']' || c == '>')
                --depth;
            if (depth == 0 && c == ',')
            {
                parts ~= part.strip;
                part = null;
            }
            else
                part ~= c;
        }
        return part.strip.length ? parts ~ part.strip : parts;
    }

    // The globals of a program are those of its context the API put there: a global added without its text fails here
    enum names = `JSON.stringify(Object.getOwnPropertyNames(globalThis).map(n => [n, typeof globalThis[n]]))`;
    auto runtime = Runtime.create();
    auto bare = runtime.createContext();
    bool[string] ofJs;
    foreach (pair; parseJSON(bare.eval(names).to!string).array)
        ofJs[pair[0].str] = true;
    auto f = Fixture.make("description_globals");
    scope (exit)
        f.close();
    const listed = f.call(Fixture.program("return " ~ names ~ ";"));
    assert(!listed.isError, listed.text);
    string[] functions, objects;
    foreach (pair; parseJSON(valueLine(listed)).array)
        if (pair[0].str !in ofJs && pair[0].str != "changes") // a refusal: a method of a set since 2026-12-22
            (pair[1].str == "function" ? functions : objects) ~= pair[0].str;
    assert(functions.canFind("openLog") && objects.canFind("investigation"), functions.to!string ~ objects.to!string);

    const short_ = description(10.minutes, TaskSettings.init);
    foreach (global; objects)
        assert(short_.canFind("declare const " ~ global ~ ": ")
            && apiReference([global], 1000).canFind("declare const " ~ global ~ ": "), global);
    // A parameter of the description is as its text in the reference writes it, or its name alone: never another type
    foreach (global; functions)
    {
        const given = parametersOf(short_, global), whole = parametersOf(apiReference([global], 1000), global);
        assert(given.length == whole.length, global);
        foreach (i, parameter; given)
            assert(parameter == whole[i] || (whole[i].startsWith(parameter) && whole[i][parameter.length] == ':'),
                global ~ ": " ~ parameter ~ " against " ~ whole[i]);
    }
}

@("run_script: its description whole within what clients show of a tool (Claude Code cut past 2048 a while)")
unittest
{
    auto f = Fixture.make("description_length");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    // Bytes, stricter than characters: Claude Code 2.1.84 and later cut a description past 2048 ("2KB"), Cursor past
    // about 6500 (docs/stories/script-api.md). It is near the limit: a line added means a line struck out
    assert(tool.description.length <= 2048, tool.description.length.to!string);
}

@("run_script: a table of groups answered with its sets, kept by name, read, gone with its log")
unittest
{
    auto f = Fixture.make("saved_groups");
    scope (exit)
        f.close();
    const id = f.openText(20);
    const groups = f.call(Fixture.program(`return investigation.groups = openLogById(` ~ id ~ `).records().groupBy(re("line ([0-9])"), 1);`));
    assert(!groups.isError && groups.text.startsWith("Table of 10 rows: value | count | records")
        && groups.text.canFind("\n1 | 11 | 11 records: #1 … #19") && groups.text.canFind(`Saved in investigation "t": groups`), groups.text);
    assert(groups.structured["rows"][1]["records"]["count"].integer == 11);
    const read = f.call(Fixture.program(`return investigation.groups.at(1).records.count();`));
    assert(valueLine(read) == "11", read.text);
    f.logs.letGoForTest(id.to!uint);
    const gone = f.call(Fixture.program(`return investigation.groups;`));
    assert(gone.isError && gone.structured["error"]["kind"].str == "logClosed", gone.text);
}

@("run_script: a record, a table and a fraction are answered, kept and read by a later program")
unittest
{
    auto f = Fixture.make("saved_stage4");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const record = f.call(Fixture.program(`return investigation.seventh = openLogById(` ~ id ~ `).records().at(7);`));
    assert(!record.isError && record.text.startsWith("Record #7 of log " ~ id) && record.text.canFind("line 7 of the test log")
        && record.text.canFind(`Saved in investigation "t": seventh`), record.text);
    assert(f.call(Fixture.program(`return investigation.seventh;`)).structured["number"].integer == 7);

    const table = f.call(Fixture.program(`return investigation.rows = openLogById(` ~ id ~ `).records().slice(10, 15).select();`,
        `"limit": 2`));
    assert(!table.isError && table.text.startsWith("Table of 5 rows: number") && table.structured["shown"].integer == 2
        && table.text.canFind(`investigation.rows.slice(2, 4)`), table.text);
    const page = f.call(Fixture.program(`return investigation.rows.slice(2, 4);`));
    assert(page.structured["count"].integer == 2 && page.structured["rows"][0]["number"].integer == 12, page.text);

    const ratio = f.call(Fixture.program(`return investigation.ratio = openLogById(` ~ id ~ `).count() / 8;`));
    assert(ratio.text.startsWith("12.5") && f.call(Fixture.program(`return investigation.ratio * 2;`)).text == "25", ratio.text);

    f.logs.letGoForTest(id.to!uint);
    const gone = f.call(Fixture.program(`return investigation.seventh;`));
    assert(gone.isError && gone.structured["error"]["kind"].str == "logClosed", gone.text);
    assert(f.call(Fixture.program(`return investigation.rows.slice(0, 1);`)).structured["count"].integer == 1,
        "a table is of no log: it outlives it");
}

@("run_script: a set past the rows of a table is refused with the hint to slice it")
unittest
{
    auto f = Fixture.make("materialize_limit");
    scope (exit)
        f.close();
    const id = f.openText(1500);
    const refused = f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().select();`));
    assert(refused.isError && refused.structured["error"]["kind"].str == "badArgument"
        && refused.text.canFind("slice("), refused.text);
}

@("run_script: the rows of an answer in the zone of the user, as other tools; a time and a table in UTC")
unittest
{
    import core.time : hours;
    import std.datetime.timezone : SimpleTimeZone;

    auto f = Fixture.make("zone_answer");
    scope (exit)
        f.close();
    f.zone = new immutable SimpleTimeZone(2.hours);
    const id = f.open("a.log", cast(const(ubyte)[]) "(1700000000.000000) can0 123#00\n(1700000001.500000) can0 124#01\n");
    const set = f.call(Fixture.program(`return openLogById(` ~ id.to!string ~ `).records();`));
    assert(!set.isError && set.text.canFind("2023-11-15T00:13:20.000+02:00"), set.text);
    const record = f.call(Fixture.program(`return openLogById(` ~ id.to!string ~ `).records().at(1);`));
    assert(record.text.canFind("00:13:21.500+02:00"), record.text);
    const time = f.call(Fixture.program(`return openLogById(` ~ id.to!string ~ `).records().firstTimeUtc();`));
    assert(time.text.startsWith("2023-11-14T22:13:20.000+00:00"), time.text);
    const table = f.call(Fixture.program(`return openLogById(` ~ id.to!string ~ `).records().select(["time"]);`));
    assert(table.text.canFind("2023-11-14T22:13:20.000+00:00"), table.text);
}

version (unittest)
{
    // A log of dmesg -T: a local time with a year, 14:22:01 and 14:22:05 on 2025-11-03
    private enum string wallClockLog = "[Mon Nov  3 14:22:01 2025] usb 1-1: new device\n"
        ~ "[Mon Nov  3 14:22:05 2025] eth0: link up\n";
}

@("run_script: a zone a program gives is of the file: its times UTC by it, in this program and the next ones of its investigation")
unittest
{
    auto f = Fixture.make("zone_given");
    scope (exit)
        f.close();
    const id = f.open("wall.log", cast(const(ubyte)[]) wallClockLog).to!string;
    const given = f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(120); return openLogById(` ~ id ~ `).records().firstTimeUtc();`));
    assert(!given.isError && given.text.startsWith("2025-11-03T12:22:01.000+00:00"), given.text);
    assert(f.call(Fixture.program(`return openLogById(` ~ id ~ `).timeZone();`)).text == "120");
    assert(f.zonesOf.of(f.logs.info(id.to!uint).path).get == 120, "by the path of its file, in the investigation");
    assert(given.text.canFind(`Saved in investigation "t": the zone of ` ~ f.logs.info(id.to!uint).path), given.text);
    assert(f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().firstTimeUtc();`)).text.startsWith("2025-11-03T12:22:01.000+00:00"));
}

@("run_script: a log opened with a zone its investigation gave its file reads its time by it; null lets it go")
unittest
{
    import std.path : buildPath;
    import std.typecons : Nullable;

    auto f = Fixture.make("zone_kept");
    scope (exit)
        f.close();
    f.zonesOf.give(buildPath(f.folder, "wall.log"), Nullable!int(-60));
    const id = f.open("wall.log", cast(const(ubyte)[]) wallClockLog).to!string;
    assert(valueLine(f.call(Fixture.program(`return openLogById(` ~ id ~ `).timeZone();`))) == "-60");
    const utc = f.open("can.log", cast(const(ubyte)[]) "(1700000000.000000) can0 123#00\n").to!string;
    assert(valueLine(f.call(Fixture.program(`return isTimeComparable(` ~ id ~ `, ` ~ utc ~ `) ? 1 : 0;`))) == "1");
    assert(valueLine(f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(null); return isTimeComparable(` ~ id ~ `, ` ~ utc
        ~ `) ? 1 : 0;`))) == "0");
    assert(f.zonesOf.of(buildPath(f.folder, "wall.log")).isNull);
}

@("run_script: a set kept before its log was given a zone is read after it: its numbers hold")
unittest
{
    auto f = Fixture.make("zone_saved");
    scope (exit)
        f.close();
    const id = f.open("wall.log", cast(const(ubyte)[]) wallClockLog).to!string;
    assert(!f.call(Fixture.program(`return investigation.all = openLogById(` ~ id ~ `).records();`)).isError);
    assert(!f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(60); return null;`)).isError);
    const again = f.call(Fixture.program(`return investigation.all.count();`));
    assert(!again.isError && valueLine(again) == "2", again.text);
}

@("run_script: a log without a year takes no zone: the error says why, nothing is kept")
unittest
{
    auto f = Fixture.make("zone_refused");
    scope (exit)
        f.close();
    const id = f.open("logcat.log", cast(const(ubyte)[]) "11-03 14:22:01.120  1234  1250 I Net: connected\n").to!string;
    const refused = f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(60); return 1;`));
    assert(refused.isError && refused.structured["error"]["kind"].str == "badArgument"
        && refused.text.canFind("no year"), refused.text);
    assert(f.zonesOf.of(f.logs.info(id.to!uint).path).isNull);
}

@("run_script: the zone of a program that fails is not kept; the zones of an investigation are not another's")
unittest
{
    auto f = Fixture.make("zone_investigation");
    scope (exit)
        f.close();
    const id = f.open("wall.log", cast(const(ubyte)[]) wallClockLog).to!string;
    const path = f.logs.info(id.to!uint).path;
    const failed = f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(120); throw new Error("no");`));
    assert(failed.isError && f.zonesOf.of(path).isNull, failed.text);
    const refused = f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(120); investigation.f = () => 1; return 1;`));
    assert(refused.text.canFind("Fields not saved") && f.zonesOf.of(path).isNull, "nor of fields not saved: " ~ refused.text);
    f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(120); return 1;`));
    f.investigations.create("other", "another question", Caller.init);
    const other = f.call(Fixture.programIn("other", `return openLogById(` ~ id ~ `).timeZone();`));
    assert(valueLine(other) == "null (no value)", other.text);
    assert(valueLine(f.call(Fixture.program(`return openLogById(` ~ id ~ `).timeZone();`))) == "120");
    const letGo = f.call(Fixture.program(`openLogById(` ~ id ~ `).setTimeZone(null); return openLogById(` ~ id ~ `).timeZone();`));
    assert(letGo.text.startsWith("null (no value)") && f.zonesOf.of(path).isNull, "null in the run over the zone of the investigation: "
        ~ letGo.text);
}

@("run_script: a set answers its intervals, and the records it was computed over, apart; a set within an object its intervals too")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make("set_intervals");
    scope (exit)
        f.close();
    const id = f.openText(10);
    enum apart = `records().where(text(re("line [013] ")))`;
    const set = f.call(Fixture.program(`return openLogById(` ~ id ~ `).` ~ apart ~ `;`));
    assert(!set.isError && set.structured["count"].integer == 3, set.text);
    assert("intervals" in set.structured && set.structured["intervals"] == parseJSON(`[[0, 2], [3, 4]]`)
        && "intervalsMore" !in set.structured, set.structured.toString);
    const range = set.structured["ranges"][0];
    assert(range["logId"].integer.to!string == id && range["from"].integer == 0 && range["to"].integer == 10,
        set.structured.toString);

    const within = f.call(Fixture.program(`return {found: openLogById(` ~ id ~ `).` ~ apart ~ `};`));
    const found = within.structured["parts"]["found"];
    assert("intervals" in found && found["intervals"] == parseJSON(`[[0, 2], [3, 4]]`) && "ranges" !in found,
        found.toString);
}

@("run_script: the data of an answer of every kind are as its output schema says")
unittest
{
    import mcp.tool_testing : schemaProblems;
    import std.algorithm.iteration : filter;
    import std.array : array, join;

    auto f = Fixture.make("answers_schema");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), f.settings, f.investigations, null, TaskSettings.init);
    const text = `const log = openLogById(` ~ f.openText(300) ~ `);`;
    const can = `const log = openLogById(` ~ f.open("a.log", cast(const(ubyte)[])("(1700000000.000000) can0 123#AA\n"
        ~ "(1700000002.500000) can0 123#BB\n(1700000003.000000) can0 123#BB\n")).to!string ~ `);`;
    bool[string] seen;
    // The answer of `script`, whose data are to have `keys` too
    void check(string script, string[] keys...)
    {
        const answer = f.call(Fixture.program(script));
        const problems = schemaProblems(tool.outputSchema, answer.structured);
        assert(!problems.length, script ~ "\n" ~ problems.join("\n"));
        foreach (key; keys)
            assert(key in answer.structured, key ~ " in the answer of " ~ script ~ ": " ~ answer.structured.toString);
        seen[answer.structured["kind"].str] = true;
    }

    check(text ~ `return log.records();`, "intervals", "ranges", "records", "shown", "more");
    check(text ~ `return log.records().where(text(re("line [0-9]*[02468] ")));`, "intervals", "intervalsMore");
    check(can ~ `return log.records();`, "firstTime", "lastTime");
    check(can ~ `return investigation.kept = log.records().at(0);`, "row", "number", "saved");
    check(text ~ `return log.records().groupBy(re("line ([0-9])"), 1);`, "fields", "rows");
    check(text ~ `return log.records().topMessages(1, {from: 0});`, "rows");
    check(text ~ `return log.records().slice(0, 5).select();`);
    check(`return timeWindow(1762161591123, 1762161592123).at(0).from;`, "utc", "ms");
    check(can ~ `return log.records().around(0, 1000);`, "windows");
    check(can ~ `return log.records().blocks(text(re("AA")), text(re("BB")));`, "spans", "logId");
    check(text ~ `return log.count();`, "value", "ranges");
    check(`return 0.5;`, "value");
    check(`return null;`);
    check(`return "x";`, "text");
    check(`return true;`, "flag");
    check(text ~ `return [log, log.records(), 1];`, "parts");
    check(text ~ `return {log, first: log.records().at(0)};`, "parts");
    check(text ~ `return log;`, "path", "status", "records");
    check(`return openLogById(77);`, "error");
    check(`return 1 +;`, "error");
    foreach (kind; tool.outputSchema["properties"]["kind"]["enum"].array)
        assert(kind.str in seen, "no answer checked is of kind " ~ kind.str);
}

@("run_script: the page of a longer list says how many in all, as its output schema has it")
unittest
{
    import mcp.tool_testing : schemaProblems;

    auto f = Fixture.make("page_schema");
    scope (exit)
        f.close();
    const id = f.open("a.log", cast(const(ubyte)[]) "alpha started\nbeta stopped\ngamma failed\nalpha started\n").to!string;
    const tool = runScriptTool(f.logs, f.scans, UTC(), f.settings, f.investigations, null, TaskSettings.init);
    const page = f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().topMessages(1, {from: 1});`));
    assert(!page.isError && page.structured["total"].integer == 3, page.text);
    const problems = schemaProblems(tool.outputSchema, page.structured);
    assert(!problems.length, problems.to!string);
}

@("run_script: a log returned in any of its states has the data its output schema says, as the schema of a log does")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;
    import log_core.log_format : ColumnInfo, ColumnKind, FormatInfo;
    import mcp.log_info : AttachedFrom, LogInfo;
    import mcp.log_texts : logData, logSchema;
    import mcp.tool_testing : schemaProblems;
    import utils.tr_text : trText;

    auto f = Fixture.make("log_schema");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), f.settings, f.investigations, null, TaskSettings.init);

    LogInfo loading;
    loading.id = DocumentId(3);
    loading.path = "/logs/a.dlt";
    loading.format = FormatInfo("dlt", "DLT", "DLT");
    loading.columns = [ColumnInfo("time", "Time", ColumnKind.Time)];
    loading.state = DocumentState(loadedBytes: 37_000_000, totalBytes: 100_000_000, records: 97_412);
    loading.elapsed = 12.seconds;
    auto failed = loading, stream = loading, attached = loading;
    failed.state.error = trText("the disk failed");
    stream.state.loaded = true;
    stream.state.expectsMore = true;
    stream.state.firstRecord = 1200;
    attached.state.loaded = true;
    attached.attachedFrom = AttachedFrom(DocumentId(1), 0, 4, true, 9, 9);

    void check(const LogInfo info, string key)
    {
        const data = logData(info);
        assert(key in data, key ~ " in " ~ data.toString);
        foreach (schema; [tool.outputSchema, logSchema])
        {
            const problems = schemaProblems(schema, data);
            assert(!problems.length, key ~ ": " ~ problems.to!string);
        }
    }

    check(loading, "remainingSeconds");
    check(failed, "error");
    check(stream, "live");
    check(stream, "goneBefore");
    check(attached, "attachmentOf");
}

@("run_script: its output schema has whileLoading, and log among its kinds")
unittest
{
    auto f = Fixture.make("output_schema");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), f.settings, f.investigations, null, TaskSettings.init);
    const output = tool.outputSchema["properties"];
    assert("whileLoading" in output.object);
    string[] kinds;
    foreach (kind; output["kind"]["enum"].array)
        kinds ~= kind.str;
    assert(kinds.canFind("log"), kinds.to!string);
}

@("run_script: records of one log near those of another by time, the windows answered and kept by name")
unittest
{
    auto f = Fixture.make("time_across");
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[]) "(1700000000.000000) can0 123#00\n(1700000010.000000) can0 124#01\n")
        .to!string;
    const b = f.open("b.log", cast(const(ubyte)[])("(1700000001.000000) can0 200#00\n(1700000005.000000) can0 201#00\n"
        ~ "(1700000011.500000) can0 202#00\n")).to!string;
    const near = f.call(Fixture.program(`return openLogById(` ~ b ~ `).records().within(openLogById(` ~ a ~ `).records().around(0, 2000));`));
    assert(!near.isError && near.structured["count"].integer == 2 && "unaligned" !in near.structured.object, near.text);
    const after = f.call(Fixture.program(`return openLogById(` ~ a ~ `).records().notFollowedBy(openLogById(` ~ b ~ `).records(), 1000);`));
    assert(after.structured["count"].integer == 1, after.text);
    const windows = f.call(Fixture.program(`return investigation.w = openLogById(` ~ a ~ `).records().around(0, 2000);`));
    assert(!windows.isError && windows.text.startsWith("2 windows of time")
        && windows.structured["saved"]["fields"][0].str == "w", windows.text);
    const again = f.call(Fixture.program(`return openLogById(` ~ b ~ `).records().within(investigation.w);`));
    assert(!again.isError && again.structured["count"].integer == 2, again.text);
}

@("run_script: a time within an object or an array is its ISO text, as a time of a program and of a table reads")
unittest
{
    auto f = Fixture.make("times_within");
    scope (exit)
        f.close();
    const answer = f.call(Fixture.program(
        `const t = timeWindow(1762161591123, 1762161592123).at(0).from; return {t, list: [t], same: String(t)};`));
    const parts = answer.structured["parts"];
    enum iso = "2025-11-03T09:19:51.123+00:00";
    assert(!answer.isError && parts["t"].str == iso && parts["list"][0].str == iso && parts["same"].str == iso, answer.text);
    assert(answer.text.canFind("t: " ~ iso ~ "\n"), answer.text);
}

@("run_script: a structure answered with its sets and records written out, kept and read again")
unittest
{
    auto f = Fixture.make("structure");
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[])("(1700000000.000000) can0 123#00\n(1700000010.000000) can0 124#01\n"))
        .to!string;
    const first = f.call(Fixture.program(`const all = openLogById(` ~ a ~ `).records();
        return investigation.s = {total: all.count(), list: [{first: all.at(0), set: all}], name: "x"};`));
    assert(!first.isError, first.text);
    const parts = first.structured["parts"];
    assert(first.structured["kind"].str == "object" && parts["total"].integer == 2 && parts["name"].str == "x");
    assert(parts["list"][0]["first"]["kind"].str == "record" && parts["list"][0]["set"]["count"].integer == 2);
    assert(first.text.canFind("total: 2"), first.text);
    assert(first.text.canFind("| 123 |") && first.text.canFind("| 124 |"), first.text);
    assert(first.structured["saved"]["fields"][0].str == "s", first.text);
    // Saved: the same structure, its record and its set of the engine again
    const again = f.call(Fixture.program(`const s = investigation.s;
        return [s.list[0].set.after(s.list[0].first).count(), s.name, s.total];`));
    assert(!again.isError && again.structured["parts"][0].integer == 1 && again.structured["parts"][1].str == "x", again.text);
}

@("run_script: an answer stops at its budget: the last sets show no rows, no more items are listed")
unittest
{
    auto f = Fixture.make("structure_budget");
    enum budget = 6000; // the quarter kept from the rows has room for several sets without them
    f.settings.budget = budget;
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[])("(1700000000.000000) can0 123#00\n(1700000010.000000) can0 124#01\n"))
        .to!string;
    const answer = f.call(Fixture.program(`const all = openLogById(` ~ a ~ `).records();
        return Array.from({length: 100}, () => all);`));
    assert(!answer.isError, answer.text);
    const parts = answer.structured["parts"].array;
    assert(parts[0]["shown"].integer > 0 && parts[$ - 1]["shown"].integer == 0, "past the budget: no rows: " ~ answer.text);
    assert(answer.structured["truncated"].boolean && parts.length < 20
        && answer.text.canFind("more not shown") && answer.structured["parts"].toString.length < budget + budget / 20, answer.text);
}

@("run_script: the blocks of a log answered as spans, kept by name, read again by a later program")
unittest
{
    auto f = Fixture.make("spans");
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[]) ("(1700000000.000000) can0 123#AA\n(1700000002.500000) can0 123#BB\n"
        ~ "(1700000003.000000) can0 123#BB\n")).to!string;
    const blocks = f.call(Fixture.program(`return investigation.b = openLogById(` ~ a ~ `).records().blocks(text(re("AA")), text(re("BB")));`));
    assert(!blocks.isError && blocks.text.startsWith("2 spans of log " ~ a ~ " (UTC)")
        && blocks.text.canFind("[#0, #2) | 2023-11-14T22:13:20.000+00:00 | 2500 ms | closed | 0")
        && blocks.text.canFind(`Saved in investigation "t": b`), blocks.text);
    assert(blocks.structured["kind"].str == "spans" && blocks.structured["saved"]["fields"][0].str == "b");
    const zoned = f.call(Fixture.program(`openLogById(` ~ a ~ `).setTimeZone(120); return openLogById(` ~ a
        ~ `).records().blocks(text(re("AA")), text(re("BB")));`));
    assert(!zoned.isError && zoned.text.canFind("[#0, #2) | 2023-11-14T20:13:20.000+00:00"), "by the zone given: "
        ~ zoned.text);
    f.call(Fixture.program(`openLogById(` ~ a ~ `).setTimeZone(null); return 0;`));
    const again = f.call(Fixture.program(`return investigation.b.orphans().starts();`));
    assert(!again.isError && again.structured["count"].integer == 1 && again.structured["first"].integer == 2,
        again.text);
}

@("run_script: log.attachments() lists the files sent in a log, an object each with the fields known; [] of a text log")
unittest
{
    import mcp.tool_testing : attachmentsLog;
    import std.conv : to;
    import std.json : parseJSON;

    auto f = Fixture.make("attachments");
    scope (exit)
        f.close();
    const id = f.openComplete("a.dlt", attachmentsLog()).to!string;
    const listed = f.call(Fixture.program(`return JSON.stringify(openLogById(` ~ id ~ `).attachments());`));
    assert(!listed.isError, listed.text);
    const text = valueLine(listed);
    assert(parseJSON(text) == parseJSON(`[{"id":0,"name":"logs/a.tar.lz4","date":"Mon Nov  3 10:19:51 2025","size":7,"packets":3,`
        ~ `"received":3,"inTurn":3,"state":"complete","firstRecordNumber":1,"lastRecordNumber":6,"serial":7,"kind":"LZ4 archive"},`
        ~ `{"id":1,"received":1,"inTurn":0,"state":"incomplete","firstRecordNumber":7,"lastRecordNumber":7,"serial":9},`
        ~ `{"id":2,"name":"empty","date":"today","size":0,"packets":0,"received":0,"inTurn":0,"state":"complete",`
        ~ `"firstRecordNumber":8,"lastRecordNumber":9,"serial":8},`
        ~ `{"id":3,"name":"part.bin","date":"today","size":9,"packets":3,"received":2,"inTurn":2,"state":"incomplete",`
        ~ `"firstRecordNumber":10,"lastRecordNumber":12,"serial":6}]`), text);

    const records = f.call(Fixture.program(`const log = openLogById(` ~ id ~ `), a = log.attachments()[0]; `
        ~ `return log.recordsAt([[a.firstRecordNumber, a.lastRecordNumber + 1]]).count();`));
    assert(!records.isError && valueLine(records) == "6", "its start, its packets, a record between, its end: "
        ~ records.text);

    const kept = f.call(Fixture.program(`investigation.files = openLogById(` ~ id ~ `).attachments(); return 1;`));
    assert(!kept.isError, kept.text);
    const read = f.call(Fixture.program(`return investigation.files.filter(a => a.state === "complete").map(a => a.id);`));
    assert(!read.isError && read.text.startsWith("- 0\n- 2"), "the array kept: " ~ read.text);

    const text_ = f.openText(3);
    const none = f.call(Fixture.program(`return openLogById(` ~ text_ ~ `).attachments().length;`));
    assert(!none.isError && valueLine(none) == "0", none.text);
}

@("run_script: log.openAttachment(id) opens a file that is a log as a log of the investigation, the answer names where it came from")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make("open_attachment");
    scope (exit)
        f.close();
    const id = f.open("outer.dlt", nestedLog(buildDltMessage() ~ buildDltMessage() ~ buildDltMessage())).to!string;
    const result = f.call(Fixture.program(`const inner = openLogById(` ~ id ~ `).openAttachment(0); `
        ~ `investigation.inner = inner; return inner.id();`));
    assert(!result.isError, result.text);
    const innerId = valueLine(result).to!uint;
    f.waitLoaded(innerId);
    const counted = f.call(Fixture.program(`return investigation.inner.records().count();`));
    assert(!counted.isError && valueLine(counted) == "3", counted.text);
    const opened = result.structured["opened"].array;
    assert(opened.length == 1 && opened[0]["attachmentOf"]["logId"].integer == id.to!long
        && opened[0]["attachmentOf"]["id"].integer == 0 && opened[0]["attachmentOf"]["whole"].boolean, result.text);
    assert(result.text.canFind(": attachment 0 of log " ~ id ~ ", "), result.text); // named so, not by its file

    const again = f.call(Fixture.program(`return investigation.inner.id() === openLogById(` ~ id ~ `).openAttachment(0).id();`));
    assert(!again.isError && valueLine(again) == "true", "one log of the file: " ~ again.text);
}

@("run_script: log.openAttachment refuses a file not in the log, without its start, an archive; an incomplete one is said so")
unittest
{
    import mcp.tool_testing : attachmentsLog;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make("open_attachment_refused");
    scope (exit)
        f.close();
    const id = f.openComplete("a.dlt", attachmentsLog()).to!string;
    const missing = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(9);`));
    assert(missing.isError && missing.text.canFind("log " ~ id ~ " has no attachment 9; its attachments: [0, 4)"),
        missing.text);
    const headless = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(1);`));
    assert(headless.isError && headless.text.canFind("attachment 1 of log " ~ id ~ " can't be read"), headless.text);
    const archive = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(0);`));
    assert(archive.isError && archive.text.canFind("is an archive") && archive.text.canFind("LZ4 archive"),
        archive.text);

    // Its 6 bytes of 9 came: read as plain text, the answer says how much of it there is
    const part = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(3).id();`));
    assert(!part.isError, part.text);
    assert(part.text.canFind("attachment 3 of log " ~ id ~ ", incomplete: bytes [0, 6) of 9"), part.text);
    assert(!part.structured["opened"][0]["attachmentOf"]["whole"].boolean);
}

@("run_script: the files of a log still loading: a file whose end hasn't come is sending, refused; the answer says so")
unittest
{
    import formats.dlt.format : DltFormat;
    import mcp.tool_testing : attachmentsLog;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make("attachments_loading");
    scope (exit)
        f.close();
    const id = f.openGrowing(attachmentsLog(), 13, new DltFormat()).to!string;
    const listed = f.call(Fixture.program(`return openLogById(` ~ id ~ `).attachments().map(a => a.state).join(",");`));
    // The file without its start may still get its end while the log loads
    assert(!listed.isError && valueLine(listed) == "complete,sending,complete,sending", listed.text);
    assert(listed.structured["whileLoading"].array.length == 1
        && listed.structured["whileLoading"][0].integer == id.to!long, listed.text);
    assert(notesOf(listed).canFind!(n => n.startsWith("Log " ~ id ~ ": ") && n.canFind("attachments")), listed.text);

    const sending = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(3);`));
    assert(sending.isError && sending.text.canFind("attachment 3 of log " ~ id ~ " ") && sending.text.canFind("sending")
        && sending.text.canFind("2 of 3") && sending.text.canFind("log.waitLoaded()"), sending.text);
}

@("run_script: a file sent in a log opened as a log counts in the maxOpenedByProgram logs a program opens")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : write;
    import std.json : JSONValue;
    import std.path : buildPath;
    import mcp.tools.script_logs : maxOpenedByProgram;

    auto f = Fixture.make("attachment_limit");
    scope (exit)
        f.close();
    const id = f.open("outer.dlt", nestedLog(buildDltMessage())).to!string;
    string code;
    foreach (i; 0 .. maxOpenedByProgram)
    {
        const path = buildPath(f.folder, i.to!string ~ ".log");
        write(path, "one\n");
        code ~= `openLog(` ~ JSONValue(path).toString ~ `); `;
    }
    const refused = f.call(Fixture.program(code ~ `return openLogById(` ~ id ~ `).openAttachment(0).id();`));
    assert(refused.isError && refused.structured["error"]["kind"].str == "badArgument"
        && refused.structured["error"]["where"].str == "openAttachment"
        && refused.structured["error"]["message"].str.canFind(maxOpenedByProgram.to!string ~ " logs"), refused.text);
}

@("run_script: a file sent in a log that no format reads is refused; a log sent in a log sent in a log opens")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make("attachment_nested");
    scope (exit)
        f.close();
    const innermost = buildDltMessage() ~ buildDltMessage() ~ buildDltMessage();
    const id = f.open("outer.dlt", nestedLog(nestedLog(innermost))).to!string;
    // A log opened from a file loads on: its file is listed, its records counted, once it is loaded
    string openedLoaded(string parent)
    {
        const opened = f.call(Fixture.program(`return openLogById(` ~ parent ~ `).openAttachment(0).id();`));
        assert(!opened.isError, opened.text);
        f.waitLoaded(valueLine(opened).to!uint);
        return valueLine(opened);
    }

    const inner = openedLoaded(openedLoaded(id));
    const nested = f.call(Fixture.program(`return openLogById(` ~ inner ~ `).records().count();`));
    assert(!nested.isError && valueLine(nested) == "3", nested.text);

    ubyte[] png = cast(ubyte[]) "\x89PNG\r\n\x1A\n".dup;
    png ~= new ubyte[64]; // zeros: not a text
    const pic = f.open("pic.dlt", nestedLog(png, "shot.png")).to!string;
    const refused = f.call(Fixture.program(`return openLogById(` ~ pic ~ `).openAttachment(0);`));
    assert(refused.isError && refused.text.canFind("attachment 0 of log " ~ pic ~ " (PNG image) is not a log a format "
        ~ "reads: can't open shot.png: "), refused.text);
    assert(!refused.text.canFind(f.attachments), "named by its name, not the file it was written to: " ~ refused.text);
}

@("run_script: a log sent compressed by gzip in a log opens as a log")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.conv : to;
    import utils.archive.samples : gzipped;

    auto f = Fixture.make("attachment_gz");
    scope (exit)
        f.close();
    const id = f.open("outer.dlt", nestedLog(gzipped(buildDltMessage() ~ buildDltMessage()), "trace.dlt.gz"))
        .to!string;
    const opened = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(0).id();`));
    assert(!opened.isError, opened.text);
    const inner = valueLine(opened);
    f.waitLoaded(inner.to!uint);
    const counted = f.call(Fixture.program(`return openLogById(` ~ inner ~ `).records().count();`));
    assert(!counted.isError && valueLine(counted) == "2", counted.text);
}

@("run_script: files listed while a log loads are noted so though its records were read once loaded; saved, said so")
unittest
{
    import formats.dlt.format : DltFormat;
    import mcp.tool_testing : attachmentsLog;
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.conv : to;

    auto f = Fixture.make("attachments_listed_then_read");
    scope (exit)
        f.close();
    const id = f.openGrowing(attachmentsLog(), 13, new DltFormat()).to!string;
    const program = "const log = openLogById(" ~ id ~ "), files = log.attachments(); "
        ~ "log.waitLoaded({timeoutMs: 5000}); log.count(); investigation.files = files; return files.length;";
    const result = whileWaiting(f, Fixture.program(program), () => f.endLoad(id));
    assert(!result.isError, result.text);
    assert(notesOf(result).canFind!(n => n.startsWith("Log " ~ id ~ ": ") && n.canFind("attachments")), result.text);
    // Of the fields saved, one note of the log: its files were listed, its records were read once it was loaded
    const ofSaved = notesOf(result).filter!(n => n.canFind("log " ~ id ~ " ")).array;
    assert(ofSaved.length == 1 && ofSaved[0].canFind("listed"), result.text);
}

@("run_script: a program stopped by its memory: the log it opened is told as it is now, not as it was when opened")
unittest
{
    import mcp.tool_testing : RefusingWhenCancelled;
    import std.array : replicate;
    import std.path : buildPath;
    static import std.file;

    auto f = Fixture.make("opened_stopped", new RefusingWhenCancelled);
    scope (exit)
        f.close();
    f.settings.limits.passGroups = 10;
    const path = buildPath(f.folder, "big.log");
    std.file.write(path, "a 1\na 2\na 3\n".replicate(200_000) ~ "b 4\nb 5\nb 6\nb 7\nb 8\nb 9\nb 10\nb 11\nb 12\n");
    const result = f.call(Fixture.program(`const l = openLog(` ~ JSONValue(path).toString
        ~ `); l.waitRecords(600009); return l.records().groupBy(re("(\\d+)"), 1);`));
    assert(result.isError && result.structured["error"]["kind"].str == "memory", result.text);
    assert(result.structured["opened"][0]["records"].integer == 600_009, result.text);
}

@("run_script: the text of an error is cut, and how long it was is said")
unittest
{
    auto f = Fixture.make("long_error");
    scope (exit)
        f.close();
    const result = f.call(Fixture.program(`throw new Error("ж".repeat(5000000));`));
    assert(result.isError && result.text.length < 20_000, result.text[0 .. 200]);
    assert(result.structured["error"]["message"].str.length < 10_000);
    assert(notesOf(result).canFind!(n => n.canFind("5,000,0")), result.structured["notes"].toString);
}

@("run_script: the next part of a string cut goes on where the shown one ends, in the units of JS")
unittest
{
    import std.conv : text;
    import std.utf : count;

    auto f = Fixture.make("long_string");
    scope (exit)
        f.close();
    const result = f.call(Fixture.program(`return "\ud83d\ude00".repeat(50000);`)); // two units each
    const shown = result.structured["text"].str.count - 1; // but the "…"
    assert(notesOf(result)[0].canFind(text("s.slice(", 2 * shown, ")")), notesOf(result)[0]);
}

@("run_script: the zone given to a file of a log is kept as that of a file is: opened again, it reads its time by it")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;

    auto f = Fixture.make("attached_zone");
    scope (exit)
        f.close();
    f.investigations = new Investigations(f.fields, &f.logs.release, &f.logs.releaseOne);
    f.investigations.create("t", "the tests", Caller.init);
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage())).to!string;
    const first = f.call(Fixture.program(`const l = openLogById(` ~ parent
        ~ `).openAttachment(0); l.setTimeZone(180); return l.id();`));
    assert(!first.isError, first.text);
    const path = f.logs.info(parent.to!uint).path;
    assert(first.text.canFind("the zone of attachment 0 of " ~ path), "named by its log, not a file of the server: "
        ~ first.text);
    cast(void) f.investigations.closeLog(f.investigations.idOf("t"), valueLine(first).to!uint, Caller.init);
    const again = f.call(Fixture.program(`return openLogById(` ~ parent ~ `).openAttachment(0).id();`));
    assert(again.text.canFind("UTC+03:00"), again.text);
}
