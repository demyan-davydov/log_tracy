//! The journal of the calls of a server (docs/stories/mcp.md, «Этап 10»; docs/stories/mcp-stateless.md, 5d): the last
//! calls of tools, each with the client that called, a short text of its arguments, the investigation it is of (apart
//! from the text: the window shows the calls of an investigation, docs/stories/scripts.md), when it started, how
//! long it took and how it ended (the error of a failed one up to maxError), the code it ran (of run_script: up to
//! maxCode, cut past it), where its script failed (ErrorPlace) if a failed call tells, and of a call that
//! became a task of MCP whether its result waits for the client, till when, or was fetched; the oldest go a batch at
//! a time once it is full (CallJournal.capacity). What the user reads to see how the model came to what it found.
//! Plain data, not thread-safe: WorkJournal keeps it under its leaf lock.
module mcp.call_journal;

import core.time : Duration;
import std.datetime.systime : SysTime;
import std.json : JSONValue;

//! How a call ended
enum CallState : ubyte
{
    running,
    done, /// answered
    failed, /// answered with an error: `CallEntry.error` says what
    cancelled, /// by the client or the end of the session: not answered
}

//! What a call of a tool does to the investigation of run_script it names, once its tool ran without an error
//! (Tool.investigationStep)
enum InvestigationStep : ubyte
{
    none,
    opens, /// it made the investigation (create_investigation)
    closes, /// it closed the investigation (close_investigation)
    concludes, /// it set its result (set_investigation_result): taken of one closed too
}

//! What became of the task of MCP a call became (CallEntry.task)
enum CallTask : ubyte
{
    none, /// it never became one, or its task ended cancelled: no result is kept
    running, /// a task, its call runs
    waiting, /// its call ended, the result is kept for the client till CallEntry.keptUntil
    fetched, /// the client fetched the result (tasks/get)
    dropped, /// the result was let go before the client fetched it: evicted (McpTasks), or its session ended
}

//! Where in its program a script failed (CallEntry.errorPlace), as the answer of run_script tells it
//! (script_answer.errorPlaceOf)
struct ErrorPlace
{
    int line; /// from 1; 0: none
    int column; /// in characters of the line, from 1; 0: none, or the error tells only the line
}

//! A call of a tool
struct CallEntry
{
    uint id; /// from 1, in the order the calls started
    string tool;
    string client; /// the client that called, as clientText names it; empty: one without a name
    string investigation; /// the name of the investigation of run_script it is of (Tool.investigationArgument); empty: of none
    string arguments; /// short: argumentsText, without the investigation and the code
    SysTime started;
    Duration took; /// once it ended
    CallState state;
    string error; /// the error, its lines kept: up to maxError (4 KB), cut past it with "…" on a line of its own; empty
                  /// unless failed
    InvestigationStep investigationStep; /// what it did to its investigation: once its tool ran without an error, answered (done) or not
                       /// (cancelled, no error); none before and otherwise
    ErrorPlace errorPlace; /// where its script failed, if its error tells: only for a failed call
    string code; /// the code it ran (Tool.codeArgument), its lines kept: up to maxCode (16 KB), cut past it with
                 /// "…" on a line of its own; empty: none
    CallTask task;
    SysTime keptUntil; /// for CallTask.waiting: when the result of its task expires
}

//! The last calls of a server, the oldest first
struct CallJournal
{
    //! The most calls kept: a call past them takes the oldest off at once, down to `kept` with it. A batch, not one a
    //! call: the window lays out the code under a call taken off the top anew, while one added at the end costs
    //! little. Of every client of the server, so more than a session needed (trial values)
    enum size_t capacity = 1000;
    enum size_t kept = 800; /// ditto

    private CallEntry[] _entries; // the oldest first
    private uint _lastId;
    private uint[string] _running; // ids by the key of their call
    private InvestigationStep[uint] _steps; // of the calls running, by their ids: what each does to its investigation once done
    private uint[string] _tasks; // ids of the calls that became tasks, by their keys, till their results are fetched
    private Duration _taskKeep; // how long the result of a task is kept once its call ended (TaskSettings.keep)

    //! @param taskKeep - how long the result of a task is kept once its call ended (TaskSettings.keep)
    this(Duration taskKeep) pure nothrow @nogc @safe
    {
        _taskKeep = taskKeep;
    }

    //! @brief A call of `tool` by `client` (clientText; empty: none named) with `arguments` (its investigation apart:
    //!   callArguments) started at `time`, `key` its own (RunningCalls: one call each in the process); `step`, what it
    //!   does to its investigation if answered without an error (Tool.investigationStep)
    void started(string key, string tool, string client, in CallArguments arguments, InvestigationStep step,
        SysTime time)
    {
        auto entry = CallEntry(++_lastId, tool, client, arguments.investigation, arguments.text, time);
        entry.code = arguments.code;
        if (_entries.length == capacity)
            dropOldest(capacity + 1 - kept);
        _entries ~= entry;
        _running[key] = entry.id;
        if (step != InvestigationStep.none)
            _steps[entry.id] = step;
    }

    //! @brief The call `key` ended at `time` as `state` (`error`: why its tool failed, also of one cancelled:
    //! McpSession tells it; `place`: where its script failed, kept for a failed call only); nothing if no such call runs. The result of its task, if it became one and was not
    //! cancelled, waits for the client from then
    void ended(string key, CallState state, string error, SysTime time, ErrorPlace place = ErrorPlace.init)
    {
        const id = key in _running;
        if (id is null)
            return;
        if (auto e = entry(*id))
        {
            e.state = state;
            e.took = time - e.started;
            e.error = state == CallState.failed ? (error.length > maxError ? cutText(error, maxError) : error) : null;
            e.errorPlace = state == CallState.failed ? place : ErrorPlace.init;
            // A cancelled call was not answered, but its tool ran (McpSession runs it to its end)
            const ran = state == CallState.done || (state == CallState.cancelled && !error.length);
            if (ran)
                if (const step = *id in _steps)
                    e.investigationStep = *step;
            if (e.task == CallTask.running)
            {
                e.task = state == CallState.cancelled ? CallTask.none : CallTask.waiting;
                e.keptUntil = time + _taskKeep;
                if (e.task == CallTask.none)
                    _tasks.remove(key);
            }
        }
        _steps.remove(*id);
        _running.remove(key);
    }

    //! @brief The call `key`, running, became a task of MCP; nothing if no such call runs
    void becameTask(string key)
    {
        const id = key in _running;
        if (id is null)
            return;
        if (auto e = entry(*id))
        {
            e.task = CallTask.running;
            _tasks[key] = *id;
        }
    }

    //! @brief The client fetched the result of the task of the call `key`; nothing if no such task waits
    void taskFetched(string key)
    {
        const id = key in _tasks;
        if (id is null)
            return;
        if (auto e = entry(*id))
            if (e.task == CallTask.waiting)
            {
                e.task = CallTask.fetched;
                _tasks.remove(key);
            }
    }

    //! @brief The result of the task of the call `key` was let go before the client fetched it (McpTasks evicted it,
    //! or its session ended); nothing if no such task waits
    void taskDropped(string key)
    {
        const id = key in _tasks;
        if (id is null)
            return;
        if (auto e = entry(*id))
            if (e.task == CallTask.waiting)
                e.task = CallTask.dropped;
        _tasks.remove(key);
    }

    // The entry of the call `id`, null if gone
    private CallEntry* entry(uint id) return
    {
        foreach (ref e; _entries)
            if (e.id == id)
                return &e;
        return null;
    }

    //! @returns the calls kept, the oldest first
    CallEntry[] entries() const
    {
        return _entries.dup;
    }

    // Takes the `count` oldest calls off; those of them running are forgotten: their ends change nothing
    private void dropOldest(size_t count)
    {
        const last = _entries[count - 1].id; // ids grow with the order
        foreach (e; _entries[0 .. count])
            _steps.remove(e.id);
        foreach (key; _running.keys)
            if (_running[key] <= last)
                _running.remove(key);
        foreach (key; _tasks.keys)
            if (_tasks[key] <= last)
                _tasks.remove(key);
        _entries = _entries[count .. $].dup; // a copy: the slice would keep the calls gone in its memory
    }
}

//! The most bytes of the code of a call the journal keeps (CallArguments.code): the rest is cut, so that a call
//! refused for its size (run_script's maxScriptBytes) or many long ones don't make the journal heavy to keep and show
enum size_t maxCode = 16 << 10;

//! The most bytes of the error of a failed call the journal keeps (CallEntry.error), shown whole under its row: an error
//! of a program is a few lines, the rest is cut
enum size_t maxError = 4 << 10;

//! The arguments of a call as the journal keeps them: the investigation they name and the code they run apart from the
//! text of the rest
struct CallArguments
{
    string investigation; //!< the value of the argument that names the investigation, if a string; else empty
    string text; //!< argumentsText of the others
    string code; //!< the value of the argument that is code, if a string, up to maxCode (cut past it); else empty
}

//! @returns `arguments` split: the investigation named by the argument `investigationArgument`
//!   (Tool.investigationArgument; empty: none), the code of the argument `codeArgument` (Tool.codeArgument; empty:
//!   none; up to maxCode, 16 KB, cut past it with "…") and the text of the others. An
//!   argument of either that is not a string stays in the text
CallArguments callArguments(const JSONValue arguments, string investigationArgument, string codeArgument = null)
{
    import std.json : JSONType;

    if (arguments.type != JSONType.object)
        return CallArguments(null, argumentsText(arguments));
    // The value of the argument `name` if it is a string (then not in the text); else null
    string apart(string name)
    {
        if (!name.length)
            return null;
        const value = name in arguments.object;
        return value !is null && value.type == JSONType.string ? value.str : null;
    }

    const investigation = apart(investigationArgument);
    const code = apart(codeArgument);
    JSONValue rest = JSONValue(string[string].init);
    foreach (name, value; arguments.object)
        if (!(investigation !is null && name == investigationArgument) && !(code !is null && name == codeArgument))
            rest[name] = value;
    return CallArguments(investigation, argumentsText(rest), code.length > maxCode ? cutText(code, maxCode) : code);
}

// `text` (longer than `max`) cut to `max` bytes, not inside a character of UTF-8, then "…" on a line of its own (as
// argumentsText cuts)
private string cutText(string text, size_t max)
{
    size_t end = max;
    while (end > 0 && (text[end] & 0xC0) == 0x80) // a byte inside a character: cut before it
        --end;
    return text[0 .. end] ~ "\n…";
}

//! @returns the arguments of a call as a short line for people: `logId=1, comment="reset here",
//!   records="[120, 125)"`; a long value is cut with "…" (a path keeps its end: the name of the file), the
//!   whole line too at `max` characters
string argumentsText(const JSONValue arguments, size_t max = 160)
{
    import std.json : JSONType;

    if (arguments.type != JSONType.object)
        return null;
    string text;
    foreach (name; sortedKeys(arguments))
    {
        if (text.length)
            text ~= ", ";
        text ~= name ~ "=" ~ valueText(name, arguments[name]);
    }
    return shortLine(text, max);
}

// The names of an object in a stable order: those of a log first, as a call names them
private string[] sortedKeys(const JSONValue object)
{
    import std.algorithm.sorting : sort;

    auto keys = object.object.keys;
    keys.sort!((a, b) => rank(a) != rank(b) ? rank(a) < rank(b) : a < b);
    return keys;
}

private int rank(string name)
{
    return name == "logId" ? 0 : name == "path" ? 1 : 2;
}

// The most characters of one argument's value on the line: a long one would hide the others
private enum size_t maxValueLength = 60;

private string valueText(string name, const JSONValue value)
{
    import std.algorithm.searching : endsWith;
    import std.json : JSONType;

    switch (value.type)
    {
    case JSONType.string:
        return `"` ~ (name.endsWith("path") ? pathEnd(value.str, maxValueLength) : shortLine(value.str, maxValueLength)) ~ `"`;
    case JSONType.object:
    case JSONType.array:
        return shortLine(value.toString, maxValueLength);
    default:
        return value.toString;
    }
}

// The last `max` characters of `path`, after "…" if it is longer
private string pathEnd(string path, size_t max)
{
    size_t characters;
    foreach_reverse (i, dchar c; path)
        if (++characters > max)
        {
            import std.utf : stride;

            return "…" ~ path[i + stride(path, i) .. $];
        }
    return path;
}

// The first line of `text`, cut at `max` characters with "…"
private string shortLine(string text, size_t max)
{
    import std.string : indexOf, stripRight;

    const newline = text.indexOf('\n');
    const line = newline < 0 ? text : text[0 .. newline].stripRight ~ " …";
    size_t characters;
    foreach (i, dchar c; line)
        if (++characters > max)
            return line[0 .. i] ~ "…";
    return line;
}

@("CallJournal: an error longer than maxError is kept cut, within a character, with \"…\" on a line of its own")
unittest
{
    import std.algorithm.searching : endsWith, startsWith;
    import std.array : replicate;
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.ended("1", CallState.failed, "x" ~ "ж".replicate(maxError), t);
    const error = journal.entries[0].error;
    assert(error.length < maxError + 10 && error.startsWith("xжж") && error.endsWith("ж\n…"), error[$ - 10 .. $]);
}

@("CallJournal: the place of the error of a failed call; none for a call that did not fail")
unittest
{
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.started("2", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.ended("1", CallState.failed, "Error at line 3, column 5: x", t, ErrorPlace(3, 5));
    journal.ended("2", CallState.cancelled, "stopped", t, ErrorPlace(3, 5));
    const e = journal.entries;
    assert(e[0].errorPlace == ErrorPlace(3, 5));
    assert(e[1].errorPlace == ErrorPlace.init, "only a failed call has one");
}

@("CallJournal: a call started, ended as done, failed or cancelled; how long it took")
unittest
{
    import core.time : msecs;
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.started("2", "run_script", null, CallArguments("q", `script="return 1;"`), InvestigationStep.none, t);
    journal.started("3", "list_investigations", null, CallArguments.init, InvestigationStep.none, t);
    journal.ended("1", CallState.done, null, t + 30.msecs);
    journal.ended("2", CallState.failed, "no log with id 1\nmore", t + 5.msecs);
    journal.ended("9", CallState.done, null, t); // no such call
    auto e = journal.entries;
    assert(e.length == 3 && e[0].id == 1 && e[0].tool == "run_script" && e[0].state == CallState.done);
    assert(e[0].investigation == "a" && e[1].investigation == "q" && e[1].arguments == `script="return 1;"` && e[2].investigation.length == 0,
        "the investigation apart from the arguments");
    assert(e[0].took == 30.msecs && e[0].error.length == 0);
    assert(e[1].state == CallState.failed && e[1].error == "no log with id 1\nmore", "the whole error, its lines kept");
    assert(e[2].state == CallState.running);
    journal.ended("3", CallState.cancelled, null, t + 1.msecs);
    journal.ended("3", CallState.done, null, t); // ended already
    assert(journal.entries[2].state == CallState.cancelled);
}

@("CallJournal: the client of each call; a call that became a task waits for its client till the keep ends, then is fetched")
unittest
{
    import core.time : minutes, msecs;
    import std.datetime.systime : Clock;

    auto journal = CallJournal(10.minutes);
    const t = Clock.currTime;
    journal.started("1", "run_script", "claude-code 2.1", CallArguments("a"), InvestigationStep.none, t);
    journal.started("2", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.started("3", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.becameTask("1");
    journal.becameTask("3");
    assert(journal.entries[0].client == "claude-code 2.1" && journal.entries[1].client == "");
    assert(journal.entries[0].task == CallTask.running && journal.entries[1].task == CallTask.none);
    journal.taskFetched("1"); // running: nothing to fetch yet
    journal.ended("1", CallState.done, null, t + 5.msecs);
    journal.ended("3", CallState.cancelled, null, t + 5.msecs);
    auto e = journal.entries;
    assert(e[0].task == CallTask.waiting && e[0].keptUntil == t + 5.msecs + 10.minutes, "kept from its end");
    assert(e[2].task == CallTask.none, "a task cancelled keeps no result");
    journal.taskFetched("1");
    journal.taskFetched("1");
    assert(journal.entries[0].task == CallTask.fetched);
}

@("CallJournal: the result of a task let go before the client fetched it is dropped; one fetched stays fetched")
unittest
{
    import core.time : minutes, msecs;
    import std.datetime.systime : Clock;

    auto journal = CallJournal(10.minutes);
    const t = Clock.currTime;
    journal.started("1", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.started("2", "run_script", null, CallArguments("a"), InvestigationStep.none, t);
    journal.becameTask("1");
    journal.becameTask("2");
    journal.ended("1", CallState.done, null, t + 5.msecs);
    journal.ended("2", CallState.done, null, t + 5.msecs);
    journal.taskFetched("2");
    journal.taskDropped("1");
    journal.taskDropped("2");
    assert(journal.entries[0].task == CallTask.dropped && journal.entries[1].task == CallTask.fetched);
    journal.taskFetched("1"); // gone: its key tells of no result any more
    assert(journal.entries[0].task == CallTask.dropped);
    assert(journal._tasks.length == 0, "no key kept of a task settled");
}

@("CallJournal: what a call does to its investigation is told once it ended done, not while it runs nor if it failed")
unittest
{
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "create_investigation", null, CallArguments("a"), InvestigationStep.opens, t);
    journal.started("2", "create_investigation", null, CallArguments("a"), InvestigationStep.opens, t);
    journal.started("3", "close_investigation", null, CallArguments("a"), InvestigationStep.closes, t);
    assert(journal.entries[0].investigationStep == InvestigationStep.none, "not while it runs");
    journal.ended("1", CallState.done, null, t);
    journal.ended("2", CallState.failed, "the name is taken", t);
    journal.ended("3", CallState.done, null, t);
    const e = journal.entries;
    assert(e[0].investigationStep == InvestigationStep.opens && e[1].investigationStep == InvestigationStep.none && e[2].investigationStep == InvestigationStep.closes);
}

@("CallJournal: a call cancelled whose tool ran without an error did its step; one whose tool failed did none")
unittest
{
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "create_investigation", null, CallArguments("a"), InvestigationStep.opens, t);
    journal.started("2", "create_investigation", null, CallArguments("b"), InvestigationStep.opens, t);
    journal.ended("1", CallState.cancelled, null, t); // the answer not sent: the investigation was made
    journal.ended("2", CallState.cancelled, "the name is taken", t);
    const e = journal.entries;
    assert(e[0].investigationStep == InvestigationStep.opens && e[1].investigationStep == InvestigationStep.none,
        "the step of a tool that ran without an error, answered or not");
}

@("CallJournal: once over capacity the oldest go at once, down to `kept`; the order stays")
unittest
{
    import std.conv : to;
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    foreach (i; 0 .. CallJournal.capacity)
    {
        journal.started(i.to!string, "create_investigation", null, CallArguments.init, InvestigationStep.opens, t);
        journal.becameTask(i.to!string);
    }
    assert(journal.entries.length == CallJournal.capacity && journal.entries[0].id == 1, "full: none gone yet");
    journal.started(CallJournal.capacity.to!string, "list_investigations", null, CallArguments.init, InvestigationStep.none, t);
    const e = journal.entries;
    assert(e.length == CallJournal.kept, "down to kept: " ~ e.length.to!string);
    const first = CallJournal.capacity + 1 - CallJournal.kept + 1;
    assert(e[0].id == first && e[$ - 1].id == CallJournal.capacity + 1, "the oldest went: " ~ e[0].id.to!string);
    assert(journal._steps.length <= e.length && journal._running.length <= e.length && journal._tasks.length <= e.length,
        "nothing kept of the calls gone, or it grows without bound");
    journal.ended("0", CallState.done, null, t); // gone with its entry
    journal.ended(CallJournal.capacity.to!string, CallState.done, null, t);
    assert(journal.entries[$ - 1].state == CallState.done && journal.entries[0].state == CallState.running);
}

@("argumentsText: the names of a log first, values short, the line cut")
unittest
{
    import std.algorithm.searching : endsWith, startsWith;
    import std.array : replicate;
    import std.json : parseJSON;
    import std.range : walkLength;
    import std.utf : validate;

    assert(argumentsText(parseJSON(`{"records": "[120, 125)", "comment": "reset here", "logId": 1}`))
        == `logId=1, comment="reset here", records="[120, 125)"`);
    assert(argumentsText(parseJSON(`{"path": "/logs/a.dlt"}`)) == `path="/logs/a.dlt"`);
    const deep = "/" ~ "папка/".replicate(20) ~ "a.dlt";
    const path = argumentsText(parseJSON(`{"path": "` ~ deep ~ `"}`));
    assert(path.startsWith(`path="…`) && path.endsWith(`/a.dlt"`), "a path keeps its end: " ~ path);
    const end = path[`path="…`.length .. $ - 1];
    validate(end); // cut between characters
    assert(deep.endsWith(end) && end.length < deep.length, path);
    assert(argumentsText(parseJSON(`{"filters": [{"column": "apid", "equals": "MAIN"}]}`))
        == `filters=[{"column":"apid","equals":"MAIN"}]`);
    assert(argumentsText(parseJSON(`{}`)) == "");
    // The value kept of a long one: its first characters, then "…"
    string kept(string value)
    {
        const text = argumentsText(parseJSON(`{"comment": "` ~ value ~ `"}`));
        assert(text.startsWith(`comment="`) && text.endsWith(`…"`), text);
        const start = text[`comment="`.length .. $ - `…"`.length];
        assert(start.length && start.walkLength <= maxValueLength && value.startsWith(start), text);
        validate(start);
        return start;
    }

    assert(kept("я".replicate(100)).walkLength == kept("x".replicate(100)).walkLength, "cut by characters, not bytes");
    assert(argumentsText(parseJSON(`{"comment": "two\nlines"}`)) == `comment="two …"`);
    const all = argumentsText(parseJSON(`{"a": "` ~ "x".replicate(59) ~ `", "b": "` ~ "y".replicate(59)
        ~ `", "c": "` ~ "z".replicate(59) ~ `"}`), 100);
    assert(all.length == 100 + "…".length && all[$ - 3 .. $] == "…");
}

@("callArguments: the investigation named apart, the text of the others; no investigation argument, or not a string: none")
unittest
{
    import std.json : parseJSON;

    const run = callArguments(parseJSON(`{"investigation": "boot", "script": "return 1;"}`), "investigation");
    assert(run.investigation == "boot" && run.text == `script="return 1;"`, run.text);
    const made = callArguments(parseJSON(`{"name": "boot", "goal": "why"}`), "name");
    assert(made.investigation == "boot" && made.text == `goal="why"`, made.text);
    const none = callArguments(parseJSON(`{"investigation": "boot"}`), null);
    assert(none.investigation.length == 0 && none.text == `investigation="boot"`, "a tool of no investigation keeps it in the text");
    const odd = callArguments(parseJSON(`{"investigation": 3}`), "investigation");
    assert(odd.investigation.length == 0 && odd.text == "investigation=3", "not a name: kept in the text");
}

@("callArguments: the code named apart with its lines; not a string: kept in the text")
unittest
{
    import std.array : replicate;
    import std.json : JSONValue;

    const script = "const a = 1;\n" ~ "x".replicate(200) ~ "\nreturn a;";
    const run = callArguments(JSONValue(["investigation": JSONValue("boot"), "script": JSONValue(script),
        "limit": JSONValue(5)]), "investigation", "script");
    assert(run.investigation == "boot" && run.code == script && run.text == "limit=5", run.text);
    const odd = callArguments(JSONValue(["script": JSONValue(3)]), null, "script");
    assert(odd.code.length == 0 && odd.text == "script=3", "not code: kept in the text");
}

@("callArguments: code longer than maxCode is kept cut, within a character, with \"…\" on a line of its own")
unittest
{
    import std.algorithm.searching : endsWith, startsWith;
    import std.array : replicate;
    import std.json : JSONValue;
    import std.utf : validate;

    const script = "x" ~ "ж".replicate(maxCode); // a character of two bytes across the cut
    const run = callArguments(JSONValue(["script": JSONValue(script)]), null, "script");
    assert(run.code.length < maxCode + 100 && run.code.startsWith("xжж") && run.code.endsWith("ж\n…"),
        run.code[$ - 20 .. $]);
    validate(run.code);
}
