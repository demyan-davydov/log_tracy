//! The counts of a log: count_by (how many records in each group: by the value of a
//! column, or by time in steps) and top_messages (the most or the least frequent messages,
//! their texts compared by template: utils/text_template). A count is exact: the records
//! selected (mcp/record_range) are folded in parallel blocks on the threads of agents
//! (domain/index/record_fold), each into a table of its own (utils/group_table) merged in
//! order, as a background job (mcp/job_call): a long count answers what it counted so far,
//! and the same call asked again answers more of the same count (docs/stories/mcp.md,
//! «Долгий подсчет»). What a count keeps of a group is its number and its first and last
//! record; the text shown of a group is made at the end, from its first record.
module mcp.counts;

import core.time : Duration, seconds;
import domain.index.match_scan : ScanProgress;
import domain.time_column : TimeColumn;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage, TimeKind;
import mcp.job_call : lookedText, ToolWork;
import mcp.jobs : JobWork, Jobs;
import mcp.logs : LogInfo, SessionLogs;
import mcp.record_range : PreparedRange, RecordQuery, recordsText;
import mcp.session : CallContext, notedResult, Tool, ToolResult;
import mcp.time_text : columnTimeText, timeColumnOf;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
import std.parallelism : TaskPool;
import utils.parallel_scan : ScanTurns;
import utils.group_table : Group, GroupTable;

//! The most groups a count takes by default: more is an error that asks to narrow it
enum size_t maxGroupsDefault = 1_000_000;

//! @returns the tool count_by over the logs of `logs`, counted as jobs of `jobs`, times
//!   written in `zone`
//! @param wait - the longest a call waits for its count: then it answers what was counted so far
//! @param maxGroups - more groups than that: an error that asks to narrow the count
//! @param states - what the counts of a log that may go on leave for the next one, of the session
Tool countByTool(SessionLogs logs, Jobs jobs, CountStates states, immutable TimeZone zone, Duration wait,
    size_t maxGroups = maxGroupsDefault)
{
    import mcp.session : ToolAnnotations;
    import std.json : parseJSON;

    Tool tool = {
        name: "count_by", title: "Count the records of a log by group",
        description: "Count the records of a log in each group: by the value of a column (group_by: its id, as "
            ~ "get_columns tells: level, app, ...) or by time in steps (group_by: time:10s, time:1m, time:500ms, "
            ~ "time:1h, time:1d; the first time column). Gives each group with its count and its first and last "
            ~ "record (read them with read_records); groups of a column the most first, time steps in order (only "
            ~ "those with records). Counts the records that match regex and filter (as search takes them) in "
            ~ "[from, to), to excluded. A long count answers what it counted so far: call again with the same arguments for more. "
            ~ "Called again once more of a loading log is loaded, it counts only the records loaded since.",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer", "description": "Id of the log"},
            "group_by": {"type": "string", "description": "Id of a column, or time:<step> (10s, 1m, 500ms, 1h, 1d)"},
            "regex": {"type": "string", "description": "Count only the records this regular expression matches"},
            "ignore_case": {"type": "boolean", "default": true},
            "column": {"type": "string", "description": "Column the regex is looked for in; the text of the record when omitted"},
            "filter": {"type": "object", "description": "Conditions on the columns, as search takes them"},
            "from": {"type": "integer", "minimum": 0, "description": "First record counted"},
            "to": {"type": "integer", "minimum": 1, "description": "End of the records counted, excluded: the last is to - 1"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 500, "default": 20, "description": "The most groups shown"},
            "partial": {"type": "boolean", "default": false,
                "description": "While the log loads: count the records loaded so far"}},
            "required": ["log", "group_by"]}`),
        outputSchema: countSchema,
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => count(logs, jobs, states, zone, wait, maxGroups,
            CountQuery.countBy(arguments), context),
    };
    return tool;
}

//! @returns the tool top_messages over the logs of `logs`, counted as jobs of `jobs`
Tool topMessagesTool(SessionLogs logs, Jobs jobs, CountStates states, immutable TimeZone zone, Duration wait,
    size_t maxGroups = maxGroupsDefault)
{
    import mcp.session : ToolAnnotations;
    import std.json : parseJSON;

    Tool tool = {
        name: "top_messages", title: "The most or least frequent messages of a log",
        description: "The most frequent messages of a log (what floods it), or the least frequent (order: least: among "
            ~ "errors the rare ones are often the cause). Texts are compared by template: numbers and hex values are "
            ~ "# (\"Retry 3 of 5 for id=48716\" is \"Retry # of # for id=#\"). per: ids of the columns of the sender "
            ~ "(e.g. ecu, app, ctx; or tag): a template is counted apart for each sender. Gives each template with "
            ~ "its count, its first and last record and its first record in full. Counts the records that match "
            ~ "regex and filter (as search takes them) in [from, to), to excluded. A long count answers what it counted so far: "
            ~ "call again with the same arguments for more.",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer", "description": "Id of the log"},
            "per": {"type": "array", "items": {"type": "string"}, "description": "Columns of the sender a template is counted apart for"},
            "order": {"type": "string", "enum": ["most", "least"], "default": "most"},
            "regex": {"type": "string", "description": "Count only the records this regular expression matches"},
            "ignore_case": {"type": "boolean", "default": true},
            "column": {"type": "string", "description": "Column the regex is looked for in; the text of the record when omitted"},
            "filter": {"type": "object", "description": "Conditions on the columns, as search takes them"},
            "from": {"type": "integer", "minimum": 0, "description": "First record counted"},
            "to": {"type": "integer", "minimum": 1, "description": "End of the records counted, excluded: the last is to - 1"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 500, "default": 20, "description": "The most templates shown"},
            "max_chars": {"type": "integer", "minimum": 1, "maximum": 20000, "default": 300},
            "partial": {"type": "boolean", "default": false,
                "description": "While the log loads: count the records loaded so far"}},
            "required": ["log"]}`),
        outputSchema: countSchema,
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => count(logs, jobs, states, zone, wait, maxGroups,
            CountQuery.topMessages(arguments), context),
    };
    return tool;
}

// The output schema of both counts
private JSONValue countSchema()
{
    import std.json : parseJSON;

    return parseJSON(`{"type": "object", "properties": {
        "log": {"type": "integer"}, "records": {"type": "integer"}, "groups": {"type": "integer"},
        "complete": {"type": "boolean"}, "counting": {"type": "boolean"}, "stopped": {"type": "boolean"}, "scanned": {"type": "integer"},
        "looked_at": {"type": "integer"},
        "loading": {"type": "boolean"}, "partial": {"type": "boolean"}, "goneBefore": {"type": "integer"},
        "renumbered": {"type": "boolean"},
        "notes": {"type": "array", "items": {"type": "string"}},
        "from": {"type": "integer"}, "to": {"type": "integer"},
        "items": {"type": "array", "items": {"type": "object"}},
        "other": {"type": "object", "properties": {"records": {"type": "integer"}, "groups": {"type": "integer"}}}},
        "required": ["log", "complete"]}`);
}

//! What a count groups by
enum Counted
{
    column, /// the value of a column
    time, /// the time of the first time column, in steps
    messages, /// the template of the text of the record, and the values of the columns of its sender
}

//! A count as the model asked it, its arguments read and checked. What it counts (key)
//! makes its job; what is shown of it (limit, order, max_chars) doesn't
struct CountQuery
{
    RecordQuery range; // which records: the regex, the filter, from, to, partial
    alias range this;
    Counted counted;
    string groupBy; // column: the id of the column
    long step; // time: the step, in nanoseconds
    string[] per; // messages: the ids of the columns of the sender
    bool least; // messages: the least frequent first
    size_t limit = 20; // the groups shown
    size_t maxChars = 300; // messages: of a template and an example

    //! @returns the query of count_by
    //! @throws ToolError for a wrong one, saying why
    static CountQuery countBy(const JSONValue arguments)
    {
        import mcp.arguments : Arguments;
        import std.algorithm.searching : startsWith;

        const args = Arguments(arguments, RecordQuery.names ~ ["group_by", "limit"]);
        CountQuery query;
        query.range = RecordQuery.read(args, arguments);
        query.limit = cast(size_t) args.capped("limit", 20, 1, 500);
        const groupBy = args.text("group_by");
        if (groupBy.startsWith("time:"))
        {
            query.counted = Counted.time;
            query.step = stepOf(groupBy);
        }
        else
            query.groupBy = groupBy;
        return query;
    }

    //! @returns the query of top_messages
    //! @throws ToolError for a wrong one, saying why
    static CountQuery topMessages(const JSONValue arguments)
    {
        import mcp.arguments : Arguments;
        import mcp.session : ToolError;

        const args = Arguments(arguments, RecordQuery.names ~ ["per", "order", "limit", "max_chars"]);
        CountQuery query;
        query.range = RecordQuery.read(args, arguments);
        query.counted = Counted.messages;
        query.per = args.strings("per");
        const order = args.text("order", "most");
        if (order != "most" && order != "least")
            throw new ToolError(`"order" is most or least, not "` ~ order ~ `"`);
        query.least = order == "least";
        query.limit = cast(size_t) args.capped("limit", 20, 1, 500);
        query.maxChars = cast(size_t) args.capped("max_chars", 300, 1, 20_000);
        return query;
    }

    //! @returns the key of the job of the count: the tool, then everything it counts by,
    //!   its range whole (a count continued by a range would be summed by the model)
    string key() const
    {
        return keyOf(true);
    }

    //! @returns the key of what a count leaves for the next one (CountStates): that of its
    //!   job but partial, the same count with partial or without
    string stateKey() const
    {
        return keyOf(false);
    }

    private string keyOf(bool withPartial) const
    {
        JSONValue key = ["from": JSONValue(from), "last": JSONValue(last)];
        range.keyInto(key);
        if (!withPartial)
            key.object.remove("partial");
        key["groupBy"] = groupBy;
        key["step"] = step;
        key["per"] = per;
        return (counted == Counted.messages ? topMessagesKey : countByKey) ~ key.toString;
    }

    //! @returns true if `key` is the key of a job of a count, of either tool
    static bool isKey(string key) pure nothrow @nogc @safe
    {
        import std.algorithm.searching : startsWith;

        return key.startsWith(countByKey) || key.startsWith(topMessagesKey);
    }

    // What the keys of the jobs of each tool start with: the keys of a session are one set
    private enum countByKey = "count_by ", topMessagesKey = "top_messages ";

    //! @returns what the groups are, after their number in the answer: "by app", "by time in
    //!   steps of 10 s", "per tag"; empty for templates of the whole log
    string groupsName() const
    {
        import std.format : format;

        final switch (counted)
        {
        case Counted.column:
            return "by " ~ groupBy;
        case Counted.time:
            return format!"by time in steps of %s"(stepText(step));
        case Counted.messages:
            return per.length ? format!"per %-(%s, %)"(per) : null;
        }
    }
}

// The step of `time:<number><unit>`, in nanoseconds
private long stepOf(string groupBy)
{
    import mcp.session : ToolError;
    import std.conv : ConvException, to;

    const spec = groupBy["time:".length .. $];
    size_t digits;
    while (digits < spec.length && spec[digits] >= '0' && spec[digits] <= '9')
        ++digits;
    long unit;
    switch (spec[digits .. $])
    {
    case "ms":
        unit = 1_000_000;
        break;
    case "s":
        unit = 1_000_000_000;
        break;
    case "m":
        unit = 60_000_000_000;
        break;
    case "h":
        unit = 3_600_000_000_000;
        break;
    case "d":
        unit = 86_400_000_000_000;
        break;
    default:
        unit = 0;
    }
    long number;
    if (digits > 0 && digits <= 6)
        number = spec[0 .. digits].to!long;
    if (unit == 0 || number == 0)
        throw new ToolError(`"group_by" "` ~ groupBy ~ `": a step of time is a number and its unit: time:10s, `
            ~ `time:1m, time:500ms, time:1h, time:1d`);
    return number * unit;
}

// A step as the answer says it: "10 s", "1 min", "500 ms"
private string stepText(long step)
{
    import std.format : format;

    if (step % 86_400_000_000_000 == 0)
        return format!"%s d"(step / 86_400_000_000_000);
    if (step % 3_600_000_000_000 == 0)
        return format!"%s h"(step / 3_600_000_000_000);
    if (step % 60_000_000_000 == 0)
        return format!"%s min"(step / 60_000_000_000);
    if (step % 1_000_000_000 == 0)
        return format!"%s s"(step / 1_000_000_000);
    return format!"%s ms"(step / 1_000_000);
}

// The key of a time step of a record without a time (of the column's kind)
private enum ulong noTime = cast(ulong) long.min;

//! @brief Which group a record is in, as a 64-bit key: what a count groups by over a log.
//! Set once, then read from the threads of the pool at once
struct Grouping
{
    Counted counted;
    const(ColumnInfo)[] columns; // column: the one; messages: of the sender
    TimeColumn time; // time: the first Time column
    long step, offset; // time: the step, and what aligns it to the local time (nanoseconds)

    //! @returns the grouping of `query` over a log of `columns`
    //! @throws ToolError for a column the log hasn't
    static Grouping of(const(ColumnInfo)[] columns, in CountQuery query, uint log)
    {
        import log_core.log_format : ColumnKind;
        import mcp.record_text : chosenColumns;
        import mcp.session : ToolError;
        import std.algorithm.searching : countUntil;
        import std.format : format;

        Grouping grouping;
        grouping.counted = query.counted;
        final switch (query.counted)
        {
        case Counted.column:
            grouping.columns = chosenColumns(columns, [query.groupBy], log);
            break;
        case Counted.time:
            grouping.time = timeColumnOf(columns, null, log);
            grouping.step = query.step;
            break;
        case Counted.messages:
            if (columns.countUntil!(c => c.kind == ColumnKind.Payload) < 0)
                throw new ToolError(format!"log %s has no column of the text of its records"(log));
            if (query.per.length)
                grouping.columns = chosenColumns(columns, query.per, log);
            break;
        }
        return grouping;
    }

    //! @returns the key of the group of the record `msg`; any thread
    ulong keyOf(ref const(LogMessage!wchar) msg) const
    {
        import log_core.column_key : columnsKey, messageKey;
        import utils.time_steps : stepOf;

        final switch (counted)
        {
        case Counted.column:
            return columnsKey(msg, columns);
        case Counted.time:
            long t;
            if (!time.timeOf(msg, t))
                return noTime;
            return cast(ulong) stepOf(t, -offset, step); // the steps start at -offset: local hours and days
        case Counted.messages:
            return messageKey(msg, columns);
        }
    }

    //! @returns the start of the time step of `key` (time), as a record stores it
    long stepStart(ulong key) const pure nothrow @nogc
    {
        import S = utils.time_steps;

        return S.stepStart(cast(long) key, -offset, step);
    }
}

// How far the scan of a count is
private enum Scan
{
    running, // or cancelled
    ended, // the whole range counted
    tooMany, // stopped at more groups than allowed
}

//! @brief What a count of a range that may go on (PreparedRange.openEnd) leaves for the next one (docs/stories/mcp.md,
//! «Этап 7»): its groups, up to which record, of which log and generation, the offset of its
//! time steps. Not changed once made; its table is its own until a count takes it.
final class CountState
{
    string key; // CountQuery.stateKey
    uint log, generation;
    size_t first, end; // the records counted: [first, end)
    long offset; // time: what aligned the steps to the local time
    GroupTable table;

    //! @brief Lets its table go now: its memory isn't the GC's
    void free() nothrow @nogc
    {
        destroy(table);
    }
}

//! @brief The states the counts of a session left (CountState), by their key and log: the two
//! latest (count_by and top_messages asked in turn), each up to a table of tens of megabytes.
//! A count takes the one of its key when it starts. Thread-safe; its lock is a leaf, taken
//! outside the lock of Jobs.
final class CountStates
{
    import core.sync.mutex : Mutex;

    private enum size_t limit = 2;
    private Mutex _lock;
    private CountState[] _states; // the oldest first

    this()
    {
        _lock = new Mutex;
    }

    //! @returns the states kept
    size_t length()
    {
        synchronized (_lock)
            return _states.length;
    }

    //! @brief Keeps `state` in place of one of its key and log; the oldest goes past the limit
    void put(CountState state)
    {
        synchronized (_lock)
        {
            dropWhere((CountState s) => s.key == state.key && s.log == state.log);
            _states ~= state;
            while (_states.length > limit)
            {
                _states[0].free();
                _states = _states[1 .. $];
            }
        }
    }

    //! @returns the state of `key` of the log `log`, no longer kept; null if there is none of
    //!   the generation `generation` (one of another goes: its records are numbered anew)
    CountState take(string key, uint log, uint generation)
    {
        synchronized (_lock)
            foreach (i, state; _states)
                if (state.key == key && state.log == log)
                {
                    _states = _states[0 .. i] ~ _states[i + 1 .. $];
                    if (state.generation == generation)
                        return state;
                    state.free();
                    return null;
                }
        return null;
    }

    //! @brief Lets the states of the log `log` go: it was closed
    void forget(uint log)
    {
        synchronized (_lock)
            dropWhere((CountState s) => s.log == log);
    }

    //! @brief Lets every state go: the session ended
    void clear()
    {
        synchronized (_lock)
            dropWhere((CountState s) => true);
    }

    // Under the lock
    private void dropWhere(scope bool delegate(CountState) which)
    {
        CountState[] kept;
        foreach (state; _states)
            if (which(state))
                state.free();
            else
                kept ~= state;
        _states = kept;
    }
}

//! @brief A count ready to scan, then scanned: the records it reads (PreparedRange), how it
//! groups them, and the groups counted so far (under a lock of its own: the scan merges
//! blocks on its thread while a call answers on its own). The work of a job of a count
//! (mcp/job_call); close() lets the records go. Its lock is a leaf: nothing else is locked,
//! leased or sent under it.
final class PreparedCount : ToolWork
{
    import core.sync.mutex : Mutex;

    private PreparedRange _range;
    private Grouping _grouping;
    private size_t _maxGroups;
    private Mutex _lock; // over what is below
    private GroupTable _groups;
    private size_t _scanned; // positions of the range merged
    private ScanProgress _looked; // the positions folded in any order, ahead of _scanned
    private Scan _scan; // how far it is
    private size_t _start; // the first record it counts: after the state it went on from
    private bool _toldMore; // an answer said how many records it counted more than the state
    private CountStates _states; // where it leaves its state (seed); null: nowhere
    private string _stateKey;

    //! @brief Leases the records of the log of `query`, compiles its filter, sets how it groups
    //! @throws ToolError for a query wrong for this log
    this(SessionLogs logs, in CountQuery query, immutable TimeZone zone, size_t maxGroups)
    {
        import mcp.record_range : Nothing;

        _lock = new Mutex;
        _looked = new ScanProgress;
        _maxGroups = maxGroups;
        _range.prepare(logs, query.range, false);
        scope (failure)
            close();
        _grouping = Grouping.of(_range.info.columns, query, query.log);
        if (_range.nothing == Nothing.no && _grouping.counted == Counted.time
            && _grouping.time.info.timeKind == TimeKind.Absolute)
            _grouping.offset = offsetAt(zone);
        _start = _range.first;
    }

    //! @brief Goes on from the state a count of `query` left in `states`, if there is one of
    //! the log as leased and its range: counts only the records after it. Leaves its own
    //! state there when it goes (close), if its range may go on (PreparedRange.openEnd). Before run()
    void seed(CountStates states, in CountQuery query)
    {
        import std.algorithm.mutation : move;

        assert(needsScan);
        _states = states;
        _stateKey = query.stateKey;
        auto state = states.take(_stateKey, query.log, _range.info.generation);
        if (state is null)
            return;
        scope (exit)
            state.free(); // what is left of it
        if (state.first != _range.first || state.end <= _range.first || state.end > _range.last + 1)
            return;
        _groups = move(state.table);
        _start = state.end;
        _scanned = _start - _range.first;
        _grouping.offset = state.offset; // the steps of the count go on as they were
    }

    //! @returns true if it counted all of its range that may go on (the log loads, a stream
    //!   goes on) and more than that is loaded now (`available` records): a call goes on from it with a count of its own.
    //!   Under the lock of Jobs (a leaf below it): it reads only its own state
    bool behind(size_t available)
    {
        synchronized (_lock)
            return _scan == Scan.ended && _range.behind(available);
    }

    //! @returns true if it has a range to count; false if it is answered without one
    bool needsScan() const pure nothrow @nogc
    {
        import mcp.record_range : Nothing;

        return _range.nothing == Nothing.no;
    }

    //! @returns the answer without a scan (needsScan is false): the log loading, a range past its end
    ToolResult early(in CountQuery query) const
    {
        import mcp.record_range : Nothing;

        JSONValue data = ["log": cast(long) query.log];
        data["records"] = 0L;
        data["complete"] = _range.nothing != Nothing.loading;
        if (_range.nothing == Nothing.loading)
            data["loading"] = true;
        auto result = notedResult(_range.nothingText(query.range, "count"), null, null, data);
        _range.markGone(result, query.range);
        return result;
    }

    //! @brief Counts its range in portions on `turns`, on the calling thread, until its end, too many
    //! groups, `cancelled` or its records closing (finished() tells which)
    void run(ScanTurns turns, scope bool delegate() cancelled)
    {
        import domain.index.record_fold : foldRecords;

        assert(needsScan);
        auto records = _range.lease.records;
        const first = _range.first;
        const filter = _range.filter;
        const grouping = &_grouping;
        const ended = foldRecords!GroupTable(records, _start, _range.last + 1, (size_t p) => p,
            (ref GroupTable acc, size_t record, ref const(LogMessage!wchar) msg) {
                if (filter is null || filter.matches(msg))
                    acc.add(grouping.keyOf(msg), record);
            },
            cancelled,
            (size_t done, ref GroupTable block) {
                synchronized (_lock)
                {
                    if (!_groups.merge(block, _maxGroups))
                    {
                        _scan = Scan.tooMany; // answered as an error
                        return false;
                    }
                    _scanned = done - first;
                }
                return true;
            }, null, _looked, turns);
        if (ended)
            synchronized (_lock)
                _scan = Scan.ended;
    }

    //! @returns true if it counted its whole range, or stopped at too many groups
    bool finished()
    {
        synchronized (_lock)
            return _scan != Scan.running;
    }

    //! @returns how far it has counted: positions, of how many
    size_t[2] progress()
    {
        import std.algorithm.comparison : max;

        synchronized (_lock)
            return [max(_scanned, _start - _range.first + _looked.positions), needsScan ? _range.last - _range.first + 1 : 0];
    }

    //! @returns true if its records are lost or closing: a job of it goes
    bool closing()
    {
        auto records = _range.lease.records;
        return records.lost || records.closing;
    }

    //! @returns true if the ring of the stream needs the room of its records (Records.yields)
    bool yields()
    {
        return _range.lease.records.yields;
    }

    //! @returns the log, when its records were leased
    ref const(LogInfo) info() const return pure nothrow @nogc
    {
        return _range.info;
    }

    //! @returns the answer to `query` (of the same count as this one's) now: the groups it
    //!   has counted so far
    //! @throws ToolError if it found too many groups
    ToolResult answer(in CountQuery query, immutable TimeZone zone)
    {
        import mcp.logs : roomError;
        import mcp.session : ToolError;
        import std.format : format;

        const first = _range.first, last = _range.last;
        const total = last - first + 1;
        Group[] chosen;
        size_t items, groups, scanned;
        bool ended, tellMore;
        synchronized (_lock)
        {
            if (_scan == Scan.tooMany)
                throw new ToolError(format!("more than %,d different %s in records %s: narrow the filter or the "
                    ~ "range")(_maxGroups, query.counted == Counted.messages ? "messages" : "values", recordsText(first, last + 1)));
            chosen = _groups.select(query.limit, orderOf(query));
            items = _groups.items;
            groups = _groups.length;
            scanned = _scanned;
            ended = _scan == Scan.ended;
            tellMore = ended && _start > first && _start <= last && !_toldMore; // once: since the last call
            _toldMore |= tellMore;
        }
        import std.algorithm.comparison : max;

        const looked = max(scanned, _start - first + _looked.positions); // read after: never behind it
        // The ring needs the room of its records: the count goes no further
        const stopped = !ended && yields;
        if (stopped && scanned == 0)
            throw roomError(query.log);
        auto shown = shownOf(chosen, query, zone);
        size_t shownItems;
        foreach (group; chosen)
            shownItems += group.count;

        import std.string : stripRight;

        const percent = ended ? 100 : scanned * 100 / total;
        auto text = format!"Log %s: %,d record%s in %,d %s %s"(query.log, items, items == 1 ? "" : "s", groups,
            query.counted == Counted.messages ? (groups == 1 ? "template" : "templates") : (groups == 1 ? "group"
            : "groups"), query.groupsName).stripRight;
        if (ended)
            text ~= format!", records %s (all of them)"(recordsText(first, last + 1));
        else if (scanned == 0)
            text ~= format!" so far: records %s are being counted"(recordsText(first, last + 1));
        else
            text ~= format!" so far, in records %s of %s"(recordsText(first, first + scanned), recordsText(first, last + 1));
        if (stopped)
            text ~= ", stopped: the stream needed the room of its records";
        if (query.counted == Counted.messages)
            text ~= query.least ? ", the least frequent first" : ", the most frequent first";
        string rows;
        foreach (line; shown.lines)
            rows ~= "\n" ~ line;
        if (groups > chosen.length)
            rows ~= format!"\nother: %,d in %,d %s"(items - shownItems, groups - chosen.length,
                groups - chosen.length == 1 ? "group" : "groups");
        string tail = _range.cutByLoadText("counted");
        if (tellMore)
            tail ~= format!"\nCounted %,d records more since the last call"(last + 1 - _start);
        if (stopped)
            tail ~= format!"\nPartial, %s%% scanned: call again to count the records left, or the rest with from=%s"(
                percent, first + scanned);
        else if (!ended)
            tail ~= format!"\nPartial, %s%% scanned%s: call again with the same arguments for the full count"(percent,
                lookedText(looked, scanned, total));

        JSONValue data = ["log": cast(long) query.log];
        data["records"] = cast(long) items;
        data["groups"] = cast(long) groups;
        data["complete"] = ended;
        if (stopped)
        {
            data["stopped"] = true;
            data["scanned"] = cast(long) percent;
        }
        else if (!ended)
        {
            data["counting"] = true;
            data["scanned"] = cast(long) percent;
            data["looked_at"] = cast(long) looked;
        }
        data["from"] = cast(long) first;
        data["to"] = cast(long)(stopped ? first + scanned : last + 1); // [from, to)
        if (_range.cutByLoad)
            data["partial"] = true;
        data["items"] = shown.items;
        if (groups > chosen.length)
        {
            JSONValue other = ["records": cast(long)(items - shownItems)];
            other["groups"] = cast(long)(groups - chosen.length);
            data["other"] = other;
        }
        auto result = notedResult(text, rows, tail, data);
        _range.markGone(result, query.range);
        return result;
    }

    //! @brief Lets the records go: no scan or answer after it. A count of all of its range
    //! that may go on (openEnd) leaves its state for the next one (seed), unless its log was closed or lost
    void close()
    {
        import std.algorithm.mutation : move;

        bool leaves;
        synchronized (_lock)
            leaves = _states !is null && _scan == Scan.ended && _range.openEnd;
        if (leaves)
        {
            auto records = _range.lease.records;
            if (!records.closing && !records.lost)
            {
                auto state = new CountState;
                state.key = _stateKey;
                state.log = _range.info.id.toInt;
                state.generation = _range.info.generation;
                state.first = _range.first;
                state.end = _range.last + 1;
                state.offset = _grouping.offset;
                state.table = move(_groups);
                _states.put(state);
            }
        }
        _range.close();
        destroy(_groups); // its memory isn't the GC's: freed now, not when the GC finalizes this
    }

    // The order of the groups shown
    private bool delegate(ref const Group, ref const Group) orderOf(in CountQuery query) const
    {
        static bool most(ref const Group a, ref const Group b) => a.count != b.count ? a.count > b.count
            : a.first < b.first;
        static bool least(ref const Group a, ref const Group b) => a.count != b.count ? a.count < b.count
            : a.first < b.first;
        static bool inTime(ref const Group a, ref const Group b) // steps without a time last
            => a.key == noTime ? false : b.key == noTime ? true : cast(long) a.key < cast(long) b.key;

        import std.functional : toDelegate;

        if (query.counted == Counted.time)
            return toDelegate(&inTime);
        return toDelegate(query.least ? &least : &most);
    }

    // The lines and the data of the groups shown, made of their first records
    private auto shownOf(const(Group)[] chosen, in CountQuery query, immutable TimeZone zone)
    {
        import log_core.column_values : writeColumnValues;
        import mcp.record_text : RecordLine, cutText;
        import std.algorithm.comparison : max, min;
        import std.array : join;
        import std.format : format;
        import utils.text_template : templateText;

        static struct Shown
        {
            string[] lines;
            JSONValue[] items;
        }

        auto records = _range.lease.records;
        LogMessage!wchar msg;
        auto line = RecordLine(_grouping.columns, 200, zone);
        string[] labels, senders, examples;
        foreach (ref group; chosen)
        {
            string label, sender, example;
            if (_grouping.counted == Counted.time)
                label = group.key == noTime ? "(no time)" : _grouping.time.columnTimeText(_grouping.stepStart(group.key), zone);
            else if (!records.decode(group.first, msg))
                label = format!"(record #%s can't be read)"(group.first);
            else
            {
                line.start(group.first);
                writeColumnValues(line, msg, _grouping.columns);
                if (_grouping.counted == Counted.column)
                    label = line.values[0];
                else
                {
                    sender = line.values.join(" ");
                    label = cutText(templateText(msg.payloadText), query.maxChars);
                    const whole = cutText(msg.payloadText, query.maxChars);
                    if (whole != label)
                        example = whole;
                }
            }
            labels ~= label;
            senders ~= sender;
            examples ~= example;
        }

        Shown shown;
        size_t labelWidth, countWidth;
        foreach (i, ref group; chosen)
        {
            if (_grouping.counted != Counted.messages)
                labelWidth = max(labelWidth, min(labels[i].length, 40));
            countWidth = max(countWidth, format!"%,d"(group.count).length);
        }
        foreach (i, ref group; chosen)
        {
            const where = format!"(first #%s, last #%s)"(group.first, group.last);
            JSONValue item = ["count": cast(long) group.count];
            item["first"] = cast(long) group.first;
            item["last"] = cast(long) group.last;
            if (_grouping.counted == Counted.messages)
            {
                shown.lines ~= format!"%*s  %s  %s%s"(countWidth, format!"%,d"(group.count), where,
                    senders[i].length ? "[" ~ senders[i] ~ "] " : "", labels[i]);
                if (examples[i].length)
                    shown.lines ~= format!"    e.g. #%s: %s"(group.first, examples[i]);
                item["template"] = labels[i];
                if (senders[i].length)
                    item["sender"] = senders[i];
                if (examples[i].length)
                    item["example"] = examples[i];
            }
            else
            {
                shown.lines ~= format!"%-*s  %*s  %s"(labelWidth, labels[i], countWidth, format!"%,d"(group.count),
                    where);
                item[_grouping.counted == Counted.time ? "time" : "value"] = labels[i];
            }
            shown.items ~= item;
        }
        return shown;
    }

    // The offset of `zone` from UTC at the first record of the range with a time (among its
    // first ones; else now), in nanoseconds: the steps of an absolute time start at the local
    // hours and days
    private long offsetAt(immutable TimeZone zone)
    {
        import std.algorithm.comparison : min;
        import std.datetime.systime : Clock, unixTimeToStdTime;

        auto records = _range.lease.records;
        LogMessage!wchar msg;
        long stdTime = Clock.currStdTime;
        foreach (record; _range.first .. min(_range.last + 1, _range.first + 1000))
        {
            long time;
            if (records.decode(record, msg) && _grouping.time.timeOf(msg, time))
            {
                stdTime = unixTimeToStdTime(0) + time / 100;
                break;
            }
        }
        return zone.utcOffsetAt(stdTime).total!"hnsecs" * 100;
    }
}

// The answer of a count
package ToolResult count(SessionLogs logs, Jobs jobs, CountStates states, immutable TimeZone zone, Duration wait,
    size_t maxGroups, in CountQuery query, CallContext context)
{
    import mcp.job_call : Answered, JobCall, callJob;
    import mcp.logs : unreadableError;
    import std.algorithm.searching : startsWith;

    // The key is the whole count; a count of all of a range that may go on is gone on from
    // by another once more is loaded. The records loaded are taken here, outside any lock: a
    // fit is decided under the lock of Jobs
    const info = logs.info(query.log);
    const available = info.state.records;
    bool fits(JobWork work)
    {
        auto counted = cast(PreparedCount) work;
        return counted !is null && !counted.behind(available);
    }

    const call = JobCall(query.key, query.log, info.generation, "count", "counting", wait);
    return callJob(jobs, call, context, &fits,
        (out ToolResult early) {
            auto prepared = new PreparedCount(logs, query, zone, maxGroups);
            if (!prepared.needsScan)
            {
                scope (exit)
                    prepared.close();
                early = prepared.early(query);
                logs.markSaid(early, prepared.info);
                return null;
            }
            // One count of a session at a time: its table may take tens of megabytes. Before the
            // seed: a count that may go on leaves its state as it goes now (closed here: it ended)
            jobs.cancelUnheld((string key) => CountQuery.isKey(key), "another count started");
            prepared.seed(states, query);
            return cast(ToolWork) prepared;
        },
        (ToolWork work, bool ended, out Answered answered) {
            auto counted = cast(PreparedCount) work;
            answered = Answered.keep; // another limit or order is answered from it too, until it idles
            auto result = counted.answer(query, zone);
            logs.markSaid(result, counted.info);
            return result;
        }, () => cast(Exception) unreadableError(query.log));
}

version (unittest)
{
    import mcp.tool_testing : ToolFixture, TurnHeld, errorOf;
    import std.datetime.timezone : UTC;
    import std.typecons : Rebindable;

    // The parts of a session, and the counts over them
    private struct Fixture
    {
        ToolFixture base;
        alias base this;
        Duration wait;
        size_t maxGroups;
        Rebindable!(immutable TimeZone) zone;
        CountStates states;

        static Fixture make(Duration wait = 20.seconds, size_t maxGroups = maxGroupsDefault)
        {
            Fixture f;
            f.base = ToolFixture.make("counts");
            f.wait = wait;
            f.maxGroups = maxGroups;
            f.zone = UTC();
            f.states = new CountStates;
            return f;
        }

        ToolResult countBy(string arguments)
        {
            import std.json : parseJSON;

            return count(logs, jobs, states, zone, wait, maxGroups, CountQuery.countBy(parseJSON(arguments)),
                CallContext.init);
        }

        ToolResult top(string arguments)
        {
            import std.json : parseJSON;

            return count(logs, jobs, states, zone, wait, maxGroups, CountQuery.topMessages(parseJSON(arguments)),
                CallContext.init);
        }

        // A logcat log of 60 records, one a second from 10:19:00: tags PLAY, TICC, NAV in turn,
        // an error every 10th; PLAY retries, the others frames done, the last one "boot complete"
        string openLogcat()
        {
            import std.conv : to;
            import std.format : format;

            string text;
            foreach (i; 0 .. 60)
            {
                const tag = ["PLAY", "TICC", "NAV"][i % 3];
                const message = i == 59 ? "boot complete" : i % 3 == 0 ? format!"Retry %s of 5 for id=%s"(i % 5,
                    i * 977) : format!"frame %s done"(i);
                text ~= format!"11-03 10:19:%02d.000  1234  1250 %s %s: %s\n"(i, i % 10 == 0 ? 'E' : 'I', tag, message);
            }
            return open("app.logcat", cast(const(ubyte)[]) text).to!string;
        }
    }
}

@("count_by: the records of each value of a column, the most first, with their first and last")
unittest
{
    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    const result = f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag"}`);
    assert(!result.isError);
    assert(result.text == "Log " ~ id ~ ": 60 records in 3 groups by tag, records [#0, #60) (all of them)\n"
        ~ "PLAY  20  (first #0, last #57)\n"
        ~ "TICC  20  (first #1, last #58)\n"
        ~ "NAV   20  (first #2, last #59)", result.text);
    const data = result.structured;
    assert(data["complete"].boolean && data["records"].integer == 60 && data["groups"].integer == 3);
    assert(data["items"][0]["value"].str == "PLAY" && data["items"][0]["count"].integer == 20);
    assert(data["items"][2]["first"].integer == 2 && data["items"][2]["last"].integer == 59);
}

@("count_by: a limit leaves the rest as other; a filter and a range count only theirs")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    const levels = f.countBy(`{"log": ` ~ id ~ `, "group_by": "level", "limit": 1}`);
    assert(levels.text.canFind("\ninfo  54  (first #1, last #59)\nother: 6 in 1 group"), levels.text);
    assert(levels.structured["other"]["records"].integer == 6);

    const errors = f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag", "filter": {"include": [{"column": "level", "check": "equals", "value": "error"}]}}`);
    assert(errors.text.canFind(": 6 records in 3 groups by tag"), errors.text);
    assert(errors.text.canFind("\nPLAY  2  (first #0, last #30)"), errors.text);

    const ranged = f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag", "regex": "frame", "from": 10, "to": 20}`);
    assert(ranged.text.canFind(": 7 records in 2 groups by tag, records [#10, #20) (all of them)"), ranged.text);
}

@("count_by: by time in steps, in order, a step aligned to the clock")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    const result = f.countBy(`{"log": ` ~ id ~ `, "group_by": "time:20s", "from": 5}`);
    assert(result.text == "Log " ~ id ~ ": 55 records in 3 groups by time in steps of 20 s, records [#5, #60) (all of them)\n"
        ~ "11-03 10:19:00.000  15  (first #5, last #19)\n"
        ~ "11-03 10:19:20.000  20  (first #20, last #39)\n"
        ~ "11-03 10:19:40.000  20  (first #40, last #59)", result.text);
    assert(result.structured["items"][1]["time"].str == "11-03 10:19:20.000");
}

@("count_by: a wrong group_by says why")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    assert(errorOf(() { f.countBy(`{"log": ` ~ id ~ `, "group_by": "app"}`); }).canFind(`no column "app"`));
    assert(errorOf(() { f.countBy(`{"log": ` ~ id ~ `, "group_by": "time:10x"}`); }).canFind("time:10s"));
    assert(errorOf(() { f.countBy(`{"log": ` ~ id ~ `, "group_by": "time:0s"}`); }).canFind("time:10s"));
    const text = f.open("plain.log", cast(const(ubyte)[]) "one\ntwo\n");
    import std.conv : to;

    assert(errorOf(() { f.countBy(`{"log": ` ~ text.to!string ~ `, "group_by": "time:1m"}`); })
        .canFind("has no time column"));
}

@("top_messages: texts by template, the most or the least first, an example of each")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    const most = f.top(`{"log": ` ~ id ~ `}`);
    assert(most.text == "Log " ~ id ~ ": 60 records in 3 templates, records [#0, #60) (all of them), "
        ~ "the most frequent first\n"
        ~ "39  (first #1, last #58)  frame # done\n"
        ~ "    e.g. #1: frame 1 done\n"
        ~ "20  (first #0, last #57)  Retry # of # for id=#\n"
        ~ "    e.g. #0: Retry 0 of 5 for id=0\n"
        ~ " 1  (first #59, last #59)  boot complete", most.text);
    assert(most.structured["items"][2]["template"].str == "boot complete");
    assert("example" !in most.structured["items"][2].object, "a text without variables is its own example");

    const least = f.top(`{"log": ` ~ id ~ `, "order": "least", "limit": 1}`);
    assert(least.text.canFind("the least frequent first\n1  (first #59, last #59)  boot complete\nother: 59 in 2 groups"),
        least.text);

    const per = f.top(`{"log": ` ~ id ~ `, "per": ["tag"]}`);
    assert(per.text.canFind(": 60 records in 4 templates per tag"), per.text);
    assert(per.text.canFind("20  (first #1, last #58)  [TICC] frame # done"), per.text);
    assert(per.text.canFind("19  (first #2, last #56)  [NAV] frame # done"), per.text);
    assert(per.structured["items"][0]["sender"].str == "PLAY" || per.structured["items"][0]["sender"].str == "TICC");
}

@("top_messages: more templates than allowed is an error that asks to narrow; max_chars cuts them")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(20.seconds, 2);
    scope (exit)
        f.close();
    const id = f.openLogcat();
    assert(errorOf(() { f.top(`{"log": ` ~ id ~ `}`); }) == "more than 2 different messages in records [#0, #60): "
        ~ "narrow the filter or the range");
    assert(f.jobs.length == 0, "the job of the error goes");
    const cut = f.top(`{"log": ` ~ id ~ `, "regex": "Retry", "max_chars": 8}`);
    assert(cut.text.canFind("Retry # "), cut.text);
}

@("count_by: a long count answers what it counted so far; the same call later the whole of the same count")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(0.seconds);
    scope (exit)
        f.close();
    const id = f.openLogcat();
    auto turn = new TurnHeld(f.scans);
    const first = f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag"}`);
    assert(first.text == "Log " ~ id ~ ": 0 records in 0 groups by tag so far: records [#0, #60) are being counted\n"
        ~ "Partial, 0% scanned: call again with the same arguments for the full count", first.text);
    assert(first.structured["counting"].boolean && !first.structured["complete"].boolean);
    assert(f.jobs.length == 1);
    turn.release();

    import core.thread : Thread;
    import core.time : msecs;

    ToolResult whole;
    foreach (_; 0 .. 300)
    {
        whole = f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag"}`);
        if (whole.structured["complete"].boolean)
            break;
        Thread.sleep(10.msecs);
    }
    assert(whole.text.canFind("(all of them)"), whole.text);
    assert(f.jobs.length == 1, "kept: another limit is answered from it");
    const other = f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag", "limit": 1}`);
    assert(other.text.canFind("other: 40 in 2 groups") && f.jobs.length == 1, other.text);

    // Another count: the one before goes (one count of a session at a time)
    auto again = new TurnHeld(f.scans);
    f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag", "from": 1}`);
    assert(f.jobs.length == 1);
    again.release();
}

@("count_by: a count says how many records it looked at past what it counted in order")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(0.seconds);
    scope (exit)
        f.close();
    const id = f.openLogcat();
    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release();
    f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag"}`);
    auto going = cast(PreparedCount) f.jobs.onlyWork;
    going._looked.add(30); // later blocks counted while the first one is not
    const first = f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag"}`);
    assert(first.text.canFind("\nPartial, 0% scanned (50% looked at): call again with the same arguments"), first.text);
    assert(first.structured["scanned"].integer == 0 && first.structured["looked_at"].integer == 30, first.text);
    assert(going.progress == [30, 60], "the progress of the job moves");
    f.jobs.end(); // before the turn is let go: the jobs leave the queue unscanned
}

@("count_by: while the log loads, its status, or with partial the records loaded")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLoading(50);
    const status = f.countBy(`{"log": ` ~ id ~ `, "group_by": "payload"}`);
    assert(status.text.canFind("Count again once it is loaded") && status.structured["loading"].boolean, status.text);
    assert(f.jobs.length == 0);
    const partial = f.countBy(`{"log": ` ~ id ~ `, "group_by": "payload", "partial": true}`);
    assert(partial.text.canFind("Only the 50 records loaded so far were counted"), partial.text);
    assert(partial.structured["partial"].boolean);
}

@("count: a count of the records loaded goes on from where it got once more are loaded")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openGrowing(30);
    const call = `{"log": ` ~ id ~ `, "partial": true}`;
    const first = f.top(call);
    assert(first.text.canFind(": 30 records in 1 template") && first.structured["partial"].boolean, first.text);
    assert(!first.text.canFind("more since"), first.text);

    f.grow(id, 30, 50);
    const more = f.top(call);
    assert(more.text.canFind(": 50 records in 1 template"), more.text);
    assert(more.text.canFind("\nCounted 20 records more since the last call"), more.text);
    assert(more.structured["items"][0]["first"].integer == 0 && more.structured["items"][0]["last"].integer == 49);
    assert((cast(PreparedCount) f.jobs.onlyWork)._looked.positions == 20, "only the records loaded since");

    const same = f.top(call);
    assert(same.text.canFind(": 50 records") && !same.text.canFind("more since"), "nothing new: the same job");

    f.grow(id, 50, 60);
    f.endLoad(id);
    const whole = f.top(`{"log": ` ~ id ~ `}`); // loaded: without partial now
    assert(whole.text.canFind(": 60 records in 1 template, records [#0, #60) (all of them)"), whole.text);
    assert(whole.text.canFind("\nCounted 10 records more since the last call"), whole.text);
    assert(!whole.text.canFind("Only the"), "not cut by the load any more");
    assert((cast(PreparedCount) f.jobs.onlyWork)._looked.positions == 10);
}

@("count: the groups of a count gone on are as of a count of the whole")
unittest
{
    import std.json : JSONValue;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openGrowing(40);
    const call = `{"log": ` ~ id ~ `, "group_by": "payload", "partial": true, "limit": 500}`;
    f.countBy(call);
    f.grow(id, 40, 70);
    const goneOn = f.countBy(call);
    f.jobs.cancelUnheld((string key) => true, "a test");
    f.endLoad(id);
    f.states.clear(); // from zero
    const whole = f.countBy(`{"log": ` ~ id ~ `, "group_by": "payload", "limit": 500}`);
    assert(goneOn.structured["items"] == whole.structured["items"], goneOn.text ~ "\n" ~ whole.text);
    assert(goneOn.structured["records"].integer == 70 && goneOn.structured["groups"].integer == 70);
}

@("count: a log read anew is counted from zero")
unittest
{
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openGrowing(30);
    const call = `{"log": ` ~ id ~ `, "partial": true}`;
    f.top(call);
    f.jobs.cancelUnheld((string key) => true, "a test"); // its state kept
    assert(f.states.length == 1);
    import mcp.tool_testing : GrowingDocument, GrowingSource, ToolFixture;

    auto source = new GrowingSource(1 << 20);
    source.write(ToolFixture.testLines(0, 30));
    f.store.replace(DocumentId(id.to!uint), new GrowingDocument(source)); // the old one kept
    f.waitRecords(id.to!uint, 30);
    const again = f.top(call);
    assert(!again.text.canFind("more since") && again.text.canFind(": 30 records"), again.text);
    assert((cast(PreparedCount) f.jobs.onlyWork)._looked.positions == 30, "all of them again");
}

@("CountStates: one per key, the two latest, of the log and generation asked; forgotten with the log")
unittest
{
    auto states = new CountStates;
    CountState state(string key, uint log, uint generation)
    {
        auto s = new CountState;
        s.key = key;
        s.log = log;
        s.generation = generation;
        s.table.add(1, 0);
        return s;
    }

    states.put(state("a", 1, 1));
    assert(states.take("a", 1, 2) is null && states.length == 0, "another generation: dropped");
    states.put(state("a", 1, 1));
    states.put(state("b", 1, 1));
    states.put(state("c", 2, 1));
    assert(states.length == 2 && states.take("a", 1, 1) is null, "the oldest went");
    auto b = states.take("b", 1, 1);
    assert(b !is null && b.table.items == 1 && states.length == 1, "taken: no longer kept");
    states.put(state("b", 1, 1));
    states.forget(2);
    assert(states.length == 1 && states.take("c", 2, 1) is null);
    states.clear();
    assert(states.length == 0);
}

@("count: a count gone on groups time by the offset of the count it goes on from")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    const query = CountQuery.countBy(parseJSON(`{"log": ` ~ id ~ `, "group_by": "time:1h"}`));
    auto seed = new CountState;
    seed.key = query.stateKey;
    seed.log = query.log;
    seed.generation = f.logs.info(query.log).generation;
    seed.end = 10;
    seed.offset = 1_800_000_000_000; // half an hour: no zone of the test has it
    f.states.put(seed);
    auto count = new PreparedCount(f.logs, query, UTC(), 1000);
    scope (exit)
        count.close();
    count.seed(f.states, query);
    assert(count._grouping.offset == seed.offset && count._start == 10);
}

@("PreparedCount: close lets its table of groups go at once, not when the GC gets to it")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    const query = CountQuery.countBy(parseJSON(`{"log": ` ~ id ~ `, "group_by": "tag"}`));
    auto count = new PreparedCount(f.logs, query, UTC(), 1000);
    import utils.test_scan_turns : CountedTurns;

    auto pool = new TaskPool(1);
    scope (exit)
        pool.finish(true);
    count.run(new CountedTurns(pool, Duration.zero), () => false);
    assert(count._groups.length == 3);
    count.close();
    assert(count._groups.length == 0, "its memory is kept");
}

@("count_by: the steps of an absolute time start at the hours of the zone of the answers")
unittest
{
    import core.time : hours, minutes;
    import formats.dlt.testing_utils : buildDltMessage;
    import std.conv : to;
    import std.datetime.timezone : SimpleTimeZone;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    f.zone = new immutable SimpleTimeZone(5.hours + 30.minutes);
    enum uint nineTwenty = 1_762_161_600; // 2025-11-03T09:20:00Z: 14:50 at +05:30
    ubyte[] data;
    foreach (i, second; [nineTwenty, nineTwenty + 1200, nineTwenty + 3600]) // 14:50, 15:10, 15:50 there
        data ~= buildDltMessage("ECU1", second, 0, 0, cast(ubyte) i, [0xAA]);
    const id = f.open("zone.dlt", data).to!string;
    const result = f.countBy(`{"log": ` ~ id ~ `, "group_by": "time:1h"}`);
    assert(result.text == "Log " ~ id ~ ": 3 records in 2 groups by time in steps of 1 h, records [#0, #3) (all of them)\n"
        ~ "2025-11-03T14:00:00.000+05:30  1  (first #0, last #0)\n"
        ~ "2025-11-03T15:00:00.000+05:30  2  (first #1, last #2)", result.text);
}

@("count_by: the data says in notes what was counted, not the groups again")
unittest
{
    import mcp.tool_testing : notesOf;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLogcat();
    assert(notesOf(f.countBy(`{"log": ` ~ id ~ `, "group_by": "level", "limit": 1}`)) == ["Log " ~ id
        ~ ": 60 records in 2 groups by level, records [#0, #60) (all of them)"]);
    assert(notesOf(f.countBy(`{"log": ` ~ id ~ `, "group_by": "tag", "from": 500}`)) == ["Log " ~ id
        ~ ": no records from #500: the log has 60 records"]);
}

@("count: of a stream whose head went, the records left are counted; once more came, a repeat counts them too")
unittest
{
    import mcp.tool_testing : notesOf;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openStream(20);
    assert(f.trimStream(id, 5) == 5);
    auto r = f.top(`{"log": ` ~ id ~ `}`);
    assert(r.structured["records"].integer == 15 && r.structured["from"].integer == 5, r.text);
    assert(notesOf(r).canFind("Records before #5 are gone: the stream keeps only its latest ones"));
    assert(r.structured["goneBefore"].integer == 5);

    f.growStream(id, 20, 25);
    r = f.top(`{"log": ` ~ id ~ `}`);
    assert(r.structured["records"].integer == 20 && r.text.canFind("Counted 5 records more since the last call"), r.text);

    r = f.top(`{"log": ` ~ id ~ `, "from": 1, "to": 4}`);
    assert(r.structured["records"].integer == 0 && r.text.canFind("Records before #5 are gone"), r.text);
}

@("count: a count whose first records went since is counted anew")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openStream(20);
    const ask = `{"log": ` ~ id ~ `}`;
    assert(f.top(ask).structured["records"].integer == 20);
    f.jobs.cancelUnheld((string key) => true, "the test lets it go"); // it leaves its state
    assert(f.states.length == 1);
    assert(f.trimStream(id, 5) == 5);
    const r = f.top(ask);
    assert(r.structured["records"].integer == 15 && !r.text.canFind("since the last call"), r.text);
}

@("count_by: a stream that needs the room of its records: the part counted is answered, with its range")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.json : parseJSON;

    enum lines = 30_000;
    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openStream(lines);
    const query = CountQuery.topMessages(parseJSON(`{"log": ` ~ id ~ `}`));
    auto count = new PreparedCount(f.logs, query, UTC(), 1000);
    scope (exit)
        count.close();
    import utils.test_scan_turns : CountedTurns;

    auto pool = new TaskPool(1);
    scope (exit)
        pool.finish(true);
    count.run(new CountedTurns(pool, Duration.zero), () { synchronized (count._lock) return count._scanned > 0; });
    const scanned = count._scanned;
    assert(scanned > 0 && scanned < lines && !count.finished);
    assert(count.answer(query, UTC()).structured["counting"].boolean, "not asked: it goes on");

    f.askStreamRoom(id, 5);
    const result = count.answer(query, UTC());
    const data = result.structured;
    assert("counting" !in data && !data["complete"].boolean && data["stopped"].boolean);
    assert(data["records"].integer == scanned && data["from"].integer == 0 && data["to"].integer == scanned);
    assert(result.text.canFind("stopped: the stream needed the room") && !result.text.canFind("for the full count"),
        result.text);

    count.close(); // the room goes on to be asked of the next lease only once this one is let go
    auto nothing = new PreparedCount(f.logs, query, UTC(), 1000); // past what was asked for
    scope (exit)
        nothing.close();
    assert(!nothing.yields);
    f.askStreamRoom(id, 100);
    assert(nothing.yields);
    assert(errorOf(() { nothing.answer(query, UTC()); }).canFind("Call again"));
}
