//! The journal of the calls of a session (docs/stories/mcp.md, «Этап 10»): the last calls of
//! tools, each with a short text of its arguments, when it started, how long it took and how
//! it ended; the oldest go once it is full. What the user reads to see how the model came to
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

//! A call of a tool
struct CallEntry
{
    uint id; /// from 1, in the order the calls started
    string tool;
    string arguments; /// short: argumentsText
    SysTime started;
    Duration took; /// once it ended
    CallState state;
    string error; /// the first line of the error, short; empty unless failed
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

    //! @brief A call of `tool` with `arguments` (argumentsText) of the request `key` started
    //! at `time`
    void started(string key, string tool, string arguments, SysTime time)
    {
        auto entry = CallEntry(++_lastId, tool, arguments, time);
        if (_entries.length < capacity)
            _entries ~= entry;
        else
        {
            if (auto key_ = keyOf(_entries[_start].id))
                _running.remove(key_);
            _entries[_start] = entry;
            _start = (_start + 1) % capacity;
        }
        _running[key] = entry.id;
    }

    //! @brief The call of the request `key` ended at `time` as `state` (`error`: why it
    //! failed); nothing if no such call runs
    void ended(string key, CallState state, string error, SysTime time)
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
                break;
            }
        _running.remove(key);
    }

    //! @brief Every call still running ends cancelled at `time`: the session ended
    void endAll(SysTime time)
    {
        foreach (key; _running.keys)
            ended(key, CallState.cancelled, null, time);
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
    journal.started("1", "run_script", `task="a"`, t);
    journal.started("2", "run_script", `task="q", script="return 1;"`, t);
    journal.started("3", "list_tasks", null, t);
    journal.ended("1", CallState.done, null, t + 30.msecs);
    journal.ended("2", CallState.failed, "no log with id 1\nmore", t + 5.msecs);
    journal.ended("9", CallState.done, null, t); // no such call
    auto e = journal.entries;
    assert(e.length == 3 && e[0].id == 1 && e[0].tool == "run_script" && e[0].state == CallState.done);
    assert(e[0].took == 30.msecs && e[0].error.length == 0);
    assert(e[1].state == CallState.failed && e[1].error == "no log with id 1 …");
    assert(e[2].state == CallState.running);
    journal.endAll(t + 1.msecs);
    assert(journal.entries[2].state == CallState.cancelled);
    journal.ended("3", CallState.done, null, t); // ended already
    assert(journal.entries[2].state == CallState.cancelled);
}

@("CallJournal: the oldest calls go once it is full, the order stays")
unittest
{
    import std.conv : to;
    import std.datetime.systime : Clock;

    CallJournal journal;
    const t = Clock.currTime;
    foreach (i; 0 .. CallJournal.capacity + 5)
        journal.started(i.to!string, "list_tasks", null, t);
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
