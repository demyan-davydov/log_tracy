//! The tool read_records: records of a log by their numbers, one line each (mcp/record_text).
//! A piece of the log (start, limit), the records around one (around, before, after) or
//! those named (records: `[1200, 1211), 1300`, intervals [from, to) as search gives them). It reads what is loaded;
//! of the rest it says how far the load has got, or that the log ends there. Of a stream whose
//! head went it reads the records left, a piece from the first of them.
module mcp.read_records;

import mcp.logs : LogInfo, SessionLogs;
import mcp.record_text : answerBudget;
import mcp.session : notedResult, Tool, ToolResult;
import std.datetime.timezone : TimeZone;
import std.json : JSONValue;

//! @returns the tool read_records over the logs of `logs`, times written in `zone`
Tool readRecordsTool(SessionLogs logs, immutable TimeZone zone)
{
    import mcp.session : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    Tool tool = {
        name: "read_records", title: "Read records of a log",
        description: "Read records of a log by their numbers, one line each: `#number | value | value`, the "
            ~ "values in the order of the columns (get_columns describes them). Give one of: start (a piece "
            ~ "of the log from this record, up to limit records), around (the records before and after one), "
            ~ "records (numbers and intervals [from, to), to excluded: `[1200, 1211), 1300`, as search gives them). Long texts are cut at "
            ~ "max_chars; read one record with a larger max_chars to see all of it. Record numbers are the "
            ~ "same whatever is filtered in the window.",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer", "description": "Id of the log"},
            "start": {"type": "integer", "minimum": 0, "description": "First record to read"},
            "around": {"type": "integer", "minimum": 0, "description": "Record to read the neighbours of"},
            "before": {"type": "integer", "minimum": 0, "maximum": 100, "default": 10,
                "description": "With around: records before it"},
            "after": {"type": "integer", "minimum": 0, "maximum": 100, "default": 10,
                "description": "With around: records after it"},
            "records": {"type": "string", "description": "Records and intervals [from, to), to excluded: [1200, 1211), 1300"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 500, "default": 50,
                "description": "The most records to read"},
            "columns": {"type": "array", "items": {"type": "string"},
                "description": "Ids of the columns to show, in this order; all when omitted"},
            "max_chars": {"type": "integer", "minimum": 1, "maximum": 20000, "default": 300,
                "description": "The most characters of a text value; the rest is cut"}},
            "required": ["log"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "log": {"type": "integer"}, "total": {"type": "integer"}, "loaded": {"type": "boolean"},
            "columns": {"type": "array", "items": {"type": "string"}},
            "records": {"type": "array", "items": {"type": "object", "properties": {
                "record": {"type": "integer"}, "parts": {"type": "integer"},
                "values": {"type": "object", "additionalProperties": {"type": "string"}}},
                "required": ["record", "values"]}},
            "next": {"type": "integer"}, "rest": {"type": "integer"}, "goneBefore": {"type": "integer"},
            "renumbered": {"type": "boolean"},
            "notes": {"type": "array", "items": {"type": "string"}}}, "required": ["log", "total", "loaded", "columns", "records"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => readRecords(logs, zone, arguments, answerBudget),
    };
    return tool;
}

//! @returns what to say of the records from `first` on that weren't read, the log having
//!   `available` records now: they aren't loaded yet, they didn't come yet (a stream going
//!   on), or the log ends before them
string missingText(size_t first, size_t available, in LogInfo info)
{
    import mcp.logs : goesOn, loadStatus;
    import std.format : format;

    if (!info.state.loaded)
        return format!"Records from #%s are not loaded yet: %s; call again later"(first, loadStatus(info));
    if (goesOn(info))
        return format!"The stream has %,d records so far, more may come: call again later"(available);
    return format!"End of the log: it has %,d records"(available);
}

// The answer of read_records; its lines stop once they take `budget` characters
package ToolResult readRecords(SessionLogs logs, immutable TimeZone zone, const JSONValue arguments, size_t budget)
{
    import log_core.log_message : LogMessage;
    import mcp.arguments : Arguments;
    import mcp.logs : loadStatus, markGone, unreadableError;
    import mcp.record_text : RecordLine, chosenColumns, recordText;
    import mcp.session : ToolError;
    import std.algorithm.comparison : min;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.format : format;
    import utils.interval_set : IntervalSet, IntervalTextException;

    auto args = Arguments(arguments, ["log", "start", "around", "before", "after", "records", "limit", "columns",
        "max_chars"]);
    const id = cast(uint) args.integer("log", 1, uint.max);
    const limit = cast(size_t) args.capped("limit", 50, 1, 500);
    const maxChars = cast(size_t) args.capped("max_chars", 300, 1, 20_000);
    if (args.has("start") + args.has("around") + args.has("records") > 1)
        throw new ToolError("give one of start, around, records");

    // The records asked for, at most `limit` of them
    enum aroundMost = 100;
    IntervalSet asked;
    size_t askedCount;
    bool cappedAround; // before or after asked more than the most
    if (args.has("records"))
    {
        try
            asked = IntervalSet.parse(args.text("records"));
        catch (IntervalTextException e)
            throw new ToolError(`argument "records": ` ~ e.msg);
        askedCount = asked.count;
    }
    else if (args.has("around"))
    {
        const center = cast(size_t) args.integer("around", 0, long.max);
        const before = cast(size_t) args.capped("before", 10, 0, aroundMost);
        const after = cast(size_t) args.capped("after", 10, 0, aroundMost);
        asked.add(center - min(center, before), center + after);
        cappedAround = args.integer("before", 0, 0, long.max) > aroundMost
            || args.integer("after", 0, 0, long.max) > aroundMost;
        askedCount = asked.count;
    }
    else
    {
        const start = cast(size_t) args.integer("start", 0, 0, long.max);
        asked.add(start, start + limit - 1);
        askedCount = limit;
    }

    LogInfo info;
    auto lease = logs.lease(id, info);
    scope (exit)
        destroy(lease);
    const columns = chosenColumns(info.columns, args.strings("columns"), id);
    const records = lease.records;
    const available = records.length;

    // The records of a stream that are gone: those left are read, a piece from start from the first of them
    const left = records.first;
    const fromStart = !args.has("records") && !args.has("around");
    const goneAsked = !asked.empty && asked.byInterval.front.first < left;
    if (goneAsked)
    {
        asked = asked.from(left);
        if (fromStart)
            asked.add(left, left + limit - 1);
        askedCount = asked.count;
    }

    auto line = RecordLine(columns, maxChars, zone);
    LogMessage!wchar msg;
    string[] lines;
    JSONValue[] items;
    IntervalSet read;
    size_t firstMissing = size_t.max; // the first record asked that the log doesn't have now
    size_t next = size_t.max; // where a piece of the log goes on
    size_t used; // characters of the lines so far
    bool full; // the lines reached the budget
    outer: foreach (interval; asked.byInterval)
        for (size_t record = interval.first;; record++)
        {
            if (record >= available)
            {
                firstMissing = record;
                break outer;
            }
            if (read.count == limit || used >= budget)
            {
                next = record;
                full = used >= budget;
                break outer;
            }
            // Not for its room (Records.yields): an answer of some records is over at once
            if (records.lost || records.closing)
                throw unreadableError(id);
            JSONValue item;
            const text = recordText(line, records, record, msg, item);
            used += text.length + 1;
            lines ~= text;
            items ~= item;
            read.add(record);
            if (record == interval.last)
                break;
        }

    string head, rows, text; // text: the lines after the rows
    if (read.empty)
        head = goneAsked && asked.empty ? format!"Log %s, none of the records asked is left"(id)
            : format!"Log %s, no records from #%s"(id, asked.empty ? 0 : asked.byInterval.front.first);
    else
    {
        head = format!"Log %s, records %s of %,d"(id, read.toString, available);
        if (!info.state.loaded)
            head ~= " (" ~ loadStatus(info) ~ ")";
        rows = format!"\n# | %-(%s | %)"(columns.map!(c => c.id));
        foreach (l; lines)
            rows ~= "\n" ~ l;
    }
    // A piece of the log from start goes on after it; records asked beyond the limit are said
    if (firstMissing != size_t.max)
        text ~= "\n" ~ missingText(firstMissing, available, info);
    else if (fromStart && next != size_t.max)
        text ~= format!"\nMore: start=%s"(next) ~ (full ? " (the answer reached its size limit)" : "");
    else if (fromStart && read.count == limit)
    {
        // The piece read all it asked for: the log goes on after it, is still loading, or ends
        const after = read.byInterval.back.last + 1;
        if (after < available)
            text ~= format!"\nMore: start=%s"(next = after);
        else
            text ~= "\n" ~ missingText(after, available, info);
    }
    if (!fromStart && next != size_t.max)
        text ~= format!"\nShown %s of %s records asked; the rest from #%s"(read.count, askedCount, next);
    if (cappedAround)
        text ~= format!"\nbefore and after are at most %s: read further with start"(aroundMost);

    JSONValue data = ["log": cast(long) id, "total": cast(long) available];
    data["loaded"] = info.state.loaded;
    data["columns"] = columns.map!(c => JSONValue(c.id)).array;
    data["records"] = items;
    if (fromStart && next != size_t.max)
        data["next"] = cast(long) next;
    if (!fromStart && next != size_t.max)
        data["rest"] = cast(long) next;
    auto result = notedResult(head, rows, text, data);
    if (goneAsked)
        markGone(result, left);
    logs.markSaid(result, info);
    return result;
}

version (unittest)
{
    import mcp.session : CallContext;
    import std.datetime.timezone : UTC;

    private struct Fixture
    {
        import domain.document_store : DocumentStore;

        DocumentStore store;
        SessionLogs logs;
        Tool tool;
        string folder;

        static Fixture make()
        {
            import domain.document : Document;
            import domain.log_document : LogDocument;
            import log_core.log_format : FormatChoice;
            import mcp.store_thread : DirectStoreThread;
            import std.conv : to;
            import std.file : mkdirRecurse, tempDir;
            import std.path : buildPath;
            import std.process : thisProcessID;

            Fixture f;
            f.store = new DocumentStore;
            f.logs = new SessionLogs(f.store, new DirectStoreThread,
                (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice));
            f.tool = readRecordsTool(f.logs, UTC());
            f.folder = buildPath(tempDir, "mcp_read_records_test_" ~ thisProcessID.to!string);
            mkdirRecurse(f.folder);
            return f;
        }

        void close()
        {
            import std.file : rmdirRecurse;

            store.closeAll();
            rmdirRecurse(folder);
        }

        // Opens a log of these bytes and waits until it is loaded; its id
        uint open(string name, const(ubyte)[] bytes)
        {
            import core.thread : Thread;
            import core.time : MonoTime, msecs;
            import std.file : write;
            import std.path : buildPath;

            const path = buildPath(folder, name);
            write(path, bytes);
            const id = logs.open(path).id.toInt;
            const deadline = MonoTime.currTime + 3000.msecs;
            while (!logs.info(id).state.loaded && MonoTime.currTime < deadline)
            {
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
            return id;
        }

        // A text log of `lines` lines: "line <i> of the test log"
        uint openText(size_t lines)
        {
            import std.conv : to;

            string text;
            foreach (i; 0 .. lines)
                text ~= "line " ~ i.to!string ~ " of the test log\n";
            return open("text.log", cast(const(ubyte)[]) text);
        }

        // Opens a text log of `lines` lines and waits until they are indexed, but not for the
        // end of its load (an event the store isn't pumped for): a log still loading
        uint openLoading(size_t lines)
        {
            import core.thread : Thread;
            import core.time : MonoTime, msecs;
            import std.conv : to;
            import std.file : write;
            import std.path : buildPath;

            string text;
            foreach (i; 0 .. lines)
                text ~= "line " ~ i.to!string ~ " of the test log\n";
            const path = buildPath(folder, "loading.log");
            write(path, text);
            const id = logs.open(path).id.toInt;
            const deadline = MonoTime.currTime + 3000.msecs;
            while (logs.info(id).state.records < lines && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            assert(!logs.info(id).state.loaded);
            return id;
        }

        ToolResult call(string arguments)
        {
            import std.json : parseJSON;

            return tool.run(parseJSON(arguments), CallContext.init);
        }
    }

    private string errorOf(scope void delegate() call)
    {
        import mcp.session : ToolError;
        import std.exception : collectException;

        auto e = collectException!ToolError(call());
        return e is null ? null : e.msg;
    }
}

@("read_records: a piece of the log from start, one line a record, where to go on")
unittest
{
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100);
    const result = f.call(`{"log": ` ~ id.to!string ~ `, "start": 10, "limit": 3}`);
    assert(!result.isError);
    assert(result.text == "Log " ~ id.to!string ~ ", records [10, 13) of 100\n"
        ~ "# | payload\n"
        ~ "#10 | line 10 of the test log\n"
        ~ "#11 | line 11 of the test log\n"
        ~ "#12 | line 12 of the test log\n"
        ~ "More: start=13", result.text);
    auto data = result.structured;
    assert(data["log"].integer == id && data["total"].integer == 100 && data["loaded"].boolean);
    assert(data["columns"].array.length == 1 && data["next"].integer == 13);
    assert(data["records"].array.length == 3);
    assert(data["records"][0]["record"].integer == 10);
    assert(data["records"][0]["values"]["payload"].str == "line 10 of the test log");
}

@("read_records: around a record, and the records named")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100).to!string;
    const around = f.call(`{"log": ` ~ id ~ `, "around": 50, "before": 2, "after": 1}`);
    assert(around.text.canFind(", records [48, 52) of 100\n") && around.text.canFind("\n#48 | ")
        && around.text.canFind("\n#51 | ") && !around.text.canFind("#52"));
    const edge = f.call(`{"log": ` ~ id ~ `, "around": 1, "before": 5, "after": 0}`);
    assert(edge.text.canFind(", records [0, 2) of 100\n"));

    const named = f.call(`{"log": ` ~ id ~ `, "records": "[#7, 9), 3"}`);
    assert(named.text.canFind(", records 3, [7, 9) of 100\n#") && named.structured["records"].array.length == 3);
    assert(!named.text.canFind("More:"));
    const cut = f.call(`{"log": ` ~ id ~ `, "records": "[0, 100)", "limit": 2}`);
    assert(cut.text.canFind(", records [0, 2) of 100\n") && cut.text.canFind("\nShown 2 of 100 records asked; the rest from #2"));
    assert(cut.structured["rest"].integer == 2 && "next" !in cut.structured.object);
}

@("read_records: past the end of a loaded log")
unittest
{
    import std.algorithm.searching : canFind, endsWith;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100).to!string;
    const tail = f.call(`{"log": ` ~ id ~ `, "start": 98, "limit": 5}`);
    assert(tail.text.canFind(", records [98, 100) of 100\n") && tail.text.endsWith("\nEnd of the log: it has 100 records"));
    assert("next" !in tail.structured.object);
    const past = f.call(`{"log": ` ~ id ~ `, "start": 500}`);
    assert(past.text == "Log " ~ id ~ ", no records from #500\nEnd of the log: it has 100 records", past.text);
}

@("read_records: the columns chosen, a long text cut")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(10).to!string;
    const cut = f.call(`{"log": ` ~ id ~ `, "start": 2, "limit": 1, "max_chars": 6, "columns": ["payload"]}`);
    assert(cut.text.canFind("\n#2 | line 2… (16 chars more)\n"), cut.text);
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "columns": ["ecu"]}`); }) == `no column "ecu" in log ` ~ id ~ "; its columns: payload");
}

@("read_records: one way of naming records at a time, numbers in range")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(10).to!string;
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "start": 1, "around": 5}`); }).canFind("one of start, around, records"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "records": "[5, 4)"}`); }).canFind("reversed"));
    assert(errorOf(() { f.call(`{"log": ` ~ id ~ `, "limit": 0}`); }).canFind("1 or more"));
    assert(errorOf(() { f.call(`{"log": 999}`); }).canFind("no log with id 999"));
}

@("read_records: a record joined of numbered parts is marked")
unittest
{
    import formats.dlt.testing_utils : BuildV1, argument, bytesOf;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    ubyte[] record(string text, ubyte counter)
    {
        BuildV1 r;
        r.counter = counter;
        r.numberOfArguments = 1;
        r.payload = argument(0x200, bytesOf(cast(ushort) text.length) ~ cast(const(ubyte)[]) text);
        return r.bytes();
    }

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.open("parts.dlt", record("one", 1) ~ record("1/2: he", 2) ~ record("2/2: llo", 3) ~ record("two", 4));
    const result = f.call(`{"log": ` ~ id.to!string ~ `, "columns": ["payload"]}`);
    assert(result.text.canFind("\n#1 | hello [joined 2 parts]\n"), result.text);
    assert(result.structured["records"][1]["parts"].integer == 2);
    assert("parts" !in result.structured["records"][0].object);
}

@("read_records: an answer stops at its size budget and says where to go on")
unittest
{
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100).to!string;
    // A line is about 30 characters: a budget of 100 takes about three
    const piece = readRecords(f.logs, UTC(), parseJSON(`{"log": ` ~ id ~ `, "start": 0, "limit": 50}`), 100);
    assert(piece.structured["records"].array.length < 10, piece.text);
    const shown = piece.structured["records"].array.length;
    assert(piece.text.canFind("\nMore: start=" ~ shown.to!string ~ " (the answer reached its size limit)"), piece.text);
    assert(piece.structured["next"].integer == shown);

    const named = readRecords(f.logs, UTC(), parseJSON(`{"log": ` ~ id ~ `, "records": "[0, 50)"}`), 100);
    assert(named.text.canFind("records asked; the rest from #"), named.text);
}

@("read_records: asked more than the most, it gives the most")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(1000).to!string;
    const many = f.call(`{"log": ` ~ id ~ `, "start": 0, "limit": 5000, "max_chars": 100000, "columns": ["payload"]}`);
    assert(many.structured["records"].array.length == 500 && many.text.canFind("\nMore: start=500"), many.text);
    const around = f.call(`{"log": ` ~ id ~ `, "around": 500, "before": 1000, "after": 1000, "limit": 500}`);
    assert(around.text.canFind(", records [400, 601) of 1,000\n"), around.text);
    assert(around.text.canFind("\nbefore and after are at most 100: read further with start"), around.text);
}

@("read_records: a piece that ends at the last record loaded says the rest is loading")
unittest
{
    import std.algorithm.searching : canFind, endsWith;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openLoading(10).to!string;
    const piece = f.call(`{"log": ` ~ id ~ `, "start": 5, "limit": 5}`);
    assert(piece.text.canFind("\nRecords from #10 are not loaded yet: loading ") && piece.text.endsWith("; call again later"),
        piece.text);
    assert("next" !in piece.structured.object && !piece.structured["loaded"].boolean);
}

@("read_records: after its log was read anew, the answer warns of the numbers once")
unittest
{
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(10);
    destroy(f.store.replace(f.logs.info(id).id, new LogDocument(f.store.sourcePath(f.logs.info(id).id), FormatChoice.init)));
    const warned = f.call(`{"log": ` ~ id.to!string ~ `, "start": 0, "limit": 1}`);
    assert(warned.text.canFind("read anew") && warned.structured["renumbered"].boolean, warned.text);
    const next = f.call(`{"log": ` ~ id.to!string ~ `, "start": 0, "limit": 1}`);
    assert(!next.text.canFind("read anew") && "renumbered" !in next.structured.object);
}

@("missingText: records not loaded yet, or past the end")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;

    LogInfo info;
    info.state = DocumentState(loadedBytes: 43, totalBytes: 100, records: 5000);
    info.elapsed = 43.seconds;
    assert(missingText(5000, 5000, info) == "Records from #5000 are not loaded yet: loading 43%, about 57 s left; call again later");
    info.state.loaded = true;
    assert(missingText(5000, 5000, info) == "End of the log: it has 5,000 records");
}

@("read_records: the data says in notes what the text says besides the records")
unittest
{
    import mcp.tool_testing : notesOf;
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.close();
    const id = f.openText(100).to!string;
    assert(notesOf(f.call(`{"log": ` ~ id ~ `, "start": 10, "limit": 3}`)) == ["Log " ~ id ~ ", records [10, 13) of 100",
        "More: start=13"]);
    assert(notesOf(f.call(`{"log": ` ~ id ~ `, "start": 98}`)) == ["Log " ~ id ~ ", records [98, 100) of 100",
        "End of the log: it has 100 records"]);
}

@("read_records: of a stream whose head went, the records left are read and the others said gone")
unittest
{
    import mcp.tool_testing : ToolFixture, notesOf;
    import std.algorithm.iteration : map;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.json : parseJSON;

    auto f = ToolFixture.make("read_trimmed");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    assert(f.trimStream(id, 5) == 5);
    ToolResult read(string more) => readRecords(f.logs, UTC(), parseJSON(`{"log": ` ~ id ~ more ~ `}`), answerBudget);
    long[] numbers(in ToolResult r) => r.structured["records"].array.map!(x => x["record"].integer).array;
    enum gone = "Records before #5 are gone: the stream keeps only its latest ones";

    auto r = read(`, "limit": 3`);
    assert(numbers(r) == [5, 6, 7] && r.text.canFind("line 5 of the test log"), "a piece from the first left");
    assert(notesOf(r).canFind(gone) && notesOf(r).canFind("More: start=8") && r.structured["goneBefore"].integer == 5);
    r = read(`, "start": 8, "limit": 3`);
    assert(numbers(r) == [8, 9, 10] && !notesOf(r).canFind(gone), "nothing asked is gone");
    r = read(`, "around": 4, "before": 2, "after": 2`);
    assert(numbers(r) == [5, 6] && notesOf(r).canFind(gone));
    r = read(`, "records": "[0, 3), [4, 7), 9"`);
    assert(numbers(r) == [5, 6, 9] && notesOf(r).canFind(gone));
    r = read(`, "records": "[0, 7), 9", "limit": 2`);
    assert(notesOf(r).canFind("Shown 2 of 3 records asked; the rest from #9"), "of those left");
    r = read(`, "records": "[1, 4)"`);
    assert(numbers(r) == [] && notesOf(r).canFind(gone));
    r = read(`, "start": 18`);
    assert(numbers(r) == [18, 19] && r.text.canFind("The stream has 20 records so far"), r.text);
    assert(!r.text.canFind("End of the log"));
}

@("read_records: the room of what it reads asked for by the ring: it reads on")
unittest
{
    import mcp.tool_testing : ToolFixture;
    import std.conv : to;
    import std.json : parseJSON;

    auto f = ToolFixture.make("read_asked");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    auto held = f.logs.lease(id.to!uint);
    f.askStreamRoom(id, 20); // of every record: a lease taken now has the last one, asked at once
    assert(f.logs.lease(id.to!uint).records.yields);
    const r = readRecords(f.logs, UTC(), parseJSON(`{"log": ` ~ id ~ `}`), answerBudget);
    assert(r.structured["records"].array.length == 1 && r.structured["records"][0]["record"].integer == 19, r.text);
}

@("read_records: of a stream with no record left, none, and said")
unittest
{
    import mcp.tool_testing : ToolFixture;
    import std.algorithm.searching : canFind;
    import std.json : parseJSON;

    auto f = ToolFixture.make("read_none");
    scope (exit)
        f.close();
    const id = f.openStreamOfNone();
    const r = readRecords(f.logs, UTC(), parseJSON(`{"log": ` ~ id ~ `}`), answerBudget);
    assert(r.structured["records"].array.length == 0 && r.text.canFind("Records before #1 are gone"), r.text);
}
