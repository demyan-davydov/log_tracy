//! Which records a tool reads, the same for every tool that scans a log (search, the
//! counts): the arguments of the selection as the model gives them (RecordQuery: a regex, a
//! filter, a range of record numbers, partial), and the selection made over the log
//! (PreparedRange: the lease of its records, the filter compiled by mcp/query, the range
//! within the records loaded, of a stream whose head went those left, or why there is nothing
//! to scan: the log loading, a range past its end, its records gone).
module mcp.record_range;

import domain.index.record_store : RecordsLease;
import log_core.rule_filter : RuleFilter;
import mcp.logs : goesOn, LogInfo, SessionLogs;
import mcp.session : ToolResult;
import std.json : JSONValue;

//! The selection of records of a call, its arguments read and checked
struct RecordQuery
{
    //! The names of its arguments
    static immutable string[] names = ["log", "regex", "ignore_case", "column", "filter", "from", "to", "partial"];

    uint log;
    string regex; // empty: none
    bool ignoreCase = true;
    string column; // the column of the regex; empty: the text of the record (ColumnKind.Payload)
    JSONValue filter; // `{include, exclude}` as given; null: none
    size_t from;
    size_t last = size_t.max; // the last record read, the one before `to` given ([from, to)); size_t.max: to the end
    bool partial; // while the log loads, the records loaded only

    //! @returns the selection of the arguments of a call, read by `args` (made with names)
    //! @throws ToolError for a wrong one, saying why
    static RecordQuery read(T)(ref const T args, const JSONValue arguments)
    {
        import mcp.session : ToolError;
        import std.format : format;

        RecordQuery query;
        query.log = cast(uint) args.integer("log", 1, uint.max);
        query.regex = args.text("regex", null);
        query.ignoreCase = args.flag("ignore_case", true);
        query.column = args.text("column", null);
        if (const filter = "filter" in arguments.object)
            query.filter = *filter;
        query.from = cast(size_t) args.integer("from", 0, 0, long.max);
        if (args.has("to"))
        {
            const to = cast(size_t) args.integer("to", 0, long.max);
            if (to <= query.from)
                throw new ToolError(format!"to %s is not after from %s: [from, to), to excluded"(to, query.from));
            query.last = to - 1;
        }
        query.partial = args.flag("partial", false);
        return query;
    }

    //! @returns true if it selects by a condition: a regex or a filter
    bool selects() const pure nothrow @nogc
    {
        return regex.length || !filter.isNull;
    }

    //! @brief Adds what it selects by to `key`, the key of a job: everything but the range,
    //! which each tool keys its own way
    void keyInto(ref JSONValue key) const
    {
        key["regex"] = regex;
        key["column"] = column;
        key["ignoreCase"] = ignoreCase;
        key["filter"] = filter; // std.json writes the members of an object sorted
        key["partial"] = partial;
    }
}

//! @returns what a tool that scans answers while the log is loading and the range asked goes
//!   past what is loaded, without partial: how far it is and how to go on. `what` is what
//!   it does: "search", "count"
string loadingText(in LogInfo info, size_t available, string what)
{
    import mcp.logs : loadStatus;
    import std.format : format;
    import std.uni : asCapitalized;

    return format!("Log %s is %s. %s again once it is loaded, give a range within the %,d records loaded (to), "
        ~ "or pass partial: true to %s them now")(info.id.toInt, loadStatus(info), what.asCapitalized, available, what);
}

//! @returns the records [from, to) as an answer says them: `[#10, #20)`, to excluded
string recordsText(size_t from, size_t to)
{
    import std.format : format;

    return format!"[#%s, #%s)"(from, to);
}

//! @returns intervals of records as the data of an answer: [[from, to], ...], to excluded, as
//!   the answers give them all
JSONValue rangesData(R)(R intervals)
{
    JSONValue[] ranges;
    foreach (i; intervals)
        ranges ~= JSONValue([JSONValue(cast(long) i.first), JSONValue(cast(long) i.last + 1)]);
    return JSONValue(ranges);
}

//! Why a selection has nothing to scan
enum Nothing
{
    no, /// it has a range to scan
    loading, /// the range goes past the records loaded, without partial
    pastEnd, /// the range starts past the records (loaded)
    gone, /// the records of the range went with the head of the stream, or none is left
}

//! @brief A selection made over a log: the lease of its records (close() lets it go), the
//! filter, the range within the records loaded
struct PreparedRange
{
    RecordsLease lease;
    LogInfo info; // the log when the records were leased
    RuleFilter filter; // null: every record
    string regexColumn; // the id of the column of the regex; empty: no regex
    size_t first, last; // the range read, within the records leased; when nothing is no
    bool openEnd; // the range asked went past the records of a log that may get more (it loads, a stream goes on)
    Nothing nothing;

    //! @brief Leases the records of the log of `query` and compiles its filter
    //! @param needsCondition - the tool reads nothing without a regex or a filter (a search)
    //! @throws ToolError for a query wrong for this log; nothing is held then
    void prepare(SessionLogs logs, in RecordQuery query, bool needsCondition)
    {
        import log_core.column_lookup : firstPayloadColumn;
        import mcp.query : compileQuery;
        import mcp.session : ToolError;
        import std.format : format;

        lease = logs.lease(query.log, info);
        scope (failure)
            close();

        if (needsCondition && !query.selects)
            throw new ToolError("give a regex, a filter or both");
        if (query.column.length && query.regex.length == 0)
            throw new ToolError(`"column" is where the regex is looked for: give a regex too, or a filter on the column`);
        // The regex is looked for in the text of the record unless another column is named
        regexColumn = query.column;
        if (regexColumn.length == 0 && query.regex.length)
        {
            const at = firstPayloadColumn(info.columns);
            if (at < 0)
                throw new ToolError(format!"log %s has no column of the text of its records: name the column of the regex"(
                    query.log));
            regexColumn = info.columns[at].id;
        }
        filter = compileQuery(info.columns, query.regex, query.ignoreCase, regexColumn, query.filter);

        const available = lease.records.length;
        const loaded = info.state.loaded;
        if (query.from >= available || query.last >= available)
        {
            if (!loaded && !query.partial)
                return cast(void)(nothing = Nothing.loading);
            if (query.from >= available)
                return cast(void)(nothing = Nothing.pastEnd);
        }
        const left = lease.records.first;
        if (left == available || query.last < left)
            return cast(void)(nothing = Nothing.gone);
        first = query.from < left ? left : query.from;
        last = query.last < available ? query.last : available - 1;
        openEnd = (!loaded || goesOn(info)) && query.last >= available;
    }

    //! @returns true if the range asked went past the records loaded (partial)
    bool cutByLoad() const pure nothrow @nogc
    {
        return openEnd && !info.state.loaded;
    }

    //! @returns true if it may go on (openEnd) and the log has records after it now, `available`
    //!   in all: what read all of it is asked anew for them
    bool behind(size_t available) const pure nothrow @nogc
    {
        return openEnd && last + 1 < available;
    }

    //! @brief Says in `result`, the answer to `query`, that records it asked for are gone
    //! (mcp.logs.markGone), if some are
    void markGone(ref ToolResult result, in RecordQuery query) const
    {
        import mcp.logs : markGone;

        if (query.from < lease.records.first && nothing != Nothing.pastEnd)
            markGone(result, lease.records.first);
    }

    //! @returns why there is nothing to scan, as the answer says it: "Log 3 is loading 40%, ...";
    //!   `what` names what the tool does (search, count)
    string nothingText(in RecordQuery query, string what) const
    {
        import mcp.logs : loadStatus;
        import std.format : format;

        const available = lease.records.length;
        final switch (nothing)
        {
        case Nothing.no:
            return null;
        case Nothing.loading:
            return loadingText(info, available, what);
        case Nothing.gone:
            return format!"Log %s: none of the records asked is left"(query.log);
        case Nothing.pastEnd:
            if (goesOn(info))
                return format!"Log %s: no records from #%s yet: the stream has %,d records so far"(query.log, query.from,
                    available);
            return info.state.loaded ? format!"Log %s: no records from #%s: the log has %,d records"(query.log, query.from,
                available) : format!"Log %s: no records loaded from #%s yet: %s"(query.log, query.from, loadStatus(info));
        }
    }

    //! @returns the line an answer of a range cut by the load ends with; empty if it wasn't.
    //!   `done` says what was done to the records: "searched", "counted"
    string cutByLoadText(string done) const
    {
        import mcp.logs : loadStatus;
        import std.format : format;

        return cutByLoad ? format!"\nOnly the %,d records loaded so far were %s: %s"(last + 1 - lease.records.first, done,
            loadStatus(info))
            : null;
    }

    //! @brief Lets the records go
    void close()
    {
        destroy(lease);
    }
}

@("loadingText: how far the load is and how to go on")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;

    LogInfo info;
    info.id = DocumentId(3);
    info.state = DocumentState(loadedBytes: 43, totalBytes: 100, records: 97_412);
    info.elapsed = 43.seconds;
    assert(loadingText(info, 97_412, "search") == "Log 3 is loading 43%, about 57 s left. Search again once it is "
        ~ "loaded, give a range within the 97,412 records loaded (to), or pass partial: true to search them now");
    assert(loadingText(info, 97_412, "count") == "Log 3 is loading 43%, about 57 s left. Count again once it is "
        ~ "loaded, give a range within the 97,412 records loaded (to), or pass partial: true to count them now");
}
