//! The tool time_range: the records of a log in a span of time, as a range of record numbers
//! with the exact time of its first and last record ("what was there from 10:19 to 10:25" →
//! records [#120455, #131003)), for search or read_records to take on. A time the model gives
//! is read by mcp/time_text. The records are found by their time through domain/time_search:
//! when the time of the column is a moment (absolute or local) and goes in order (the time
//! summary of the log tells, or a sample of it), the range is found by binary search, at once;
//! otherwise (a time since boot, a duration, a log out of order) by an exact parallel scan of
//! the records that may lie in the span (the blocks of the summary that may hold it, or all of
//! them), a background job (mcp/job_call) that also says how many records between the first and
//! the last are outside the span.
module mcp.time_range;

import core.time : Duration, seconds;
import domain.index.match_scan : ScanProgress;
import domain.index.record_store : Records;
import domain.time_column : TimeColumn;
import domain.time_search : Edge, RecordRun, TimeSearch;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage, TimeKind;
import mcp.job_call : ToolWork;
import mcp.jobs : JobWork, Jobs;
import mcp.logs : LogInfo, SessionLogs;
import mcp.record_range : recordsText;
import mcp.session : CallContext, notedResult, Tool, ToolResult;
import mcp.time_text : columnTimeText, givenTimeText, readColumnTime, secondsBefore, timeColumnOf;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
import utils.parallel_scan : ScanTurns;

//! @returns the tool time_range over the logs of `logs`, its scans jobs of `jobs`
//! @param wait - the longest a call waits for a scan: then it answers how far it has got
//! @param samples - the records sampled to tell whether the time of a log is in order
Tool timeRangeTool(SessionLogs logs, Jobs jobs, immutable TimeZone zone, Duration wait, size_t samples = 4096)
{
    import mcp.session : ToolAnnotations;
    import std.json : parseJSON;

    Tool tool = {
        name: "time_range", title: "Records of a span of time",
        description: "The records of a log in a span of time, as a range of record numbers, with the exact time of "
            ~ "its first and last record: pass from and to of the answer (record numbers, [from, to): to excluded) "
            ~ "to search, count_by or top_messages as they are, or to read_records as records [from, to). from_time "
            ~ "and to_time ([from_time, to_time): to_time excluded, 10:19 to 10:20 is that minute; one may be left out) as read_records shows times: 2025-11-03T10:19:51.123 "
            ~ "with or without an offset (+01:00, Z; without: the local time), or the time of day only (10:19, "
            ~ "10:19:51.5: the date of the log); seconds for a time since boot and a duration column. column: the "
            ~ "time column (get_columns), the first one when omitted. A log whose time is not in order is scanned: "
            ~ "the answer says how many records between the first and the last are outside the span.",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer", "description": "Id of the log"},
            "from_time": {"type": ["string", "number"], "description": "Start of the span"},
            "to_time": {"type": ["string", "number"], "description": "End of the span, excluded"},
            "column": {"type": "string", "description": "Id of the time column; the first one when omitted"},
            "partial": {"type": "boolean", "default": false,
                "description": "While the log loads: look in the records loaded so far"}},
            "required": ["log"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer"}, "records": {"type": "integer"}, "complete": {"type": "boolean"},
            "from": {"type": "integer"}, "to": {"type": "integer"},
            "first_time": {"type": "string"}, "last_time": {"type": "string"},
            "outside": {"type": "integer"}, "in_order": {"type": "boolean"}, "scanning": {"type": "boolean"},
            "looked_at": {"type": "integer"},
            "loading": {"type": "boolean"}, "partial": {"type": "boolean"}, "goneBefore": {"type": "integer"},
            "renumbered": {"type": "boolean"},
            "notes": {"type": "array", "items": {"type": "string"}}},
            "required": ["log", "complete"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => timeRange(logs, jobs, zone, wait, samples,
            arguments, context, () => context.cancelled),
    };
    return tool;
}

//! The span of a call, its arguments read and checked against the log
struct TimeSpan
{
    uint log;
    TimeColumn column;
    long from = long.min, to = long.max; // in the column's terms, [from, to): to excluded; long.max: no end
    bool dateOfLog; // a time of day was given: the date is the log's
    bool partial;

    //! @returns the last time in the span, in the column's terms: the one before `to`, the end
    //!   itself for no end; long.min for an end there (no time is before it: answered at once)
    long last() const pure nothrow @nogc @safe
    {
        import utils.saturated : saturatedAdd;

        return to == long.max ? long.max : saturatedAdd(to, -1);
    }

    //! @returns the key of a job scanning the span
    //! @param end - the records it reads: more of them are a scan of its own. 0 for a stream going
    //!   on, whose every call would start one: a call picks up the scan of the records of before
    string key(size_t end) const
    {
        JSONValue key = ["column": JSONValue(column.info.id)];
        key["from"] = from;
        key["to"] = to;
        key["partial"] = partial;
        key["end"] = end;
        return keyStart ~ key.toString;
    }

    //! @returns true if `key` is the key of a job of time_range
    static bool isKey(string key) pure nothrow @nogc @safe
    {
        import std.algorithm.searching : startsWith;

        return key.startsWith(keyStart);
    }

    private enum keyStart = "time_range ";
}

//! What an exact scan of a span found: the records in it, and how many records with a time
//! lie between the first and the last of them outside it (the log out of order). Records
//! are added in order; a part after another is merged in.
struct SpanFound
{
    size_t count; // records in the span
    size_t first, last;
    size_t between; // outside the span between first and last
    size_t pending; // outside the span after last
    size_t outside; // outside the span, all of them

    //! @returns what records with a time all outside the span tell, `count` of them
    static SpanFound skipped(size_t count) pure nothrow @nogc
    {
        SpanFound found;
        found.outside = count;
        return found;
    }

    //! @brief Adds the record `record`, in the span or not
    void add(size_t record, bool inSpan) pure nothrow @nogc
    {
        if (!inSpan)
        {
            ++outside;
            if (count)
                ++pending;
            return;
        }
        if (count == 0)
            first = record;
        else
            between += pending;
        pending = 0;
        last = record;
        ++count;
    }

    //! @brief Adds what was found in records after these
    void merge(ref const SpanFound later) pure nothrow @nogc
    {
        if (later.count == 0)
        {
            if (count)
                pending += later.outside;
        }
        else if (count == 0)
        {
            first = later.first;
            last = later.last;
            between = later.between;
            pending = later.pending;
            count = later.count;
        }
        else
        {
            const beforeFirst = later.outside - later.between - later.pending;
            between += pending + beforeFirst + later.between;
            pending = later.pending;
            last = later.last;
            count += later.count;
        }
        outside += later.outside;
    }
}

//! @brief An exact scan of a span over the records of a log, the work of a job: the runs of
//! records that may lie in it (TimeSearch.crossing), the records skipped between them outside
final class SpanScan : ToolWork
{
    import core.sync.mutex : Mutex;
    import domain.index.record_store : RecordsLease;

    private RecordsLease _lease;
    private LogInfo _info;
    private TimeSpan _span;
    private const(RecordRun)[] _runs; // in order; an empty last one: the records with a time skipped after the others
    private Mutex _lock; // over what is below
    private SpanFound _found;
    private size_t _scanned; // the records of the runs merged, in order
    private bool _ended;
    private ScanProgress _looked; // the records folded in any order, ahead of _scanned

    this(RecordsLease lease, LogInfo info, TimeSpan span, const(RecordRun)[] runs)
    {
        _looked = new ScanProgress;
        _lease = lease;
        _info = info;
        _span = span;
        _runs = runs;
        _lock = new Mutex;
    }

    void run(ScanTurns turns, scope bool delegate() cancelled)
    {
        import domain.index.record_fold : foldRecords;

        const span = _span;
        size_t before; // the records of the runs before
        foreach (run; _runs)
        {
            const skipped = SpanFound.skipped(run.outsideBefore);
            synchronized (_lock)
                _found.merge(skipped);
            const ended = foldRecords!SpanFound(_lease.records, run.begin, run.end, (size_t p) => p,
                (ref SpanFound acc, size_t record, ref const(LogMessage!wchar) msg) {
                    long time;
                    if (span.column.timeOf(msg, time))
                        acc.add(record, time >= span.from && time <= span.last);
                },
                cancelled,
                (size_t done, ref SpanFound block) {
                    synchronized (_lock)
                    {
                        _found.merge(block);
                        _scanned = before + done - run.begin;
                    }
                    return true;
                }, null, _looked, turns);
            if (!ended)
                return;
            before += run.end - run.begin;
        }
        synchronized (_lock)
            _ended = true;
    }

    //! The records of the runs: those the scan reads
    private size_t total() const pure nothrow @nogc
    {
        size_t sum;
        foreach (run; _runs)
            sum += run.end - run.begin;
        return sum;
    }

    bool finished()
    {
        synchronized (_lock)
            return _ended;
    }

    size_t[2] progress()
    {
        import std.algorithm.comparison : max;

        synchronized (_lock)
            return [max(_scanned, _looked.positions), total];
    }

    bool closing()
    {
        auto records = _lease.records;
        return records.lost || records.closing;
    }

    //! @returns true if the ring of the stream needs the room of its records (Records.yields)
    bool yields()
    {
        return _lease.records.yields;
    }

    void close()
    {
        destroy(_lease);
    }

    //! @returns the log, when its records were leased
    ref const(LogInfo) info() const return pure nothrow @nogc
    {
        return _info;
    }

    //! @returns the answer now, as far as the scan has got
    ToolResult answer(immutable TimeZone zone)
    {
        SpanFound found;
        size_t scanned;
        bool ended;
        synchronized (_lock)
        {
            found = _found;
            scanned = _scanned;
            ended = _ended;
        }
        import mcp.logs : roomError;
        import std.algorithm.comparison : max;

        // The ring needs the room of its records: a part of a span tells neither of its ends
        if (!ended && yields)
            throw roomError(_span.log);
        const looked = max(scanned, _looked.positions); // read after: never behind it
        // While the log loads, records yet to come may fall in the span: a log out of order
        return spanAnswer(_lease.records, _info, _span, zone, SpanResult(found, false, ended ? total : scanned, total,
            !_info.state.loaded, looked));
    }
}

// The answer of time_range. The samples it reads on the call's thread (thousands of records
// of a log maybe cold) stop once `cancelled` or the log is closing: a server that stops waits
// for its calls
package ToolResult timeRange(SessionLogs logs, Jobs jobs, immutable TimeZone zone, Duration wait, size_t samples,
    const JSONValue arguments, CallContext context, scope bool delegate() cancelled)
{
    import mcp.arguments : Arguments;
    import mcp.job_call : Answered, JobCall, callJob;
    import mcp.logs : goesOn, markGone, unreadableError;
    import mcp.session : ToolError;
    import std.format : format;

    const args = Arguments(arguments, ["log", "from_time", "to_time", "column", "partial"]);
    TimeSpan span;
    span.log = cast(uint) args.integer("log", 1, uint.max);
    span.partial = args.flag("partial", false);
    if (!args.has("from_time") && !args.has("to_time"))
        throw new ToolError("give from_time, to_time or both");

    LogInfo info;
    auto lease = logs.leaseForTime(span.log, info); // a job takes a copy of its own
    auto records = lease.records;
    span.column = timeColumnOf(info.columns, args.text("column", null), span.log);
    const n = records.length;
    const left = records.first; // of a stream whose head went; 0 otherwise
    const count = n - left;
    LogMessage!wchar msg;
    size_t sampledSoFar;
    void sampled() // before each record sampled
    {
        if (sampledSoFar++ % stopCheckSamples != 0)
            return;
        if (cancelled())
            throw new ToolError("the call was cancelled");
        if (records.closing)
            throw unreadableError(span.log);
    }

    // The date of a time of day: the first record of the log with a time, by the summary;
    // without it (or of another column than the axis) among its first ones, or else of a
    // sample of all of it: a log loading may have no summary near its end
    const search = TimeSearch(records, span.column);
    long day;
    bool dayKnown;
    const bySummary = search.axis && search.summarized;
    if (bySummary)
        dayKnown = search.edgeTime(0, n, Edge.first, day, &sampled);
    else
    {
        foreach (record; left .. count < dateRecords ? n : left + dateRecords)
        {
            sampled();
            if ((dayKnown = span.column.timeAt(records, record, msg, day)) == true)
                break;
        }
        for (size_t i = 0; !dayKnown && count > 1 && i < samples; ++i)
        {
            sampled();
            dayKnown = span.column.timeAt(records, left + i * (count - 1) / (samples - 1), msg, day);
        }
    }
    if (args.has("from_time"))
        span.from = span.column.readColumnTime(arguments["from_time"], "from_time", zone, day, span.dateOfLog);
    if (args.has("to_time"))
        span.to = span.column.readColumnTime(arguments["to_time"], "to_time", zone, day, span.dateOfLog);
    if (args.has("from_time") && args.has("to_time")
        && !(span.column.moment ? span.from < span.to : secondsBefore(arguments["from_time"], arguments["to_time"])))
        throw new ToolError(format!"from_time %s is not before to_time %s: to_time is excluded"(
            span.column.moment ? span.column.columnTimeText(span.from, zone) : givenTimeText(arguments["from_time"], ""),
            span.column.moment ? span.column.columnTimeText(span.to, zone) : givenTimeText(arguments["to_time"], "")));

    JSONValue data = ["log": cast(long) span.log];
    if (count == 0)
    {
        data["records"] = 0L;
        data["complete"] = info.state.loaded;
        auto none = notedResult(!info.state.loaded ? loadingSpanText(info, 0) : goesOn(info)
            ? format!"Log %s has no records now, more may come"(span.log) : format!"Log %s has no records"(span.log), null,
            null, data);
        if (left > 0)
            markGone(none, left);
        return none;
    }

    // A span no time is in: both bounds up to one unit of the column, or its end before any time
    if (span.to == long.min || span.last < span.from)
    {
        auto none = spanAnswer(records, info, span, zone, SpanResult(SpanFound.init, true, count, count));
        logs.markSaid(none, info);
        return none;
    }

    // While it loads: the span may go on past the records loaded
    if (!info.state.loaded && !span.partial)
    {
        long lastTime;
        bool known;
        if (bySummary)
            known = search.edgeTime(0, n, Edge.last, lastTime, &sampled);
        else
            for (size_t record = n; record > left && n - record < 1000 && !known;)
            {
                sampled();
                known = span.column.timeAt(records, --record, msg, lastTime);
            }
        if (!known || span.last > lastTime || !span.column.moment)
        {
            data["records"] = 0L;
            data["complete"] = false;
            data["loading"] = true;
            return notedResult(loadingSpanText(info, count), null, null, data);
        }
    }

    size_t first, end;
    if (span.column.moment && search.inOrder(samples, &sampled)
        && search.firstReaching(span.from, false, first, &sampled)
        && search.firstReaching(span.last, true, end, &sampled))
    {
        SpanFound found;
        if (first < end)
            found = SpanFound(end - first, first, end - 1);
        // In order, the span goes on past the records loaded only if no record loaded is after it
        auto result = spanAnswer(records, info, span, zone, SpanResult(found, true, count, count, !info.state.loaded && end == n));
        logs.markSaid(result, info);
        return result;
    }

    // An exact scan, a job: the one of another span before goes (a model asking while the log
    // loads would leave a scan per call otherwise)
    bool fits(JobWork work) => cast(SpanScan) work !is null; // the key is the whole span
    const call = JobCall(span.key(goesOn(info) ? 0 : n), span.log, info.generation, "scan", "scanning", wait);
    return callJob(jobs, call, context, &fits,
        (out ToolResult early) {
            jobs.cancelUnheld((string key) => TimeSpan.isKey(key), "another span was asked for");
            return cast(ToolWork) new SpanScan(lease, info, span, search.crossing(span.from, span.last));
        },
        (ToolWork work, bool ended, out Answered answered) {
            auto scan = cast(SpanScan) work;
            answered = Answered.whole;
            auto result = scan.answer(zone);
            logs.markSaid(result, scan.info);
            return result;
        }, () => cast(Exception) unreadableError(span.log));
}

// What was found of a span, and how
private struct SpanResult
{
    SpanFound found;
    bool inOrder; // by binary search: nothing is known of what lies outside
    size_t looked, total; // records looked at, of how many
    bool cutByLoad; // records loaded later may be in the span too
    size_t ahead; // records looked at in any order, more than `looked` while a scan goes on
}

// What time_range answers while the log is loading and the span may go on past it
private string loadingSpanText(in LogInfo info, size_t available)
{
    import mcp.logs : loadStatus;
    import std.format : format;

    return format!"Log %s is %s. Ask again once it is loaded, or pass partial: true to look in the %,d records loaded"(
        info.id.toInt, loadStatus(info), available);
}

// The answer of a span
private ToolResult spanAnswer(const Records records, in LogInfo info, in TimeSpan span, immutable TimeZone zone,
    in SpanResult result)
{
    import mcp.logs : goesOn, markGone;
    import std.format : format;

    LogMessage!wchar msg;
    string timeAt(size_t record)
    {
        long time;
        return span.column.timeAt(records, record, msg, time) ? span.column.columnTimeText(time, zone) : "(no time)";
    }

    const found = result.found;
    const ended = result.looked == result.total;
    string edgeText(long time) => time == long.min ? "the start" : time == long.max ? "the end"
        : span.column.columnTimeText(time, zone);
    const spanText = edgeText(span.from) ~ " to " ~ edgeText(span.to);
    JSONValue data = ["log": cast(long) span.log];
    data["records"] = cast(long) found.count;
    data["complete"] = ended;
    data["in_order"] = result.inOrder;
    string text;
    if (found.count == 0)
        text = format!"Log %s: no records from %s"(span.log, spanText);
    else
    {
        const firstTime = timeAt(found.first), lastTime = timeAt(found.last);
        text = format!"Log %s: records %s, the first at %s, the last at %s: %,d record%s from %s"(span.log,
            recordsText(found.first, found.last + 1), firstTime, lastTime, found.count, found.count == 1 ? "" : "s", spanText);
        data["from"] = cast(long) found.first;
        data["to"] = cast(long) found.last + 1; // [from, to)
        data["first_time"] = firstTime;
        data["last_time"] = lastTime;
        if (!result.inOrder)
        {
            data["outside"] = cast(long) found.between;
            if (found.between)
                text ~= format!("\n%,d record%s between them %s outside the span: the time of the log is not in "
                    ~ "order")(found.between, found.between == 1 ? "" : "s", found.between == 1 ? "is" : "are");
        }
    }
    if (span.dateOfLog)
        text ~= "\nA time without its date or year is read on the date of the log's first record";
    if (result.cutByLoad)
    {
        import mcp.logs : loadStatus;

        // The records loaded, not result.total: a scan of the runs of a summary looks at fewer
        text ~= format!"\nOnly the %,d records loaded so far were looked at: %s"(records.length - records.first,
            loadStatus(info));
        data["partial"] = true;
    }
    if (!ended)
    {
        import mcp.job_call : lookedText;

        data["scanning"] = true;
        data["looked_at"] = cast(long) (result.ahead > result.looked ? result.ahead : result.looked);
        text ~= format!"\nPartial, %s%% scanned%s: call again with the same arguments for the whole span"(
            result.looked * 100 / result.total, lookedText(result.ahead, result.looked, result.total));
    }
    if (goesOn(info) && ended)
        text ~= format!"\nThe stream goes on: its records before #%s were looked at"(records.length);
    auto answer = notedResult(text, null, null, data); // no rows: all of the text is notes
    if (records.first > 0)
        markGone(answer, records.first);
    return answer;
}

// The first records of a log the date of a time of day is looked for in
private enum size_t dateRecords = 1000;

// The records sampled on the call's thread between its checks of a cancel
private enum size_t stopCheckSamples = 64;

version (unittest)
{
    import mcp.tool_testing : ToolFixture, TurnHeld, errorOf;
    import std.datetime.timezone : UTC;

    // The parts of a session, and time_range over them
    private struct Fixture
    {
        ToolFixture base;
        alias base this;
        Duration wait = 20.seconds;
        size_t samples = 4096; // to tell whether a log without a summary is in order

        static Fixture make(Duration wait = 20.seconds)
        {
            Fixture f;
            f.base = ToolFixture.make("time_range");
            f.wait = wait;
            return f;
        }

        //! @param cancelled - whether the call was cancelled; null: never
        ToolResult call(string arguments, bool delegate() cancelled = null)
        {
            import std.json : parseJSON;

            bool never() => false;
            return timeRange(logs, jobs, UTC(), wait, samples, parseJSON(arguments), CallContext.init,
                cancelled !is null ? cancelled : &never);
        }

        // A DLT log of records at these seconds since the epoch
        string openDlt(const(uint)[] seconds)
        {
            import formats.dlt.testing_utils : buildDltMessage;
            import std.conv : to;

            ubyte[] data;
            foreach (i, second; seconds)
                data ~= buildDltMessage("ECU1", second, 0, 0, cast(ubyte) i, [0xAA]);
            return open("log.dlt", data).to!string;
        }
    }

    // 2025-11-03T10:19:00Z, in seconds since the epoch
    private enum uint moment = 1_762_165_140;
}

@("time_range: a log in order, by binary search: the range and the times of its ends")
unittest
{
    import std.algorithm.iteration : map;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.range : iota;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openDlt(iota(0, 100).map!(i => moment + cast(uint) i * 10).array); // one every 10 s
    const result = f.call(`{"log": ` ~ id ~ `, "from_time": "2025-11-03T10:20:00Z", "to_time": "2025-11-03T10:21:05Z"}`);
    assert(result.text == "Log " ~ id ~ ": records [#6, #13), the first at 2025-11-03T10:20:00.000+00:00, the last at "
        ~ "2025-11-03T10:21:00.000+00:00: 7 records from 2025-11-03T10:20:00.000+00:00 to "
        ~ "2025-11-03T10:21:05.000+00:00", result.text);
    const data = result.structured;
    assert(data["from"].integer == 6 && data["to"].integer == 13 && data["in_order"].boolean && data["complete"].boolean);
    assert(f.jobs.length == 0, "no job: binary search");

    const day = f.call(`{"log": ` ~ id ~ `, "from_time": "10:20:01", "to_time": "10:20:31"}`);
    assert(day.text.canFind(": records [#7, #10),") && day.text.canFind("on the date of the log's first record"), day.text);
    const open = f.call(`{"log": ` ~ id ~ `, "from_time": "10:35"}`);
    assert(open.text.canFind(": records [#96, #100),") && open.text.canFind(" to the end"), open.text);
    const before = f.call(`{"log": ` ~ id ~ `, "to_time": "10:18"}`);
    assert(before.text.canFind(": no records from the start to 2025-11-03T10:18:00.000+00:00"), before.text);
    const between = f.call(`{"log": ` ~ id ~ `, "from_time": "10:20:01", "to_time": "10:20:02"}`);
    assert(between.text.canFind(": no records from"), between.text);
    const minute = f.call(`{"log": ` ~ id ~ `, "from_time": "10:20", "to_time": "10:21"}`);
    assert(minute.text.canFind(": records [#6, #12),"), "to_time excluded: " ~ minute.text);
}

@("time_range: a log out of order is scanned exactly, and says what lies outside")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    // 10:19:00, :10, :20, then a jump back to :05, then :30, :40
    const id = f.openDlt([moment, moment + 10, moment + 20, moment + 5, moment + 30, moment + 40]);
    const result = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:08", "to_time": "10:19:35"}`);
    assert(result.text.canFind(": records [#1, #5), the first at 2025-11-03T10:19:10.000+00:00, the last at 2025-11-03T10:19:30.000+00:00: "
        ~ "3 records from"), result.text);
    assert(result.text.canFind("\n1 record between them is outside the span: the time of the log is not in order"),
        result.text);
    assert(!result.structured["in_order"].boolean && result.structured["outside"].integer == 1);
}

@("time_range: a log out of order where a sample would not tell is scanned: the summary tells")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    f.samples = 2; // the first record and the last only
    const id = f.openDlt([moment, moment + 10, moment + 5, moment + 20]);
    const result = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:08", "to_time": "10:19:15"}`);
    assert(!result.structured["in_order"].boolean, result.text);
    assert(result.text.canFind(": records [#1, #2),"), result.text);
}

@("time_range: a log out of order scans the blocks of its summary that may hold the span, and the records after them")
unittest
{
    import core.thread : Thread;
    import core.time : msecs, MonoTime;
    import std.conv : to;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(0.seconds);
    scope (exit)
        f.close();
    uint[] seconds;
    foreach (block; 0 .. 3)
        foreach (i; 0 .. 4096)
            seconds ~= moment + block * 10_000 + i;
    seconds ~= moment + 5; // out of order, after the blocks
    const id = f.openDlt(seconds);

    ToolResult whole(string call)
    {
        ToolResult result;
        foreach (_; 0 .. 500)
        {
            result = f.call(call);
            if (result.structured["complete"].boolean)
                break;
            Thread.sleep(10.msecs);
        }
        return result;
    }

    const second = `{"log": ` ~ id ~ `, "from_time": "13:05:40", "to_time": "13:05:51"}`; // block 1
    // The first call asks for the summary of the log: a pass of the document builds it
    whole(second);
    const deadline = MonoTime.currTime + 10.seconds;
    while (MonoTime.currTime < deadline)
    {
        auto lease = f.logs.lease(cast(uint) id.to!int);
        if (lease.records.timeBlocks.length == 3)
            break;
        f.store.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    assert(f.logs.lease(cast(uint) id.to!int).records.timeBlocks.length == 3, "the summary built");

    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release(); // a failed assert doesn't leave the scans held
    f.call(second);
    const progress = (cast(SpanScan) f.jobs.onlyWork).progress;
    turn.release();
    // Block 1 and the record after the blocks, block 2 between them: closer than a block of a
    // scan (TimeSearch.crossing), it is scanned with them; block 0 is skipped
    assert(progress == [0, 2 * 4096 + 1], "blocks 1 and 2 and the record after the blocks");
    const inSecond = whole(second);
    assert(inSecond.text.canFind(": records [#4096, #4107),") && inSecond.structured["outside"].integer == 0,
        inSecond.text);

    // Block 0 and the record after the blocks: the blocks skipped between are outside
    const first = whole(`{"log": ` ~ id ~ `, "from_time": "10:19:00", "to_time": "10:19:06"}`);
    assert(first.text.canFind(": records [#0, #12289),") && first.text.canFind(": 7 records from"), first.text);
    assert(first.structured["outside"].integer == 4090 + 2 * 4096, first.text);
}

@("time_range: a scan not done in time answers how far it got; the same call picks it up")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(0.seconds);
    scope (exit)
        f.close();
    const id = f.openDlt([moment, moment + 10, moment + 5]);
    auto turn = new TurnHeld(f.scans);
    const first = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:00", "to_time": "10:19:07"}`);
    assert(first.text.canFind("Partial, 0% scanned: call again with the same arguments"), first.text);
    assert(first.structured["scanning"].boolean && f.jobs.length == 1);
    turn.release();
    ToolResult whole;
    foreach (_; 0 .. 300)
    {
        whole = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:00", "to_time": "10:19:07"}`);
        if (whole.structured["complete"].boolean)
            break;
        Thread.sleep(10.msecs);
    }
    assert(whole.text.canFind(": records [#0, #3),") && whole.text.canFind("\n1 record between them"), whole.text);
    assert(f.jobs.length == 0);
}

@("time_range: a scan says how many records it looked at past what it scanned in order")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(0.seconds);
    scope (exit)
        f.close();
    const id = f.openDlt([moment, moment + 10, moment + 5, moment + 7]);
    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release();
    const call = `{"log": ` ~ id ~ `, "from_time": "10:19:00", "to_time": "10:19:07"}`;
    f.call(call);
    auto going = cast(SpanScan) f.jobs.onlyWork;
    going._looked.add(2);
    const first = f.call(call);
    assert(first.text.canFind("\nPartial, 0% scanned (50% looked at): call again with the same arguments"), first.text);
    assert(first.structured["looked_at"].integer == 2, first.text);
    assert(going.progress == [2, 4], "the progress of the job moves");
    f.jobs.end(); // before the turn is let go: the jobs leave the queue unscanned
}

@("SpanFound: parts merged in order count what lies between the first and the last")
unittest
{
    // in: 2, 5, 9; out: 0, 1, 3, 4, 6, 7, 8, 10
    const inSpan = [false, false, true, false, false, true, false, false, false, true, false];
    SpanFound whole;
    foreach (i, yes; inSpan)
        whole.add(i, yes);
    foreach (cut; 0 .. inSpan.length + 1)
    {
        SpanFound a, b;
        foreach (i, yes; inSpan[0 .. cut])
            a.add(i, yes);
        foreach (i, yes; inSpan[cut .. $])
            b.add(cut + i, yes);
        a.merge(b);
        assert(a == whole);
    }
    assert(whole.count == 3 && whole.first == 2 && whole.last == 9 && whole.between == 5 && whole.outside == 8);
}

@("time_range: the samples read on the call's thread stop once the call is cancelled, before a job")
unittest
{
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.range : iota;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openDlt(iota(0, 300).map!(i => moment + cast(uint) i).array);
    size_t asked;
    const error = errorOf(() {
        f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:10", "to_time": "10:19:20"}`, () => ++asked > 2);
    });
    assert(error == "the call was cancelled", error);
    assert(f.jobs.length == 0, "no scan started");
    assert(f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:10", "to_time": "10:19:20"}`).structured["complete"].boolean);
}

@("time_range: a wrong call says why")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openDlt([moment]);
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `}`); }) == "give from_time, to_time or both");
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "from_time": "soon"}`); }).canFind("is no time"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "from_time": "10:20", "to_time": "10:19"}`); })
        .canFind("is not before to_time"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "from_time": "10:20", "to_time": "10:20"}`); })
        .canFind("is not before to_time"), "to_time is excluded: an empty span");
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "from_time": 1, "column": "ecu"}`); }).canFind("is no time"));
    const text = f.open("plain.log", cast(const(ubyte)[]) "one\ntwo\n").to!string;
    assert(errorOf(() { f.call(`{"log": ` ~ text ~ `, "from_time": "10:19"}`); }) == "log " ~ text
        ~ " has no time column");
}

@("time_range: while the log loads, a span past the records loaded is its status; within them, or with partial, an answer")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    ubyte[] data;
    foreach (i; 0 .. 10)
        data ~= buildDltMessage("ECU1", moment + i * 10, 0, 0, cast(ubyte) i, [0xAA]);
    const id = f.openLoading("loading.dlt", data, 10);
    const past = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:30", "to_time": "10:30"}`);
    assert(past.text.canFind("Ask again once it is loaded, or pass partial: true to look in the 10 records loaded"),
        past.text);
    assert(past.structured["loading"].boolean && !past.structured["complete"].boolean);
    const within = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:30", "to_time": "10:19:50"}`);
    assert(within.text.canFind(": records [#3, #5),") && "partial" !in within.structured.object, within.text);
    assert(!within.text.canFind("Only the"), "a span in order ending before the last record loaded is whole");
    const toLast = f.call(`{"log": ` ~ id ~ `, "from_time": "10:20:20", "to_time": "10:20:30"}`);
    assert(toLast.text.canFind(": records [#8, #9),"), "a span ending at the last record loaded, excluded, is whole: "
        ~ toLast.text);
    const partial = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:30", "to_time": "10:30", "partial": true}`);
    assert(partial.text.canFind(": records [#3, #10),"), partial.text);
    assert(partial.text.canFind("\nOnly the 10 records loaded so far were looked at: loading"), partial.text);
}

@("time_range: a time since boot is read in seconds and scanned exactly")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    import std.conv : to;

    const id = f.open("boot.dmesg", cast(const(ubyte)[]) ("[    0.500000] one\n[    1.000000] two\n"
        ~ "[    2.250000] three\n[    3.000000] four\n")).to!string;
    const result = f.call(`{"log": ` ~ id ~ `, "from_time": 0.9, "to_time": "2.5"}`);
    assert(result.text.canFind(": records [#1, #3), the first at 1.000000, the last at 2.250000: 2 records from 0.900000 to 2.500000"),
        result.text);
    assert(f.call(`{"log": ` ~ id ~ `, "from_time": 0.9, "to_time": 2.25}`).text.canFind(": records [#1, #2),"),
        "to_time excluded");
    const within = f.call(`{"log": ` ~ id ~ `, "from_time": "0.9999999991", "to_time": "0.9999999993"}`);
    assert(!within.isError && within.structured["records"].integer == 0,
        "both bounds up to the same nanosecond: no record, not a wrong call");
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "from_time": "0.9999999993", "to_time": "0.9999999991"}`); })
        .canFind("is not before to_time"), "the bounds compared as given");
    assert(!result.structured["in_order"].boolean && result.structured["outside"].integer == 0);
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "from_time": "10:19"}`); }).canFind("counts seconds"));
}

@("time_range: a span no record can be in answers none at once, without a scan")
unittest
{
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.open("boot.dmesg", cast(const(ubyte)[]) "[    0.500000] one\n[    1.000000] two\n").to!string;
    foreach (bounds; [`"from_time": "0.9999999991", "to_time": "0.9999999993"`, `"to_time": -1e12`,
        `"from_time": -2e12, "to_time": -1e12`])
    {
        const none = f.call(`{"log": ` ~ id ~ `, ` ~ bounds ~ `}`);
        assert(!none.isError && none.structured["records"].integer == 0, bounds ~ ": " ~ none.text);
        assert(f.jobs.length == 0, bounds ~ ": no scan");
    }
}

@("time_range: a long run of records without a time is searched by the summary, without decoding")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.format : format;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    string text;
    foreach (i; 0 .. 5)
        text ~= format!"11-03 10:19:%02d.000  1234  1250 I TAG: early %s\n"(i * 10, i);
    foreach (i; 0 .. 3000) // the middle is 1,500 records before a time: past probeRecords
        text ~= "--------- beginning of main\n";
    foreach (i; 0 .. 5)
        text ~= format!"11-03 10:20:%02d.000  1234  1250 I TAG: late %s\n"(i * 10, i);
    const id = f.open("gap.logcat", cast(const(ubyte)[]) text).to!string;
    const result = f.call(`{"log": ` ~ id ~ `, "from_time": "10:20:05", "to_time": "10:20:25"}`);
    assert(result.text.canFind(": records [#3006, #3008),"), result.text);
    assert(result.structured["in_order"].boolean,
        "by binary search: the summary reads the times of a block without decoding (domain/time_search)");
}

@("time_range: the data says in notes how the times were read")
unittest
{
    import mcp.tool_testing : notesOf;
    import std.algorithm.searching : canFind, startsWith;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openDlt([moment, moment + 10, moment + 20]);
    const notes = notesOf(f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:05", "to_time": "10:19:30"}`));
    assert(notes.length == 2 && notes[0].startsWith("Log " ~ id ~ ": records [#1, #3), the first at ")
        && notes[0].canFind("2 records from 2025-11-03T10:19:05.000+00:00 to 2025-11-03T10:19:30.000+00:00"), notes[0]);
    assert(notes[1] == "A time without its date or year is read on the date of the log's first record");
}

version (unittest)
{
    // A stream of candump lines at these seconds, its records before `first` gone
    private string openTrimmedStream(ref Fixture f, const(double)[] seconds, size_t first)
    {
        import domain.index.test_store : canLines;
        import formats.can.candump : CandumpFormat;

        const id = f.openStream(cast(const(ubyte)[]) canLines(seconds), seconds.length, new CandumpFormat());
        assert(f.trimStream(id, first) == first);
        return id;
    }
}

@("time_range: of a stream whose head went, in order or not, among the records left, said with the stream going on")
unittest
{
    import mcp.tool_testing : notesOf;
    import std.algorithm.searching : canFind;

    foreach (inOrder; [true, false])
    {
        auto f = Fixture.make();
        scope (exit)
            f.close();
        const id = openTrimmedStream(f, inOrder ? [1, 2, 3, 4, 5, 6] : [1, 2, 3, 5, 4, 6], 2);
        const r = f.call(`{"log": ` ~ id ~ `, "from_time": "1970-01-01T00:00:01Z", "to_time": "1970-01-01T00:00:05Z"}`);
        const data = r.structured;
        assert(data["in_order"].boolean == inOrder && data["complete"].boolean, r.text);
        assert(data["from"].integer == 2 && data["to"].integer == (inOrder ? 4 : 5) && data["records"].integer == 2, r.text);
        assert(notesOf(r).canFind("Records before #2 are gone: the stream keeps only its latest ones"));
        assert(data["goneBefore"].integer == 2);
        assert(r.text.canFind("The stream goes on: its records before #6 were looked at"), r.text);
    }
}

@("time_range: of a stream whose head went, the date of a time of day is of the records left, sampled too")
unittest
{
    import domain.index.test_store : noTime;
    import std.algorithm.searching : canFind;

    enum day = 86_400.0;
    {
        auto f = Fixture.make();
        scope (exit)
            f.close();
        const id = openTrimmedStream(f, [1, day + 1, day + 2, day + 3], 1);
        const r = f.call(`{"log": ` ~ id ~ `, "from_time": "00:00:02", "to_time": "00:00:04"}`);
        assert(r.structured["from"].integer == 2 && r.structured["to"].integer == 4, r.text);
    }
    double[] late = [day + 5]; // no time in the first records left: a sample tells the date
    foreach (_; 0 .. dateRecords + 10)
        late ~= noTime;
    late ~= day + 7;
    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = openTrimmedStream(f, late, 1);
    const r = f.call(`{"log": ` ~ id ~ `, "from_time": "00:00:06", "to_time": "00:00:08"}`);
    assert(r.structured["from"].integer == late.length - 1, r.text);
}

@("time_range: of a stream with no record left, none, and said")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openStreamOfNone();
    const r = f.call(`{"log": ` ~ id ~ `, "from_time": "1970-01-01T00:00:01Z"}`);
    assert(r.structured["records"].integer == 0 && r.text.canFind("Records before #1 are gone"), r.text);
}

@("time_range: of a stream going on, a repeat picks up the scan though more records came")
unittest
{
    import core.time : msecs;
    import domain.index.test_store : canLines;
    import formats.can.candump : CandumpFormat;

    auto f = Fixture.make(1.msecs);
    scope (exit)
        f.close();
    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release();
    const id = f.openStream(cast(const(ubyte)[]) canLines([1, 3, 2, 4]), 4, new CandumpFormat());
    const ask = `{"log": ` ~ id ~ `, "from_time": "1970-01-01T00:00:01Z"}`;
    assert(!f.call(ask).structured["complete"].boolean);
    auto work = f.jobs.onlyWork;
    f.growStream(id, cast(const(ubyte)[]) canLines([5]), 5);
    f.call(ask);
    assert(f.jobs.onlyWork is work, "not begun anew");
}

@("time_range: a stream that needs the room of its records while they are scanned: call again")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import domain.time_search : RecordRun;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openStream(20);
    LogInfo info;
    auto lease = f.logs.lease(id.to!uint, info);
    TimeSpan span;
    span.log = id.to!uint;
    auto scan = new SpanScan(lease, info, span, [RecordRun(0, 20)]);
    scope (exit)
        scan.close();
    f.askStreamRoom(id, 5);
    assert(scan.yields && errorOf(() { scan.answer(UTC()); }).canFind("Call again"));
}
