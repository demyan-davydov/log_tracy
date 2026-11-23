//! The tool time_range: the records of a log in a span of time, as a range of record numbers
//! with the exact time of its first and last record ("what was there from 10:19 to 10:25" →
//! records #120,455-#131,002), for search or read_records to take on. A time the model gives
//! is read by mcp/time_text. When the time of the column is a moment (absolute or local) and
//! goes in order (a sample of the log tells), the range is found by binary search, at once;
//! otherwise (a time since boot, a duration, a log out of order) by an exact parallel scan,
//! a background job (mcp/job_call) that also says how many records between the first and the
//! last are outside the span.
module mcp.time_range;

import core.time : Duration, seconds;
import domain.index.match_scan : ScanProgress;
import domain.index.record_store : Records;
import domain.time_column : TimeColumn;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage, TimeKind;
import mcp.job_call : ToolWork;
import mcp.jobs : JobWork, Jobs;
import mcp.logs : LogInfo, SessionLogs;
import mcp.session : CallContext, notedResult, Tool, ToolResult;
import mcp.time_text : columnTimeText, readColumnTime, timeColumnOf;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
import std.parallelism : TaskPool;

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
            ~ "its first and last record: pass the range to search or read_records (from, to). from_time and "
            ~ "to_time (both included; one may be left out) as read_records shows times: 2025-11-03T10:19:51.123 "
            ~ "with or without an offset (+01:00, Z; without: the local time), or the time of day only (10:19, "
            ~ "10:19:51.5: the date of the log); seconds for a time since boot and a duration column. column: the "
            ~ "time column (get_columns), the first one when omitted. A log whose time is not in order is scanned: "
            ~ "the answer says how many records between the first and the last are outside the span.",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer", "description": "Id of the log"},
            "from_time": {"type": ["string", "number"], "description": "Start of the span"},
            "to_time": {"type": ["string", "number"], "description": "End of the span, included"},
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
            "loading": {"type": "boolean"}, "partial": {"type": "boolean"}, "renumbered": {"type": "boolean"},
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
    long from = long.min, to = long.max; // in the column's terms, both included
    bool dateOfLog; // a time of day was given: the date is the log's
    bool partial;

    //! @returns the key of a job scanning the span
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

//! @brief An exact scan of a span over the records of a log, the work of a job
final class SpanScan : ToolWork
{
    import core.sync.mutex : Mutex;
    import domain.index.record_store : RecordsLease;

    private RecordsLease _lease;
    private LogInfo _info;
    private TimeSpan _span;
    private size_t _end; // the records scanned: [0, _end)
    private Mutex _lock; // over what is below
    private SpanFound _found;
    private size_t _scanned;
    private bool _ended;
    private ScanProgress _looked; // the records folded in any order, ahead of _scanned

    this(RecordsLease lease, LogInfo info, TimeSpan span, size_t end)
    {
        _looked = new ScanProgress;
        _lease = lease;
        _info = info;
        _span = span;
        _end = end;
        _lock = new Mutex;
    }

    void run(TaskPool pool, scope bool delegate() cancelled)
    {
        import domain.index.record_fold : foldRecords;

        const span = _span;
        const ended = foldRecords!SpanFound(_lease.records, 0, _end, (size_t p) => p,
            (ref SpanFound acc, size_t record, ref const(LogMessage!wchar) msg) {
                long time;
                if (span.column.timeOf(msg, time))
                    acc.add(record, time >= span.from && time <= span.to);
            },
            cancelled,
            (size_t done, ref SpanFound block) {
                synchronized (_lock)
                {
                    _found.merge(block);
                    _scanned = done;
                }
                return true;
            }, pool, _looked);
        if (ended)
            synchronized (_lock)
                _ended = true;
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
            return [max(_scanned, _looked.positions), _end];
    }

    bool closing()
    {
        auto records = _lease.records;
        return records.lost || records.closing;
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
        import std.algorithm.comparison : max;

        const looked = max(scanned, _looked.positions); // read after: never behind it
        // While the log loads, records yet to come may fall in the span: a log out of order
        return spanAnswer(_lease.records, _info, _span, zone, SpanResult(found, false, ended ? _end : scanned, _end,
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
    import mcp.logs : unreadableError;
    import mcp.session : ToolError;
    import std.format : format;

    const args = Arguments(arguments, ["log", "from_time", "to_time", "column", "partial"]);
    TimeSpan span;
    span.log = cast(uint) args.integer("log", 1, uint.max);
    span.partial = args.flag("partial", false);
    if (!args.has("from_time") && !args.has("to_time"))
        throw new ToolError("give from_time, to_time or both");

    LogInfo info;
    auto lease = logs.lease(span.log, info); // a job takes a copy of its own
    auto records = lease.records;
    span.column = timeColumnOf(info.columns, args.text("column", null), span.log);
    const n = records.length;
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

    // The date of a time of day: the first record of the log with a time, among its first
    // ones, or else of a sample of all of it
    long day;
    bool dayKnown;
    foreach (record; 0 .. n < probeRecords ? n : probeRecords)
    {
        sampled();
        if ((dayKnown = span.column.timeAt(records, record, msg, day)) == true)
            break;
    }
    for (size_t i = 0; !dayKnown && n > 1 && i < samples; ++i)
    {
        sampled();
        dayKnown = span.column.timeAt(records, i * (n - 1) / (samples - 1), msg, day);
    }
    if (args.has("from_time"))
        span.from = span.column.readColumnTime(arguments["from_time"], "from_time", zone, day, span.dateOfLog);
    if (args.has("to_time"))
        span.to = span.column.readColumnTime(arguments["to_time"], "to_time", zone, day, span.dateOfLog);
    if (span.to < span.from)
        throw new ToolError(format!"from_time %s is after to_time %s"(span.column.columnTimeText(span.from, zone),
            span.column.columnTimeText(span.to, zone)));

    JSONValue data = ["log": cast(long) span.log];
    if (n == 0)
    {
        data["records"] = 0L;
        data["complete"] = info.state.loaded;
        return notedResult(info.state.loaded ? format!"Log %s has no records"(span.log) : loadingSpanText(info, 0), null,
            null, data);
    }

    // While it loads: the span may go on past the records loaded
    if (!info.state.loaded && !span.partial)
    {
        long lastTime;
        size_t record = n;
        bool known;
        while (record > 0 && n - record < 1000 && !known)
        {
            sampled();
            known = span.column.timeAt(records, --record, msg, lastTime);
        }
        if (!known || span.to > lastTime || !span.column.moment)
        {
            data["records"] = 0L;
            data["complete"] = false;
            data["loading"] = true;
            return notedResult(loadingSpanText(info, n), null, null, data);
        }
    }

    size_t first, end;
    if (span.column.moment && inOrder(records, span.column, samples, &sampled)
        && firstAfter(records, span.column, span.from, false, first, &sampled)
        && firstAfter(records, span.column, span.to, true, end, &sampled))
    {
        SpanFound found;
        if (first < end)
            found = SpanFound(end - first, first, end - 1);
        // In order, the span goes on past the records loaded only if no record loaded is after it
        auto result = spanAnswer(records, info, span, zone, SpanResult(found, true, n, n, !info.state.loaded && end == n));
        logs.markSaid(result, info);
        return result;
    }

    // An exact scan, a job: the one of another span before goes (a model asking while the log
    // loads would leave a scan per call otherwise)
    bool fits(JobWork work) => cast(SpanScan) work !is null; // the key is the whole span
    const call = JobCall(span.key(n), span.log, info.generation, "scan", "scanning", wait);
    return callJob(jobs, call, context, &fits,
        (out ToolResult early) {
            jobs.cancelUnheld((string key) => TimeSpan.isKey(key), "another span was asked for");
            return cast(ToolWork) new SpanScan(lease, info, span, n);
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
    import std.format : format;

    LogMessage!wchar msg;
    string timeAt(size_t record)
    {
        long time;
        return span.column.timeAt(records, record, msg, time) ? span.column.columnTimeText(time, zone) : "(no time)";
    }

    const found = result.found;
    const ended = result.looked == result.total;
    const spanText = (span.from == long.min ? "the start" : span.column.columnTimeText(span.from, zone)) ~ " to "
        ~ (span.to == long.max ? "the end" : span.column.columnTimeText(span.to, zone));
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
        text = format!"Log %s: records #%s-#%s, from %s to %s: %,d record%s from %s"(span.log, found.first, found.last,
            firstTime, lastTime, found.count, found.count == 1 ? "" : "s", spanText);
        data["from"] = cast(long) found.first;
        data["to"] = cast(long) found.last;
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

        text ~= format!"\nOnly the %,d records loaded so far were looked at: %s"(result.total, loadStatus(info));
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
    return notedResult(text, null, null, data); // no rows: all of the text is notes
}

// true if the times of a sample of `samples` records, evenly spread, are in order. `sampled`
// is called before each record read (it throws to stop)
private bool inOrder(ref const Records records, in TimeColumn column, size_t samples, scope void delegate() sampled)
{
    const n = records.length;
    LogMessage!wchar msg;
    long previous = long.min;
    foreach (i; 0 .. samples < n ? samples : n)
    {
        const record = samples < n ? i * (n - 1) / (samples - 1) : i;
        sampled();
        long time;
        if (!column.timeAt(records, record, msg, time))
            continue;
        if (time < previous)
            return false;
        previous = time;
    }
    return true;
}

// Sets `found` to the first record whose time is at or past `time` (`after`: past it) of a
// log in order; records.length if none. A record without a time is passed for the next one
// with a time, up to probeRecords of them: false past that (a long run without a time would
// make the search a scan on the call's thread: an exact scan, a job, does it then)
private bool firstAfter(ref const Records records, in TimeColumn column, long time, bool after, out size_t found,
    scope void delegate() sampled)
{
    LogMessage!wchar msg;
    size_t lo = 0, hi = records.length;
    found = records.length;
    while (lo < hi)
    {
        const mid = lo + (hi - lo) / 2;
        size_t at = mid;
        long t;
        for (;; ++at)
        {
            if (at == hi)
                break;
            sampled();
            if (column.timeAt(records, at, msg, t))
                break;
            if (at + 1 - mid == probeRecords)
                return false;
        }
        if (at == hi)
        {
            hi = mid; // no time in [mid, hi): the answer, if any, is before
            continue;
        }
        if (after ? t > time : t >= time)
        {
            found = at;
            hi = mid;
        }
        else
            lo = at + 1;
    }
    return true;
}

// The most records without a time a binary search passes for one with a time
private enum size_t probeRecords = 1000;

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
            return timeRange(logs, jobs, UTC(), wait, 4096, parseJSON(arguments), CallContext.init,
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
    assert(result.text == "Log " ~ id ~ ": records #6-#12, from 2025-11-03T10:20:00.000+00:00 to "
        ~ "2025-11-03T10:21:00.000+00:00: 7 records from 2025-11-03T10:20:00.000+00:00 to "
        ~ "2025-11-03T10:21:05.000+00:00", result.text);
    const data = result.structured;
    assert(data["from"].integer == 6 && data["to"].integer == 12 && data["in_order"].boolean && data["complete"].boolean);
    assert(f.jobs.length == 0, "no job: binary search");

    const day = f.call(`{"log": ` ~ id ~ `, "from_time": "10:20:01", "to_time": "10:20:30"}`);
    assert(day.text.canFind(": records #7-#9,") && day.text.canFind("on the date of the log's first record"), day.text);
    const open = f.call(`{"log": ` ~ id ~ `, "from_time": "10:35"}`);
    assert(open.text.canFind(": records #96-#99,") && open.text.canFind(" to the end"), open.text);
    const before = f.call(`{"log": ` ~ id ~ `, "to_time": "10:18"}`);
    assert(before.text.canFind(": no records from the start to 2025-11-03T10:18:00.000+00:00"), before.text);
    const between = f.call(`{"log": ` ~ id ~ `, "from_time": "10:20:01", "to_time": "10:20:02"}`);
    assert(between.text.canFind(": no records from"), between.text);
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
    assert(result.text.canFind(": records #1-#4, from 2025-11-03T10:19:10.000+00:00 to 2025-11-03T10:19:30.000+00:00: "
        ~ "3 records from"), result.text);
    assert(result.text.canFind("\n1 record between them is outside the span: the time of the log is not in order"),
        result.text);
    assert(!result.structured["in_order"].boolean && result.structured["outside"].integer == 1);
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
    assert(whole.text.canFind(": records #0-#2,") && whole.text.canFind("\n1 record between them"), whole.text);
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
        .canFind("is after to_time"));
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
    assert(within.text.canFind(": records #3-#5,") && "partial" !in within.structured.object, within.text);
    assert(!within.text.canFind("Only the"), "a span in order ending before the last record loaded is whole");
    const partial = f.call(`{"log": ` ~ id ~ `, "from_time": "10:19:30", "to_time": "10:30", "partial": true}`);
    assert(partial.text.canFind(": records #3-#9,"), partial.text);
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
    assert(result.text.canFind(": records #1-#2, from 1.000000 to 2.250000: 2 records from 0.900000 to 2.500000"),
        result.text);
    assert(!result.structured["in_order"].boolean && result.structured["outside"].integer == 0);
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "from_time": "10:19"}`); }).canFind("counts seconds"));
}

@("time_range: a long run of records without a time is no binary search on the call's thread, but a scan")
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
    assert(result.text.canFind(": records #3006-#3007,"), result.text);
    assert(!result.structured["in_order"].boolean, "searched by a scan");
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
    assert(notes.length == 2 && notes[0].startsWith("Log " ~ id ~ ": records #1-#2, from ")
        && notes[0].canFind("2 records from 2025-11-03T10:19:05.000+00:00 to 2025-11-03T10:19:30.000+00:00"), notes[0]);
    assert(notes[1] == "A time without its date or year is read on the date of the log's first record");
}
