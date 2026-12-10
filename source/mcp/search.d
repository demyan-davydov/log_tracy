//! The tool search: the records of a log a query matches (mcp/query), in a range of record
//! numbers, forward or backward. It answers the records (one line each, a long text shown
//! around the match), only their numbers as ranges, or only how many there are. A search
//! stops at its limit and says where to go on; it scans the records loaded, in parallel
//! blocks on the threads of agents (mcp/agent_scans), never the window's.
//! Its parts: the query as asked (SearchQuery: what it scans is the key of its job); the
//! search ready to scan, which holds what the scan reads and answers it at any moment
//! (PreparedSearch: the work of a job of mcp/jobs, going on in the background once a call
//! waited long enough); what the scan found so far, by numbers (SearchScan).
module mcp.search;

import domain.index.match_scan : ScanProgress;
import domain.index.record_store : Records;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;
import core.time : Duration, seconds;
import mcp.job_call : ToolWork;
import mcp.jobs : JobWork, Jobs, Release;
import mcp.record_range : Nothing, PreparedRange, RecordQuery, rangesData, recordsText;
import utils.interval_set : Interval, intervalsText;
import mcp.logs : LogInfo, SessionLogs;
import mcp.record_text : RecordLine, answerBudget;
import mcp.session : CallContext, notedResult, Tool, ToolResult;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;
import std.parallelism : TaskPool;
import utils.parallel_scan : ScanTurns;
import utils.interval_set : IntervalSet;
import utils.text_regex : TextRegex;

//! @returns the tool search over the logs of `logs`, scanned as jobs of `jobs`, times written
//!   in `zone`
//! @param wait - the longest a call waits for its scan: then it answers what was found so far
//! @param budget - the most characters of the lines of records of an answer
Tool searchTool(SessionLogs logs, Jobs jobs, immutable TimeZone zone, Duration wait, size_t budget = answerBudget)
{
    import mcp.session : ToolAnnotations;
    import std.json : parseJSON;

    Tool tool = {
        name: "search", title: "Search a log",
        description: "Find the records of a log that match a query: a regex (in the text of the records, or in "
            ~ "another column), a filter of conditions on the columns (get_columns tells their ids and checks), "
            ~ "or both. A filter has include groups (a record matches if any group matches; the conditions of a "
            ~ "group all must match) and exclude groups (a record matching one is dropped). A condition is "
            ~ "{\"column\", \"check\": equals|contains|regex|range, \"value\"} or, for range, \"min\" and \"max\"; "
            ~ "levels by name (fatal ... verbose), durations in seconds, as read_records shows them. "
            ~ "mode records (the default) gives the records, a long text shown around the match; ids only "
            ~ "their numbers as ranges (cheaper: read them later with read_records records); count only how "
            ~ "many. Searches [from, to) (record numbers, to excluded), backward with reverse (the last error "
            ~ "before a record: to and reverse). It stops at limit and says where to go on. A long search "
            ~ "answers what it found so far and goes on in the background: the call it says to make next picks "
            ~ "it up. Several regexes in one query are slow.",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer", "description": "Id of the log"},
            "regex": {"type": "string", "description": "Regular expression to find"},
            "ignore_case": {"type": "boolean", "default": true, "description": "The regex in any letter case"},
            "column": {"type": "string", "description": "Column the regex is looked for in; the text of the record when omitted"},
            "filter": {"type": "object", "description": "Conditions on the columns", "properties": {
                "include": {"type": "array", "items": {"type": "array", "items": {"$ref": "#/$defs/condition"}}},
                "exclude": {"type": "array", "items": {"type": "array", "items": {"$ref": "#/$defs/condition"}}}}},
            "from": {"type": "integer", "minimum": 0, "description": "First record searched"},
            "to": {"type": "integer", "minimum": 1, "description": "End of the records searched, excluded: the last is to - 1"},
            "reverse": {"type": "boolean", "default": false, "description": "Search from the record before to back to from"},
            "mode": {"type": "string", "enum": ["records", "ids", "count"], "default": "records"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 500, "default": 50,
                "description": "The most records (ids: ranges) to give"},
            "columns": {"type": "array", "items": {"type": "string"}, "description": "Columns shown; all when omitted"},
            "max_chars": {"type": "integer", "minimum": 1, "maximum": 20000, "default": 300},
            "partial": {"type": "boolean", "default": false,
                "description": "While the log loads: search the records loaded so far"}},
            "required": ["log"],
            "$defs": {"condition": {"type": "object", "properties": {
                "column": {"type": "string"}, "check": {"type": "string", "enum": ["equals", "contains", "regex", "range"]},
                "value": {"type": ["string", "number"]}, "min": {"type": ["string", "number"]},
                "max": {"type": ["string", "number"]}, "ignore_case": {"type": "boolean"}},
                "required": ["column", "check"]}}}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer"}, "matches": {"type": "integer"}, "complete": {"type": "boolean"},
            "loading": {"type": "boolean"}, "partial": {"type": "boolean"}, "reverse": {"type": "boolean"},
            "from": {"type": "integer"}, "to": {"type": "integer"}, "next": {"type": "integer"},
            "searching": {"type": "boolean"}, "stopped": {"type": "boolean"}, "goneBefore": {"type": "integer"}, "renumbered": {"type": "boolean"}, "looked_at": {"type": "integer"},
            "notes": {"type": "array", "items": {"type": "string"}},
            "records": {"type": "array", "items": {"type": "object"}},
            "ids": {"type": "string"},
            "ranges": {"type": "array", "items": {"type": "array", "items": {"type": "integer"}}}},
            "required": ["log", "matches", "complete"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => search(logs, jobs, zone, wait, budget, arguments, context),
    };
    return tool;
}

//! What a search gives
enum SearchMode
{
    records, /// the records, one line each
    ids, /// their numbers, as ranges
    count, /// how many
}

//! A search as the model asked it, its arguments read and checked. What it scans (scanKey,
//! start) makes the job of the search; how its records are shown (`max_chars`, `columns`)
//! doesn't: the same scan shown otherwise picks up the same job
struct SearchQuery
{
    RecordQuery range; // which records: the regex, the filter, from, to, partial
    alias range this;
    bool reverse;
    SearchMode mode;
    size_t limit = 50; // records: records, ids: ranges, count: none
    size_t maxChars = 300;
    string[] columns; // the ids of the columns shown; empty: all

    //! @returns the query of the arguments of a call
    //! @throws ToolError for a wrong one, saying why
    static SearchQuery parse(const JSONValue arguments)
    {
        import mcp.arguments : Arguments;
        import mcp.session : ToolError;
        import std.algorithm.searching : countUntil;

        const args = Arguments(arguments, RecordQuery.names ~ ["reverse", "mode", "limit", "columns", "max_chars"]);
        SearchQuery query;
        query.range = RecordQuery.read(args, arguments);
        const modeName = args.text("mode", "records");
        const modeAt = ["records", "ids", "count"].countUntil(modeName);
        if (modeAt < 0)
            throw new ToolError(`"mode" is one of records, ids, count, not "` ~ modeName ~ `"`);
        query.mode = cast(SearchMode) modeAt;
        query.limit = cast(size_t) args.capped("limit", 50, 1, 500);
        query.maxChars = cast(size_t) args.capped("max_chars", 300, 1, 20_000);
        query.reverse = args.flag("reverse", false);
        query.columns = args.strings("columns");
        return query;
    }

    //! @returns the record the scan starts from: `from`, or the last one (before `to`) backward. A
    //!   search going on answers a query that starts further on (its continuation) from its matches
    size_t start() const pure nothrow @nogc
    {
        return reverse ? last : from;
    }

    //! @returns what the scan of the query is, as a key of its job: everything it finds by,
    //!   its arguments as read (defaults filled in), but its start and how it is shown. A
    //!   count keeps its start: a count continued by a range would be summed by the model
    string scanKey() const
    {
        JSONValue key = ["end": JSONValue(reverse ? from : last)];
        range.keyInto(key);
        key["reverse"] = reverse;
        key["mode"] = cast(int) mode;
        if (mode == SearchMode.count)
            key["start"] = start;
        else
            key["limit"] = limit;
        return "search " ~ key.toString; // the keys of the jobs of every tool of a session are one set
    }
}

//! @brief What a scan of a search found so far, by the positions of its range in the order
//! of the scan (0 is where it starts: `from`, or `to` backward), and how far it has got. It
//! keeps every match from its start, numbers only, so that a query starting further on (a
//! continuation) is answered from them; it stops once `limit` matches (ids: ranges) lie at or
//! after the furthest start asked. Not thread-safe: PreparedSearch holds it under its lock.
struct SearchScan
{
    //! What a scan found from a start, at one moment (from())
    static struct Found
    {
        size_t[] positions; // records: the matches, up to limit + 1
        size_t[2][] ranges; // ids: the ranges, cut at the start, up to limit + 1
        size_t matches; // count: every match
        bool stopped; // at the limit: more matches are left
        bool ended; // it went through all of its range
        size_t scanned; // the positions scanned so far
    }

    private SearchMode _mode;
    private size_t _limit;
    private size_t[] _found; // records: the positions of the matches, in order
    private IntervalSet _ids; // ids: the positions of the matches; one next to its edge range widens it in place
    private size_t _matches;
    private size_t _furthest; // the furthest start asked
    private size_t _past; // records: the matches at or after _furthest; ids: the ranges reaching it
    private size_t _lastTaken = size_t.max;
    private bool _stopped;
    private size_t _scanned;
    private bool _ended;

    this(SearchMode mode, size_t limit) pure nothrow @nogc
    {
        _mode = mode;
        _limit = limit;
    }

    //! @brief Takes the next match of the scan, at the position `p`
    //! @returns false if it stopped there: the limit is reached
    bool take(size_t p)
    {
        final switch (_mode)
        {
        case SearchMode.count:
            break;
        case SearchMode.ids:
            const widens = !_ids.empty && p == _ids.byInterval.back.last + 1;
            if (!widens && _past == _limit)
                return stop();
            _ids.add(p);
            if (widens ? p == _furthest : p >= _furthest)
                _past++; // a new range at or after the furthest start, or one that just reached it
            break;
        case SearchMode.records:
            if (_past == _limit)
                return stop();
            _found ~= p;
            if (p >= _furthest)
                _past++;
            break;
        }
        _matches++;
        _lastTaken = p;
        return true;
    }

    //! @brief The scan went through the first `positions` positions (every match in them taken)
    void scannedTo(size_t positions) pure nothrow @nogc
    {
        if (positions > _scanned)
            _scanned = positions;
    }

    //! @brief The scan went through all of its range
    void ended() pure nothrow @nogc
    {
        _ended = true;
    }

    //! @returns true if the scan stopped at its limit, or went through its range
    bool finished() const pure nothrow @nogc
    {
        return _ended || _stopped;
    }

    //! @returns true if the scan went through its range, not stopped at its limit
    bool wentThrough() const pure nothrow @nogc
    {
        return _ended;
    }

    //! @returns the positions scanned so far
    size_t scanned() const pure nothrow @nogc
    {
        return _scanned;
    }

    //! @brief A query asks from the position `p`: it is answered from the matches if the
    //! scan has got there (and didn't stop before it); the limit then counts from it on
    //! @returns false if the scan can't answer it
    bool adopt(size_t p)
    {
        import std.range : assumeSorted;

        if (_stopped ? p > _lastTaken : !_ended && p > _scanned)
            return false;
        if (p > _furthest)
        {
            _furthest = p;
            if (_mode == SearchMode.records)
                _past = _found.length - _found.assumeSorted.lowerBound(p).length;
            else if (_mode == SearchMode.ids)
            {
                _past = 0;
                foreach (range; _ids.byInterval)
                    if (range.last >= p)
                        _past++;
            }
        }
        return true;
    }

    //! @returns what was found from the position `p` on, now
    Found from(size_t p) const
    {
        import std.algorithm.comparison : max, min;
        import std.range : assumeSorted;

        Found found;
        found.stopped = _stopped;
        found.ended = _ended;
        found.scanned = _scanned;
        final switch (_mode)
        {
        case SearchMode.count:
            found.matches = _matches;
            break;
        case SearchMode.ids:
            foreach (range; _ids.byInterval)
            {
                if (range.last < p)
                    continue;
                if (found.ranges.length > _limit)
                    break;
                found.ranges ~= [max(range.first, p), range.last];
            }
            break;
        case SearchMode.records:
            const at = _found.assumeSorted.lowerBound(p).length;
            found.positions = _found[at .. min($, at + _limit + 1)].dup;
            break;
        }
        return found;
    }

    private bool stop()
    {
        _stopped = true;
        return false;
    }
}

//! @brief A search ready to scan, then scanned: the lease of the records it reads, its
//! filter and range, and what it found so far (SearchScan, under a lock of its own: the scan
//! takes matches on its thread while a call answers on its own). The work of a job of a
//! search (mcp/jobs); close() lets the records go. Its lock is a leaf: nothing else is
//! locked, leased or sent under it.
final class PreparedSearch : ToolWork
{
    import core.sync.mutex : Mutex;

    private PreparedRange _range; // the records leased, the filter, the range scanned
    private bool _reverse;
    private bool _snippets; // a long text is shown around the match of the regex
    private Mutex _lock; // over _scan
    private SearchScan _scan;
    private ScanProgress _looked; // the records scanned in any order, ahead of _scan
    private ToolResult _early; // the answer without a scan: the log loading, nothing in the range
    private bool _answered; // _early is the answer

    //! @brief Leases the records of the log of `query` and compiles its filter
    //! @throws ToolError for a query wrong for this log
    this(SessionLogs logs, in SearchQuery query)
    {
        import log_core.log_format : ColumnKind;
        import mcp.record_text : chosenColumns;
        import std.algorithm.searching : countUntil;

        _lock = new Mutex;
        _looked = new ScanProgress;
        _range.prepare(logs, query.range, true);
        scope (failure)
            close();
        chosenColumns(_range.info.columns, query.columns, query.log); // checked now: the answer shows them
        if (_range.nothing != Nothing.no)
        {
            JSONValue data = ["log": cast(long) query.log];
            data["matches"] = 0L;
            data["complete"] = _range.nothing != Nothing.loading;
            if (_range.nothing == Nothing.loading)
                data["loading"] = true;
            auto early = notedResult(_range.nothingText(query.range, "search"), null, null, data);
            _range.markGone(early, query.range);
            return answerNow(early);
        }
        _reverse = query.reverse;
        _snippets = query.mode == SearchMode.records && query.regex.length
            && _range.info.columns.countUntil!(c => c.id == _range.regexColumn && c.kind == ColumnKind.Payload) >= 0;
        _scan = SearchScan(query.mode, query.limit);
    }

    //! @returns true if it has a range to scan; false if it was answered without one
    bool needsScan() const pure nothrow @nogc
    {
        return !_answered;
    }

    //! @brief Scans its range in portions on `turns`, on the calling thread, until its end, its limit,
    //! `cancelled` or its records closing (finished() tells which)
    void run(ScanTurns turns, scope bool delegate() cancelled)
    {
        import domain.anchors : Anchors;
        import domain.index.match_scan : scanMatches;

        assert(needsScan);
        Anchors none;
        auto records = _range.lease.records;
        const first = _range.first, last = _range.last, reverse = _reverse;
        const ended = scanMatches!size_t(records, 0, last - first + 1, (size_t p) => reverse ? last - p : first + p,
            _range.filter, none, cancelled, (size_t done, const(size_t)[] found) {
                synchronized (_lock)
                {
                    foreach (record; found)
                        if (!_scan.take(reverse ? last - record : record - first))
                            return false;
                    _scan.scannedTo(done);
                }
                return true;
            }, null, _looked, turns);
        if (ended)
            synchronized (_lock)
                _scan.ended();
    }

    //! @returns true if the scan reached its end or its limit: it neither was cancelled nor
    //!   lost its records
    bool finished()
    {
        synchronized (_lock)
            return _scan.finished;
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

    //! @returns how far the scan has got: positions scanned, of how many
    size_t[2] progress()
    {
        import std.algorithm.comparison : max;

        synchronized (_lock)
            return [max(_scan.scanned, _looked.positions), _answered ? 0 : _range.last - _range.first + 1];
    }

    //! @brief The search, of the same scan as `query`, ended before records that would change the
    //! answer: `query` is answered by one of its own. Backward, the log has some past its end that
    //! are asked for too; forward, it went through all of a range that may go on
    //! (PreparedRange.behind). One still going on is picked up, or a repeat would never end on a
    //! stream that goes on; not a backward one that began at a record named (`to`) before the end of
    //! the log: it never gets to the ones after it. Under the lock of Jobs (a leaf below it), as adopt()
    //! @param available - the records the log has now
    bool behind(in SearchQuery query, size_t available)
    {
        if (_answered)
            return false;
        synchronized (_lock)
            return _reverse ? (_scan.finished || !_range.openEnd) && query.last > _range.last && _range.last + 1 < available
                : _scan.wentThrough && _range.behind(available);
    }

    //! @brief The search goes on and `query`, of the same scan, starts within what it scanned
    //! (a continuation): it is answered from here
    //! @returns false if it can't be
    bool adopt(in SearchQuery query)
    {
        size_t p;
        if (_answered || !positionOf(query, p))
            return false;
        synchronized (_lock)
            return _scan.adopt(p);
    }

    //! @returns the log, when its records were leased
    ref const(LogInfo) info() const return pure nothrow @nogc
    {
        return _range.info;
    }

    //! @returns the answer to `query` now, of the scan as far as it has got, from the start
    //!   of the query (the same scan as this one's, adopted)
    //! @param budget - the most characters of the lines of records
    //! @param cut - set true if the answer stops before what was found: its limit or budget
    ToolResult answer(in SearchQuery query, size_t budget, immutable TimeZone zone, out bool cut)
    {
        import log_core.log_format : ColumnKind;
        import mcp.record_text : chosenColumns, recordText, snippetText;
        import std.algorithm.iteration : map;
        import std.algorithm.searching : countUntil;
        import std.array : array;
        import std.format : format;
        import mcp.logs : roomError;
        import std.utf : toUTF16;

        if (_answered)
            return _early;
        size_t p;
        const fits = positionOf(query, p);
        assert(fits, "a query of the same scan, within its range");
        SearchScan.Found found;
        synchronized (_lock)
            found = _scan.from(p);
        // Read after what was scanned in order: never behind it
        import std.algorithm.comparison : max;

        const looked = max(found.scanned, _looked.positions);

        const reverse = _reverse, first = _range.first, last = _range.last;
        size_t recordAt(size_t position) => reverse ? last - position : first + position;
        const n = last - first + 1;
        const mode = query.mode, limit = query.limit;

        // What is shown of what was found from the start
        string[] lines;
        JSONValue[] items;
        size_t matches, ranges, lastShown;
        bool byLimit, byBudget;
        const(ColumnInfo)[] columns;
        final switch (mode)
        {
        case SearchMode.records:
            columns = chosenColumns(_range.info.columns, query.columns, query.log);
            auto line = RecordLine(columns, query.maxChars, zone);
            const payloadAt = _snippets ? columns.countUntil!(c => c.kind == ColumnKind.Payload) : -1;
            TextRegex finder;
            if (payloadAt >= 0)
                finder = TextRegex(query.regex.toUTF16, query.ignoreCase);
            auto records = _range.lease.records;
            LogMessage!wchar msg;
            size_t used;
            const maxChars = query.maxChars;
            foreach (i, position; found.positions)
            {
                if (i == limit)
                {
                    byLimit = true;
                    break;
                }
                if (used >= budget)
                {
                    byBudget = true;
                    break;
                }
                JSONValue item;
                const text = recordText(line, records, recordAt(position), msg, item,
                    (ref RecordLine l, ref const LogMessage!wchar m) {
                        if (payloadAt < 0 || m.payloadText.length <= maxChars)
                            return;
                        finder.forEachMatch(m.payloadText, (size_t start, size_t end) {
                            l.replace(payloadAt, snippetText(m.payloadText, start, end, maxChars));
                            return false; // the first one
                        });
                    });
                used += text.length + 1;
                lines ~= text;
                items ~= item;
                lastShown = position;
            }
            matches = lines.length;
            break;
        case SearchMode.ids:
            foreach (i, range; found.ranges)
            {
                if (i == limit)
                {
                    byLimit = true;
                    break;
                }
                matches += range[1] - range[0] + 1;
                ranges++;
                lastShown = range[1];
            }
            break;
        case SearchMode.count:
            matches = found.matches;
            break;
        }
        if (found.stopped && !byBudget)
            byLimit = true; // more matches are left past what is shown
        cut = byLimit || byBudget;
        // The ring needs the room of its records: no scan goes on, a later call starts where it got to
        const stopped = !cut && !found.ended && yields;
        const searching = !cut && !found.ended && !stopped;
        const complete = !cut && found.ended;

        // What was searched: up to the last match shown, all of the range, or as far as the scan has got
        const nothingYet = searching && found.scanned <= p;
        if (stopped && found.scanned <= p)
            throw roomError(query.log);
        const endAt = cut ? lastShown : found.ended ? n - 1 : nothingYet ? p : found.scanned - 1;
        const answerFirst = reverse ? first : recordAt(p), answerLast = reverse ? recordAt(p) : last;
        const searchedFirst = reverse ? recordAt(endAt) : recordAt(p);
        const searchedLast = reverse ? recordAt(p) : recordAt(endAt);
        JSONValue data = ["log": cast(long) query.log];
        data["matches"] = cast(long) matches;
        data["complete"] = complete;
        if (searching)
        {
            data["searching"] = true;
            data["looked_at"] = cast(long) looked;
        }
        if (stopped)
            data["stopped"] = true;
        data["from"] = cast(long)(nothingYet ? answerFirst : searchedFirst);
        data["to"] = cast(long)(nothingYet ? answerLast : searchedLast) + 1; // [from, to)
        if (reverse)
            data["reverse"] = true;
        if (_range.cutByLoad)
            data["partial"] = true;

        const stopText = byBudget ? " (the answer reached its size limit)" : byLimit ? " (the limit)" : "";
        auto text = format!"Log %s: %,d %s"(query.log, matches, matches == 1 ? "match" : "matches");
        if (mode == SearchMode.ids)
            text ~= format!" in %s range%s"(ranges, ranges == 1 ? "" : "s") ~ stopText;
        else
            text ~= stopText;
        if (nothingYet)
            text ~= format!" so far: records %s are being searched"(recordsText(answerFirst, answerLast + 1));
        else
            text ~= " in records " ~ recordsText(searchedFirst, searchedLast + 1);
        if (reverse)
            text ~= ", searched backward";
        if (searching && !nothingYet)
            text ~= format!" so far, of %s; still searching"(recordsText(answerFirst, answerLast + 1));
        if (stopped)
            text ~= format!", of %s; stopped: the stream needed the room of its records"(recordsText(answerFirst, answerLast + 1));
        // Later blocks scanned while an earlier one is not (a thread slowed down): the search
        // isn't idle, though it goes on from where it searched in order
        if (searching && looked > found.scanned)
            text ~= format!", %,d of %,d looked at"(looked, n);
        else if (complete)
            text ~= " (all of them)";
        string rows, tail = _range.cutByLoadText("searched");

        final switch (mode)
        {
        case SearchMode.records:
            if (lines.length)
                rows = format!"\n# | %-(%s | %)"(columns.map!(c => c.id));
            foreach (l; lines)
                rows ~= "\n" ~ l;
            data["records"] = items;
            break;
        case SearchMode.ids:
            auto shown = found.ranges[0 .. ranges].map!(r => [recordAt(r[0]), recordAt(r[1])]).array;
            if (reverse) // found from the end: shown in the order of the numbers
            {
                import std.algorithm.mutation : reverse;

                foreach (ref r; shown)
                    r = [r[1], r[0]];
                shown.reverse;
            }
            const intervals = shown.map!(r => Interval(r[0], r[1])).array;
            const list = intervalsText(intervals);
            if (list.length)
                rows = "\n" ~ list;
            data["ids"] = list;
            data["ranges"] = rangesData(intervals);
            break;
        case SearchMode.count:
            break;
        }
        if (cut || stopped || (searching && mode != SearchMode.count))
        {
            // On from what was shown; or, still searching, from where the scan has got: the
            // same search going on in the background answers it
            import std.algorithm.comparison : min;

            // Backward the next record searched is the last of the next call: its to is the one after it
            const next = recordAt(min(cut ? lastShown + 1 : nothingYet ? p : found.scanned, n - 1)) + (reverse ? 1 : 0);
            tail ~= format!"\nMore: %s=%s"(reverse ? "to" : "from", next);
            data["next"] = cast(long) next;
            if (searching)
                tail ~= " (the search goes on: that call picks it up)";
        }
        else if (searching)
            tail ~= "\nStill counting: call again with the same arguments for the full count";
        auto result = notedResult(text, rows, tail, data);
        _range.markGone(result, query.range);
        return result;
    }

    //! @brief Lets the records go: no scan or answer after it
    void close()
    {
        _range.close();
    }

    // The position of the start of `query` in the range of this scan; false if outside. A start
    // among the records gone is the first one left, as the range was made
    private bool positionOf(in SearchQuery query, out size_t p) const pure nothrow @nogc
    {
        if (_reverse)
        {
            if (query.last < _range.first)
                return false;
            p = query.last >= _range.last ? 0 : _range.last - query.last;
        }
        else
        {
            const left = _range.lease.records.first;
            const from = query.from < left ? left : query.from;
            if (from < _range.first || from > _range.last)
                return false;
            p = from - _range.first;
        }
        return true;
    }

    private void answerNow(ToolResult result)
    {
        _early = result;
        _answered = true;
    }
}

// The answer of search
package ToolResult search(SessionLogs logs, Jobs jobs, immutable TimeZone zone, Duration wait, size_t budget,
    const JSONValue arguments, CallContext context)
{
    import mcp.job_call : Answered, JobCall, callJob;
    import mcp.logs : unreadableError;

    const query = SearchQuery.parse(arguments);
    const info = logs.info(query.log); // outside any lock: a fit is decided under the lock of Jobs
    const available = info.state.records;
    bool fits(JobWork work)
    {
        auto search = cast(PreparedSearch) work;
        return search !is null && !search.behind(query, available) && search.adopt(query);
    }

    const call = JobCall(query.scanKey, query.log, info.generation, "search", "searching", wait);
    return callJob(jobs, call, context, &fits,
        (out ToolResult early) {
            auto prepared = new PreparedSearch(logs, query);
            if (prepared.needsScan)
                return cast(ToolWork) prepared;
            scope (exit)
                prepared.close();
            bool cut;
            early = prepared.answer(query, budget, zone, cut);
            logs.markSaid(early, prepared.info);
            return null;
        },
        (ToolWork work, bool ended, out Answered answered) {
            auto search = cast(PreparedSearch) work;
            bool cut;
            auto answer = search.answer(query, budget, zone, cut);
            // Its whole answer given, it goes; a continuation of one cut picks it up
            answered = cut ? Answered.keep : Answered.whole;
            logs.markSaid(answer, search.info);
            return answer;
        }, () => cast(Exception) unreadableError(query.log));
}

version (unittest)
{
    import mcp.agent_scans : AgentScans;
    import mcp.tool_testing : ToolFixture, TurnHeld, errorOf;
    import std.datetime.timezone : UTC;

    // The parts of a session, and the tool search over them
    private struct Fixture
    {
        ToolFixture base;
        alias base this;
        Tool tool;

        static Fixture make(Duration wait = 20.seconds)
        {
            Fixture f;
            f.base = ToolFixture.make("search");
            f.tool = searchTool(f.logs, f.jobs, UTC(), wait);
            return f;
        }

        ToolResult callWithBudget(string arguments, size_t budget)
        {
            import std.json : parseJSON;

            return search(logs, jobs, UTC(), 20.seconds, budget, parseJSON(arguments), CallContext.init);
        }

        ToolResult call(string arguments)
        {
            import std.json : parseJSON;

            return tool.run(parseJSON(arguments), CallContext.init);
        }
    }
}

@("search: the records a regex matches, one line each, all of them found")
unittest
{
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    const result = f.call(`{"log": ` ~ id ~ `, "regex": "line 1[0-2] "}`);
    assert(!result.isError);
    assert(result.text == "Log " ~ id ~ ": 3 matches in records [#0, #100) (all of them)\n"
        ~ "# | payload\n"
        ~ "#10 | line 10 of the test log\n"
        ~ "#11 | line 11 of the test log\n"
        ~ "#12 | line 12 of the test log", result.text);
    auto data = result.structured;
    assert(data["log"].integer == id.to!long && data["matches"].integer == 3 && data["complete"].boolean);
    assert(data["from"].integer == 0 && data["to"].integer == 100 && "next" !in data.object, "[from, to)");
    assert(data["records"].array.length == 3 && data["records"][0]["record"].integer == 10);
}

@("search: a limit stops it and says where to go on, forward and backward")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    const first = f.call(`{"log": ` ~ id ~ `, "regex": "line 1[0-9] ", "limit": 3}`);
    assert(first.text.canFind(": 3 matches (the limit) in records [#0, #13)\n"), first.text);
    assert(first.text.canFind("\nMore: from=13"), first.text);
    assert(first.structured["next"].integer == 13 && !first.structured["complete"].boolean);

    const back = f.call(`{"log": ` ~ id ~ `, "regex": "line", "to": 51, "reverse": true, "limit": 2}`);
    assert(back.text.canFind(": 2 matches (the limit) in records [#49, #51), searched backward\n"), back.text);
    assert(back.text.canFind("\n#50 | line 50") && back.text.canFind("\n#49 | line 49"));
    assert(back.text.canFind("\nMore: to=49"), back.text);
    assert(back.structured["next"].integer == 49, "the next record searched backward, 48, before it: to excluded");
    const on = f.call(`{"log": ` ~ id ~ `, "regex": "line", "to": 49, "reverse": true, "limit": 2}`);
    assert(on.text.canFind("\n#48 | line 48") && on.text.canFind("\n#47 | line 47") && !on.text.canFind("#49 |"), on.text);

    const rest = f.call(`{"log": ` ~ id ~ `, "regex": "line 1[0-9] ", "from": 13, "to": 16}`);
    assert(rest.text.canFind(": 3 matches in records [#13, #16) (all of them)"), rest.text);
}

@("search: ids gives the numbers as ranges, count only how many")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    const ids = f.call(`{"log": ` ~ id ~ `, "regex": "line (1[0-4]|3[01]|50) ", "mode": "ids"}`);
    assert(ids.text == "Log " ~ id ~ ": 8 matches in 3 ranges in records [#0, #100) (all of them)\n"
        ~ "[10, 15), [30, 32), 50", ids.text);
    assert(ids.structured["ids"].str == "[10, 15), [30, 32), 50" && ids.structured["ranges"].array.length == 3);
    assert(ids.structured["ranges"][0][0].integer == 10 && ids.structured["ranges"][0][1].integer == 15);

    const cut = f.call(`{"log": ` ~ id ~ `, "regex": "line (1[0-4]|3[01]|50) ", "mode": "ids", "limit": 2}`);
    assert(cut.text.canFind(": 7 matches in 2 ranges (the limit)"), cut.text);
    assert(cut.text.canFind("\n[10, 15), [30, 32)\nMore: from=32"), cut.text);

    const count = f.call(`{"log": ` ~ id ~ `, "regex": "7", "mode": "count"}`);
    assert(count.text == "Log " ~ id ~ ": 19 matches in records [#0, #100) (all of them)", count.text);
    assert(count.structured["matches"].integer == 19 && "records" !in count.structured.object);
}

@("search: a long text is shown around the match")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.array : replicate;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const line = "x".replicate(200) ~ " the needle " ~ "y".replicate(200) ~ "\n";
    const id = f.open("long.log", cast(const(ubyte)[])("first\n" ~ line)).to!string;
    const result = f.call(`{"log": ` ~ id ~ `, "regex": "needle", "max_chars": 20}`);
    assert(result.text.canFind("\n#1 | (") && result.text.canFind("chars before) …") && result.text.canFind("needle"),
        result.text);
}

@("search: wrong arguments say why")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(10);
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `}`); }) == "give a regex, a filter or both");
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "regex": "a", "from": 5, "to": 3}`); }).canFind("to 3 is not after from 5"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "regex": "a", "from": 5, "to": 5}`); }).canFind("to excluded"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "regex": "a", "mode": "all"}`); }).canFind("records, ids, count"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "regex": "a", "column": "ecu"}`); }).canFind(`no column "ecu"`));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "regex": "(a"}`); }).length);
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "filter": {"exclude": [[]]}}`); }).canFind("has no conditions"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "column": "payload", "filter": {"include": [{"column": "payload", "check": "contains", "value": "a"}]}}`); })
        .canFind("give a regex too"));
}

@("search: a range past the end of a loaded log is cut at its end")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(10);
    const result = f.call(`{"log": ` ~ id ~ `, "regex": "line 9 ", "from": 5, "to": 501}`);
    assert(result.text.canFind(": 1 match in records [#5, #10) (all of them)"), result.text);
    const past = f.call(`{"log": ` ~ id ~ `, "regex": "line", "from": 50}`);
    assert(past.text == "Log " ~ id ~ ": no records from #50: the log has 10 records", past.text);
}

@("search: a filter on the columns of a DLT log, include and exclude")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    ubyte[] data;
    foreach (i; 0 .. 10)
        data ~= buildDltMessage(i % 2 ? "ECU2" : "ECU1", cast(uint) i, 0, 0, cast(ubyte) i, [0xAA]);
    import std.conv : to;

    const id = f.open("ecus.dlt", data).to!string;
    const ecu2 = f.call(`{"log": ` ~ id ~ `, "mode": "ids",
        "filter": {"include": [[{"column": "ecu", "check": "equals", "value": "ecu2"}]]}}`);
    assert(ecu2.structured["ids"].str == "1, 3, 5, 7, 9", ecu2.text);
    const rest = f.call(`{"log": ` ~ id ~ `, "mode": "count",
        "filter": {"exclude": [[{"column": "ecu", "check": "equals", "value": "ECU2"}]]}}`);
    assert(rest.structured["matches"].integer == 5);
}

@("search: while the log loads, a range past what is loaded answers the load, or searches what is loaded")
unittest
{
    import std.algorithm.searching : canFind, startsWith;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLoading(20);
    const waiting = f.call(`{"log": ` ~ id ~ `, "regex": "line 1"}`);
    assert(waiting.text.startsWith("Log " ~ id ~ " is loading ") && waiting.text.canFind("partial: true"), waiting.text);
    assert(waiting.structured["loading"].boolean && !waiting.structured["complete"].boolean);

    const within = f.call(`{"log": ` ~ id ~ `, "regex": "line 1", "to": 16, "mode": "count"}`);
    assert(within.text == "Log " ~ id ~ ": 7 matches in records [#0, #16) (all of them)", within.text);

    const partial = f.call(`{"log": ` ~ id ~ `, "regex": "line 1", "partial": true, "mode": "count"}`);
    assert(partial.text.canFind(": 11 matches in records [#0, #20) (all of them)\nOnly the 20 records loaded so far "
        ~ "were searched: loading "), partial.text);
    assert(partial.structured["partial"].boolean);

    const past = f.call(`{"log": ` ~ id ~ `, "regex": "line", "from": 50, "partial": true}`);
    assert(past.text.startsWith("Log " ~ id ~ ": no records loaded from #50 yet: loading "), past.text);
}

@("search: records stop at the size of the answer, which is said apart from the limit")
unittest
{
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    // A line is about 30 characters: a budget of 100 takes about four
    const result = f.callWithBudget(`{"log": ` ~ id ~ `, "regex": "line"}`, 100);
    const taken = result.structured["records"].array.length;
    assert(taken > 0 && taken < 10, result.text);
    assert(result.text.canFind("matches (the answer reached its size limit) in records [#0, #"), result.text);
    assert(result.structured["next"].integer == taken && !result.structured["complete"].boolean);
}

@("search: ids of long runs of records, forward and backward, are ranges")
unittest
{
    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    const query = `{"log": ` ~ id ~ `, "regex": "line ([0-3]?[0-9]|[6-8][0-9]) ", "mode": "ids"`;
    const forward = f.call(query ~ `}`);
    assert(forward.structured["ids"].str == "[0, 40), [60, 90)", forward.text);
    const backward = f.call(query ~ `, "reverse": true}`);
    assert(backward.structured["ids"].str == "[0, 40), [60, 90)", backward.text);
    const one = f.call(query ~ `, "reverse": true, "limit": 1}`);
    assert(one.structured["ids"].str == "[60, 90)" && one.structured["next"].integer == 60, one.text);
}

version (unittest)
{
    // The search of the job of `query` going on, held by nobody once it returns
    private PreparedSearch searchGoingOn(ref Fixture f, string arguments)
    {
        import std.conv : to;
        import std.json : parseJSON;

        const query = SearchQuery.parse(parseJSON(arguments));
        auto job = f.jobs.pickUp(query.scanKey, query.log, f.logs.info(query.log).generation, (JobWork w) => true);
        assert(job !is null, "a job goes on");
        scope (exit)
            f.jobs.release(job, Release.keep);
        return cast(PreparedSearch) job.work;
    }
}

@("SearchScan: the matches from any start asked, and a limit counted from the furthest one")
unittest
{
    auto ids = SearchScan(SearchMode.ids, 2);
    assert(ids.take(3) && ids.take(4));
    ids.scannedTo(10);
    auto found = ids.from(0);
    assert(found.ranges == [[3, 4]] && found.scanned == 10 && !found.stopped && !found.ended);
    assert(ids.take(5) && ids.take(8), "5 widens the range being found");
    assert(!ids.take(20), "a third range is past the limit");
    found = ids.from(0);
    assert(found.ranges == [[3, 5], [8, 8]] && found.stopped);
    assert(ids.from(4).ranges == [[4, 5], [8, 8]], "cut at the start");
    assert(ids.adopt(4) && !ids.adopt(9), "stopped: nothing is known past its last match");

    auto records = SearchScan(SearchMode.records, 3);
    assert(records.take(0) && records.take(1));
    records.scannedTo(2);
    assert(!records.adopt(5), "not scanned there yet");
    assert(records.adopt(2), "a continuation from where it has got");
    assert(records.take(2) && records.take(3) && records.take(4), "the limit counts from 2");
    assert(!records.take(5) && records.finished);
    assert(records.from(0).positions == [0, 1, 2, 3], "every match kept: up to limit + 1 from a start");
    assert(records.from(2).positions == [2, 3, 4]);
    assert(records.adopt(0), "the first call asked again");
}

@("PreparedSearch: each start is answered from the same matches, the first one too")
unittest
{
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    const base = `{"log": ` ~ id ~ `, "regex": "line", "limit": 3`;
    auto search = new PreparedSearch(f.logs, SearchQuery.parse(parseJSON(base ~ `}`)));
    scope (exit)
        search.close();
    // As if scanned this far: 0 and 1 found, then a continuation from 2, then 2, 3, 4 and the limit
    synchronized (search._lock)
    {
        search._scan.take(0);
        search._scan.take(1);
        search._scan.scannedTo(2);
    }
    const continued = SearchQuery.parse(parseJSON(base ~ `, "from": 2}`));
    assert(search.adopt(continued));
    synchronized (search._lock)
    {
        search._scan.take(2);
        search._scan.take(3);
        search._scan.take(4);
        search._scan.take(5);
    }
    bool cut;
    const fromTwo = search.answer(continued, 1000, UTC(), cut);
    assert(cut && fromTwo.text.canFind(": 3 matches (the limit) in records [#2, #5)\n"), fromTwo.text);
    assert(fromTwo.text.canFind("\nMore: from=5"), fromTwo.text);
    const first = SearchQuery.parse(parseJSON(base ~ `}`));
    assert(search.adopt(first), "the first call asked again fits");
    const fromZero = search.answer(first, 1000, UTC(), cut);
    assert(cut && fromZero.text.canFind(": 3 matches (the limit) in records [#0, #3)\n"), fromZero.text);
    assert(fromZero.structured["next"].integer == 3);
    assert(!search.adopt(SearchQuery.parse(parseJSON(base ~ `, "from": 6}`))), "past its last match");
}

@("PreparedSearch: a cancelled scan answers what it found so far")
unittest
{
    import std.json : parseJSON;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    const query = SearchQuery.parse(parseJSON(`{"log": ` ~ id ~ `, "regex": "line"}`));
    auto search = new PreparedSearch(f.logs, query);
    scope (exit)
        search.close();
    assert(search.needsScan);
    search.run(null, () => true);
    assert(!search.finished, "cancelled before its first block");
    bool cut;
    const answer = search.answer(query, 1000, UTC(), cut);
    assert(answer.text.canFind("records [#0, #100) are being searched") && answer.text.canFind("More: from=0"), answer.text);

    const asked = f.call(`{"log": ` ~ id ~ `, "regex": "line", "from": 500}`);
    assert(asked.text.canFind("no records from #500"), "answered without a scan");
}

@("PreparedSearch: answers while its scan takes matches")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import std.json : parseJSON;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(3000);
    const query = SearchQuery.parse(parseJSON(`{"log": ` ~ id ~ `, "regex": "line", "mode": "ids"}`));
    auto search = new PreparedSearch(f.logs, query);
    scope (exit)
        search.close();
    shared bool done;
    auto scanning = new Thread({
        search.run(null, () => false);
        atomicStore(done, true);
    });
    scanning.start();
    long seen;
    bool cut;
    while (!atomicLoad(done))
    {
        const answer = search.answer(query, 1000, UTC(), cut);
        const matches = answer.structured["matches"].integer;
        assert(matches >= seen, "what was found only grows");
        seen = matches;
    }
    scanning.join();
    assert(search.answer(query, 1000, UTC(), cut).structured["matches"].integer == 3000);
}

@("search: a long search answers what it found so far, and the same call picks up its job")
unittest
{
    import core.time : msecs, seconds;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(30.msecs);
    scope (exit)
        f.close();
    const id = f.openText(100);
    auto turn = new TurnHeld(f.scans);
    const call = `{"log": ` ~ id ~ `, "regex": "line 1[0-2] "}`;
    const waited = f.call(call);
    assert(waited.text == "Log " ~ id ~ ": 0 matches so far: records [#0, #100) are being searched\n"
        ~ "More: from=0 (the search goes on: that call picks it up)", waited.text);
    assert(waited.structured["searching"].boolean && waited.structured["next"].integer == 0);
    assert(f.jobs.length == 1);

    const shown = f.call(`{"log": ` ~ id ~ `, "regex": "line 1[0-2] ", "max_chars": 10}`);
    assert(shown.structured["searching"].boolean && f.jobs.length == 1, "shown otherwise: the same job");

    turn.release();
    f.tool = searchTool(f.logs, f.jobs, UTC(), 5.seconds); // waits long enough now
    const all = f.call(call);
    assert(all.text.canFind(": 3 matches in records [#0, #100) (all of them)"), all.text);
    assert(f.jobs.length == 0, "answered for good: the job goes");
}

@("search: a continuation from where the search has got picks up its job; a count only the same call")
unittest
{
    import core.time : msecs;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(30.msecs);
    scope (exit)
        f.close();
    const id = f.openText(100);
    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release();
    const call = `{"log": ` ~ id ~ `, "regex": "line", "limit": 5`;
    f.call(call ~ `}`);
    auto going = searchGoingOn(f, call ~ `}`);
    synchronized (going._lock) // as if it had scanned [#0, #30) and found #10 and #20
    {
        going._scan.take(10);
        going._scan.take(20);
        going._scan.scannedTo(30);
    }
    const first = f.call(call ~ `}`);
    assert(first.text.canFind(": 2 matches in records [#0, #30) so far, of [#0, #100); still searching"), first.text);
    assert(first.text.canFind("\nMore: from=30 (the search goes on"), first.text);
    const next = f.call(call ~ `, "from": 30}`);
    assert(next.text == "Log " ~ id ~ ": 0 matches so far: records [#30, #100) are being searched\n"
        ~ "More: from=30 (the search goes on: that call picks it up)", next.text);
    assert(f.jobs.length == 1 && searchGoingOn(f, call ~ `}`) is going, "the same job");
    f.call(call ~ `, "from": 50}`);
    assert(f.jobs.length == 1 && searchGoingOn(f, call ~ `, "from": 50}`) !is going, "past it: a new job replaced it");

    const count = `{"log": ` ~ id ~ `, "regex": "line", "mode": "count"`;
    const counting = f.call(count ~ `}`);
    assert(counting.text.canFind("\nStill counting: call again with the same arguments"), counting.text);
    assert(f.jobs.length == 2);
    f.call(count ~ `, "from": 10}`);
    assert(f.jobs.length == 3, "a count from elsewhere is another count");
    f.jobs.end(); // before the turn is let go: the jobs leave the queue unscanned
}

@("search: a search says how many records it looked at past what it searched in order")
unittest
{
    import core.time : msecs;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(30.msecs);
    scope (exit)
        f.close();
    const id = f.openText(100);
    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release();
    const call = `{"log": ` ~ id ~ `, "regex": "line", "limit": 5`;
    f.call(call ~ `}`);
    auto going = searchGoingOn(f, call ~ `}`);
    going._looked.add(60); // later blocks scanned while the first one is not
    const first = f.call(call ~ `}`);
    assert(first.text.canFind(": 0 matches so far: records [#0, #100) are being searched, 60 of 100 looked at\n"),
        first.text);
    assert(first.structured["next"].integer == 0 && first.structured["looked_at"].integer == 60,
        "on from what was searched in order: nothing is skipped");
    assert(going.progress == [60, 100], "the progress of the job moves");

    synchronized (going._lock) // the first block too now
    {
        going._scan.take(10);
        going._scan.scannedTo(30);
    }
    const more = f.call(call ~ `}`);
    assert(more.text.canFind(": 1 match in records [#0, #30) so far, of [#0, #100); still searching, 60 of 100 looked at"),
        more.text);
    going._looked.add(30);
    synchronized (going._lock)
        going._scan.scannedTo(90);
    const even = f.call(call ~ `}`);
    assert(!even.text.canFind("looked at") && even.structured["looked_at"].integer == 90,
        "nothing past what was searched in order: not said");
    f.jobs.end(); // before the turn is let go: the jobs leave the queue unscanned
}

@("search: a log closed in the middle of a search can't be read any more")
unittest
{
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make(5.seconds);
    scope (exit)
        f.close();
    const id = f.openText(100);
    auto turn = new TurnHeld(f.scans);
    string error;
    auto call = new Thread({ error = errorOf(() { f.call(`{"log": ` ~ id ~ `, "regex": "line"}`); }); });
    call.start();
    while (f.jobs.length == 0)
        Thread.sleep(1.msecs);
    f.store.closeAll(); // the window closed it: the lease of the search is closing
    turn.release();
    call.join();
    assert(error.canFind("can't be read any more"), error);
}

@("search: once the scans of agents finish, a search is refused")
unittest
{
    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(10);
    f.scans.finish();
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "regex": "line"}`); }) == "the server is stopping: no scan runs any more");
}

@("search: the data says in notes what was searched and the call that goes on")
unittest
{
    import mcp.tool_testing : notesOf;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    assert(notesOf(f.call(`{"log": ` ~ id ~ `, "regex": "line 1[0-9] ", "limit": 3}`)) == ["Log " ~ id
        ~ ": 3 matches (the limit) in records [#0, #13)", "More: from=13"]);
    assert(notesOf(f.call(`{"log": ` ~ id ~ `, "regex": "line 1", "mode": "ids", "to": 13}`)) == ["Log " ~ id
        ~ ": 4 matches in 2 ranges in records [#0, #13) (all of them)"]);
    assert(notesOf(f.call(`{"log": ` ~ id ~ `, "regex": "line", "from": 500}`)) == ["Log " ~ id
        ~ ": no records from #500: the log has 100 records"]);
}

@("search: of a stream whose head went, the records left are searched and the others said gone")
unittest
{
    import mcp.tool_testing : ToolFixture, notesOf;
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    auto f = ToolFixture.make("search_trimmed");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    assert(f.trimStream(id, 5) == 5);
    ToolResult ask(string more) => search(f.logs, f.jobs, UTC(), 20.seconds, 10_000,
        parseJSON(`{"log": ` ~ id ~ `, "regex": "line", "mode": "ids"` ~ more ~ `}`), CallContext.init);
    enum gone = "Records before #5 are gone: the stream keeps only its latest ones";

    auto r = ask("");
    assert(r.structured["ids"].str == "[5, 20)" && r.structured["from"].integer == 5, r.text);
    assert(notesOf(r).canFind(gone) && r.structured["goneBefore"].integer == 5);
    assert(ask(`, "reverse": true`).structured["ids"].str == "[5, 20)");
    assert(!notesOf(ask(`, "from": 5`)).canFind(gone));
    r = ask(`, "from": 1, "to": 4`);
    assert(r.structured["matches"].integer == 0 && r.structured["complete"].boolean && notesOf(r).canFind(gone), r.text);
    assert(ask(`, "from": 3, "to": 7`).structured["ids"].str == "[5, 7)");
    r = ask(`, "from": 30`);
    assert(r.text.canFind("no records from #30 yet: the stream has 20 records so far"), r.text);
}

@("search: a call from a record gone picks up the search from the first one left")
unittest
{
    import core.time : msecs;
    import mcp.tool_testing : ToolFixture, TurnHeld;
    import std.json : parseJSON;

    auto f = ToolFixture.make("search_trimmed_again");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    assert(f.trimStream(id, 5) == 5);
    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release();
    ToolResult ask(string more) => search(f.logs, f.jobs, UTC(), 1.msecs, 10_000,
        parseJSON(`{"log": ` ~ id ~ `, "regex": "line"` ~ more ~ `}`), CallContext.init);

    assert(ask("").structured["searching"].boolean);
    auto work = f.jobs.onlyWork;
    ask(`, "from": 0`);
    ask(`, "from": 3`);
    assert(f.jobs.onlyWork is work, "not begun anew");
}

@("search: a repeat of one cut by its limit, on a stream that got more records: backward from the latest of them")
unittest
{
    import mcp.tool_testing : ToolFixture;
    import std.json : parseJSON;

    auto f = ToolFixture.make("search_latest");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    ToolResult ask(string more) => search(f.logs, f.jobs, UTC(), 20.seconds, 10_000,
        parseJSON(`{"log": ` ~ id ~ `, "regex": "line", "limit": 1, "reverse": true` ~ more ~ `}`), CallContext.init);
    long found(string more) => ask(more).structured["records"].array[0]["record"].integer;

    assert(found("") == 19);
    auto work = f.jobs.onlyWork;
    assert(found("") == 19 && f.jobs.onlyWork is work, "nothing came: the same search");
    f.growStream(id, 20, 25);
    assert(found(`, "to": 20`) == 19 && f.jobs.onlyWork is work, "asked up to where it looked: the same search");
    assert(found("") == 24);
    assert(found(`, "to": 11`) == 10);
}

@("search: backward from a record, still searching, then from the end: not picked up from the search of the first")
unittest
{
    import core.time : msecs;
    import mcp.tool_testing : ToolFixture, TurnHeld;
    import std.json : parseJSON;

    auto f = ToolFixture.make("search_to_end_going");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    auto turn = new TurnHeld(f.scans);
    scope (exit)
        turn.release();
    ToolResult ask(string more) => search(f.logs, f.jobs, UTC(), 1.msecs, 10_000,
        parseJSON(`{"log": ` ~ id ~ `, "regex": "line", "reverse": true` ~ more ~ `}`), CallContext.init);

    assert(ask(`, "to": 11`).structured["searching"].boolean);
    auto first = f.jobs.onlyWork;
    ask("");
    auto second = f.jobs.onlyWork;
    assert(second !is first, "records #11 to #19 are asked too");
    f.growStream(id, 20, 25);
    ask("");
    assert(f.jobs.onlyWork is second, "from the end of a stream that goes on: picked up");
}

@("search: backward from a record, then from the end: not answered from the search of the first")
unittest
{
    import mcp.tool_testing : ToolFixture;
    import std.json : parseJSON;

    auto f = ToolFixture.make("search_to_end");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    long found(string more) => search(f.logs, f.jobs, UTC(), 20.seconds, 10_000,
        parseJSON(`{"log": ` ~ id ~ `, "regex": "line", "limit": 1, "reverse": true` ~ more ~ `}`), CallContext.init)
        .structured["records"].array[0]["record"].integer;

    assert(found(`, "to": 11`) == 10);
    assert(found("") == 19);
}

@("search: the last page of a search of a stream has the records that came since")
unittest
{
    import mcp.tool_testing : ToolFixture;
    import std.json : parseJSON;

    auto f = ToolFixture.make("search_last_page");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    ToolResult ask(string more, size_t budget) => search(f.logs, f.jobs, UTC(), 20.seconds, budget,
        parseJSON(`{"log": ` ~ id ~ `, "regex": "line"` ~ more ~ `}`), CallContext.init);

    const next = ask("", 100).structured["next"].integer; // every match found, the answer cut by its size
    assert(next < 20);
    f.growStream(id, 20, 25);
    import std.conv : to;

    const last = ask(`, "from": ` ~ next.to!string, 10_000).structured;
    assert(last["complete"].boolean && last["to"].integer == 25 && last["records"].array[$ - 1]["record"].integer == 24);
}

@("search: of a stream with no record left, nothing to search, and said")
unittest
{
    import mcp.tool_testing : ToolFixture;
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    auto f = ToolFixture.make("search_none");
    scope (exit)
        f.close();
    const id = f.openStreamOfNone();
    const r = search(f.logs, f.jobs, UTC(), 20.seconds, 10_000, parseJSON(`{"log": ` ~ id ~ `, "regex": "x"}`),
        CallContext.init);
    assert(r.structured["matches"].integer == 0 && r.text.canFind("Records before #1 are gone"), r.text);
}

version (unittest)
{
    // Runs `work` until it has merged some of its scan, not all: as when the ring asks for the room
    private void runPart(ToolWork work, scope size_t delegate() merged)
    {
        import utils.test_scan_turns : CountedTurns;

        auto pool = new TaskPool(1);
        scope (exit)
            pool.finish(true);
        work.run(new CountedTurns(pool, Duration.zero), () => merged() > 0);
    }
}

@("search: a stream that needs the room of its records: what was found is answered, with where to go on")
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
    const query = SearchQuery.parse(parseJSON(`{"log": ` ~ id ~ `, "regex": "line", "mode": "ids"}`));
    auto search = new PreparedSearch(f.logs, query);
    scope (exit)
        search.close();
    runPart(search, () { synchronized (search._lock) return search._scan.scanned; });
    const scanned = search._scan.scanned;
    assert(scanned > 0 && scanned < lines && !search.finished);
    bool cut;
    assert(search.answer(query, 10_000, UTC(), cut).structured["searching"].boolean, "not asked: it goes on");

    f.askStreamRoom(id, 5);
    assert(search.yields);
    const result = search.answer(query, 10_000, UTC(), cut);
    const data = result.structured;
    assert("searching" !in data && !data["complete"].boolean && data["stopped"].boolean);
    assert(data["next"].integer == scanned && data["to"].integer == scanned && data["matches"].integer == scanned);
    assert(result.text.canFind("\nMore: from=" ~ scanned.to!string) && !result.text.canFind("goes on")
        && !result.text.canFind("still searching"), result.text);
    assert(result.text.canFind("stopped: the stream needed the room"), result.text);
}

@("search: a stream that needs the room of its records before any was searched: call again")
unittest
{
    import std.json : parseJSON;
    import mcp.tool_testing : TurnHeld;
    import std.algorithm.searching : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openStream(20);
    const arguments = `{"log": ` ~ id ~ `, "regex": "line", "mode": "count"}`;
    {
        auto turn = new TurnHeld(f.scans);
        scope (exit)
            turn.release();
        search(f.logs, f.jobs, UTC(), 0.seconds, 10_000, parseJSON(arguments), CallContext.init); // waits for its turn
        auto held = new PreparedSearch(f.logs, SearchQuery.parse(parseJSON(arguments)));
        scope (exit)
            held.close();
        f.askStreamRoom(id, 5);
        bool cut;
        assert(errorOf(() { held.answer(SearchQuery.parse(parseJSON(arguments)), 10_000, UTC(), cut); })
            .canFind("Call again"));
    }
    assert(f.trimStream(id, 5) == 5, "the job waiting for its turn let the log go");
    const again = f.call(arguments);
    assert(again.structured["matches"].integer == 15 && again.structured["goneBefore"].integer == 5, again.text);
}
