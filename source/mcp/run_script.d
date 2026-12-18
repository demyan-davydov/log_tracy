//! The tool run_script: a program of the record sets (log_script) over the logs of the server,
//! run while the call waits, under a time of its own counted from its admission to the agent scans
//! (mcp/agent_scans), its scans taking turns by portions; its logs opened, waited for and read as it
//! names them (mcp/script_logs), its answer written before they are let go (mcp/script_answer). A program
//! answers whole or not at all (docs/stories/scripts.md, the plan of scripts, stage 2). It runs in an investigation
//! (mcp/investigations): its fields read through InvestigationReads, which notes the versions seen; what it wrote to
//! them and the zones it gave its logs are saved at once after an answer with no error, or none
//! (InvestigationFields.commit, save), the answer saying which. A run ends (Investigations.end) out of the queue of the
//! scans: the last run of an investigation closed meanwhile lets the investigation's logs go as it ends, which waits
//! for the store's thread, which a busy window holds, and no other run is to wait so.
module mcp.run_script;

import core.time : Duration, minutes, seconds;
import log_script.script_result : ScriptResult;
import log_script.script_limits : ScriptLimits;
import mcp.agent_scans : AgentScans;
import mcp.logs : InvestigationLogs;
import mcp.session : answerBudget;
import log_script.script_run : ScriptOutcome;
import mcp.script_answer : AnswerShape, Saving;
import mcp.log_zones : GivenZone;
import mcp.investigations : quoted, Investigations, InvestigationRun, investigationNameSchema;
import std.typecons : Nullable;
import mcp.investigation_fields : InvestigationFields;
import mcp.mcp_tasks : TaskSettings;
import mcp.session : Caller, Tool, ToolResult;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;

//! What the programs of a server run under; the numbers are first guesses
struct ScriptSettings
{
    Duration time = 10.minutes; //!< of a program, from its turn of the agent scans: against one without end
    Duration queue = 30.seconds; //!< the longest a call waits for that turn
    ScriptLimits limits; //!< of memory, stack, strings, predicates
    size_t rows = 20; //!< of a record set shown, unless the call says
    size_t budget = answerBudget; //!< characters of the rows of an answer (mcp/session)
}

//! The most bytes of a program
enum size_t maxScriptBytes = 64 << 10;

//! The most rows of a record set a call may ask for
enum size_t maxRows = 200;

//! The most characters of a text value of a record or a row an answer may be asked to show (max_chars); a program
//! reads one whole by materialize
enum size_t maxValueChars = 20_000;

//! @returns the tool run_script over the logs of `logs`, its programs taking turns with the scans
//!   of `scans`, the times of records written in `zone` (a time and a table of a program in UTC),
//!   what its programs keep between calls in `investigations`: the investigations of the server, their fields and zones of files; `home`, the
//!   folder ~/ of a path stands for (openLog, mcp/arguments.resolvePath). A call may become a task of MCP, for the
//!   time of its turn and its program (Tool.taskLimit); its description tells how, by `tasks`: those of the server
Tool runScriptTool(InvestigationLogs logs, AgentScans scans, immutable TimeZone zone, ScriptSettings settings,
    Investigations investigations, string home, TaskSettings tasks)
{
    import mcp.session : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    auto runner = new ScriptRunner(logs, scans, zone, settings, investigations, home);
    Tool tool = {
        name: "run_script", title: "Run a program over logs",
        description: description(settings.time, settings.limits.tableRows, tasks),
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "investigation": ` ~ investigationNameSchema("The investigation the program runs in (create_investigation): its fields are the program's investigation")
                ~ `,
            "script": {"type": "string", "description": "The body of a function of JavaScript, ending with return"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 20,
                "description": "The most records of a set to show"},
            "max_chars": {"type": "integer", "minimum": 1, "maximum": 20000, "default": 300,
                "description": "The most characters of a text value of a record or a row shown; the rest is cut"}},
            "required": ["investigation", "script"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "kind": {"type": "string", "enum": ["records", "record", "table", "time", "windows", "spans", "number",
                "null", "text", "boolean", "array", "object", "log", "error"]},
            "text": {"type": "string"}, "flag": {"type": "boolean"}, "parts": {}, "truncated": {"type": "boolean"},
            "logId": {"type": "integer"}, "count": {"type": "integer"}, "first": {"type": "integer"},
            "last": {"type": "integer"}, "firstTime": {"type": "string"}, "lastTime": {"type": "string"},
            "records": {"type": "array", "items": {"type": "object"}}, "shown": {"type": "integer"},
            "more": {"type": "integer"}, "value": {"type": "number"},
            "record": {"type": "integer"}, "row": {"type": "object"}, "utc": {"type": "string"},
            "ms": {"type": "number"}, "fields": {"type": "array", "items": {"type": "object"}},
            "rows": {"type": "array", "items": {"type": "object"}},
            "ranges": {"type": "array", "items": {"type": "object"}}, "computedTo": {"type": "integer"},
            "whileLoading": {"type": "array", "items": {"type": "integer"}}, "goneBefore": {"type": "integer"}, "renumbered": {"type": "boolean"},
            "trimmed": {"type": "array", "items": {"type": "integer"}},
            "unaligned": {"type": "array", "items": {"type": "integer"}}, "undecided": {"type": "boolean"},
            "error": {"type": "object", "properties": {"kind": {"type": "string"}, "message": {"type": "string"},
                "where": {"type": "string"}, "hint": {"type": "string"}, "line": {"type": "integer"},
                "column": {"type": "integer"}, "code": {"type": "string"}}},
            "saved": {"type": "object", "properties": {"investigation": {"type": "string"},
                "fields": {"type": "array", "items": {"type": "string"}},
                "deleted": {"type": "array", "items": {"type": "string"}},
                "zones": {"type": "array", "items": {"type": "string"}}}},
            "notSaved": {"type": "string"},
            "opened": {"type": "array", "items": {"type": "object"}},
            "notes": {"type": "array", "items": {"type": "string"}}}}`),
        investigationArgument: "investigation",
        codeArgument: "script",
        taskLimit: settings.queue + settings.time,
        annotations: ToolAnnotations(false, false, false),
        run: (const JSONValue arguments, CallContext context) => runner.call(arguments, () => context.cancelled,
            context.caller),
    };
    return tool;
}

// What the model is told of the tool: its calls, with the time a program has, and how a call that runs long answers
// a client that takes tasks of MCP (`tasks`)
private string description(Duration time, size_t tableRows, TaskSettings tasks)
{
    import std.format : format;

    return "Run a short JavaScript program over logs and get one answer. It runs in an investigation "
        ~ "(create_investigation first, one a question): `investigation` in the program is the investigation's object, its fields kept between "
        ~ "its programs (see below). The program "
        ~ "is the body of a function: it ends with `return` of what you need: a record set, a record, a time, a "
        ~ "table, windows of time, spans, a number, a string, true, false, null, or arrays and objects of these "
        ~ "nested as you like (a record or a set inside is shown and kept as itself). Write one program per "
        ~ "question, branch inside it and return everything you need at once ({total: s.count(), first: s.at(0), "
        ~ "top: s.topMessages(5)}); return when your judgement is needed. Calls are "
        ~ "synchronous, no await; no network or console, and no files but the logs it opens. "
        ~ format!"It runs for %s at most, sharing the threads of the scans with the programs of all agents. "(
            timeText(time))
        ~ format!"If your client takes tasks of MCP, a call that runs longer than %s answers by a task (tasks/get); "(
            timeText(tasks.answerWithin))
        ~ format!"its result is kept %s after it ends.\n"(timeText(tasks.keep))
        ~ "  openLog(\"/path/a.dlt\")      opens a log file of this machine, its format detected, ~/ for the home "
        ~ "folder; openLog(path, \"text\") in the format of that id (a format list_tabs or the answer of a log names). "
        ~ "The log is the investigation's from then on, until close_log or close_investigation: keep it in a field "
        ~ "(investigation.ecu = openLog(path)) "
        ~ "and the later programs read investigation.ecu. A file already open in Log Tracy (as a log of any investigation, or a tab) in the format asked is "
        ~ "not read again. A program opens 8 at most; the answer names them with their ids. A log loads after "
        ~ "openLog returns: its sets hold the records loaded so far, none at first; investigation.log.waitLoaded() "
        ~ "before reading all of it\n"
        ~ "A record set has no index: count() it (length too), narrow it with where(), page it with slice(from, to) "
        ~ "as an array's (slice(-10): the last 10); a small one is walked as an array: for (const r of set.slice(0, 50)) "
        ~ "r.record, r.values.payload (the values by the ids of the columns; a time reads as its ISO text, t.slice(11, "
        ~ "19), and counts as milliseconds, t2 - t1). The "
        ~ "answer of a set is its count, its first and last records, its records as intervals (for add_finding) and the "
        ~ "first `limit` of them, a long text cut at `max_chars` (300): read one record whole with a larger one. "
        ~ "An answer is JSON of its own form (kind, parts, notes, records): in JS the value is as the program made "
        ~ "it (c.started, not c.parts.started). Examples:\n"
        ~ "  return investigation.log = openLog(\"/logs/a.dlt\");\n"
        ~ "  return investigation.log.records().where(col(\"level\").eq(\"error\").and(text(re(\"timeout\", \"i\"))));\n"
        ~ "  const net = investigation.log.records().where(col(\"tag\").eq(\"Net\"));\n"
        ~ "  return net.where(text(re(\"retry\"))).count();\n"
        ~ "  const crash = investigation.log.records().first(text(re(\"FATAL\"))).at(0);\n"
        ~ "  return investigation.log.records().before(crash).last(col(\"level\").eq(\"error\"), 5);\n"
        ~ "Recipes (`app` is the column of the program: app, tag, process or program, as log.columns() tells):\n"
        ~ "  what changes over a log, the first program to run on a log you look into a fault in:\n"
        ~ "    return changes(investigation.log.records(), {per: \"app\"});\n"
        ~ "  changes(set, {per, slices, top}) cuts the set into 8 parts of as many records and gives the messages "
        ~ "(templates, apart for each value of `per`) that started (none in the first two parts), stopped (none in the "
        ~ "last two), changed (counts by part far from even; the messages of a program in the same parts are one row, "
        ~ "`alike` the others), with their counts by part and first and last records; and the values of `per` silent "
        ~ "long before the end, paused (quiet far longer than their usual gap, then on again), restarted (a new pid). "
        ~ "A message steady over the whole log is in none of them: a lead to look into, not a verdict\n"
        ~ "  the rare messages: for (const m of set.topMessages(50, {least: true})) m.template, m.count, m.first "
        ~ "(a record number), m.records (a set)\n"
        ~ "  how a message goes over time (a steady rate is background, a change is news):\n"
        ~ "    return investigation.log.records().where(text(re(\"timed out\"))).histogram(60000);\n"
        ~ "  the requests with no answer: requests.notFollowedBy(answers, 5000), keyed as blocks() takes it\n"
        ~ "The fields of the investigation: investigation.errors = set keeps a value for the later programs of the investigation, read as "
        ~ "investigation.errors (`return investigation.errors.slice(20, 40);`, investigation.errors.where(...)); return investigation.errors = set to "
        ~ "see it too. The fields are saved as the program ends, all at once, only if it ended well and its "
        ~ "answer is no error; else none is. A field assigned before it is read is saved; one read is saved if it "
        ~ "changed, in place too (investigation.list.push(x)); delete investigation.x or investigation.x = undefined deletes it; null is a "
        ~ "value. Sets of the fields are found as the program ends, within its time. A value no field keeps "
        ~ "(a function, a cycle) saves none of them, the answer says "
        ~ "why. Two programs of an investigation that read and write the same field at once: the later is told to run "
        ~ "again. The fields of an investigation are not another's. "
        ~ "A set kept as found goes on with its log: read again it gives its records "
        ~ "and those written since, the new ones alone read (cut by first, last or slice, it is found anew). "
        ~ "To compare with later, keep a list: `investigation.old = errors.snapshot()` stays the records it had, so "
        ~ "`errors.difference(investigation.old)` is what came since. A list, a record, spans and a table with record "
        ~ "sets (groupBy, topMessages) are kept by their numbers, a log by its id; every set goes stale when its log "
        ~ "is let go or read anew (reading the field then fails: find the records "
        ~ "again); spans of a log still written are marked as such when read: find them again. A number, a time and a "
        ~ "table of values, a string and windows of time are kept by their value and outlive the log. An array or "
        ~ "an object is kept as it was: read again with its sets and records, it fails "
        ~ "as a whole once one of them is stale. The fields of all investigations of the server, those of other clients too, have one limit and none "
        ~ "is dropped to make room: list_investigations tells them and their weight, delete what you don't need or "
        ~ "close_investigation an investigation you are done with. A field written over a log still loading is of what it had then, "
        ~ "the answer says so.\n"
        ~ "An answer says for each log the records it was computed over, and those the log has now if it has "
        ~ "others; of a log read by a field of a list, a table or spans too, none past those they were found in, so that a program "
        ~ "going on from that end misses none; windows of time are of no records and bound none. An error names no ranges. A big answer shows no rows of the later sets, then no later items: return less, or keep it in a "
        ~ "field and read it in parts.\n"
        ~ "  a log                      not a set; its records are "
        ~ "log.records(), all of them (log.records(from, to): those numbered [from, to), to excluded; "
        ~ "log.recordsAt([{first, end}, ...]): those of the intervals). Its properties: "
        ~ "id(), count() (how many records it has), growing() (more may come: a stream, a file written on "
        ~ "or not read whole), firstRecordNumber() (of a stream, those before it are gone), columns() ("
        ~ "each with its id, title, kind, time, values of a level or an enumeration), timeKind() (absolute, local, localnoyear, sinceboot, "
        ~ "none), timeZone(), setTimeZone(minutes)\n"
        ~ "  set.log()                  the log of a set\n"
        ~ "A set is a description: no record is read until a value is asked of it (count(), at(), rank(), a time, a "
        ~ "table, the return), and then the whole chain is done at once: where(p).count() builds no list, "
        ~ "where(p).slice(0, 5) stops at the fifth record, a set used in two places is read once. Of a set you have "
        ~ "(a field of the investigation, row.records of a group) and a predicate, write known.where(p): the records of known alone are "
        ~ "read, not the log\n"
        ~ "  set.where(predicate)       the records of a set a predicate matches\n"
        ~ "  set.count()                how many records a set has: a plain number\n"
        ~ "  col(\"id\")                  a column (log.columns() tells the ids), with\n"
        ~ "    .eq(v, {ignoreCase}), .ne(v, {ignoreCase}), .in([v, w], {ignoreCase}), .contains(v, {ignoreCase}), "
        ~ ".range(min, max), "
        ~ ".matches(re(...))\n"
        ~ "  text(re(...))              a regular expression in the text of the record\n"
        ~ "  re(\"pattern\", \"flags\")     a regular expression of the portable dialect; flags i, s, m\n"
        ~ "  p.and(q), p.or(q), p.not() predicates joined\n"
        ~ "  set.slice(from, to)        the records of a set from the position `from` to the one before `to`, as an "
        ~ "array's slice: to page through it; to left out: to the end; below 0: from the end (slice(-10) the last 10)\n"
        ~ "  set.snapshot()             the records of a set read now, as a set of its own, a list of those records: "
        ~ "it grows no more; a set built of very many steps (a loop that grows it) has to be fixed on the way\n"
        ~ "  set.first(p, n), set.last(p, n) the first / last n (1 if left out) records of a set p matches; the "
        ~ "scan stops at them; set.first(), set.last(5) of all the set\n"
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
        ~ "  set.at(k)                  the record at the position k of a set (below 0 from the end: at(-1) the "
        ~ "last), or null\n"
        ~ "  set.materialize([\"id\", …]) a table of the record and the values of these columns of each record "
        ~ format!"(none named: all), a set of %s records at most: slice() a bigger one\n"(tableRows)
        ~ "  table.slice(from, to)      the rows of a table from the position `from` to the one before `to`, as set.slice\n"
        ~ "  set.groupBy(key)           a table: a row a value of the key, in the order of their first records: its "
        ~ "fields (col.<id> of a column, value of a regular expression), count, records (the records of the group); "
        ~ "the records without the key a last row of none. A key: a column \"app\", columns [\"ecu\", \"app\"], or a "
        ~ "regular expression and its group, a number or a name: groupBy(re(\"user=(\\\\w+)\"), 1), "
        ~ "{column: \"payload\"} to look in a column, not the text of the record\n"
        ~ "  set.distinct(key)          the same without records\n"
        ~ "  set.topMessages(n, {per, least}) the n most frequent messages, numbers, hex and base64 left out "
        ~ "(template \"retry # of #\"): template, count, records, filled (the template with the values put back: "
        ~ "one value of a # in all its records the value, up to 8 \"{0|5}\", more \"#\"; a value past 40 units cut, "
        ~ "with \"…\" after it; {, |, }, # of a value not "
        ~ "escaped), varying (the # of more than 8 values, numbered from 1 among the # of values, a # written in the text not counted: "
        ~ "\"#2: >8 values, 3..42000\", the least and the most of numbers; then notes: places past #64 not summed up, "
        ~ "records of another count of places left out; joined by \"; \", \"\" if none; a run of base64 is one value, "
        ~ "even of several words); {least: true}: the least frequent (a rare "
        ~ "message is often the one); {per: \"app\"} or {per: [\"ecu\", \"app\"]}: a message counted apart for each app, a column "
        ~ "of the row each; n rows in all, not n for each app\n"
        ~ format!"  set.extract(re, group, {column}) a row a record the group is found in: record, value; a set of %s "(
            tableRows)
        ~ "records at most: slice() a bigger one\n"
        ~ "  set.histogram(stepMs, {origin}) how many records a step of time, the steps with records: time, count; "
        ~ "from the first record of the set; {origin: 0}: from midnight UTC (of a log of a time since boot: from "
        ~ "boot), or from a time. The time of a step UTC, of a log of a time since boot milliseconds since boot\n"
        ~ "  table.count(), table.at(k) how many rows; the row k as an object of its fields, or null: "
        ~ "row[\"col.app\"], row.count, row.records (a record set like any other: count(), at(0), not a number), "
        ~ "row.first and row.last (the numbers of the first and the last record of its set), a time an object of "
        ~ "time, a time since boot milliseconds, no value null. A table is walked as an array of such rows: for "
        ~ "(const row of t), t.map(...), t.filter(...), t.rows, t.length; "
        ~ "a field is read once, as the program first asks for it\n"
        ~ "  table.sortBy(field, {descending}) the rows by a field, stable, no value last: "
        ~ "sortBy(\"count\", {descending: true}).slice(0, 10) the top 10\n"
        ~ "  set.firstTimeUtc(), set.lastTimeUtc()   the time of the first / last record of a set with one, as "
        ~ "UTC as its log can tell it, or null (a log whose time is since boot alone has none): an object shown as a "
        ~ "time; in arithmetic it is milliseconds since 1970 with a fraction: t2 - t1 is the milliseconds between, "
        ~ "+t the number (t1 === t2 compares the objects: compare +t1 === +t2); JSON.stringify writes it as the "
        ~ "answer does, UTC text\n"
        ~ "  set.timeExtentUtc()         the least and the most time of the records of a set (not of the first and the "
        ~ "last: a log glued from several or of several ECUs goes back in time), exact over every record of the set the "
        ~ "log had: {min, max, from, to}. min, max: times as above. from, to: the first and the last record of the LOG "
        ~ "read (not of the set): to below the last record of the log now means it grew since (log.waitLoaded() "
        ~ "first for a whole log); from above 0 means the records before it were gone (a stream keeps its latest "
        ~ "ones). Null: the whole answer for a log whose time is since boot alone; min and max when no record of the "
        ~ "set has a time; from and to when the log had no record\n"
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
        ~ "its log: other.records().within(log.records().where(text(re(\"restart\"))).around(5000, 5000)) "
        ~ "the records of the other log within 5 s of a restart in log\n"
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
        ~ "log.records().blocks(text(re(\"req id=\")), text(re(\"resp id=\")), {key: re(\"id=(\\\\d+)\"), group: 1, "
        ~ "maxSpanMs: 2000}).overLimit() the requests answered after 2 s\n"
        ~ "  set.gapRuns(gapMs, {key, group, column}) spans: the runs of records of a set with at most gapMs between "
        ~ "neighbours (with a key, of each value apart)\n"
        ~ "  spans.count(), spans.at(k), spans.slice(from, to) how many; the span k, {first, length, start, "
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
        ~ "joined: other.records().within(sessions.windows()) the records of the other log during any of the sessions "
        ~ "(during each: walk sessions.at(k) and timeWindow(start, +start + duration + 0.001)). Of a log whose clock goes back, within(spans) and "
        ~ "within(spans.windows()) of it differ\n"
        ~ "Of a log still written an unclosed block may close and a run go on: the answer says so.\n"
        ~ "Times of two logs are related as isTimeComparable says; if they can't be, the answer says so.\n"
        ~ "  log.setTimeZone(minutes)   gives the log (all of it; of a set found: set.log().setTimeZone) the zone "
        ~ "its times are written in, minutes east of UTC (120: UTC+2; -300: UTC-5), or null: as the log says. From "
        ~ "then on, in this program and the next ones of its investigation, its times are UTC by it (firstTimeUtc, tables, "
        ~ "isTimeComparable); times and tables found before stay as they were, sets hold. The zone is of the file "
        ~ "for the investigation, saved with its fields (a program whose fields are not saved keeps none); other investigations "
        ~ "and the app don't see it. A log written in UTC may take one "
        ~ "too (a device that wrote its local time); one without a year or of a time since boot may not. The rows of "
        ~ "records in answers still write the time as the log does. Ask the user the zone, "
        ~ "don't guess it\n"
        ~ "  log.timeZone()             the zone of the log in minutes east of UTC: 0 for a log written in "
        ~ "UTC; null if none is given to a log of a local time, or it can't take one\n"
        ~ "The times of records are written in the zone of the user with its offset (a "
        ~ "local time of a log, of no zone, without one); a time of a program and the times of a table in UTC, its durations in milliseconds. \n"
        ~ "  openLogById(7)             the log of that id: a tab of the user (its id in list_tabs, not "
        ~ "the place of the tab), or a log of an investigation (log.id()); it becomes this investigation's too\n"
        ~ "  tab(7)                     a tab of the user while shared: tab(7).filter() the predicate of its "
        ~ "filter, as the tab shows records (openLogById(7).records().where(tab(7).filter())); "
        ~ "tab(7).selectedIndexes(), tab(7).anchorIndexes() the records the user selected, anchored, as an array of "
        ~ "intervals {first, end} (record numbers, end excluded), the first ones only of very many: s.hasMore if "
        ~ "there are more, s.count the records in all; read once a program, as they were then; their records are "
        ~ "openLogById(7).recordsAt(s); tab(7).activeIndex() the record of the row the user picked last, or null. "
        ~ "Numbers only: the log is not taken\n"
        ~ "  log.attachments()          the files sent inside a log (DLT; [] for other formats): an array of {id, name, "
        ~ "date, size, packets, received, inTurn, state (complete, incomplete: packets missing, sending: the log still "
        ~ "loads, failed: the sender reported error and osError), record and lastRecord (the records that carried it: "
        ~ "log.recordsAt([{first: a.record, end: a.lastRecord + 1}])), serial, kind (\"LZ4 archive\"), logFormat (the "
        ~ "format that reads it as a log)}, a field left out when not known. Its first bytes are read for its kind\n"
        ~ "  log.openAttachment(id)     the file of that id as a log of the investigation, its format detected (or "
        ~ "openAttachment(id, \"dlt\")): a log with all its methods, counted in the 8 a program opens; another format is another log; an "
        ~ "archive (one file compressed by gzip is none) or a file still sending is refused, an incomplete one is its bytes up to its first missing packet\n"
        ~ "  log.waitLoaded({timeout})  waits until a log is loaded; log.waitRecords(n, {timeout}) until it has records "
        ~ "up to #n-1 (a stream, a log loading). timeout in milliseconds, 60000 "
        ~ "at most and by default. true: it did; false: the time ran out, or the log won't grow any more. "
        ~ "log.loading(): true while it loads (a stream: while what it had at first is read; false for a log lost "
        ~ "or failed while loading, which loads no further; growing() tells whether "
        ~ "more may come). count(), growing() and firstRecordNumber() read the log, as every value of it does: a "
        ~ "log still loading is read as far as it is loaded\n"
        ~ "  set.waitFirst({timeout})   the first record of a set; while it has none, waits for one to be written "
        ~ "(a stream, a log being written), looking at what is new alone; null if the time ran out or none can come. "
        ~ "A set with records already answers at once: wait for those after a record seen, "
        ~ "errors.after(seen).waitFirst(). Not of a set cut by first, last or slice, nor of one found already "
        ~ "(snapshot(), a field kept of a snapshot, a group, timeRange, within, precededBy and the like, spans.starts() and ends(), "
        ~ "timeRangeBootMs of a log whose time is since boot) or before a record\n"
        ~ "After a wait (waitFirst, waitLoaded, waitRecords) the program sees every log as it is by then: a set "
        ~ "described before counts what came since, count() may differ and positions move if the head of a stream "
        ~ "went. Numbers, records and tables you got stay as they were, and a set found already (as above) is "
        ~ "a list of those records: errors.difference(old) are the errors new since, all.difference(old) every "
        ~ "record but those. The range of an answer is of the last read of a log; if it was shorter before a wait, the "
        ~ "answer says up to where it was read then: go on from there for what you got before the wait. "
        ~ "While it waits the program holds no log: a stream may take the room of its earlier "
        ~ "records, and the answer says if some are gone\n"
        ~ "A log still loading is read as far as it is loaded, and the answer says so (whileLoading: the logs read so). "
        ~ "For an answer that must cover all of it, call log.waitLoaded() first; if it gives false (60 s past), answer "
        ~ "of what is loaded or return log.loading() and run again later, not waiting in a loop. Until a log is loaded "
        ~ "a query by time reads all that is loaded, each run anew: once loaded it is quick. A program over a stream may stop "
        ~ "because the stream needs the room of the records it reads: run it again, narrower. A wrong argument "
        ~ "throws an error the program may catch (e.name === \"BadArgument\", e.where, e.hint); other errors end it.";
}

// How a run ended, for what its answer says of its logs: an answer that is an error (of the program or of its
// answer), past its time or not
private imported!"mcp.script_logs".RunEnd runEnd(in ToolResult result, in imported!"log_script.script_run".ScriptOutcome outcome)
{
    import log_script.script_error : ScriptErrorKind;
    import mcp.script_logs : RunEnd;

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

    // The answer of run_script; `cancelled`: of the call; `caller` makes it
    ToolResult call(const JSONValue arguments, bool delegate() cancelled, Caller caller)
    {
        import core.time : MonoTime;
        import mcp.arguments : Arguments;
        import mcp.session : ToolError;
        import std.format : format;

        auto args = Arguments(arguments, ["investigation", "script", "limit", "max_chars"]);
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
        import mcp.script_answer : AnswerShape, errorAnswer, valueAnswer;
        import mcp.script_logs : ScriptLogs;
        import mcp.session : ToolError;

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
            import mcp.script_answer : noteRest, noteSaving;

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
            investigation.zones.give(zone.path, zone.minutes);
            saving.zoned ~= zone.path;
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
        InvestigationFields fields;
        Investigations investigations;
        Rebindable!(immutable TimeZone) zone; // of the user: UTC unless set

        // A fixture of the server `name` with the investigation "t", the one of program()
        static Fixture make(string name)
        {
            Fixture f;
            f.base = ToolFixture.make("run_script_" ~ name);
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
    const code = `const log = openLog(` ~ JSONValue(path).toString ~ `); return log.waitLoaded({timeout: 5000}) `
        ~ `? log.records().count() : -1;`;
    const result = f.call(Fixture.program(code));
    assert(!result.isError, result.text);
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
    const formats = f.call(Fixture.program(`const p = [` ~ paths ~ `]; for (let i = 0; i < 8; i++) openLog(p[i]); `
            ~ `openLog(p[0], "dlt"); return 0;`));
    assert(formats.isError && formats.structured["error"]["message"].str.canFind("8"),
        "a file opened in another format is another log: the ninth, " ~ formats.text);
}

@("run_script: waiting on a loading log: false once the time is out; its records, once as many as asked, are read")
unittest
{
    auto f = Fixture.make("wait");
    scope (exit)
        f.close();
    const id = f.openLoading(20);
    const timed = f.call(Fixture.program(`return openLogById(` ~ id ~ `).waitLoaded({timeout: 100}) ? 1 : 0;`));
    assert(!timed.isError && timed.structured["value"].integer == 0, timed.text);
    const part = f.call(Fixture.program(`return openLogById(` ~ id ~ `).loading() === true ? 1 : 0;`));
    assert(!part.isError && part.structured["value"].integer == 1, part.text);
    const enough = f.call(Fixture.program(`const log = openLogById(` ~ id ~ `); const s = log.records(); `
            ~ `return log.waitRecords(20, {timeout: 1000}) ? s.count() : -1;`));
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
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).waitRecords(1000, {timeout: 50000}) ? 1 : 0;`));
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
    const none = f.call(Fixture.program(`return openLogById(` ~ id ~ `).waitRecords(20, {timeout: 100}) ? 1 : 0;`));
    assert(!none.isError && none.structured["value"].integer == 0, none.text);
    f.growStream(id, 10, 20);
    const came = f.call(Fixture.program(`return openLogById(` ~ id ~ `).waitRecords(20, {timeout: 1000}) ? 1 : 0;`));
    assert(!came.isError && came.structured["value"].integer == 1, came.text);
}

@("run_script: after a wait the answer prints a record come since, and the range is of the last read")
unittest
{
    auto f = Fixture.make("wait_answer");
    scope (exit)
        f.close();
    const stream = timedStream(f);
    const program = "const log = openLogById(" ~ stream ~ "), had = log.count(); log.setTimeZone(0); "
        ~ "log.waitRecords(20, {timeout: 5000}); return had === 10 && log.count() === 20 ? log.records().at(15) : 'no';";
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
        ~ "log.waitRecords(20, {timeout: 5000}); return seen;";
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
        ~ "log.waitRecords(20, {timeout: 5000}); return investigation.x;";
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
        ~ "log.waitRecords(20, {timeout: 5000}); return had;";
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
        ~ "log.waitRecords(20, {timeout: 5000}); log.firstRecordNumber(); return had;";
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
        ~ "log.waitRecords(20, {timeout: 5000}); return old;";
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
        ~ "log.waitRecords(20, {timeout: 5000}); return log.records();";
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
        ~ "log.waitRecords(20, {timeout: 5000}); return first;";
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
        ~ "log.setTimeZone(0); log.waitRecords(20, {timeout: 5000}); return first;";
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
        ~ `log.waitRecords(20, {timeout: 5000}); return s;`;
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
        const program = `const old = openLogById(` ~ a ~ `), spans = old.records().blocks(text(re("AA")), text(re("BB"))), `
            ~ `table = old.records().groupBy(re("#(..)"), 1), first = old.records().at(0), log = openLogById(` ~ stream ~ `); `
            ~ `log.setTimeZone(0); log.waitRecords(20, {timeout: 5000}); return ` ~ returned ~ `;`;
        const result = whileWaiting(f, Fixture.program(program), () {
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
    const program = "const log = openLogById(" ~ stream ~ "), s = log.records(), seen = s.at(s.count() - 1); "
        ~ "log.setTimeZone(0); return s.after(seen).waitFirst({timeout: 5000});";
    const came = whileWaiting(f, Fixture.program(program), () => growTimed(f, stream));
    assert(!came.isError && came.text.startsWith("Record #10 of log " ~ stream), came.text);
    assert(came.structured["ranges"].array[0]["to"].integer == 20, came.structured.toString);
    const none = f.call(Fixture.program(`return openLogById(` ~ stream ~ `).records().after(19).waitFirst({timeout: 300});`));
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
            `return openLogById(` ~ id ~ `).records().where(text(re("nothing"))).waitFirst({timeout: 50000});`));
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

@("run_script: max_chars cuts a text value of a row, 300 by default")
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
    f.settings.limits.passGroups = 10;
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().groupBy(re("line (\\d+)"), 1);`));
    const error = result.structured["error"];
    assert(result.isError && error["kind"].str == "memory" && error["where"].str == "groupBy", result.text);
    assert(result.text.canFind("more than 10 groups in one pass"), result.text);
    f.settings.limits.passGroups = 100;
    assert(!f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().groupBy(re("line (\\d+)"), 1);`)).isError);
}

@("run_script: a program of an investigation the user closed stops, its call told the user's words")
unittest
{
    import mcp.investigations : ClosedBy;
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
    assert(closed && error == `The user closed investigation "t" in Log Tracy and stopped its program. Do not create it`
        ~ ` again or go on with its question unless the user asks you to`, error);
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
        import mcp.script_logs : zonesGiven;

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
    assert(!answer.isError && answer.text.startsWith("20\nLog " ~ id ~ ": computed over records [#0, #20), as far as it "
        ~ "was loaded") && answer.text.canFind("log.waitLoaded() first"), answer.text);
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
    assert(saved.text.canFind("This run read log " ~ id ~ " while it was loading (records [#0, #20)): the fields it "
        ~ "saved may be of what it had then"), saved.text);
    const loaded = f.openText(5);
    const plain = f.call(Fixture.program(`investigation.m = openLogById(` ~ loaded ~ `).count(); return 1;`));
    assert(!plain.text.canFind("while it was loading"), plain.text);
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
    assert(late.text.canFind("Log " ~ id ~ ": read as far as it was loaded")
        && late.text.canFind("the log is still loading: run again once it is loaded"), late.text);
}

@("run_script: a stream that goes on is said with the answer")
unittest
{
    auto f = Fixture.make("stream");
    scope (exit)
        f.close();
    const id = f.openStream(5);
    const result = f.call(Fixture.program(`return openLogById(` ~ id ~ `).count();`));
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
    assert(runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init)
        .description.canFind("10 minutes at most"));
}

@("runScriptTool: a call may become a task of MCP for its turn and its program; the description says how")
unittest
{
    import mcp.mcp_tasks : TaskSettings;

    auto f = Fixture.make("task");
    scope (exit)
        f.close();
    ScriptSettings settings;
    const tool = runScriptTool(f.logs, f.scans, UTC(), settings, f.investigations, null, TaskSettings.init);
    assert(tool.taskLimit == settings.queue + settings.time);
    assert(tool.description.canFind("runs longer than 10 s answers by a task")
        && tool.description.canFind("its result is kept 10 minutes after it ends"), tool.description);
}

@("run_script: its description tells the investigation, its fields and slice")
unittest
{
    auto f = Fixture.make("description_values");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    assert(tool.investigationArgument == "investigation", "its investigation named for the journal of the window");
    foreach (word; ["create_investigation", "investigation.errors = ", "delete investigation.", ".slice(", "list_investigations", "close_investigation", "close_log"])
        assert(tool.description.canFind(word), word);
    foreach (word; ["saved(", "`name`", "forget_value", "list_values", "investigations of the session", "in the session", "sessions and the app"])
        assert(!tool.description.canFind(word), word);
    assert(tool.description.canFind("investigations of the server"), "one limit of the fields, every client's");
    assert("investigation" in tool.inputSchema["properties"].object && "name" !in tool.inputSchema["properties"].object
        && "saved" in tool.outputSchema["properties"].object && "notSaved" in tool.outputSchema["properties"].object);
}

@("run_script: its description tells the time since boot of DLT, of each ECU its own, and JSON of a time")
unittest
{
    auto f = Fixture.make("description_boot");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    foreach (word; ["timestamp of DLT", `where(col("ecu")`, "JSON.stringify"])
        assert(tool.description.canFind(word), word);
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

@("run_script: intervals kept in a field weigh under a kilobyte and give the same records to a later program")
unittest
{
    import mcp.investigation_fields : InvestigationField;

    auto f = Fixture.make("packed_field");
    scope (exit)
        f.close();
    const id = f.openText(100);
    const kept = f.call(Fixture.program(`investigation.sel = [0, 10, 20, 30, 40, 50, 60].map(n => ({first: n, end: n + 3}));
        return openLogById(` ~ id ~ `).recordsAt(investigation.sel).count();`));
    assert(!kept.isError && valueLine(kept) == "21" && kept.text.canFind(`Saved in investigation "t": sel`), kept.text);
    auto run = f.investigations.begin("t");
    InvestigationField sel;
    assert(f.fields.read(run.id, "sel", sel));
    f.investigations.end(run);
    assert(sel.bytes < 1024, "packed: " ~ sel.bytes.to!string);
    const again = f.call(Fixture.program(`return openLogById(` ~ id ~ `).recordsAt(investigation.sel).count() === 21
        && investigation.sel[6].end === 63 ? 1 : 0;`));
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
    assert(none.canFind(`"boot"`) && none.canFind("t") && none.canFind("create_investigation"), none);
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

@("run_script: two runs of an investigation that read a field and write it: the later one is told to run again")
unittest
{
    import log_script.script_run : ScriptOutcome;

    auto f = Fixture.make("investigation_conflict");
    scope (exit)
        f.close();
    f.call(Fixture.program(`investigation.n = 1; return 1;`));
    // The run reads n; another run writes it meanwhile, as the first program still goes on
    auto run = f.investigations.begin("t");
    scope (exit)
        f.investigations.end(run);
    imported!"mcp.investigation_fields".InvestigationField seen;
    assert(f.fields.read(run.id, "n", seen));
    f.call(Fixture.program(`investigation.n = investigation.n + 1; return 1;`));
    const committed = f.fields.commit(run.id, imported!"mcp.investigation_fields".FieldsCommit(["n": seen.version_],
        [imported!"mcp.investigation_fields".InvestigationWrite("n", false, seen.value)]));
    assert(!committed.ok && committed.why.canFind("run again"), committed.why);
    assert(valueLine(f.call(Fixture.program(`return investigation.n;`))) == "2");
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
    f.call(Fixture.program(`return investigation.s = openLogById(` ~ id ~ `).records().snapshot();`));
    f.growStream(id, 3, 10);
    const count = f.call(Fixture.program(`return investigation.s.count();`));
    assert(count.text.canFind("Log " ~ id ~ ": computed over records [#0, #3); it has [#0, #10) now"), count.text);
    assert(count.structured["ranges"][0]["to"].integer == 3, count.structured.toString);
    const mixed = f.call(Fixture.program(`return investigation.s.count() + openLogById(` ~ id ~ `).count();`));
    assert(mixed.text.canFind("computed over records [#0, #3)"), "the smaller end: " ~ mixed.text);
    f.trimStream(id, 5);
    const gone = f.call(Fixture.program(`return investigation.s.count();`));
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
    const answerFailed = f.call(Fixture.program(`investigation.cut = 1; return openLogById(` ~ id ~ `).records().where(col("nope").eq(1)).count();`));
    assert(answerFailed.isError && f.fieldsOf == ["total", "nothing"], "an answer that is an error saves nothing");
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

@("run_script: its description tells the times, records, tables and fractions of stage 4")
unittest
{
    auto f = Fixture.make("description_stage4");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    foreach (word; ["firstTimeUtc()", "lastTimeUtc()", "timeExtentUtc()", "firstBootTimeMs()", "isTimeComparable(", ".at(",
            ".materialize(", "milliseconds"])
        assert(tool.description.canFind(word), word);
}

@("run_script: its description tells the sets of one log: first, last, union, after, records, rank, timeRange")
unittest
{
    auto f = Fixture.make("description_sets");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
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
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    foreach (word; [".groupBy(", ".distinct(", ".topMessages(", ".extract(", ".histogram(", "table.at(",
            "table.count()", ".sortBy(", "row.records", "a field is read once",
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

@("runScriptTool: its description says the rows a table may have, as the limits are")
unittest
{
    auto f = Fixture.make("description_rows");
    scope (exit)
        f.close();
    ScriptSettings settings;
    settings.limits.tableRows = 50;
    const tool = runScriptTool(f.logs, f.scans, UTC(), settings, f.investigations, null, TaskSettings.init);
    assert(tool.description.canFind("a set of 50 records at most") && !tool.description.canFind("1000"), tool.description);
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
    assert(f.call(Fixture.program(`return investigation.seventh;`)).structured["record"].integer == 7);

    const table = f.call(Fixture.program(`return investigation.rows = openLogById(` ~ id ~ `).records().slice(10, 15).materialize();`,
        `"limit": 2`));
    assert(!table.isError && table.text.startsWith("Table of 5 rows: record") && table.structured["shown"].integer == 2
        && table.text.canFind(`investigation.rows.slice(2, 4)`), table.text);
    const page = f.call(Fixture.program(`return investigation.rows.slice(2, 4);`));
    assert(page.structured["count"].integer == 2 && page.structured["rows"][0]["record"].integer == 12, page.text);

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
    const refused = f.call(Fixture.program(`return openLogById(` ~ id ~ `).records().materialize();`));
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
    const table = f.call(Fixture.program(`return openLogById(` ~ id.to!string ~ `).records().materialize(["time"]);`));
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

@("run_script: its description tells a log is not a set: its records, its properties, the log of a set")
unittest
{
    const text = description(10.seconds, 1000, TaskSettings.init);
    foreach (word; ["openLog(", "openLogById(", "tab(", "not a set", "log.records()", "log.records(from, to)", "count()", "growing()",
            "firstRecordNumber()", "columns()", "timeKind()", "set.log()"])
        assert(text.canFind(word), word);
    assert(!text.canFind("every record of log n"));
}

@("run_script: its description tells the waits, what a set found is after one, and the ranges of kept values and errors")
unittest
{
    const text = description(10.seconds, 1000, TaskSettings.init);
    foreach (word; ["set.waitFirst({timeout})", "After a wait", "a list of those records", "found in",
            "An error names no ranges"])
        assert(text.canFind(word), word);
    assert(!text.canFind("a wait after them is refused"), "a program may wait after a value");
}

@("run_script: neither its description nor its schemas tell partial or a loading answer; a log answered is of its kinds")
unittest
{
    import std.json : JSONType;

    const text = description(10.seconds, 1000, TaskSettings.init);
    assert(!text.canFind("partial") && text.canFind("log.waitLoaded()") && text.canFind("as far as it is loaded"), text);
    auto f = Fixture.make("schema_partial");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), f.settings, f.investigations, null, TaskSettings.init);
    assert("partial" !in tool.inputSchema["properties"].object);
    const output = tool.outputSchema["properties"];
    assert("partial" !in output.object && "loading" !in output.object && "whileLoading" in output.object);
    string[] kinds;
    foreach (kind; output["kind"]["enum"].array)
        kinds ~= kind.str;
    assert(kinds.canFind("log") && !kinds.canFind("loading"), kinds.to!string);
}

@("run_script: its description tells setTimeZone and timeZone")
unittest
{
    auto f = Fixture.make("description_zone");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    foreach (word; [".setTimeZone(", ".timeZone()", "minutes east of UTC"])
        assert(tool.description.canFind(word), word);
}

@("run_script: its description names none of the tools that read records: a program reads them")
unittest
{
    auto f = Fixture.make("description_tools");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
    foreach (going; ["read_records", "get_columns", "count_by", "top_messages", "time_range", "search,"])
        assert(!tool.description.canFind(going), going);
}

@("run_script: its description tells the spans: blocks, gapRuns, their methods, windows joined, kept by numbers")
unittest
{
    auto f = Fixture.make("description_spans");
    scope (exit)
        f.close();
    const tool = runScriptTool(f.logs, f.scans, UTC(), ScriptSettings.init, f.investigations, null, TaskSettings.init);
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
    const near = f.call(Fixture.program(`return openLogById(` ~ b ~ `).records().within(openLogById(` ~ a ~ `).records().around(0, 2000));`));
    assert(!near.isError && near.structured["count"].integer == 2 && !near.text.canFind("not aligned"), near.text);
    const after = f.call(Fixture.program(`return openLogById(` ~ a ~ `).records().notFollowedBy(openLogById(` ~ b ~ `).records(), 1000);`));
    assert(after.structured["count"].integer == 1, after.text);
    const windows = f.call(Fixture.program(`return investigation.w = openLogById(` ~ a ~ `).records().around(0, 2000);`));
    assert(!windows.isError && windows.text.startsWith("2 windows of time")
        && windows.structured["saved"]["fields"][0].str == "w", windows.text);
    const again = f.call(Fixture.program(`return openLogById(` ~ b ~ `).records().within(investigation.w);`));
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

@("run_script: past the budget of an answer sets show no rows, past twice it no more items are listed")
unittest
{
    auto f = Fixture.make("structure_budget");
    f.settings.budget = 200;
    scope (exit)
        f.close();
    const a = f.open("a.log", cast(const(ubyte)[])("(1700000000.000000) can0 123#00\n(1700000010.000000) can0 124#01\n"))
        .to!string;
    const answer = f.call(Fixture.program(`const all = openLogById(` ~ a ~ `).records();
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

    auto f = Fixture.make("attachments");
    scope (exit)
        f.close();
    const id = f.openComplete("a.dlt", attachmentsLog()).to!string;
    const listed = f.call(Fixture.program(`return JSON.stringify(openLogById(` ~ id ~ `).attachments());`));
    assert(!listed.isError, listed.text);
    const text = valueLine(listed);
    assert(text == `[{"id":0,"name":"logs/a.tar.lz4","date":"Mon Nov  3 10:19:51 2025","size":7,"packets":3,`
        ~ `"received":3,"inTurn":3,"state":"complete","record":1,"lastRecord":6,"serial":7,"kind":"LZ4 archive"},`
        ~ `{"id":1,"received":1,"inTurn":0,"state":"incomplete","record":7,"lastRecord":7,"serial":9},`
        ~ `{"id":2,"name":"empty","date":"today","size":0,"packets":0,"received":0,"inTurn":0,"state":"complete",`
        ~ `"record":8,"lastRecord":9,"serial":8},`
        ~ `{"id":3,"name":"part.bin","date":"today","size":9,"packets":3,"received":2,"inTurn":2,"state":"incomplete",`
        ~ `"record":10,"lastRecord":12,"serial":6}]`, text);

    const records = f.call(Fixture.program(`const log = openLogById(` ~ id ~ `), a = log.attachments()[0]; `
        ~ `return log.recordsAt([{first: a.record, end: a.lastRecord + 1}]).count();`));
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

    import core.thread : Thread;
    import core.time : MonoTime, msecs;

    auto f = Fixture.make("open_attachment");
    scope (exit)
        f.close();
    const id = f.open("outer.dlt", nestedLog(buildDltMessage() ~ buildDltMessage() ~ buildDltMessage())).to!string;
    const result = f.call(Fixture.program(`const inner = openLogById(` ~ id ~ `).openAttachment(0); `
        ~ `investigation.inner = inner; return inner.id();`));
    assert(!result.isError, result.text);
    const innerId = valueLine(result).to!uint;
    const deadline = MonoTime.currTime + 3000.msecs;
    while (!f.logs.info(innerId).state.loaded && MonoTime.currTime < deadline)
    {
        f.store.dispatchEvents(); // its load is followed from there
        Thread.sleep(1.msecs);
    }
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
    assert(archive.isError && archive.text.canFind("is an archive (LZ4 archive): it can't be opened as a log"),
        archive.text);

    // Its 6 bytes of 9 came: read as plain text, the answer says how much of it there is
    const part = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(3).id();`));
    assert(!part.isError, part.text);
    assert(part.text.canFind("attachment 3 of log " ~ id ~ ", incomplete: bytes [0, 6) of 9"), part.text);
    assert(!part.structured["opened"][0]["attachmentOf"]["whole"].boolean);
}

@("run_script: the description tells log.attachments() and log.openAttachment(id)")
unittest
{
    import std.algorithm.searching : canFind;

    const text = description(10.seconds, 1000, TaskSettings.init);
    assert(text.canFind("log.attachments()") && text.canFind("log.openAttachment(id)"), text);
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
    assert(listed.text.canFind("Log " ~ id ~ ": its attachments listed while"), listed.text);

    const sending = f.call(Fixture.program(`return openLogById(` ~ id ~ `).openAttachment(3);`));
    assert(sending.isError && sending.text.canFind("attachment 3 of log " ~ id ~ " is still sending: 2 of 3 packets "
        ~ "so far; log.waitLoaded() first"), sending.text);
}

@("run_script: a file sent in a log opened as a log counts in the 8 logs a program opens")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : write;
    import std.json : JSONValue;
    import std.path : buildPath;

    auto f = Fixture.make("attachment_limit");
    scope (exit)
        f.close();
    const id = f.open("outer.dlt", nestedLog(buildDltMessage())).to!string;
    string code;
    foreach (i; 0 .. 8)
    {
        const path = buildPath(f.folder, i.to!string ~ ".log");
        write(path, "one\n");
        code ~= `openLog(` ~ JSONValue(path).toString ~ `); `;
    }
    const refused = f.call(Fixture.program(code ~ `return openLogById(` ~ id ~ `).openAttachment(0).id();`));
    assert(refused.isError && refused.text.canFind("a program opens at most 8 logs"), refused.text);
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
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make("attachments_listed_then_read");
    scope (exit)
        f.close();
    const id = f.openGrowing(attachmentsLog(), 13, new DltFormat()).to!string;
    const program = "const log = openLogById(" ~ id ~ "), files = log.attachments(); "
        ~ "log.waitLoaded({timeout: 5000}); log.count(); investigation.files = files; return files.length;";
    const result = whileWaiting(f, Fixture.program(program), () => f.endLoad(id));
    assert(!result.isError, result.text);
    assert(result.text.canFind("Log " ~ id ~ ": its attachments listed while"), result.text);
    assert(result.text.canFind("This run listed the files sent in log " ~ id ~ " while it was loading"), result.text);
    assert(!result.text.canFind("This run read log " ~ id), "its records were read once loaded: " ~ result.text);
}
