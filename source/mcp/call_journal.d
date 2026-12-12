//! The journal of the calls of a session (docs/stories/mcp.md, «Этап 10»): the last calls of
//! tools, each with a short text of its arguments, the task of run_script it is of (apart from
//! the text: the window groups the calls of a task, docs/stories/scripts.md), when it started, how
//! long it took and how it ended; the oldest go once it is full. What the user reads to see how the model came to
//! what it found. Plain data, not thread-safe: SessionStatus keeps it under its leaf lock.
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

//! What a call of a tool does to the task of run_script it names, once its tool ran without an error (Tool.taskStep)
enum TaskStep : ubyte
{
    none,
    opens, /// it made the task (create_task)
    closes, /// it closed the task (close_task)
}

//! A call of a tool
struct CallEntry
{
    uint id; /// from 1, in the order the calls started
    string tool;
    string task; /// the name of the task of run_script it is of (Tool.taskArgument); empty: of none
    string arguments; /// short: argumentsText, without the task
    SysTime started;
    Duration took; /// once it ended
    CallState state;
    string error; /// the first line of the error, short; empty unless failed
    TaskStep taskStep; /// what it did to its task: once its tool ran without an error, answered (done) or not
                       /// (cancelled, no error); none before and otherwise
}

//! The last calls of a session, the oldest first
struct CallJournal
{
    //! The most calls kept
    enum size_t capacity = 200;

    private CallEntry[] _entries; // a ring once full: the oldest at _start
    private size_t _start;
    private uint _lastId;
    private uint[string] _running; // ids by the key of their request
    private TaskStep[uint] _steps; // of the calls running, by their ids: what each does to its task once done

    //! @brief A call of `tool` with `arguments` (its task apart: callArguments) of the request `key` started at
    //! `time`; `step`, what it does to its task if answered without an error (Tool.taskStep)
    void started(string key, string tool, in CallArguments arguments, TaskStep step, SysTime time)
    {
        auto entry = CallEntry(++_lastId, tool, arguments.task, arguments.text, time);
        if (_entries.length < capacity)
            _entries ~= entry;
        else
        {
            _steps.remove(_entries[_start].id);
            if (auto key_ = keyOf(_entries[_start].id))
                _running.remove(key_);
            _entries[_start] = entry;
            _start = (_start + 1) % capacity;
        }
        _running[key] = entry.id;
        if (step != TaskStep.none)
            _steps[entry.id] = step;
    }

    //! @brief The call of the request `key` ended at `time` as `state` (`error`: why its tool
    //! failed, also of one cancelled: McpSession tells it); nothing if no such call runs
    void ended(string key, CallState state, string error, SysTime time)
    {
        endedAs(key, state, error, time, true);
    }

    //! @brief Every call still running ends cancelled at `time`: the session ended. Whether their tools ran is not
    //! known: none did its step
    void endAll(SysTime time)
    {
        foreach (key; _running.keys)
            endedAs(key, CallState.cancelled, null, time, false);
    }

    // ended; `toldByTool`: its tool ended (else the session did), so a cancelled one without an error ran
    private void endedAs(string key, CallState state, string error, SysTime time, bool toldByTool)
    {
        const id = key in _running;
        if (id is null)
            return;
        foreach (ref e; _entries)
            if (e.id == *id)
            {
                e.state = state;
                e.took = time - e.started;
                e.error = state == CallState.failed ? shortLine(error, 200) : null;
                // A cancelled call was not answered, but its tool ran (McpSession runs it to its end)
                const ran = state == CallState.done || (toldByTool && state == CallState.cancelled && !error.length);
                if (ran)
                    if (const step = *id in _steps)
                        e.taskStep = *step;
                break;
            }
        _steps.remove(*id);
        _running.remove(key);
    }

    //! @returns the calls kept, the oldest first
    CallEntry[] entries() const
    {
        CallEntry[] all;
        all.reserve(_entries.length);
        foreach (i; 0 .. _entries.length)
            all ~= _entries[(_start + i) % _entries.length];
        return all;
    }

    private string keyOf(uint id) const
    {
        foreach (key, value; _running)
            if (value == id)
                return key;
        return null;
    }
}

//! The arguments of a call as the journal keeps them: the task they name apart from the text of the rest
struct CallArguments
{
    string task; //!< the value of the argument that names the task, if a string; else empty
    string text; //!< argumentsText of the others
}

//! @returns `arguments` split: the task named by the argument `taskArgument` (Tool.taskArgument; empty: none) and
//!   the text of the others
CallArguments callArguments(const JSONValue arguments, string taskArgument)
{
    import std.json : JSONType;

    if (!taskArgument.length || arguments.type != JSONType.object)
        return CallArguments(null, argumentsText(arguments));
    const named = taskArgument in arguments.object;
    if (named is null || named.type != JSONType.string)
        return CallArguments(null, argumentsText(arguments));
    JSONValue rest = JSONValue(string[string].init);
    foreach (name, value; arguments.object)
        if (name != taskArgument)
            rest[name] = value;
    return CallArguments(named.str, argumentsText(rest));
}

//! @returns the arguments of a call as a short line for people: `log=3, regex="err|fail",
//!   limit=50`; a long value is cut with "…" (a path keeps its end: the name of the file), the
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
    return name == "log" ? 0 : name == "path" ? 1 : 2;
}

private string valueText(string name, const JSONValue value)
{
    import std.algorithm.searching : endsWith;
    import std.json : JSONType;

    switch (value.type)
    {
    case JSONType.string:
        return `"` ~ (name.endsWith("path") ? pathEnd(value.str, 60) : shortLine(value.str, 60)) ~ `"`;
    case JSONType.object:
    case JSONType.array:
        return shortLine(value.toString, 60);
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

@("CallJournal: a call started, ended as done, failed or cancelled; how long it took")
unittest
{
    import core.time : msecs;
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "run_script", CallArguments("a"), TaskStep.none, t);
    journal.started("2", "run_script", CallArguments("q", `script="return 1;"`), TaskStep.none, t);
    journal.started("3", "list_tasks", CallArguments.init, TaskStep.none, t);
    journal.ended("1", CallState.done, null, t + 30.msecs);
    journal.ended("2", CallState.failed, "no log with id 1\nmore", t + 5.msecs);
    journal.ended("9", CallState.done, null, t); // no such call
    auto e = journal.entries;
    assert(e.length == 3 && e[0].id == 1 && e[0].tool == "run_script" && e[0].state == CallState.done);
    assert(e[0].task == "a" && e[1].task == "q" && e[1].arguments == `script="return 1;"` && e[2].task.length == 0,
        "the task apart from the arguments");
    assert(e[0].took == 30.msecs && e[0].error.length == 0);
    assert(e[1].state == CallState.failed && e[1].error == "no log with id 1 …");
    assert(e[2].state == CallState.running);
    journal.endAll(t + 1.msecs);
    assert(journal.entries[2].state == CallState.cancelled);
    journal.ended("3", CallState.done, null, t); // ended already
    assert(journal.entries[2].state == CallState.cancelled);
}

@("CallJournal: what a call does to its task is told once it ended done, not while it runs nor if it failed")
unittest
{
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "create_task", CallArguments("a"), TaskStep.opens, t);
    journal.started("2", "create_task", CallArguments("a"), TaskStep.opens, t);
    journal.started("3", "close_task", CallArguments("a"), TaskStep.closes, t);
    assert(journal.entries[0].taskStep == TaskStep.none, "not while it runs");
    journal.ended("1", CallState.done, null, t);
    journal.ended("2", CallState.failed, "the name is taken", t);
    journal.ended("3", CallState.done, null, t);
    const e = journal.entries;
    assert(e[0].taskStep == TaskStep.opens && e[1].taskStep == TaskStep.none && e[2].taskStep == TaskStep.closes);
}

@("CallJournal: a call cancelled whose tool ran without an error did its step; one ended by endAll did none")
unittest
{
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    journal.started("1", "create_task", CallArguments("a"), TaskStep.opens, t);
    journal.started("2", "create_task", CallArguments("b"), TaskStep.opens, t);
    journal.started("3", "close_task", CallArguments("a"), TaskStep.closes, t);
    journal.ended("1", CallState.cancelled, null, t); // the answer not sent: the task was made
    journal.ended("2", CallState.cancelled, "the name is taken", t);
    journal.endAll(t); // the session ended: whether its tool ran is not known
    const e = journal.entries;
    assert(e[0].taskStep == TaskStep.opens && e[1].taskStep == TaskStep.none && e[2].taskStep == TaskStep.none,
        "the step of a tool that ran without an error, answered or not");
}

@("CallJournal: the oldest calls go once it is full, the order stays")
unittest
{
    import std.conv : to;
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    foreach (i; 0 .. CallJournal.capacity + 5)
        journal.started(i.to!string, "list_tasks", CallArguments.init, TaskStep.none, t);
    const e = journal.entries;
    assert(e.length == CallJournal.capacity);
    assert(e[0].id == 6 && e[$ - 1].id == CallJournal.capacity + 5, "the oldest went");
    journal.ended("0", CallState.done, null, t); // gone with its entry
    journal.ended((CallJournal.capacity + 4).to!string, CallState.done, null, t);
    assert(journal.entries[$ - 1].state == CallState.done);
}

@("argumentsText: the names of a log first, values short, the line cut")
unittest
{
    import std.array : replicate;
    import std.json : parseJSON;

    assert(argumentsText(parseJSON(`{"regex": "err|fail", "log": 3, "limit": 50}`))
        == `log=3, limit=50, regex="err|fail"`);
    assert(argumentsText(parseJSON(`{"path": "/logs/a.dlt"}`)) == `path="/logs/a.dlt"`);
    const deep = "/" ~ "папка/".replicate(20) ~ "a.dlt";
    assert(argumentsText(parseJSON(`{"path": "` ~ deep ~ `"}`)) == `path="…` ~ "/папка".replicate(9) ~ `/a.dlt"`,
        "a path keeps its end: " ~ argumentsText(parseJSON(`{"path": "` ~ deep ~ `"}`)));
    assert(argumentsText(parseJSON(`{"filters": [{"column": "apid", "equals": "MAIN"}]}`))
        == `filters=[{"column":"apid","equals":"MAIN"}]`);
    assert(argumentsText(parseJSON(`{}`)) == "");
    const long_ = argumentsText(parseJSON(`{"comment": "` ~ "я".replicate(100) ~ `"}`));
    assert(long_ == `comment="` ~ "я".replicate(60) ~ `…"`, long_);
    assert(argumentsText(parseJSON(`{"comment": "two\nlines"}`)) == `comment="two …"`);
    const all = argumentsText(parseJSON(`{"a": "` ~ "x".replicate(59) ~ `", "b": "` ~ "y".replicate(59)
        ~ `", "c": "` ~ "z".replicate(59) ~ `"}`), 100);
    assert(all.length == 100 + "…".length && all[$ - 3 .. $] == "…");
}

@("callArguments: the task named apart, the text of the others; no task argument, or not a string: none")
unittest
{
    import std.json : parseJSON;

    const run = callArguments(parseJSON(`{"task": "boot", "script": "return 1;"}`), "task");
    assert(run.task == "boot" && run.text == `script="return 1;"`, run.text);
    const made = callArguments(parseJSON(`{"name": "boot", "goal": "why"}`), "name");
    assert(made.task == "boot" && made.text == `goal="why"`, made.text);
    const none = callArguments(parseJSON(`{"task": "boot"}`), null);
    assert(none.task.length == 0 && none.text == `task="boot"`, "a tool of no task keeps it in the text");
    const odd = callArguments(parseJSON(`{"task": 3}`), "task");
    assert(odd.task.length == 0 && odd.text == "task=3", "not a name: kept in the text");
}
