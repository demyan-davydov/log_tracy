//! The logs of a program: a log (Log), not a set of its records, of an investigation. openLog(path) opens a file, its
//! format detected, openLog(path, format) in the format of that id; openLogById(id) takes the log of that id (a tab of
//! the user, a log of an investigation); the host holds each for the investigation of the run (ScriptHost.openLog,
//! openLogById). Its records are records() (or records(from, to): numbered [from, to); recordsAt(intervals): those of
//! an array of pairs [from, to), as tab(id).selected() gives them), and its properties are its methods:
//! id, count, growing, firstRecordNumber, columns (id, title, kind, time, values), appColumn, timeKind (its files sent,
//! attachments and openAttachment, are script_attachments') and
//! its zone: setTimeZone(minutes) gives the log the zone its times are written in (minutes east of
//! UTC; null: as the log says), timeZone() reads it. The host notes it for the investigation of the run, which keeps it
//! for its next programs if the run's fields are saved (ScriptHost.zoneGiven), and the log reads its times by it from
//! then on (LogSource.reclock); what was read before stays as it was (docs/stories/scripts.md, the clocks of logs). A
//! method of a set called on a log is a wrong argument that says so; set.log() is the log of a set.
module log_script.script_logs;

import log_algebra.log_ref : LogRef;
import log_script.script_library : arrayMethods;
import domain.document_id : DocumentId;
import log_algebra.clock : LogClock;
import log_algebra.core_error : badArgument;
import log_algebra.record_node : RecordNode;
import core.time : Duration;
import log_script.script_api : guarded, JsRecords, letLogsGo, optionsOf, plain, plainNull, position, records,
    ScriptRun, stringOf;
import log_script.script_wait : timeoutOf;
import quickjs_ng;
import std.typecons : Nullable;

//! The zones a log may be given, minutes east of UTC: from UTC-12:00 to UTC+14:00
enum int westmostZone = -12 * 60, eastmostZone = 14 * 60;

//! A log of a program: openLog(path), openLogById(id), a field of its investigation
package struct JsLog
{
    DocumentId id;
}

//! The methods of a set a log doesn't have: called on a log, each says its records are records()
package immutable string[] setOnlyMethods = ["where", "slice", "firstTimeUtc", "lastTimeUtc", "timeExtentUtc", "firstBootMs",
    "lastBootMs", "at", "select", "firstWhere", "lastWhere", "union", "intersection", "difference", "after", "before",
    "indexOf", "snapshot", "timeRange", "timeRangeBootMs", "groupBy", "distinct", "topMessages", "changes", "extract", "histogram", "around",
    "within", "precededBy", "followedBy", "notPrecededBy", "notFollowedBy", "clockOffsets", "blocks", "gapRuns",
    "waitFirst", "toArray"] ~ arrayMethods;

package Value openLogFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "openLog", (ref ScriptRun run) {
        enum usage = `openLog("/logs/a.dlt"): its format detected; openLog("/logs/a.txt", "text"): in the format of `
            ~ `that id (as list_tabs and the answer of a log name it); "~/..." for the home folder`;
        if (run.host.openLog is null)
            throw badArgument("openLog", "this run opens no logs", usage);
        if (args.length < 1 || args.length > 2)
            throw badArgument("openLog", "it takes the path of a log and the id of a format", usage);
        const path = stringOf(run, args, 0, args.length, "openLog", usage);
        const format = args.length == 2 ? stringOf(run, args, 1, 2, "openLog", usage) : null;
        if (args.length == 2 && format.length == 0)
            throw badArgument("openLog", "the format is named by its id", usage);
        const id = run.host.openLog(path, format);
        run.host.logs.outline(id, "openLog");
        return run.classes.log.wrap(context, JsLog(id));
    });
}

package Value openLogByIdFunction(Context context, Value, scope Value[] args)
{
    return guarded(context, "openLogById", (ref ScriptRun run) {
        enum usage = "openLogById(7): the log 7, a tab of the user (list_tabs) or a log of an investigation, as log.id() names it";
        if (run.host.openLogById is null)
            throw badArgument("openLogById", "this run takes no log by its id", usage);
        if (args.length != 1)
            throw badArgument("openLogById", "it takes the id of one log", usage);
        const id = run.host.openLogById(logOf(args[0], "openLogById", usage));
        run.host.logs.outline(id, "openLogById"); // asked now: a log not open stops the program here
        return run.classes.log.wrap(context, JsLog(id));
    });
}

// Whether a log is still loading: false once what it had was split into records
package Value loadingMethod(Context context, ref JsLog self, scope Value[] args)
{
    return guarded(context, "loading", (ref ScriptRun run) {
        noArguments(args, "loading");
        return context.make(run.host.loading !is null && run.host.loading(self.id));
    });
}

package Value waitLoadedMethod(Context context, ref JsLog self, scope Value[] args)
{
    return guarded(context, "waitLoaded", (ref ScriptRun run) {
        enum usage = "log.waitLoaded(), log.waitLoaded({timeoutMs: 30000}): milliseconds, 60000 at most";
        if (args.length > 1)
            throw badArgument("waitLoaded", "it takes the options alone", usage);
        return waited(context, run, self.id, Nullable!size_t.init, args, "waitLoaded", usage);
    });
}

package Value waitRecordsMethod(Context context, ref JsLog self, scope Value[] args)
{
    return guarded(context, "waitRecords", (ref ScriptRun run) {
        enum usage = "log.waitRecords(1000), log.waitRecords(1000, {timeoutMs: 30000}): until it has records "
            ~ "up to #999, milliseconds, 60000 at most";
        if (args.length < 1 || args.length > 2)
            throw badArgument("waitRecords", "it takes how many records and the options", usage);
        const records = Nullable!size_t(position(args[0], "waitRecords", "the count of records", usage));
        return waited(context, run, self.id, records, args[1 .. $], "waitRecords", usage);
    });
}

// Waits for the log by the host. The program's logs are let go for it: after it they are read as they
// are by then (script_api.letLogsGo)
private Value waited(Context context, ref ScriptRun run, DocumentId id, Nullable!size_t records,
    scope Value[] options, string op, string usage)
{
    const timeout = timeoutOf(options, op, usage);
    if (run.host.waitLog is null)
        throw badArgument(op, "this run waits for no logs", usage);
    run.host.logs.outline(id, op);
    letLogsGo(run);
    return context.make(run.host.waitLog(id, records, timeout));
}

//! @returns the log a program names by its id, from 1
//! @throws CoreException (badArgument) for anything else
package DocumentId logOf(ref Value v, string op, string usage)
{
    if (v.isNumber)
    {
        const number = v.to!double;
        if (number >= 1 && number <= uint.max && number == cast(long) number)
            return DocumentId(cast(uint) number);
    }
    throw badArgument(op, "a log is named by its id, a whole number from 1", usage);
}

// The records of a log: all of them, or those numbered [from, to)
package Value logRecordsMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_script.script_sets : numbered;

    return guarded(context, "records", (ref ScriptRun run) {
        enum usage = "log.records(): all its records; log.records(100, 200): those numbered [100, 200), 200 "
            ~ "excluded; log.records(100): from 100 on";
        run.host.logs.outline(self.id, "records");
        auto whole = RecordNode.all(LogRef(self.id, 0));
        return records(context, run, args.length == 0 ? whole : numbered(run, whole, args, usage));
    });
}

//! The most intervals recordsAt takes: a set of more is built of where() or of a set before. A trial value
enum size_t maxRecordsAtIntervals = 10_000;

// The records of a log in the intervals of an array of pairs [from, to) (to excluded), in any order, overlapping or
// not: one set, their union. Pairs as the intervals of an answer and of add_finding are; {first, end} objects until
// 2026-12-20 (docs/stories/top-messages-pages.md)
package Value recordsAtMethod(Context context, ref JsLog self, scope Value[] args)
{
    import std.algorithm.sorting : sort;
    import std.format : format;
    import utils.interval_set : Interval;

    return guarded(context, "recordsAt", (ref ScriptRun run) {
        enum usage = "log.recordsAt(tab(7).selected()), log.recordsAt([[10, 20], [30, 31]]): the records "
            ~ "numbered [from, to) of each pair";
        if (args.length != 1 || !args[0].isArray)
            throw badArgument("recordsAt", "it takes one array of intervals, pairs [from, to) each", usage);
        auto given = args[0];
        const n = cast(size_t) given.length;
        if (n > maxRecordsAtIntervals)
            throw badArgument("recordsAt", format!"%s intervals given: it takes %s at most"(n, maxRecordsAtIntervals),
                usage);
        Interval[] intervals;
        foreach (i; 0 .. n)
        {
            auto item = given[i];
            if (!item.isArray || item.length != 2)
                throw badArgument("recordsAt", "an interval is a pair [from, to), an array of two numbers", usage);
            auto fromValue = item[0], toValue = item[1];
            const from = position(fromValue, "recordsAt", "from", usage);
            const to = position(toValue, "recordsAt", "to", usage);
            if (to < from)
                throw badArgument("recordsAt", format!"the interval [%s, %s) ends before it begins"(from, to), usage);
            if (to > from)
                intervals ~= Interval(from, to - 1);
        }
        run.host.logs.outline(self.id, "recordsAt");
        intervals.sort!((a, b) => a.first < b.first);
        Interval[] joined; // overlapping and adjacent ones as one
        foreach (interval; intervals)
            if (joined.length && interval.first <= joined[$ - 1].last + 1)
                joined[$ - 1].last = interval.last > joined[$ - 1].last ? interval.last : joined[$ - 1].last;
            else
                joined ~= interval;
        const whole = RecordNode.all(LogRef(self.id, 0));
        const(RecordNode) united(const(Interval)[] some) // halves joined in turn: a tree as deep as log2 of them
        {
            if (some.length == 1)
                return RecordNode.range(whole, some[0].first, some[0].last + 1);
            const half = some.length / 2;
            return RecordNode.unite(united(some[0 .. half]), united(some[half .. $]));
        }

        return records(context, run, joined.length ? united(joined) : RecordNode.range(whole, 0, 0));
    });
}

package Value idMethod(Context context, ref JsLog self, scope Value[] args)
{
    return guarded(context, "id", (ref ScriptRun run) {
        noArguments(args, "id");
        return context.make(cast(double) self.id.toInt);
    });
}

// How many records a log has, as records().count() tells it: those gone from its head not counted
package Value logCountMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_algebra.aggregates : count;
    import log_algebra.operations : all;

    return guarded(context, "count", (ref ScriptRun run) {
        noArguments(args, "count");
        const found = count(all(run.host.logs, self.id));
        return plain(context, run, cast(double) found.value.value, found.caveats);
    });
}

// Whether more records may come: a stream, a file written on or not read whole (LogReading.growing)
package Value growingMethod(Context context, ref JsLog self, scope Value[] args)
{
    return guarded(context, "growing", (ref ScriptRun run) {
        noArguments(args, "growing");
        return context.make(run.host.logs.of(self.id, "growing").reading.growing);
    });
}

// The number of the first record a log still has: 0 of a file, past those gone of a stream
package Value firstRecordNumberMethod(Context context, ref JsLog self, scope Value[] args)
{
    return guarded(context, "firstRecordNumber", (ref ScriptRun run) {
        noArguments(args, "firstRecordNumber");
        return context.make(cast(double) run.host.logs.of(self.id, "firstRecordNumber").reading.first);
    });
}

// The columns of a log: id, title, kind, the time of a
// time column, the values of a level or an enumeration
package Value columnsMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_core.log_format : ColumnKind, columnKindName;
    import log_core.log_message : timeKindName;
    import log_core.rule_filter : levelNames;

    return guarded(context, "columns", (ref ScriptRun run) {
        noArguments(args, "columns");
        auto written = context.newArray();
        foreach (i, ref column; run.host.logs.outline(self.id, "columns").columns)
        {
            auto item = context.newObject();
            item["id"] = context.make(column.id);
            item["title"] = context.make(column.title);
            item["kind"] = context.make(columnKindName(column.kind));
            if (column.kind == ColumnKind.Time)
                item["time"] = context.make(timeKindName(column.timeKind));
            // The values a level or an enumeration takes, by name
            const values = column.kind == ColumnKind.Level ? levelNames[1 .. $]
                : column.kind == ColumnKind.Enum ? column.labels : null;
            if (values.length)
            {
                auto names = context.newArray();
                foreach (k, name; values)
                    names[k] = context.make(name);
                item["values"] = names;
            }
            written[i] = item;
        }
        return written;
    });
}

// The id of the column that names the app that wrote a record ("app", "tag"), null for a log without one: what
// changes() keeps apart by default
package Value appColumnMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_algebra.caveats : Caveats;
    import log_core.log_format : appColumnId;

    return guarded(context, "appColumn", (ref ScriptRun run) {
        noArguments(args, "appColumn");
        const id = appColumnId(run.host.logs.outline(self.id, "appColumn").columns);
        return id is null ? plainNull(context, run, Caveats.init) : context.make(id);
    });
}

// How a log reads its time: absolute, local,
// localnoyear, localnodate, sinceboot, none (a log of no time)
package Value timeKindMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_core.log_message : timeKindName;

    return guarded(context, "timeKind", (ref ScriptRun run) {
        noArguments(args, "timeKind");
        return context.make(timeKindName(run.host.logs.outline(self.id, "timeKind").clock.reading));
    });
}

// The log of a set
package Value setLogMethod(Context context, ref JsRecords self, scope Value[] args)
{
    return guarded(context, "log", (ref ScriptRun run) {
        noArguments(args, "log");
        return run.classes.log.wrap(context, JsLog(self.node.log.log));
    });
}

// A method of a set called on a log: a wrong argument that says its records are records()
package Value notOfLogMethod(string op)(Context context, ref JsLog self, scope Value[] args)
{
    import std.format : format;

    return guarded(context, op, (ref ScriptRun run) {
        throw badArgument(op, "a log is not a set of records",
            format!"log.records().%s(...): %s of its records"(op, op));
        return Value.init;
    });
}

// What JSON.stringify of a log refuses: written out it would be its fields, nothing a program reads
package Value logToJsonMethod(Context context, ref JsLog self, scope Value[] args)
{
    return guarded(context, "toJSON", (ref ScriptRun run) {
        throw badArgument("toJSON", "a log is not written out as JSON",
            "write out its properties: id(), count(), growing(), firstRecordNumber(), columns(), appColumn(), timeKind(), loading()");
        return Value.init;
    });
}

package Value setTimeZoneMethod(Context context, ref JsLog self, scope Value[] args)
{
    import std.format : format;

    return guarded(context, "setTimeZone", (ref ScriptRun run) {
        enum op = "setTimeZone", usage = "log.setTimeZone(120): its times are written at UTC+2;"
            ~ " setTimeZone(null): as the log says";
        if (args.length != 1)
            throw badArgument(op, "it takes the zone: minutes east of UTC, or null", usage);
        const minutes = zoneOf(args[0], op, usage);
        const id = self.id;
        const clock = run.host.logs.outline(id, op).clock;
        if (!clock.takesZone)
            throw badArgument(op, format!"log %s takes no zone: its time %s"(id.toInt, whyNoZone(clock)),
                "a zone is given to a log of a date and a time with a year, of UTC or local");
        if (run.host.zoneGiven !is null)
            run.host.zoneGiven(id, minutes);
        run.host.logs.reclock(id, minutes.isNull ? LogClock.init : LogClock.zoned(minutes.get), op);
        return context.make(null);
    });
}

package Value timeZoneMethod(Context context, ref JsLog self, scope Value[] args)
{
    import log_algebra.caveats : Caveats;

    return guarded(context, "timeZone", (ref ScriptRun run) {
        if (args.length)
            throw badArgument("timeZone", "it takes no arguments", "log.timeZone()");
        const zone = run.host.logs.outline(self.id, "timeZone").clock.zoneMinutes;
        return zone.isNull ? plainNull(context, run, Caveats.init) : plain(context, run, zone.get, Caveats.init);
    });
}

// A call of no arguments given some: a wrong argument
private void noArguments(scope Value[] args, string op)
{
    if (args.length)
        throw badArgument(op, "it takes no arguments", "log." ~ op ~ "()");
}

// The zone a program gives: whole minutes east of UTC within the zones there are, or null
private Nullable!int zoneOf(ref Value v, string op, string usage)
{
    if (v.isNull)
        return Nullable!int.init;
    if (v.isNumber)
    {
        const number = v.to!double;
        if (number >= westmostZone && number <= eastmostZone && number == cast(int) number)
            return Nullable!int(cast(int) number);
    }
    throw badArgument(op, "a zone is whole minutes east of UTC, from -720 to 840, or null", usage);
}

// Why a log of the clock `clock` takes no zone
private string whyNoZone(in LogClock clock)
{
    import log_core.log_message : TimeKind;

    final switch (clock.reading)
    {
    case TimeKind.LocalNoYear:
        return "has no year: whatever the zone, it is not on the time of other logs";
    case TimeKind.LocalNoDate:
        return "has no date: whatever the zone, it is not on the time of other logs";
    case TimeKind.SinceBoot:
        return "is since boot: another axis, not a zone";
    case TimeKind.None:
    case TimeKind.Absolute:
    case TimeKind.Local:
        return "is none";
    }
}

version (unittest)
{
    import core.time : msecs, seconds;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.value : Moment;
    import log_script.script_error : ScriptErrorKind;
    import log_script.script_run;
    import log_script.script_stop : ScriptStop;
    import std.algorithm.searching : canFind;

    // A zone the host was told of
    struct Given
    {
        DocumentId log;
        Nullable!int minutes;
    }

    // A run over the test logs whose host keeps the zones given in `given`
    ScriptOutcome runZoned(string code, ref Given[] given)
    {
        auto t = TestEvaluation(testStores());
        auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
        Given[]* kept = &given;
        host.zoneGiven = (DocumentId log, Nullable!int minutes) { *kept ~= Given(log, minutes); };
        return runScript(code, host);
    }
}

version (unittest)
{
    // What a host of the tests was asked of its logs
    private final class AskedLogs
    {
        string[] opened;
        string[] waited; // "<log> <records, -1: loaded> <timeout ms>"
        bool answer = true;

        DocumentId open(string path, string format)
        {
            import log_algebra.core_error : badArgument;

            if (path == "/none")
                throw badArgument("openLog", "no file /none");
            opened ~= format is null ? path : path ~ " as " ~ format;
            return DocumentId(1);
        }

        bool loading(DocumentId log)
        {
            return log.toInt == 1;
        }

        bool wait(DocumentId log, Nullable!size_t records, Duration timeout)
        {
            import std.format : format;

            waited ~= format!"%s %s %s"(log.toInt, records.isNull ? -1L : cast(long) records.get, timeout.total!"msecs");
            return answer;
        }

        // `code` run over the test logs of `t` with this host
        ScriptOutcome run(ref TestEvaluation t, string code)
        {
            auto host = testHost(t.evaluation, new ScriptStop(5.seconds));
            host.openLog = &open;
            host.loading = &loading;
            host.waitLog = &wait;
            return runScript(code, host);
        }
    }
}

@("openLog: opens by the host, its format detected or of the id given; a path refused may be caught")
unittest
{
    auto t = TestEvaluation(testStores());
    auto asked = new AskedLogs;
    auto outcome = asked.run(t, `return openLog("~/a.dlt").id();`);
    assert(outcome.ok && numberOf(outcome) == 1, outcome.error.message);
    assert(asked.opened == ["~/a.dlt"] && t.logs.opened.length == 0, "opened by the host, nothing read");
    outcome = asked.run(t, `return openLog("~/a.txt", "text").id();`);
    assert(outcome.ok && asked.opened == ["~/a.dlt", "~/a.txt as text"], outcome.error.message);
    outcome = asked.run(t, `try { openLog("/none"); return 0; } catch (e) { return 7; }`);
    assert(outcome.ok && numberOf(outcome) == 7, outcome.error.message);
    foreach (code; [`openLog();`, `openLog(1);`, `openLog("a", {});`, `openLog("a", "");`, `openLog("a", "b", "c");`])
        assert(errorOf(asked.run(t, code)).kind == ScriptErrorKind.badArgument, code);
}

@("at, slice: a position below 0 over a log still loading says the log loads and to wait for it, as count() - 1 of none gives")
unittest
{
    auto t = TestEvaluation(testStores());
    auto asked = new AskedLogs;
    foreach (code; [`const s = openLog("~/a.dlt").records(); return s.at(-1);`,
        `const s = openLog("~/a.dlt").records(); return s.slice(-3, 3);`])
    {
        const error = errorOf(asked.run(t, code));
        assert(error.kind == ScriptErrorKind.badArgument && error.message.canFind("loading")
            && error.hint.canFind("waitLoaded()"), code ~ ": " ~ error.message ~ " / " ~ error.hint);
    }
}

@("openLogById: the host takes the log of the id; a host that takes none refuses it")
unittest
{
    auto t = TestEvaluation(testStores());
    auto host = ScriptHost(t.evaluation, new ScriptStop(5.seconds));
    const refused = errorOf(runScript(`openLogById(1);`, host));
    assert(refused.kind == ScriptErrorKind.badArgument && refused.where == "openLogById", refused.message);
    DocumentId[] taken;
    host.openLogById = (DocumentId id) { taken ~= id; return id; };
    const outcome = runScript(`return openLogById(2).id();`, host);
    assert(outcome.ok && numberOf(outcome) == 2 && taken == [DocumentId(2)], outcome.error.message);
}

@("waitLoaded, waitRecords: the host is asked what to wait for and how long; true or false for the program")
unittest
{
    import log_script.script_wait : longestWait;
    import mcp.tools.script_reference : apiReference;
    import std.algorithm.searching : canFind;
    import std.format : format;

    const longest = longestWait.total!"msecs";
    auto t = TestEvaluation(testStores());
    auto asked = new AskedLogs;
    auto outcome = asked.run(t,
            `const s = openLogById(1).records(); return openLogById(1).waitLoaded() && openLogById(1).waitRecords(10, {timeoutMs: 500}) ? s.count() : -1;`);
    assert(outcome.ok && numberOf(outcome) == 4, outcome.error.message);
    assert(asked.waited == [format!"1 -1 %s"(longest), "1 10 500"], "described before the waits, read after them");
    asked.answer = false;
    outcome = asked.run(t, `return openLogById(1).waitLoaded({timeoutMs: 0}) ? 1 : 0;`);
    assert(outcome.ok && numberOf(outcome) == 0);
    foreach (code; [format!`openLogById(1).waitLoaded({timeoutMs: %s});`(longest + 1),
            `openLogById(1).waitLoaded({timeoutMs: -1});`,
            `openLogById(1).waitLoaded(500);`, `openLogById(1).waitRecords();`, `openLogById(1).waitRecords(1.5);`])
        assert(errorOf(asked.run(t, code)).kind == ScriptErrorKind.badArgument, code);

    // The longest wait is told to the program, in the refusal and in the reference of the model
    const told = format!"%s "(longest);
    const refused = errorOf(asked.run(t, format!`openLogById(1).waitLoaded({timeoutMs: %s});`(longest + 1)));
    assert(refused.message.canFind(told), refused.message);
    assert(apiReference(["Log"], 1).canFind(told ~ "at most"), "api/Log.md");
}

@("waitLoaded: after a value of the log too, which is read anew after the wait")
unittest
{
    import log_script.script_wait : longestWait;
    import std.format : format;

    auto t = TestEvaluation(testStores());
    auto asked = new AskedLogs;
    const outcome = asked.run(t, `const log = openLogById(1); log.records().count(); log.waitRecords(2); return log.count();`);
    assert(outcome.ok && numberOf(outcome) == 4, outcome.error.message);
    assert(asked.waited == [format!"1 2 %s"(longestWait.total!"msecs")] && t.logs.opened == [DocumentId(1): size_t(2)], "leased before and after");
}

@("loading: true while the log is loading, false once it is loaded")
unittest
{
    auto t = TestEvaluation(testStores());
    auto asked = new AskedLogs;
    auto outcome = asked.run(t, `return openLogById(1).loading() === true && openLogById(2).loading() === false ? 1 : 0;`);
    assert(outcome.ok && numberOf(outcome) == 1, outcome.error.message);
}

@("Log: a log, not a set: its records are records(), its id id()")
unittest
{
    assert(numberOf(run(`return openLogById(1) instanceof Object && typeof openLogById(1).records === "function" ? 1 : 0;`)) == 1);
    assert(recordsOf(run(`return openLogById(1).records();`)) == [0, 1, 2, 3]);
    assert(numberOf(run(`return openLogById(1).id();`)) == 1);
}

@("Log.recordsAt: the records of pairs [from, to) in any order, joined; empty ones none; wrong intervals refused")
unittest
{
    import std.conv : to;

    assert(recordsOf(run(`return openLogById(1).recordsAt([[2, 4], [0, 1]]);`)) == [0, 2, 3]);
    assert(recordsOf(run(`return openLogById(1).recordsAt([[0, 2], [1, 3]]);`)) == [0, 1, 2], "overlapping: once");
    assert(recordsOf(run(`return openLogById(1).recordsAt([[1, 1]]);`)).length == 0, "empty: none");
    assert(recordsOf(run(`return openLogById(1).recordsAt([]);`)).length == 0);
    foreach (code; [`recordsAt()`, `recordsAt(3)`, `recordsAt([[3, 1]])`, `recordsAt([[-1, 1]])`, `recordsAt([[0]])`,
            `recordsAt([5])`, `recordsAt([{first: 0, end: 1}])`, `recordsAt([[0, 1, 2]])`,
            `recordsAt(Array.from({length: ` ~ (maxRecordsAtIntervals + 1).to!string ~ `}, (_, i) => [i, i + 1]))`])
    {
        const error = errorOf(run(`openLogById(1).` ~ code ~ `; return 1;`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "recordsAt", code ~ ": " ~ error.message);
    }
}

@("openLogById: an id of no log, a log closed, refused at openLogById itself")
unittest
{
    foreach (code; [`openLogById(0);`, `openLogById(1.5);`, `openLogById("1");`, `openLogById();`])
    {
        const error = errorOf(run(code ~ " return 1;"));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "openLogById", code);
    }
    const closed = errorOf(run(`try { openLogById(7); } catch (e) {} return 1;`));
    assert(closed.kind == ScriptErrorKind.logClosed && closed.where == "openLogById", closed.message);
}

@("Log: a method of a set is a wrong argument that says its records are records()")
unittest
{
    foreach (op; ["where", "slice", "groupBy", "firstTimeUtc", "at", "within", "timeRange", "select"])
    {
        const error = errorOf(run(`return openLogById(1).` ~ op ~ `(1);`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == op
            && error.hint.canFind("log.records()."), op ~ ": " ~ error.message ~ " | " ~ error.hint);
    }
}

@("Log: every method of a set but those of a log too is a wrong argument that says records(); none missed")
unittest
{
    // A method added to RecordSet and not to setOnlyMethods would be a bare TypeError on a log
    // length, first, last: properties of a set (its count, the numbers of its ends), not methods
    const code = `const ofLog = new Set(["count", "log", "records", "toJSON", "constructor", "length", "first", "last"]);`
        ~ ` const names = Object.getOwnPropertyNames(Object.getPrototypeOf(openLogById(1).records()))`
        ~ `.filter(n => !ofLog.has(n));`
        ~ ` const refused = names.filter(n => { try { openLogById(1)[n](); return false; }`
        ~ ` catch (e) { return e.name === "BadArgument" && e.hint.includes("log.records()."); } });`
        ~ ` return refused.length === names.length ? names.length : -1;`;
    assert(numberOf(run(code)) == setOnlyMethods.length);
}

@("records: of a log all its records, those numbered [from, to), or from one on; three arguments a wrong argument")
unittest
{
    assert(recordsOf(run(`return openLogById(1).records(1, 3);`)) == [1, 2]);
    assert(recordsOf(run(`return openLogById(1).records(2);`)) == [2, 3]);
    assert(recordsOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).records();`)) == [2, 3],
        "of a set, none: the set itself");
    foreach (code; [`openLogById(1).records(1, 2, 3)`, `openLogById(1).records().records(1, 2, 3)`])
    {
        const error = errorOf(run(`return ` ~ code ~ `;`));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "records", code);
    }
}

@("count: of a log, its records there are, as records().count(); a head gone told")
unittest
{
    assert(numberOf(run(`return openLogById(1).count();`)) == 4);
    const trimmed = run(`return openLogById(2).count();`);
    assert(numberOf(trimmed) == 2 && trimmed.value.caveats.trimmed == [DocumentId(2)]);
    assert(numberOf(run(`return openLogById(2).count() === openLogById(2).records().count() ? 1 : 0;`)) == 1);
}

@("firstRecordNumber: the number of the first record a log still has; 0 of a file")
unittest
{
    assert(numberOf(run(`return openLogById(1).firstRecordNumber();`)) == 0);
    assert(numberOf(run(`return openLogById(2).firstRecordNumber();`)) == 2);
}

@("growing: whether more records may come; not of a file read whole")
unittest
{
    assert(numberOf(run(`return openLogById(1).growing() ? 1 : 0;`)) == 0);
    assert(numberOf(run(`return openLogById(2).growing() ? 1 : 0;`)) == 1, "a stream");
}

@("columns: of a log: id, title, kind; the time of a time column")
unittest
{
    assert(numberOf(run(`const l = openLogById(1), id = l.appColumn(); return id === "tag" && l.columns().some(c => c.id === id) ? 1 : 0;`)) == 1);
    const code = `const c = openLogById(1).columns(); const t = c.find(x => x.kind === "time");`
        ~ ` const tag = c.find(x => x.id === "tag");`
        ~ ` return [Array.isArray(c), tag !== undefined && tag.title.length > 0, t.time === "localnoyear",`
        ~ ` tag.time === undefined].every(x => x) ? c.length : -1;`;
    assert(numberOf(run(code)) > 3);
}

@("columns: the values of a level or an enumeration")
unittest
{
    const code = `const level = openLogById(1).columns().find(x => x.kind === "level");`
        ~ ` return level.values.join(",") + "|" + (openLogById(1).columns().find(x => x.id === "tag").values === undefined);`;
    assert(run(code).result.text == "fatal,error,warn,info,debug,verbose|true", run(code).result.text);
}

@("timeKind: how a log reads its time")
unittest
{
    foreach (log, expected; ["1": "localnoyear", "2": "absolute", "3": "sinceboot", "4": "local"])
        assert(numberOf(run(`return openLogById(` ~ log ~ `).timeKind() === "` ~ expected ~ `" ? 1 : 0;`)) == 1, log);
}

@("timeKind, setTimeZone: a log of times of day alone takes no zone")
unittest
{
    import domain.index.test_store : storeOf, TestSource;
    import formats.registry : detectFormat;

    const text = "10:00:00 INFO a\n10:00:01 WARN is\n10:00:02 INFO b\n";
    auto t = TestEvaluation([DocumentId(1): storeOf(new TestSource(text), detectFormat("a.log", cast(const(ubyte)[]) text))]);
    auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
    assert(numberOf(runScript(`return openLogById(1).timeKind() === "localnodate" ? 1 : 0;`, host)) == 1);
    const error = errorOf(runScript(`openLogById(1).setTimeZone(60); return 1;`, host));
    assert(error.kind == ScriptErrorKind.badArgument && error.where == "setTimeZone"
        && error.message.canFind("date") && !error.message.canFind("year"), // not the refusal of a log without a year
        error.message);
}

@("log: the log of a set")
unittest
{
    assert(numberOf(run(`return openLogById(1).records().where(col("tag").eq("Disk")).log().id();`)) == 1);
    assert(numberOf(run(`return openLogById(3).records().slice(1, 2).log().timeKind() === "sinceboot" ? 1 : 0;`)) == 1);
    assert(errorOf(run(`return openLogById(1).records().log(1);`)).where == "log");
}

@("install: a set has no setTimeZone, timeZone: the zone is of its log")
unittest
{
    foreach (name; ["setTimeZone", "timeZone"])
    {
        const error = errorOf(run(`return openLogById(4).records().` ~ name ~ `;`));
        assert(error.kind == ScriptErrorKind.script && error.message.canFind("set." ~ name)
            && error.message.canFind("log." ~ name), name ~ ": " ~ error.message);
    }
}

@("isTimeComparable: of logs too, beside their numbers and sets")
unittest
{
    assert(numberOf(run(`return isTimeComparable(openLogById(2), openLogById(2)) ? 1 : 0;`)) == 1);
    assert(numberOf(run(`return isTimeComparable(openLogById(1), 2) ? 1 : 0;`)) == 0);
}

@("Log: returned it is the log, alone or in a structure; written as JSON, a wrong argument that says what to do")
unittest
{
    const returned = run(`return openLogById(3);`);
    assert(returned.ok && returned.result.kind == ScriptResult.Kind.log && returned.result.log == DocumentId(3),
        returned.error.message);
    const nested = run(`return {log: openLogById(2), n: 1};`);
    assert(nested.ok && nested.result.field("log").kind == ScriptResult.Kind.log
        && nested.result.field("log").log == DocumentId(2), nested.error.message);
    const json = errorOf(run(`JSON.stringify(openLogById(1)); return 1;`));
    assert(json.kind == ScriptErrorKind.badArgument && json.where == "toJSON" && json.hint.canFind("count()")
        && !json.hint.canFind("at("), json.hint);
}

@("timeZone: 0 for a log of UTC; null for a local time no zone was given, one without a year, since boot")
unittest
{
    assert(numberOf(run(`return openLogById(2).timeZone();`)) == 0);
    assert(isNone(run(`return openLogById(4).timeZone();`)) && isNone(run(`return openLogById(1).timeZone();`)));
    assert(isNone(run(`return openLogById(3).timeZone();`)));
    assert(errorOf(run(`return openLogById(4).timeZone(1);`)).where == "timeZone");
}

@("setTimeZone: the log reads its times by the zone from then on, and the host keeps it")
unittest
{
    Given[] given;
    enum hour = 3600 * 1_000_000_000L;
    const local = scalarOf!Moment(run(`return openLogById(4).records().firstTimeUtc();`)).ns;
    const zoned = runZoned(`const r = openLogById(4).setTimeZone(120); if (r !== null) throw 1;`
        ~ ` return openLogById(4).records().firstTimeUtc();`, given);
    assert(scalarOf!Moment(zoned).ns == local - 2 * hour, "14:22 at UTC+2 is 12:22 UTC");
    assert(given == [Given(DocumentId(4), Nullable!int(120))]);
    given = null;
    assert(numberOf(runZoned(`openLogById(4).setTimeZone(120); return openLogById(4).timeZone();`, given)) == 120);
    assert(numberOf(runZoned(`openLogById(4).setTimeZone(-90); return isTimeComparable(4, 2) ? 1 : 0;`, given)) == 1,
        "a local time given a zone and UTC");
}

@("setTimeZone: null gives the log back the time it says: UTC, or a local time of no zone")
unittest
{
    Given[] given;
    assert(isNone(runZoned(`openLogById(4).setTimeZone(60); openLogById(4).setTimeZone(null); return openLogById(4).timeZone();`, given)));
    assert(given[$ - 1] == Given(DocumentId(4), Nullable!int.init));
    assert(numberOf(runZoned(`openLogById(2).setTimeZone(180); openLogById(2).setTimeZone(null); return openLogById(2).timeZone();`,
        given)) == 0);
}

@("setTimeZone: a log of UTC takes a zone too: its device wrote a local time")
unittest
{
    Given[] given;
    assert(numberOf(runZoned(`openLogById(2).setTimeZone(-60); return openLogById(2).timeZone();`, given)) == -60);
}

@("setTimeZone: of a log, through the log of a set too; a set found before goes on by the clock of now")
unittest
{
    Given[] given;
    const code = `const a = openLogById(4).records().slice(0, 1); a.log().setTimeZone(60);`
        ~ ` return a.where(text(re("usb"))).count() + openLogById(4).timeZone();`;
    assert(numberOf(runZoned(code, given)) == 61);
    assert(given == [Given(DocumentId(4), Nullable!int(60))]);
}

@("isTimeComparable: of a set found before its log was given a zone, by the zone now")
unittest
{
    Given[] given;
    assert(numberOf(runZoned(`const a = openLogById(4).records(); openLogById(4).setTimeZone(120);`
        ~ ` return isTimeComparable(a, 2) ? 1 : 0;`, given)) == 1);
    assert(numberOf(runZoned(`openLogById(4).setTimeZone(120); const a = openLogById(4).records(); openLogById(4).setTimeZone(null);`
        ~ ` return isTimeComparable(a, 2) ? 1 : 0;`, given)) == 0, "a zone let go: not comparable any more");
}

@("setTimeZone: refused, the zone kept as it was, for a log without a year, since boot, and for a wrong zone")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.format : format;

    Given[] given;
    foreach (code; [`openLogById(1).setTimeZone(60);`, `openLogById(3).setTimeZone(60);`, `openLogById(4).setTimeZone(1.5);`,
            `openLogById(4).setTimeZone("+02:00");`, format!`openLogById(4).setTimeZone(%s);`(eastmostZone + 1),
            format!`openLogById(4).setTimeZone(%s);`(westmostZone - 1),
            `openLogById(4).setTimeZone();`, `openLogById(4).setTimeZone(60, 1);`])
    {
        const error = errorOf(runZoned(code ~ " return 1;", given));
        assert(error.kind == ScriptErrorKind.badArgument && error.where == "setTimeZone", code);
        assert(error.hint.length, code);
    }
    const refused = errorOf(runZoned(format!`openLogById(4).setTimeZone(%s); return 1;`(eastmostZone + 1), given));
    assert(refused.message.canFind(westmostZone.to!string) && refused.message.canFind(eastmostZone.to!string),
        "the range told is the one held: " ~ refused.message);
    assert(given.length == 0, "the host told nothing");
    assert(numberOf(runZoned(`try { openLogById(4).setTimeZone(900); } catch (e) {} return openLogById(4).timeZone() === null ? 1 : 0;`,
        given)) == 1, "a wrong zone may be caught");
}

@("setTimeZone: a fault of the host keeping it ends the program past every catch")
unittest
{
    import log_algebra.core_error : logClosed;

    auto t = TestEvaluation(testStores());
    auto host = testHost(t.evaluation, new ScriptStop(10.seconds));
    host.zoneGiven = (DocumentId log, Nullable!int minutes) { throw logClosed("setTimeZone", "gone", "open it"); };
    const error = errorOf(runScript(`try { openLogById(4).setTimeZone(60); } catch (e) {} return 1;`, host));
    assert(error.kind == ScriptErrorKind.logClosed && error.where == "setTimeZone");
}
