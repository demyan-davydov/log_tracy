//! The tool run_script: a program of the record sets (log_script) over the logs of the session,
//! run while the call waits, under a time of its own counted from its admission to the agent scans
//! (mcp/agent_scans), its scans taking turns by portions; its logs opened, waited for and read as it
//! names them (mcp/script_logs), its answer written before they are let go (mcp/script_answer). Not a
//! job of mcp/jobs: a program answers whole or not at all (docs/stories/scripts.md, stage 2).
module mcp.run_script;

import core.time : Duration, minutes, seconds;
import log_script.script_result : ScriptResult;
import log_script.script_limits : ScriptLimits;
import mcp.agent_scans : AgentScans;
import mcp.log_zones : LogZones;
import mcp.logs : SessionLogs;
import mcp.record_text : answerBudget;
import mcp.script_values : Keeping, ScriptValues;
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

//! What the programs of one session keep between their calls
struct ScriptSession
{
    ScriptValues values; //!< kept by name (`name`, saved())
    LogZones zones; //!< given to the files of logs (log.setTimeZone)
}

//! The most bytes of a program
enum size_t maxScriptBytes = 64 << 10;

//! The most rows of a record set a call may ask for
enum size_t maxRows = 200;

//! @returns the tool run_script over the logs of `logs`, its programs taking turns with the scans
//!   of `scans`, the times of records written in `zone` (a time and a table of a program in UTC),
//!   what its programs keep between calls in `session`: the values by name, the zones of files
Tool runScriptTool(SessionLogs logs, AgentScans scans, immutable TimeZone zone, ScriptSettings settings,
    ScriptSession session, string home = null)
{
    import mcp.session : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    auto runner = new ScriptRunner(logs, scans, zone, settings, session, home);
    Tool tool = {
        name: "run_script", title: "Run a program over logs",
        description: description(settings.time, settings.limits.tableRows),
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "script": {"type": "string", "description": "The body of a function of JavaScript, ending with return"},
            "partial": {"type": "boolean", "default": false,
                "description": "Read a log still loading as far as it is loaded"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 20,
                "description": "The most records of a set to show"},
            "name": {"type": "string", "maxLength": 32,
                "description": "Keep the value the program returns under this name: later programs read it as saved(name)"}},
            "required": ["script"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "kind": {"type": "string", "enum": ["records", "record", "table", "time", "windows", "spans", "number",
                "null", "text", "boolean", "array", "object", "loading", "error"]},
            "text": {"type": "string"}, "flag": {"type": "boolean"}, "parts": {}, "truncated": {"type": "boolean"},
            "log": {"type": "integer"}, "count": {"type": "integer"}, "first": {"type": "integer"},
            "last": {"type": "integer"}, "firstTime": {"type": "string"}, "lastTime": {"type": "string"},
            "records": {"type": "array", "items": {"type": "object"}}, "shown": {"type": "integer"},
            "more": {"type": "integer"}, "value": {"type": "number"}, "loading": {"type": "boolean"},
            "record": {"type": "integer"}, "row": {"type": "object"}, "utc": {"type": "string"},
            "ms": {"type": "number"}, "fields": {"type": "array", "items": {"type": "object"}},
            "rows": {"type": "array", "items": {"type": "object"}},
            "ranges": {"type": "array", "items": {"type": "object"}}, "computedTo": {"type": "integer"},
            "partial": {"type": "boolean"}, "goneBefore": {"type": "integer"}, "renumbered": {"type": "boolean"},
            "trimmed": {"type": "array", "items": {"type": "integer"}},
            "unaligned": {"type": "array", "items": {"type": "integer"}}, "undecided": {"type": "boolean"},
            "error": {"type": "object", "properties": {"kind": {"type": "string"}, "message": {"type": "string"},
                "where": {"type": "string"}, "hint": {"type": "string"}, "line": {"type": "integer"},
                "column": {"type": "integer"}, "code": {"type": "string"}}},
            "saved": {"type": "string"},
            "opened": {"type": "array", "items": {"type": "object"}},
            "notes": {"type": "array", "items": {"type": "string"}}}}`),
        annotations: ToolAnnotations(false, false, false),
        run: (const JSONValue arguments, CallContext context) => runner.call(arguments, () => context.cancelled),
    };
    return tool;
}

// What the model is told of the tool: its calls, with the time a program has
private string description(Duration time, size_t tableRows)
{
    import std.format : format;

    return "Run a short JavaScript program over the logs open in this session and get one answer. The program "
        ~ "is the body of a function: it ends with `return` of what you need: a record set, a record, a time, a "
        ~ "table, windows of time, spans, a number, a string, true, false, null, or arrays and objects of these "
        ~ "nested as you like (a record or a set inside is shown and kept as itself). Write one program per "
        ~ "question, branch inside it and return everything you need at once ({total: s.count(), first: s.at(0), "
        ~ "top: s.topMessages(5)}); return when your judgement is needed. Calls are "
        ~ "synchronous, no await; no network or console, and no files but the logs it opens. "
        ~ format!"It runs for %s at most, sharing the threads of the scans with the searches of all agents.\n"(timeText(time))
        ~ "  logs(n)                    the log n (the id open_log and list_logs give): not a set; its records are "
        ~ "log.records(), all of them (log.records(from, to): those numbered [from, to), to excluded). Its properties: "
        ~ "number(), count() (how many records it has), growing() (more may come: a stream, a file written on "
        ~ "or not read whole), firstRecordNumber() (of a stream, those before it are gone), columns() (as "
        ~ "get_columns writes them: id, title, kind, time), timeKind() (absolute, local, localnoyear, sinceboot, "
        ~ "none), timeZone(), setTimeZone(minutes)\n"
        ~ "  openLog(\"/path/a.dlt\")      opens a log as open_log does, ~/ for the home folder: any log file of this "
        ~ "machine; it stays in the session, the answer names it with its id. A program opens 8 at most\n"
        ~ "  log.waitLoaded({timeout})  waits until a log is loaded; log.waitRecords(n, {timeout}) until it has records "
        ~ "up to #n-1 (a stream, a log loading), which is then read as far as loaded. timeout in milliseconds, 60000 "
        ~ "at most and by default. true: it did; false: the time ran out, or the log won't grow any more. "
        ~ "log.loading(): true while it loads (a stream: while what it had at first is read; growing() tells whether "
        ~ "more may come). count(), growing() and firstRecordNumber() read the log, as every value of it does: on a "
        ~ "log still loading they stop the program unless partial is passed\n"
        ~ "  set.waitFirst({timeout})   the first record of a set; while it has none, waits for one to be written "
        ~ "(a stream, a log being written), looking at what is new alone; null if the time ran out or none can come. "
        ~ "A set with records already answers at once: wait for those after a record seen, "
        ~ "errors.after(seen).waitFirst(). Not of a set cut by first, last or slice, nor of one found already "
        ~ "(snapshot(), saved() of a snapshot, a group, timeRange, within, precededBy and the like, spans.starts() and ends(), "
        ~ "timeRangeBootMs of a log whose time is since boot) or before a record\n"
        ~ "After a wait (waitFirst, waitLoaded, waitRecords) the program sees every log as it is by then: a set "
        ~ "described before counts what came since, count() may differ and positions move if the head of a stream "
        ~ "went. Numbers, records and tables you got stay as they were, and a set found already (as above) is "
        ~ "a list of those records: errors.difference(old) are the errors new since, all.difference(old) every "
        ~ "record but those. The range of an answer is of the last read of a log; if it was shorter before a wait, the "
        ~ "answer says up to where it was read then: go on from there for what you got before the wait. "
        ~ "While it waits the program holds no log: a stream may take the room of its earlier "
        ~ "records, and the answer says if some are gone\n"
        ~ "  set.log()                  the log of a set\n"
        ~ "A set is a description: no record is read until a value is asked of it (count(), at(), rank(), a time, a "
        ~ "table, the return), and then the whole chain is done at once: where(p).count() builds no list, "
        ~ "where(p).slice(0, 5) stops at the fifth record, a set used in two places is read once. Of a set you have "
        ~ "(saved, row.records of a group) and a predicate, write known.where(p): the records of known alone are "
        ~ "read, not the log\n"
        ~ "  set.where(predicate)       the records of a set a predicate matches\n"
        ~ "  set.count()                how many records a set has: a plain number\n"
        ~ "  col(\"id\")                  a column (get_columns tells the ids), with\n"
        ~ "    .eq(v, {ignoreCase}), .contains(v, {ignoreCase}), .range(min, max), .matches(re(...))\n"
        ~ "  text(re(...))              a regular expression in the text of the record\n"
        ~ "  re(\"pattern\", \"flags\")     a regular expression of the portable dialect; flags i, s, m\n"
        ~ "  p.and(q), p.or(q), p.not() predicates joined\n"
        ~ "  set.slice(offset, limit)   `limit` records of a set from the position `offset`: to page through it\n"
        ~ "  set.snapshot()             the records of a set read now, as a set of its own, a list of those records: "
        ~ "it grows no more; a set built of very many steps (a loop that grows it) has to be fixed on the way\n"
        ~ "  set.first(p, n), set.last(p, n) the first / last n (1 if left out) records of a set p matches; the "
        ~ "scan stops at them\n"
        ~ "  a.union(b), a.intersection(b), a.difference(b) the records of a or b, of both, of a and not b: sets of "
        ~ "one log (relate logs by time)\n"
        ~ "  set.after(r), set.before(r) the records of a set after / before the record r (not it): a record "
        ~ "(set.at(k)) or its number in the log\n"
        ~ "  set.records(from, to)      the records of a set numbered [from, to), to excluded: set.records(n, n + 1) the "
        ~ "record n\n"
        ~ "  set.rank(r)                the position of the record r in a set, or null if it is not in it\n"
        ~ "  set.timeRange(from, to)    the records of a set with a time from to to, UTC, [from, to): to excluded (a "
        ~ "record on the bound of two ranges in a row is in the second; the records of the time t: timeRange(t, +t + "
        ~ "0.001)); a time is one of a set (firstTimeUtc()), milliseconds since 1970 UTC or a Date, each bound as you "
        ~ "like: timeRange(new Date(\"2025-11-03T14:22:00Z\"), t + 5000). "
        ~ "Write the zone of a Date of a string (Z or +02:00): one without is read in the zone of the machine\n"
        ~ "  set.timeRangeBootMs(from, to) the same in milliseconds since boot, [from, to), of a log whose time is "
        ~ "since boot (dmesg) or that has one (the timestamp of DLT)\n"
        ~ "  saved(\"name\")             the value an earlier program kept under that name (see `name`)\n"
        ~ "  set.at(k)                  the record at the position k of a set, or null\n"
        ~ "  set.materialize([\"id\", …]) a table of the record and the values of these columns of each record "
        ~ format!"(none named: all), a set of %s records at most: slice() a bigger one\n"(tableRows)
        ~ "  table.slice(offset, limit) `limit` rows of a table from the position `offset`\n"
        ~ "  set.groupBy(key)           a table: a row a value of the key, in the order of their first records: its "
        ~ "fields (col.<id> of a column, value of a regular expression), count, records (the records of the group); "
        ~ "the records without the key a last row of none. A key: a column \"app\", columns [\"ecu\", \"app\"], or a "
        ~ "regular expression and its group, a number or a name: groupBy(re(\"user=(\\\\w+)\"), 1), "
        ~ "{column: \"payload\"} to look in a column, not the text of the record\n"
        ~ "  set.distinct(key)          the same without records\n"
        ~ "  set.topMessages(n, {per, least}) the n most frequent messages, numbers left out (template "
        ~ "\"retry # of #\"): template, count, records; {least: true}: the least frequent (a rare message is often "
        ~ "the one); {per: \"app\"} or {per: [\"ecu\", \"app\"]}: a message counted apart for each app, a column "
        ~ "of the row each; n rows in all, not n for each app\n"
        ~ format!"  set.extract(re, group, {column}) a row a record the group is found in: record, value; a set of %s "(
            tableRows)
        ~ "records at most: slice() a bigger one\n"
        ~ "  set.histogram(stepMs, {origin}) how many records a step of time, the steps with records: time, count; "
        ~ "from the first record of the set; {origin: 0}: from midnight UTC (of a log of a time since boot: from "
        ~ "boot), or from a time. The time of a step UTC, of a log of a time since boot milliseconds since boot\n"
        ~ "  table.count(), table.at(k) how many rows; the row k as an object of its fields, or null: "
        ~ "row[\"col.app\"], row.count, row.records (a record set like any other), a time an object of time, a time "
        ~ "since boot milliseconds, no value null. Walk the groups: for (let i = 0; i < t.count(); ++i) t.at(i); "
        ~ "of a table kept, read it once: const t = saved(\"groups\"), not saved() in the loop (each reads it anew)\n"
        ~ "  table.sortBy(field, {descending}) the rows by a field, stable, no value last: "
        ~ "sortBy(\"count\", {descending: true}).slice(0, 10) the top 10\n"
        ~ "  set.firstTimeUtc(), set.lastTimeUtc()   the time of the first / last record of a set with one, as "
        ~ "UTC as its log can tell it, or null (a log whose time is since boot alone has none): an object shown as a "
        ~ "time; in arithmetic it is milliseconds since 1970 with a fraction: t2 - t1 is the milliseconds between, "
        ~ "+t the number (t1 === t2 compares the objects: compare +t1 === +t2); JSON.stringify writes it as the "
        ~ "answer does, UTC text\n"
        ~ "  set.firstBootTimeMs(), set.lastBootTimeMs() the time since boot of the device, in milliseconds, of a "
        ~ "log whose time is since boot (dmesg) or that has one (the timestamp of DLT); else null. In DLT each ECU "
        ~ "counts from its own start, again after a restart: narrow to one first, where(col(\"ecu\").eq(\"ECU1\"))\n"
        ~ "  isTimeComparable(a, b)     whether times of two logs (numbers, logs or sets of them) can be compared: of one "
        ~ "log always; of two, only if both are UTC: written in UTC or given a zone (else their clocks may differ by "
        ~ "hours: ask the user the zone of each)\n"
        ~ "  set.around(beforeMs, afterMs) windows of time from beforeMs before to afterMs after each record of the "
        ~ "set with a time, [t - beforeMs, t + afterMs): a record afterMs after not in, around(5000, 0) not the "
        ~ "time t itself; those that overlap or touch joined\n"
        ~ "  timeWindow(from, to)       one window of time, [from, to): to excluded; a time as in timeRange\n"
        ~ "  set.within(windows)        the records of a set (of any log) with a time in the windows, by the clock of "
        ~ "its log: logs(2).records().within(logs(1).records().where(text(re(\"restart\"))).around(5000, 5000)) "
        ~ "the records of log 2 within 5 s of a restart in log 1\n"
        ~ "  windows.count(), windows.at(k) how many windows; the window k, {from, to} of times ([from, to): to "
        ~ "excluded), or null\n"
        ~ "  x.precededBy(y, dtMs), x.followedBy(y, dtMs) the records of x with a record of y (a set of any log) at "
        ~ "most dtMs before / after them; x.notPrecededBy(y, dtMs), x.notFollowedBy(y, dtMs) those with none: "
        ~ "requests.notFollowedBy(answers, 2000) the requests with no answer in 2 s. Of a log still written, a "
        ~ "record too recent to tell is left out and the answer says so; {undecided: true} gives those records\n"
        ~ "  a.clockOffsets(b)          by an event in two logs (a and b its records in each), how far the clock of b "
        ~ "is from that of a: a table of one row, pairs, median, q1, q3, min, max in milliseconds (a median near "
        ~ "whole hours is a difference of zones). The nearest records are paired: the event must be rarer than the "
        ~ "offset\n"
        ~ "  set.blocks(open, close, {key, group, column, maxSpanMs}) spans: the blocks of the log of a set from a "
        ~ "record open matches to one close matches (predicates as where takes), nested ones deeper; key as groupBy "
        ~ "takes it pairs records of one value (a regular expression is looked for in both): "
        ~ "logs(1).records().blocks(text(re(\"req id=\")), text(re(\"resp id=\")), {key: re(\"id=(\\\\d+)\"), group: 1, "
        ~ "maxSpanMs: 2000}).overLimit() the requests answered after 2 s\n"
        ~ "  set.gapRuns(gapMs, {key, group, column}) spans: the runs of records of a set with at most gapMs between "
        ~ "neighbours (with a key, of each value apart)\n"
        ~ "  spans.count(), spans.at(k), spans.slice(offset, limit) how many; the span k, {first, length, start, "
        ~ "duration, status, depth} (its first record and how many it reaches over: [first, first + length), a time or milliseconds since boot, milliseconds, closed / "
        ~ "unclosed / orphanClose / overLimit, how deep it is nested), or null; a part of them\n"
        ~ "  spans.unclosed(), spans.orphans(), spans.overLimit() the blocks not closed to the end of the log; the "
        ~ "closings with no opening; the blocks longer than maxSpanMs\n"
        ~ "  spans.atDepth(min, max)    the spans nested min to max deep (0: in none)\n"
        ~ "  spans.starts(), spans.ends() a record set of their first / last records\n"
        ~ format!("  spans.durations()          a table of the spans: log, first, length, start, duration, status, depth, "
            ~ "the fields of their key; %s spans at most: slice() more. With a key it reads the first record of each "
            ~ "span: keep it in a variable, not durations() in a loop\n")(tableRows)
        ~ "  s.overlapping(t), s.containing(t), s.during(t) the spans of s that share a time with a span of t, "
        ~ "contain one, lie within one (t of any log)\n"
        ~ "  set.within(spans)          the records of a set within spans of its log, by their numbers\n"
        ~ "  spans.windows()            their windows of time, the last record of each in, those that overlap or touch "
        ~ "joined: logs(2).records().within(sessions.windows()) the records of log 2 during any of the sessions "
        ~ "(during each: walk sessions.at(k) and timeWindow(start, +start + duration + 0.001)). Of a log whose clock goes back, within(spans) and "
        ~ "within(spans.windows()) of it differ\n"
        ~ "Of a log still written an unclosed block may close and a run go on: the answer says so.\n"
        ~ "Times of two logs are related as isTimeComparable says; if they can't be, the answer says so.\n"
        ~ "  log.setTimeZone(minutes)   gives the log (all of it; of a set found: set.log().setTimeZone) the zone "
        ~ "its times are written in, minutes east of UTC (120: UTC+2; -300: UTC-5), or null: as the log says. From "
        ~ "then on, in this program and the next ones, its times are UTC by it (firstTimeUtc, tables, "
        ~ "isTimeComparable); times and tables found before stay as they were, sets hold. The zone is of the file "
        ~ "for this session (a log opened again in it keeps it); other sessions and the app don't see it, and it "
        ~ "ends with the session. A log written in UTC may take one "
        ~ "too (a device that wrote its local time); one without a year or of a time since boot may not. Other "
        ~ "tools (read_records, search, time_range) still write the time as the log does. Ask the user the zone, "
        ~ "don't guess it\n"
        ~ "  log.timeZone()             the zone of the log in minutes east of UTC: 0 for a log written in "
        ~ "UTC; null if none is given to a log of a local time, or it can't take one\n"
        ~ "The times of records are written as other tools write them: in the zone of the user with its offset (a "
        ~ "local time of a log, of no zone, without one); a time of a program and the times of a table in UTC, its durations in milliseconds. "
        ~ "A record set has no length or index: count() it, narrow it with where(), page it with slice(). The "
        ~ "answer of a set is its count, its first and last records and the first `limit` of them. Examples:\n"
        ~ "  return logs(1).records().where(col(\"level\").eq(\"error\").and(text(re(\"timeout\", \"i\"))));\n"
        ~ "  const net = logs(1).records().where(col(\"tag\").eq(\"Net\"));\n"
        ~ "  return net.where(text(re(\"retry\"))).count();\n"
        ~ "  const crash = logs(1).records().first(text(re(\"FATAL\"))).at(0);\n"
        ~ "  return logs(1).records().before(crash).last(col(\"level\").eq(\"error\"), 5);\n"
        ~ "Pass `name` to keep what the program returns (null is not kept) under that "
        ~ "name in this session, then read it in any later program: `return saved(\"errors\").slice(20, 20);`, "
        ~ "`saved(\"errors\").where(...)`. A set returned as found goes on with its log: saved() gives its records "
        ~ "and those written since, the new ones alone read (cut by first, last or slice, it is found anew). "
        ~ "To compare with later, keep a list: `return errors.snapshot()` stays the records it had, so "
        ~ "`errors.difference(saved(\"old\"))` is what came since. A list, a record, spans and a table with record "
        ~ "sets (groupBy, topMessages) are kept by their numbers; every set goes stale when its log is closed or read anew (saved() then fails: find the records "
        ~ "again); spans of a log still written are marked as such when read: find them again. A number, a time and a "
        ~ "table of values, a string and windows of time are kept by their value and outlive the log. An array or "
        ~ "an object is kept as it was returned: saved(\"name\") gives it back with its sets and records, and fails "
        ~ "as a whole once one of them is stale. Only a "
        ~ "limited number "
        ~ "of values fit and none is dropped to make room: list_values tells them, forget_value lets one go. A "
        ~ "program that fails keeps nothing.\n"
        ~ "An answer says for each log the records it was computed over, and those the log has now if it has "
        ~ "others; of a log read by saved() of a list, a table or spans too, none past those they were found in, so that a program "
        ~ "going on from that end misses none; windows of time are of no records and bound none. An error names no ranges. A big answer shows no rows of the later sets, then no later items: return less, or read a kept "
        ~ "value in parts.\n"
        ~ "A log still loading stops the program at the first value asked of it, unless partial is passed. A program over a stream may stop "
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
    import utils.parallel_scan : ScanTurns;

    private SessionLogs _logs;
    private AgentScans _scans;
    private immutable TimeZone _zone;
    private ScriptSettings _settings;
    private ScriptSession _session;

    private string _home;

    this(SessionLogs logs, AgentScans scans, immutable TimeZone zone, ScriptSettings settings, ScriptSession session,
        string home = null)
    {
        _home = home;
        _logs = logs;
        _scans = scans;
        _zone = zone;
        _settings = settings;
        _session = session;
    }

    // The answer of run_script; `cancelled`: of the call
    ToolResult call(const JSONValue arguments, bool delegate() cancelled)
    {
        import core.time : MonoTime;
        import mcp.arguments : Arguments;
        import mcp.session : ToolError;
        import std.format : format;

        auto args = Arguments(arguments, ["script", "partial", "limit", "name"]);
        const script = args.text("script");
        const name = args.has("name") ? args.text("name") : null;
        if (name !is null)
            ScriptValues.checkName(name);
        if (script.length > maxScriptBytes)
            throw new ToolError(format!"the program is too long: %,d bytes, at most %,d"(script.length,
                maxScriptBytes));
        const rows = cast(size_t) args.capped("limit", _settings.rows, 1, maxRows);
        const partial = args.flag("partial", false);

        const queueEnd = MonoTime.currTime + _settings.queue;
        ToolResult result;
        const ran = _scans.run((ScanTurns turns) { result = runAdmitted(turns, script, name, partial, rows, cancelled); },
            () => cancelled() || MonoTime.currTime >= queueEnd);
        if (ran)
            return result;
        if (cancelled())
            throw new ToolError("the call was cancelled");
        throw new ToolError(format!"the scans of AI agents were busy for %s: run the program again in a moment"(
            timeText(_settings.queue)));
    }

    // The program `script` run as a run of the agent scans (admitted, its scans in portions on `turns`),
    // its logs and its evaluation let go once its answer is written
    private ToolResult runAdmitted(ScanTurns turns, string script, string name, bool partial, size_t rows,
        bool delegate() cancelled)
    {
        import log_algebra.evaluation : Evaluation;
        import log_algebra.leased_log : ScanResources;
        import log_script.script_error : ScriptErrorKind;
        import log_script.script_run : runScript, ScriptHost;
        import log_script.script_stop : ScriptStop;
        import mcp.script_answer : AnswerShape, errorAnswer, loadingAnswer, noteSaved, valueAnswer;
        import mcp.script_logs : ScriptLogs;
        import mcp.session : ToolError;

        // Its time from now: it is admitted, the waits for the turns of its scans count
        // The limits of the passes are the stop's: null as `grown` below lifts them (the engine keeps none)
        // Each asks the other: the stop whether the logs need their room, the logs whether to stop a wait
        ScriptLogs scriptLogs;
        auto stop = new ScriptStop(_settings.time, () => cancelled() || _scans.finishing, null, _settings.limits,
            () => scriptLogs !is null && scriptLogs.yields);
        scriptLogs = new ScriptLogs(_logs, _session.zones, partial, () => stop.requested, _home, _scans);
        scope (exit)
            scriptLogs.close();
        // No counter of the records read: nothing tells the progress of a program
        auto evaluation = new Evaluation(&scriptLogs.open, ScanResources(null, null, () => stop.requested,
            &stop.grown, turns), &scriptLogs.describe);
        scope (exit)
            evaluation.close(); // first: the leases of the evaluation, then those of the answer
        // saved(name): the readings of what it read as it was kept noted for the ranges of the answer
        ScriptResult savedHere(string name)
        {
            import log_algebra.value : EngineValue = Value, readingsOf;

            auto kept = valueNamed(name);
            kept.eachFixed((ref const EngineValue one) { scriptLogs.keptRead(readingsOf(one)); });
            return kept;
        }

        auto host = ScriptHost(evaluation, stop, _scans.threadPriority, &savedHere);
        host.zoneGiven = &scriptLogs.giveZone;
        host.openLog = &scriptLogs.openPath;
        host.loading = &scriptLogs.loading;
        host.waitLog = &scriptLogs.wait;
        const outcome = runScript(script, host, _settings.limits);
        if (!scriptLogs.stoppedByLoad.isNull)
        {
            auto loading = loadingAnswer(scriptLogs.stoppedByLoad.get);
            scriptLogs.noteOpened(loading);
            return loading;
        }
        if (!outcome.ok && outcome.error.kind == ScriptErrorKind.cancelled && _scans.finishing)
            throw new ToolError("the server is stopping: the program was cancelled");
        const shape = AnswerShape(rows, AnswerShape.init.maxChars, _settings.budget, _zone);
        if (outcome.ok)
            scriptLogs.leaseAgain(); // those a wait let go, for their records to be printed
        auto result = outcome.ok ? valueAnswer(outcome.result, scriptLogs,
            (log) => evaluation.outline(log, "answer").clock, shape, stop)
            : errorAnswer(outcome.error, script);
        if (name !is null && outcome.ok && !result.isError)
            noteSaved(result, name, keep(name, outcome.result));
        scriptLogs.mark(result, !result.isError);
        scriptLogs.noteOpened(result);
        return result;
    }

    // What saved(name) of a program reads: the value kept, as it was; for a set the program's own
    // evaluation judges it by its log (log_algebra.operations.rebound)
    private ScriptResult valueNamed(string name)
    {
        import log_algebra.core_error : badArgument;
        import mcp.script_values : KeptValue;
        import std.format : format;
        import std.json : JSONValue;

        KeptValue kept;
        if (_session.values.find(name, kept))
            return kept.value;
        const names = _session.values.names;
        throw badArgument("saved", format!"no value is kept as %s"(JSONValue(name).toString),
            names.length ? format!"the values kept: %-(%s, %) (list_values tells them)"(names)
                : "nothing is kept yet: a program keeps its value with the name argument");
    }

    // Keeps the value of a program as `name`; null has no value to keep
    private Keeping keep(string name, const ScriptResult value)
    {
        import log_algebra.table : NoValue;
        import log_algebra.value : Scalar;
        import std.sumtype : match;

        const none = value.kind == ScriptResult.Kind.value && value.value.value.match!(
            (const Scalar s) => s.match!((const NoValue _) => true, _ => false), _ => false);
        return none ? Keeping(false, false, "it is null: there is nothing in it to keep") : _session.values.keep(name, value);
    }
}

version (unittest)
{
    import core.time : msecs;
    import mcp.tool_testing : errorOf, notesOf, ToolFixture, TurnHeld;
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
        ScriptValues values;
        LogZones zones;
        Rebindable!(immutable TimeZone) zone; // of the user: UTC unless set

        static Fixture make(string name)
        {
            Fixture f;
            f.base = ToolFixture.make("run_script_" ~ name);
            f.values = new ScriptValues;
            f.zones = new LogZones;
            return f;
        }

        ToolResult call(string arguments, bool delegate() cancelled = null)
        {
            import std.json : parseJSON;

            return new ScriptRunner(logs, scans, zone is null ? UTC() : zone.get, settings, session).call(parseJSON(arguments),
                cancelled !is null ? cancelled : delegate() => false);
        }

        ScriptSession session()
        {
            return ScriptSession(values, zones);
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
    const result = f.call(Fixture.program(`return logs(` ~ id ~ `).records().where(text(re("line 1[0-2] "))).count();`));
    assert(!result.isError && valueLine(result) == "3", result.text);
    assert(result.structured["kind"].str == "number" && result.structured["value"].integer == 3);
}

@("run_script: openLog opens a log of the session, kept in it, and the answer names it")
unittest
{
    import std.file : write;
    import std.json : JSONValue;
    import std.path : buildPath;

    auto f = Fixture.make("open_log");
    scope (exit)
        f.close();
    const path = buildPath(f.folder, "opened.log");
    write(path, "one\ntwo\nthree\n");
    const code = `const log = openLog(` ~ JSONValue(path).toString ~ `); return log.waitLoaded({timeout: 5000}) `
        ~ `? log.records().count() : -1;`;
    const result = f.call(Fixture.program(code, `"partial": true`));
    assert(!result.isError, result.text);
    const opened = result.structured["opened"].array;
    assert(opened.length == 1 && opened[0]["path"].str == path, result.structured.toString);
    const id = opened[0]["log"].integer;
    assert(result.text.canFind("Opened log " ~ id.to!string ~ ": " ~ path), result.text);
    assert(f.logs.info(cast(uint) id).path == path, "it stays in the session");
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

@("run_script: a program opens at most 8 logs, the same one twice counted once")
unittest
{
    import std.file : write;
    import std.json : JSONValue;
    import std.path : buildPath;

    auto f = Fixture.make("open_limit");
    scope (exit)
        f.close();
    string paths;
    foreach (i; 0 .. 9)
    {
        const path = buildPath(f.folder, "n" ~ i.to!string ~ ".log");
        write(path, "line\n");
        paths ~= JSONValue(path).toString ~ ",";
    }
    const result = f.call(Fixture.program(`const p = [` ~ paths ~ `]; for (let i = 0; i < 8; i++) openLog(p[i]); `
            ~ `openLog(p[0]); openLog(p[8]); return 0;`));
    assert(result.isError && result.structured["error"]["message"].str.canFind("8"), result.text);
    assert(result.structured["opened"].array.length == 8, "those opened are named in an error too");
}

@("run_script: waiting on a loading log: false once the time is out; its records, once as many as asked, are read")
unittest
{
    auto f = Fixture.make("wait");
    scope (exit)
        f.close();
    const id = f.openLoading(20);
    const timed = f.call(Fixture.program(`return logs(` ~ id ~ `).waitLoaded({timeout: 100}) ? 1 : 0;`));
    assert(!timed.isError && timed.structured["value"].integer == 0, timed.text);
    const part = f.call(Fixture.program(`return logs(` ~ id ~ `).loading() === true ? 1 : 0;`));
    assert(!part.isError && part.structured["value"].integer == 1, part.text);
    const enough = f.call(Fixture.program(`const log = logs(` ~ id ~ `); const s = log.records(); `
            ~ `return log.waitRecords(20, {timeout: 1000}) ? s.count() : -1;`));
    assert(!enough.isError && enough.structured["value"].integer == 20, enough.text);
    assert(enough.structured["partial"].boolean, "read as far as loaded, and said so");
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
    const result = f.call(Fixture.program(`return logs(` ~ id ~ `).waitRecords(1000, {timeout: 50000}) ? 1 : 0;`));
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
    const none = f.call(Fixture.program(`return logs(` ~ id ~ `).waitRecords(20, {timeout: 100}) ? 1 : 0;`));
    assert(!none.isError && none.structured["value"].integer == 0, none.text);
    f.growStream(id, 10, 20);
    const came = f.call(Fixture.program(`return logs(` ~ id ~ `).waitRecords(20, {timeout: 1000}) ? 1 : 0;`));
    assert(!came.isError && came.structured["value"].integer == 1, came.text);
}

@("run_script: after a wait the answer prints a record come since, and the range is of the last read")
unittest
{
    auto f = Fixture.make("wait_answer");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = logs(" ~ stream ~ "), had = log.count(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeout: 5000}); return had === 10 && log.count() === 20 ? log.records().at(15) : 'no';";
    const result = whileWaiting(f, Fixture.program(program), stream, () => growTimed(f, stream));
    assert(!result.isError && result.text.startsWith("Record #15 of log " ~ stream), result.text);
    assert(result.text.canFind("can0"), result.text);
    const ranges = result.structured["ranges"].array;
    assert(ranges.length == 1 && ranges[0]["to"].integer == 20, result.structured.toString);
}

@("run_script: a log read before a wait and not after it: the range is of what was read, what it has now said")
unittest
{
    auto f = Fixture.make("wait_unread");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = logs(" ~ stream ~ "), had = log.count(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeout: 5000}); return had;";
    const result = whileWaiting(f, Fixture.program(program), stream, () => growTimed(f, stream));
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
    const program = "const log = logs(" ~ stream ~ "), had = log.count(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeout: 5000}); log.firstRecordNumber(); return had;";
    const result = whileWaiting(f, Fixture.program(program), stream, () => growTimed(f, stream));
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
    const program = "const log = logs(" ~ stream ~ "), old = log.records().snapshot(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeout: 5000}); return old;";
    const result = whileWaiting(f, Fixture.program(program), stream, () {
        assert(f.trimStream(stream, 5) == 5, "the waiting program holds it");
        growTimed(f, stream);
    });
    assert(!result.isError && result.text.startsWith("5 records of log " ~ stream), result.text);
    assert("goneBefore" in result.structured && result.structured["goneBefore"].integer == 5,
        result.structured.toString);
}

@("run_script: a record taken before a wait and gone since is said to be gone")
unittest
{
    auto f = Fixture.make("wait_gone_record");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = logs(" ~ stream ~ "), first = log.records().at(0); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeout: 5000}); return first;";
    const result = whileWaiting(f, Fixture.program(program), stream, () {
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
    const program = "const first = logs(" ~ text ~ ").records().at(0), log = logs(" ~ stream ~ "); "
        ~ "log.setTimeZone(0); log.waitRecords(20, {timeout: 5000}); return first;";
    const result = whileWaiting(f, Fixture.program(program), stream, () {
        f.logs.close(text.to!uint);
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
    f.call(Fixture.program(`return logs(` ~ a ~ `).records().blocks(text(re("AA")), text(re("BB")));`, `"name": "b"`));
    const stream = timedStream(f);
    const program = `const s = saved("b"), log = logs(` ~ stream ~ `); log.setTimeZone(0); `
        ~ `log.waitRecords(20, {timeout: 5000}); return s;`;
    const result = whileWaiting(f, Fixture.program(program), stream, () {
        f.logs.close(a.to!uint);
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
    import core.thread : Thread;
    import core.time : MonoTime;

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
        const program = `const old = logs(` ~ a ~ `), spans = old.records().blocks(text(re("AA")), text(re("BB"))), `
            ~ `table = old.records().groupBy(re("#(..)"), 1), first = old.records().at(0), log = logs(` ~ stream ~ `); `
            ~ `log.setTimeZone(0); log.waitRecords(20, {timeout: 5000}); return ` ~ returned ~ `;`;
        const result = whileWaiting(f, Fixture.program(program), stream, () {
            auto before = f.store.replace(DocumentId(a.to!uint),
                new LogDocument(buildPath(f.folder, "a.log"), FormatChoice.init));
            destroy(before);
            const deadline = MonoTime.currTime + 3000.msecs;
            while (!f.logs.info(a.to!uint).state.loaded && MonoTime.currTime < deadline)
            {
                f.store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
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
    const program = "const log = logs(" ~ stream ~ "), s = log.records(), seen = s.at(s.count() - 1); "
        ~ "log.setTimeZone(0); return s.after(seen).waitFirst({timeout: 5000});";
    const came = whileWaiting(f, Fixture.program(program), stream, () => growTimed(f, stream));
    assert(!came.isError && came.text.startsWith("Record #10 of log " ~ stream), came.text);
    assert(came.structured["ranges"].array[0]["to"].integer == 20, came.structured.toString);
    const none = f.call(Fixture.program(`return logs(` ~ stream ~ `).records().after(19).waitFirst({timeout: 300});`));
    assert(!none.isError && none.structured["kind"].str == "null", none.structured.toString);
    assert(none.structured["ranges"].array[0]["to"].integer == 20, "looked as far as that");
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
            `return logs(` ~ id ~ `).records().where(text(re("nothing"))).waitFirst({timeout: 50000});`));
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
    const result = f.call(Fixture.program(`return logs(` ~ id ~ `).records().where(text(re("line [5-7] ")));`, `"limit": 2`));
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
    const column = f.call(Fixture.program("const all = logs(" ~ id ~ ").records();\nreturn all.where(col(\"nope\").eq(\"x\"));"));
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
    f.settings.limits.passGroups = 10;
    const result = f.call(Fixture.program(`return logs(` ~ id ~ `).records().groupBy(re("line (\\d+)"), 1);`));
    const error = result.structured["error"];
    assert(result.isError && error["kind"].str == "memory" && error["where"].str == "groupBy", result.text);
    assert(result.text.canFind("more than 10 groups in one pass"), result.text);
    f.settings.limits.passGroups = 100;
    assert(!f.call(Fixture.program(`return logs(` ~ id ~ `).records().groupBy(re("line (\\d+)"), 1);`)).isError);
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

version (unittest)
{
    // The answer of `program`, run on another thread, the ring of the stream `stream` asking the
    // room of its records before 5 once the program has given the stream a zone; the ring cut
    // after the call. The store of the fixture works on the thread that asks it
    // (DirectStoreThread), and this one asks the room: `program` opens all its logs (logs(id))
    // before it gives the zone, which touches no store, so that the two never touch it at once.
    // The zone is seen in the zones of the session, under their lock
    // A stream of 10 records with a time a zone may be given to (candump)
    private string timedStream(ref Fixture f)
    {
        import domain.index.test_store : canLines;
        import formats.can.candump : CandumpFormat;

        return f.openStream(cast(const(ubyte)[]) canLines([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]), 10, new CandumpFormat());
    }

    // Runs `program` on a thread of its own and does `meanwhile` while it waits: it gives the stream a zone
    // right before its wait, which marks it
    private ToolResult whileWaiting(ref Fixture f, string program, string stream, scope void delegate() meanwhile)
    {
        import core.thread : Thread;

        f.settings.time = 20.seconds;
        const path = f.logs.info(stream.to!uint).path;
        ToolResult result;
        auto call = new Thread({ result = f.call(program); });
        call.start();
        while (f.zones.of(path).isNull && call.isRunning)
            Thread.sleep(1.msecs);
        if (!f.zones.of(path).isNull)
        {
            Thread.sleep(100.msecs); // into the wait
            meanwhile();
        }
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
        const path = f.logs.info(stream.to!uint).path;
        ToolResult result;
        auto call = new Thread({ result = f.call(program); });
        call.start();
        while (f.zones.of(path).isNull && call.isRunning)
            Thread.sleep(1.msecs);
        if (f.zones.of(path).isNull)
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
    const program = "const s = logs(" ~ stream ~ "); s.count(); s.setTimeZone(0); for (;;);";
    const result = roomAsked(f, Fixture.program(program), stream);
    assert(result.isError && result.structured["error"]["kind"].str == "roomNeeded", result.text);
    assert(result.text.canFind("run the program again"), result.text);
}

@("run_script: a program scanning another log stops once the ring of a stream it read needs the room")
unittest
{
    auto f = Fixture.make("room_scan");
    scope (exit)
        f.close();
    const text = f.openText(2000);
    const stream = timedStream(f);
    const program = "const t = logs(" ~ text ~ "), s = logs(" ~ stream ~ "); s.count(); s.setTimeZone(0); "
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
    assert(partial.text.startsWith("20\nLog " ~ id ~ ": computed over records [#0, #20), as far as it was loaded"), partial.text);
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
    assert(result.text == "5\nLog " ~ id ~ ": computed over records [#0, #5), a stream: more may come", result.text);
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
    assert(errorOf({ f.call(`{}`); }) !is null, "no script");
}

@("runScriptTool: its description says the time a program has")
unittest
{
    auto f = Fixture.make("description");
    scope (exit)
        f.close();
    assert(runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session).description.canFind("10 minutes at most"));
}

@("run_script: its description tells name, saved and slice")
unittest
{
    auto f = Fixture.make("description_values");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session);
    foreach (word; ["`name`", "saved(", ".slice(", "forget_value", "list_values"])
        assert(tool.description.canFind(word), word);
    assert("name" in tool.inputSchema["properties"].object && "saved" in tool.outputSchema["properties"].object);
}

@("run_script: its description tells the time since boot of DLT, of each ECU its own, and JSON of a time")
unittest
{
    auto f = Fixture.make("description_boot");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session);
    foreach (word; ["timestamp of DLT", `where(col("ecu")`, "JSON.stringify"])
        assert(tool.description.canFind(word), word);
}

@("run_script: the value of a program kept under its name, a set by its numbers, read by a later program")
unittest
{
    auto f = Fixture.make("saved_set");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const first = f.call(Fixture.program(`return logs(` ~ id ~ `).records().where(text(re("line [1-4]. ")));`, `"name": "tens", "limit": 2`));
    assert(!first.isError && first.structured["saved"].str == "tens" && first.text.canFind(`Kept as "tens"`), first.text);
    assert(first.text.canFind(`saved("tens").slice(2, 2)`), "how to read the rest: " ~ first.text);
    assert(f.values.names == ["tens"]);

    const count = f.call(Fixture.program(`return saved("tens").count();`));
    assert(valueLine(count) == "40" && count.structured["kind"].str == "number" && "saved" !in count.structured.object, count.text);
    const page = f.call(Fixture.program(`return saved("tens").slice(2, 2);`));
    assert(page.text.canFind("\n#12 | line 12 of the test log") && page.structured["count"].integer == 2
        && page.structured["first"].integer == 12, page.text);
    const narrower = f.call(Fixture.program(`return saved("tens").where(text(re("line 2.")));`, `"name": "twenties"`));
    assert(narrower.structured["count"].integer == 10 && f.values.names == ["tens", "twenties"], narrower.text);
    const again = f.call(Fixture.program(`return logs(` ~ id ~ `).records().where(text(re("line 5. ")));`, `"name": "tens"`));
    assert(again.text.canFind("replacing the earlier value") && f.values.names == ["tens", "twenties"], again.text);
    assert(valueLine(f.call(Fixture.program(`return saved("tens").count();`))) == "10", "the new one is read");
}

@("run_script: a set kept goes on with its log: its records and those written since, of the ranges of the log")
unittest
{
    auto f = Fixture.make("range_query");
    scope (exit)
        f.close();
    const id = f.openStream(3);
    f.call(Fixture.program(`return logs(` ~ id ~ `).records().where(text(re("line")));`, `"name": "s"`));
    f.growStream(id, 3, 10);
    const count = f.call(Fixture.program(`return saved("s").count();`));
    assert(valueLine(count) == "10" && count.text.canFind("Log " ~ id ~ ": computed over records [#0, #10)")
        && !count.text.canFind("it has"), count.text);
    assert(!count.text.canFind("undecided"), count.text);
}

@("run_script: a value of a snapshot kept before its log grew says the records it was found in, not those of the log")
unittest
{
    auto f = Fixture.make("range_kept");
    scope (exit)
        f.close();
    const id = f.openStream(3);
    f.call(Fixture.program(`return logs(` ~ id ~ `).records().snapshot();`, `"name": "s"`));
    f.growStream(id, 3, 10);
    const count = f.call(Fixture.program(`return saved("s").count();`));
    assert(count.text.canFind("Log " ~ id ~ ": computed over records [#0, #3); it has [#0, #10) now"), count.text);
    assert(count.structured["ranges"][0]["to"].integer == 3, count.structured.toString);
    const mixed = f.call(Fixture.program(`return saved("s").count() + logs(` ~ id ~ `).count();`));
    assert(mixed.text.canFind("computed over records [#0, #3)"), "the smaller end: " ~ mixed.text);
    f.trimStream(id, 5);
    const gone = f.call(Fixture.program(`return saved("s").count();`));
    assert(gone.text.canFind("computed over records [#5, #5)"), "never an end before the start: " ~ gone.text);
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
    const kept = f.call(Fixture.program(`return logs(` ~ timed ~ `).records().around(0, 1000);`, `"name": "w"`));
    assert(!kept.isError, kept.text);
    const alone = f.call(Fixture.program(`return saved("w").count();`));
    assert(!alone.isError && !alone.text.canFind("computed over") && "ranges" !in alone.structured.object, alone.text);
    const other = f.openText(5);
    const mixed = f.call(Fixture.program(`return logs(` ~ other ~ `).count() + saved("w").count();`));
    assert(!mixed.isError && mixed.structured["ranges"].array.length == 1, mixed.text);
}

@("run_script: an error names no records it was computed over; a log read as far as loaded is still said")
unittest
{
    auto f = Fixture.make("range_error");
    scope (exit)
        f.close();
    const id = f.openText(5);
    const failed = f.call(Fixture.program(`logs(` ~ id ~ `).count(); throw new Error("no");`));
    assert(failed.isError && !failed.text.canFind("computed over") && "ranges" !in failed.structured.object,
        failed.text);
    const loading = f.openLoading(20);
    const partial = f.call(Fixture.program(`logs(` ~ loading ~ `).count(); throw new Error("no");`, `"partial": true`));
    assert(partial.isError && !partial.text.canFind("computed over") && partial.text.canFind("as far as it was loaded")
        && partial.structured["partial"].boolean, partial.text);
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
        const answer = f.call(Fixture.program(half ~ ` return ` ~ returned ~ `;`, `"name": "k"`));
        assert(!answer.isError, returned ~ ": " ~ answer.text);
        const read = f.call(Fixture.program(`return saved("k");`));
        assert(!read.isError, returned ~ " read: " ~ read.text);
    }
    foreach (thrown; [`throw h;`, `throw new Error(long_);`, `return saved(h);`])
    {
        const answer = f.call(Fixture.program(half ~ ` ` ~ thrown));
        assert(answer.isError && !answer.text.canFind("Internal error"), thrown ~ ": " ~ answer.text);
    }
}

@("run_script: a number is kept by its value, null is not kept, an error or no name keeps nothing")
unittest
{
    auto f = Fixture.make("saved_scalar");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const number = f.call(Fixture.program(`return logs(` ~ id ~ `).count();`, `"name": "total"`));
    assert(number.text.canFind(`Kept as "total"`) && number.structured["saved"].str == "total", number.text);
    assert(f.call(Fixture.program(`return saved("total") + 1;`)).text == "101");

    const none = f.call(Fixture.program(`return null;`, `"name": "nothing"`));
    assert(!none.isError && none.text.canFind(`Not kept as "nothing"`) && none.text.canFind("null")
        && "saved" !in none.structured.object && f.values.names == ["total"], none.text);
    const wrong = f.call(Fixture.program(`return logs(` ~ id ~ `).records().where(col("nope").eq("x"));`, `"name": "bad"`));
    assert(wrong.isError && f.values.names == ["total"], "an error leaves nothing");
    f.settings.time = 100.msecs;
    const late = f.call(Fixture.program(`for (;;);`, `"name": "endless"`));
    assert(late.isError && f.values.names == ["total"], "a program past its time leaves nothing");
    f.settings.time = ScriptSettings.init.time;
    f.call(Fixture.program(`return logs(` ~ id ~ `).records();`));
    assert(f.values.names == ["total"], "no name: nothing kept");
}

@("run_script: a name nothing is kept under says what is; a name not allowed is refused before the program")
unittest
{
    auto f = Fixture.make("saved_unknown");
    scope (exit)
        f.close();
    f.values.keep("alpha", imported!"log_algebra.value".Value(imported!"log_algebra.value".Datum(
        imported!"log_algebra.value".Scalar(imported!"log_algebra.value".Number(1)))));
    const missing = f.call(Fixture.program(`return saved("beta");`));
    assert(missing.isError && missing.structured["error"]["kind"].str == "badArgument"
        && missing.structured["error"]["where"].str == "saved" && missing.structured["error"]["hint"].str.canFind("alpha"),
        missing.text);
    assert(errorOf({ f.call(Fixture.program("return 1;", `"name": "no good"`)); }).canFind("name"));
    assert(errorOf({ f.call(Fixture.program("return 1;", `"name": 5`)); }) !is null);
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
    f.call(Fixture.program(`return logs(` ~ closing ~ `).records();`, `"name": "gone"`));
    f.logs.close(closing.to!uint);
    const closed = f.call(Fixture.program(`try { return saved("gone"); } catch (e) { return 1; }`));
    assert(closed.isError && closed.structured["error"]["kind"].str == "logClosed"
        && closed.structured["error"]["hint"].str.length, closed.text);

    const reread = f.openText(10);
    f.call(Fixture.program(`return logs(` ~ reread ~ `).records().where(text(re("line 1")));`, `"name": "old"`));
    auto old = f.store.replace(DocumentId(reread.to!uint), new LogDocument(buildPath(f.folder, "text.log"), FormatChoice.init));
    destroy(old);
    {
        import core.thread : Thread;
        import core.time : MonoTime;

        const deadline = MonoTime.currTime + 3000.msecs;
        while (!f.logs.info(reread.to!uint).state.loaded && MonoTime.currTime < deadline)
        {
            f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    }
    const anew = f.call(Fixture.program(`return saved("old").count();`));
    assert(anew.isError && anew.structured["error"]["kind"].str == "logClosed" && anew.text.canFind("read anew"), anew.text);
    assert(f.values.names == ["gone", "old"], "the store drops none by itself");
}

@("run_script: a full store keeps nothing more: the answer is whole, a note says why; a replacement works")
unittest
{
    auto f = Fixture.make("saved_full");
    scope (exit)
        f.close();
    f.values = new ScriptValues(1);
    const first = f.call(Fixture.program("return 1;", `"name": "one"`));
    assert(first.text.canFind("Kept as"), first.text);
    const second = f.call(Fixture.program("return 2;", `"name": "two"`));
    assert(!second.isError && second.text.startsWith("2\n") && second.structured["value"].integer == 2
        && second.text.canFind(`Not kept as "two"`) && second.text.canFind("forget_value")
        && "saved" !in second.structured.object && f.values.names == ["one"], second.text);
    assert(f.call(Fixture.program("return 3;", `"name": "one"`)).text.canFind("replacing"), "the name there");
}

@("run_script: its description tells the times, records, tables and fractions of stage 4")
unittest
{
    auto f = Fixture.make("description_stage4");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session);
    foreach (word; ["firstTimeUtc()", "lastTimeUtc()", "firstBootTimeMs()", "isTimeComparable(", ".at(",
            ".materialize(", "milliseconds"])
        assert(tool.description.canFind(word), word);
}

@("run_script: its description tells the sets of one log: first, last, union, after, records, rank, timeRange")
unittest
{
    auto f = Fixture.make("description_sets");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session);
    foreach (word; [".first(", ".last(", ".union(", ".intersection(", ".difference(", ".after(", ".before(",
            ".records(", ".rank(", ".timeRange(", ".timeRangeBootMs(", "[from, to)", "to excluded"])
        assert(tool.description.canFind(word), word);
}

@("run_script: its description tells the aggregates and the rows of a table")
unittest
{
    auto f = Fixture.make("description_tables");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session);
    foreach (word; [".groupBy(", ".distinct(", ".topMessages(", ".extract(", ".histogram(", "table.at(",
            "table.count()", ".sortBy(", "row.records", "not saved() in the loop",
            "{per: \"app\"}", "n rows in all, not n for each", ".around(", "timeWindow(", ".within(",
            ".precededBy(", ".followedBy(", ".notPrecededBy(", ".notFollowedBy(", "{undecided: true}",
            ".clockOffsets(", "windows of time", "its durations in milliseconds"])
        assert(tool.description.canFind(word), word);
}

@("run_script: a table of groups answered with its sets, kept by name, read, gone with its log")
unittest
{
    auto f = Fixture.make("saved_groups");
    scope (exit)
        f.close();
    const id = f.openText(20);
    const groups = f.call(Fixture.program(`return logs(` ~ id ~ `).records().groupBy(re("line ([0-9])"), 1);`,
        `"name": "groups"`));
    assert(!groups.isError && groups.text.startsWith("Table of 10 rows: value | count | records")
        && groups.text.canFind("\n1 | 11 | 11 records: #1 … #19") && groups.text.canFind(`Kept as "groups"`), groups.text);
    assert(groups.structured["rows"][1]["records"]["count"].integer == 11);
    const read = f.call(Fixture.program(`return saved("groups").at(1).records.count();`));
    assert(valueLine(read) == "11", read.text);
    f.logs.close(id.to!uint);
    const gone = f.call(Fixture.program(`return saved("groups");`));
    assert(gone.isError && gone.structured["error"]["kind"].str == "logClosed", gone.text);
}

@("runScriptTool: its description says the rows a table may have, as the limits are")
unittest
{
    auto f = Fixture.make("description_rows");
    scope (exit)
        f.close();
    ScriptSettings settings;
    settings.limits.tableRows = 50;
    const tool = runScriptTool(f.logs, f.scans, UTC(), settings, f.session);
    assert(tool.description.canFind("a set of 50 records at most") && !tool.description.canFind("1000"), tool.description);
}

@("run_script: a record, a table and a fraction are answered, kept and read by a later program")
unittest
{
    auto f = Fixture.make("saved_stage4");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const record = f.call(Fixture.program(`return logs(` ~ id ~ `).records().at(7);`, `"name": "seventh"`));
    assert(!record.isError && record.text.startsWith("Record #7 of log " ~ id) && record.text.canFind("line 7 of the test log")
        && record.text.canFind(`Kept as "seventh"`), record.text);
    assert(f.call(Fixture.program(`return saved("seventh");`)).structured["record"].integer == 7);

    const table = f.call(Fixture.program(`return logs(` ~ id ~ `).records().slice(10, 5).materialize();`,
        `"name": "rows", "limit": 2`));
    assert(!table.isError && table.text.startsWith("Table of 5 rows: record") && table.structured["shown"].integer == 2
        && table.text.canFind(`saved("rows").slice(2, 2)`), table.text);
    const page = f.call(Fixture.program(`return saved("rows").slice(2, 2);`));
    assert(page.structured["count"].integer == 2 && page.structured["rows"][0]["record"].integer == 12, page.text);

    const ratio = f.call(Fixture.program(`return logs(` ~ id ~ `).count() / 8;`, `"name": "ratio"`));
    assert(ratio.text.startsWith("12.5") && f.call(Fixture.program(`return saved("ratio") * 2;`)).text == "25", ratio.text);

    f.logs.close(id.to!uint);
    const gone = f.call(Fixture.program(`return saved("seventh");`));
    assert(gone.isError && gone.structured["error"]["kind"].str == "logClosed", gone.text);
    assert(f.call(Fixture.program(`return saved("rows").slice(0, 1);`)).structured["count"].integer == 1,
        "a table is of no log: it outlives it");
}

@("run_script: a set past the rows of a table is refused with the hint to slice it")
unittest
{
    auto f = Fixture.make("materialize_limit");
    scope (exit)
        f.close();
    const id = f.openText(1500);
    const refused = f.call(Fixture.program(`return logs(` ~ id ~ `).records().materialize();`));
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
    const set = f.call(Fixture.program(`return logs(` ~ id.to!string ~ `).records();`));
    assert(!set.isError && set.text.canFind("2023-11-15T00:13:20.000+02:00"), set.text);
    const record = f.call(Fixture.program(`return logs(` ~ id.to!string ~ `).records().at(1);`));
    assert(record.text.canFind("00:13:21.500+02:00"), record.text);
    const time = f.call(Fixture.program(`return logs(` ~ id.to!string ~ `).records().firstTimeUtc();`));
    assert(time.text.startsWith("2023-11-14T22:13:20.000+00:00"), time.text);
    const table = f.call(Fixture.program(`return logs(` ~ id.to!string ~ `).records().materialize(["time"]);`));
    assert(table.text.canFind("2023-11-14T22:13:20.000+00:00"), table.text);
}

version (unittest)
{
    // A log of dmesg -T: a local time with a year, 14:22:01 and 14:22:05 on 2025-11-03
    private enum string wallClockLog = "[Mon Nov  3 14:22:01 2025] usb 1-1: new device\n"
        ~ "[Mon Nov  3 14:22:05 2025] eth0: link up\n";
}

@("run_script: a zone a program gives is of the file: its times UTC by it, in this program and the next ones")
unittest
{
    auto f = Fixture.make("zone_given");
    scope (exit)
        f.close();
    const id = f.open("wall.log", cast(const(ubyte)[]) wallClockLog).to!string;
    const given = f.call(Fixture.program(`logs(` ~ id ~ `).setTimeZone(120); return logs(` ~ id ~ `).records().firstTimeUtc();`));
    assert(!given.isError && given.text.startsWith("2025-11-03T12:22:01.000+00:00"), given.text);
    assert(f.call(Fixture.program(`return logs(` ~ id ~ `).timeZone();`)).text == "120");
    assert(f.zones.of(f.logs.info(id.to!uint).path).get == 120, "by the path of its file, in the session");
    assert(f.call(Fixture.program(`return logs(` ~ id ~ `).records().firstTimeUtc();`)).text.startsWith("2025-11-03T12:22:01.000+00:00"));
}

@("run_script: a log opened with a zone given to its file in the session reads its time by it; null lets it go")
unittest
{
    import std.path : buildPath;
    import std.typecons : Nullable;

    auto f = Fixture.make("zone_kept");
    scope (exit)
        f.close();
    f.zones.give(buildPath(f.folder, "wall.log"), Nullable!int(-60));
    const id = f.open("wall.log", cast(const(ubyte)[]) wallClockLog).to!string;
    assert(f.call(Fixture.program(`return logs(` ~ id ~ `).timeZone();`)).text == "-60");
    const utc = f.open("can.log", cast(const(ubyte)[]) "(1700000000.000000) can0 123#00\n").to!string;
    assert(f.call(Fixture.program(`return isTimeComparable(` ~ id ~ `, ` ~ utc ~ `) ? 1 : 0;`)).text == "1");
    assert(f.call(Fixture.program(`logs(` ~ id ~ `).setTimeZone(null); return isTimeComparable(` ~ id ~ `, ` ~ utc
        ~ `) ? 1 : 0;`)).text == "0");
    assert(f.zones.of(buildPath(f.folder, "wall.log")).isNull);
}

@("run_script: a set kept before its log was given a zone is read after it: its numbers hold")
unittest
{
    auto f = Fixture.make("zone_saved");
    scope (exit)
        f.close();
    const id = f.open("wall.log", cast(const(ubyte)[]) wallClockLog).to!string;
    assert(!f.call(Fixture.program(`return logs(` ~ id ~ `).records();`, `"name": "all"`)).isError);
    assert(!f.call(Fixture.program(`logs(` ~ id ~ `).setTimeZone(60); return null;`)).isError);
    const again = f.call(Fixture.program(`return saved("all").count();`));
    assert(!again.isError && valueLine(again) == "2", again.text);
}

@("run_script: a log without a year takes no zone: the error says why, nothing is kept")
unittest
{
    auto f = Fixture.make("zone_refused");
    scope (exit)
        f.close();
    const id = f.open("logcat.log", cast(const(ubyte)[]) "11-03 14:22:01.120  1234  1250 I Net: connected\n").to!string;
    const refused = f.call(Fixture.program(`logs(` ~ id ~ `).setTimeZone(60); return 1;`));
    assert(refused.isError && refused.structured["error"]["kind"].str == "badArgument"
        && refused.text.canFind("no year"), refused.text);
    assert(f.zones.of(f.logs.info(id.to!uint).path).isNull);
}

@("run_script: its description tells a log is not a set: its records, its properties, the log of a set")
unittest
{
    const text = description(10.seconds, 1000);
    foreach (word; ["the log n", "not a set", "log.records()", "log.records(from, to)", "count()", "growing()",
            "firstRecordNumber()", "columns()", "timeKind()", "set.log()"])
        assert(text.canFind(word), word);
    assert(!text.canFind("every record of log n"));
}

@("run_script: its description tells the waits, what a set found is after one, and the ranges of kept values and errors")
unittest
{
    const text = description(10.seconds, 1000);
    foreach (word; ["set.waitFirst({timeout})", "After a wait", "a list of those records", "found in",
            "An error names no ranges"])
        assert(text.canFind(word), word);
    assert(!text.canFind("a wait after them is refused"), "a program may wait after a value");
}

@("run_script: its description tells setTimeZone and timeZone")
unittest
{
    auto f = Fixture.make("description_zone");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session);
    foreach (word; [".setTimeZone(", ".timeZone()", "minutes east of UTC", "read_records"])
        assert(tool.description.canFind(word), word);
}

@("run_script: its description tells the spans: blocks, gapRuns, their methods, windows joined, kept by numbers")
unittest
{
    auto f = Fixture.make("description_spans");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.session);
    foreach (word; ["set.blocks(open, close", "maxSpanMs", "set.gapRuns(gapMs", "spans.at(k)", "spans.unclosed()",
            "spans.orphans()", "spans.overLimit()", "spans.atDepth(", "spans.starts()", "spans.durations()",
            "s.overlapping(t)", "s.containing(t)", "s.during(t)", "set.within(spans)", "spans.windows()",
            "during any of", "keep it in a variable", "spans of a log still written"])
        assert(tool.description.canFind(word), word);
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
    const near = f.call(Fixture.program(`return logs(` ~ b ~ `).records().within(logs(` ~ a ~ `).records().around(0, 2000));`));
    assert(!near.isError && near.structured["count"].integer == 2 && !near.text.canFind("not aligned"), near.text);
    const after = f.call(Fixture.program(`return logs(` ~ a ~ `).records().notFollowedBy(logs(` ~ b ~ `).records(), 1000);`));
    assert(after.structured["count"].integer == 1, after.text);
    const windows = f.call(Fixture.program(`return logs(` ~ a ~ `).records().around(0, 2000);`, `"name": "w"`));
    assert(!windows.isError && windows.text.startsWith("2 windows of time")
        && windows.structured["saved"].str == "w", windows.text);
    const again = f.call(Fixture.program(`return logs(` ~ b ~ `).records().within(saved("w"));`));
    assert(!again.isError && again.structured["count"].integer == 2, again.text);
}

@("run_script: a structure answered with its sets and records written out, kept and read again")
unittest
{
    auto f = Fixture.make("structure");
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[])("(1700000000.000000) can0 123#00\n(1700000010.000000) can0 124#01\n"))
        .to!string;
    const first = f.call(Fixture.program(`const all = logs(` ~ a ~ `).records();
        return {total: all.count(), list: [{first: all.at(0), set: all}], name: "x"};`, `"name": "s"`));
    assert(!first.isError, first.text);
    const parts = first.structured["parts"];
    assert(first.structured["kind"].str == "object" && parts["total"].integer == 2 && parts["name"].str == "x");
    assert(parts["list"][0]["first"]["kind"].str == "record" && parts["list"][0]["set"]["count"].integer == 2);
    assert(first.text.canFind("total: 2"), first.text);
    assert(first.text.canFind("| 123 |") && first.text.canFind("| 124 |"), first.text);
    assert(first.structured["saved"].str == "s", first.text);
    // Saved: the same structure, its record and its set of the engine again
    const again = f.call(Fixture.program(`const s = saved("s");
        return [s.list[0].set.after(s.list[0].first).count(), s.name, s.total];`));
    assert(!again.isError && again.structured["parts"][0].integer == 1 && again.structured["parts"][1].str == "x", again.text);
}

@("run_script: past the budget of an answer sets show no rows, past twice it no more items are listed")
unittest
{
    auto f = Fixture.make("structure_budget");
    f.settings.budget = 200;
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[])("(1700000000.000000) can0 123#00\n(1700000010.000000) can0 124#01\n"))
        .to!string;
    const answer = f.call(Fixture.program(`const all = logs(` ~ a ~ `).records();
        return Array.from({length: 100}, () => all);`));
    assert(!answer.isError, answer.text);
    assert(answer.structured["truncated"].boolean && answer.structured["parts"].array.length < 10
        && answer.text.canFind("more not shown") && answer.text.length < 2000, answer.text);
}

@("run_script: the blocks of a log answered as spans, kept by name, read again by a later program")
unittest
{
    auto f = Fixture.make("spans");
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[]) ("(1700000000.000000) can0 123#AA\n(1700000002.500000) can0 123#BB\n"
        ~ "(1700000003.000000) can0 123#BB\n")).to!string;
    const blocks = f.call(Fixture.program(`return logs(` ~ a ~ `).records().blocks(text(re("AA")), text(re("BB")));`,
        `"name": "b"`));
    assert(!blocks.isError && blocks.text.startsWith("2 spans of log " ~ a ~ " (UTC)")
        && blocks.text.canFind("[#0, #2) | 2023-11-14T22:13:20.000+00:00 | 2500 ms | closed | 0")
        && blocks.text.canFind("Kept as \"b\""), blocks.text);
    assert(blocks.structured["kind"].str == "spans" && blocks.structured["saved"].str == "b");
    const zoned = f.call(Fixture.program(`logs(` ~ a ~ `).setTimeZone(120); return logs(` ~ a
        ~ `).records().blocks(text(re("AA")), text(re("BB")));`));
    assert(!zoned.isError && zoned.text.canFind("[#0, #2) | 2023-11-14T20:13:20.000+00:00"), "by the zone given: "
        ~ zoned.text);
    f.call(Fixture.program(`logs(` ~ a ~ `).setTimeZone(null); return 0;`));
    const again = f.call(Fixture.program(`return saved("b").orphans().starts();`));
    assert(!again.isError && again.structured["count"].integer == 1 && again.structured["first"].integer == 2,
        again.text);
}
