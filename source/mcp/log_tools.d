//! The tools over the logs of a session that open, list, describe and close them: open_log,
//! list_logs, close_log, get_columns (docs/stories/mcp.md, «Инструменты»); list_logs gives the
//! tabs of the user too while the user shares the state of the app («Этап 11»): their filters
//! and search as the filter of search (mcp/query), the records selected. Their texts are for
//! the model, in English; the same answers as data match their output schemas.
module mcp.log_tools;

import mcp.jobs : Jobs;
import mcp.log_zones : LogZones;
import mcp.logs : goesOn, goneText, LogInfo, SessionLogs, TabInfo, loadProgress, secondsLeft, secondsText;
import log_core.log_format : ColumnInfo;
import mcp.session : Tool, ToolResult;
import std.json : JSONValue;
import std.typecons : Nullable;
import utils.interval_set : Interval;

//! @returns the tools over the logs of `logs`; closing a log cancels its jobs of `jobs`, then
//!   tells `closed`
//! @param home - the home folder of the user, for paths starting with ~
//! @param closed - told of a log closed: what the session keeps of it goes; null: nobody
//! @param zones - given to the files of logs, told with each log; null: none
Tool[] logTools(SessionLogs logs, Jobs jobs, string home, void delegate(uint log) closed = null,
    LogZones zones = null)
{
    import mcp.arguments : Arguments;
    import mcp.session : CallContext, ToolAnnotations, ToolResult;
    import std.json : parseJSON;

    Tool openLog = {
        name: "open_log", title: "Open a log",
        description: "Open a log file (DLT, logcat, syslog, plain text and other formats) to read and search it. "
            ~ "Returns the id of the log, which the other tools take, and its summary: size, format, how far it "
            ~ "has loaded, its columns. Opening the same path again gives the same log. A large log loads in the "
            ~ "background: the other tools answer what is loaded or how long is left. A log in an archive (zip, tar, "
            ~ "tar.gz) is opened by the path of the archive and its path in it: /logs/bundle.zip/dir/trace.dlt; "
            ~ "a .gz is opened as the log it holds.",
        inputSchema: parseJSON(`{"type": "object", "properties": {"path": {"type": "string",
            "description": "Absolute path of the log file, or of the archive and the log in it; ~/ for the home folder"}}, "required": ["path"]}`),
        outputSchema: logSchema,
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) {
            auto args = Arguments(arguments, ["path"]);
            const info = logs.open(args.path("path", home));
            auto result = ToolResult(summaryText(info), logData(info));
            tellZone(result, info, zones);
            logs.markSaid(result, info);
            return result;
        },
    };
    Tool listLogs = {
        name: "list_logs", title: "List the open logs",
        description: "List the logs open in this session with their ids and summaries: format, how far each "
            ~ "has loaded, its columns. While the user shares the state of the app, also the user's tabs: the id "
            ~ "of each tab is the id of its log for the other tools (the records numbered as the user sees them), "
            ~ "its filters and search as the filter of search (pass them to search as they are), the records the "
            ~ "user selected.",
        inputSchema: parseJSON(`{"type": "object", "properties": {}}`),
        outputSchema: listSchema,
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) {
            import std.array : join;

            import mcp.app_state : askToShare;

            Arguments(arguments, []);
            string[] texts;
            JSONValue[] items;
            foreach (ref info; logs.list)
            {
                auto one = ToolResult(summaryText(info), logData(info));
                tellZone(one, info, zones);
                logs.markSaid(one, info);
                texts ~= one.text;
                items ~= one.structured;
            }
            auto text = texts.length ? texts.join("\n\n") : "No logs are open; open one with open_log";
            JSONValue data = ["logs": items];
            TabInfo[] shared_;
            if (logs.tabs(shared_)) // the user may stop sharing at any moment: asked once
            {
                JSONValue[] tabs;
                string[] tabTexts;
                foreach (ref tab; shared_)
                {
                    tabTexts ~= tabText(tab);
                    tabs ~= tabData(tab);
                }
                text ~= "\n\nTabs of the user (shared by the user):\n" ~ (tabTexts.length ? tabTexts.join("\n\n")
                    : "no tabs are open");
                data["tabs"] = tabs;
            }
            else if (logs.canShare)
                text ~= "\n\nThe user's tabs are not shared with you: if you need what the user has open, "
                    ~ askToShare;
            return ToolResult(text, data);
        },
    };
    Tool closeLog = {
        name: "close_log", title: "Close a log",
        description: "Close a log of this session when done with it: it frees the memory of a large log. "
            ~ "Its id is no longer valid; the logs of the session are closed when it ends anyway.",
        inputSchema: parseJSON(`{"type": "object", "properties": {"log": {"type": "integer",
            "description": "Id of the log"}}, "required": ["log"]}`),
        annotations: ToolAnnotations(false, false, false),
        run: (const JSONValue arguments, CallContext context) {
            import std.conv : to;

            auto args = Arguments(arguments, ["log"]);
            const id = cast(uint) args.integer("log", 1, uint.max);
            logs.close(id);
            jobs.cancelLog(id); // after: never under the lock of the logs (docs/stories/mcp.md, step 4)
            if (closed !is null)
                closed(id);
            return ToolResult("Log " ~ id.to!string ~ " closed");
        },
    };
    Tool getColumns = {
        name: "get_columns", title: "Describe the columns of a log",
        description: "Describe the columns of a log: the id of each (the filters of search name columns by it), "
            ~ "what it holds, its values for a level or an enumeration, and the checks a filter can make on it "
            ~ "(equals, contains, regex, range).",
        inputSchema: parseJSON(`{"type": "object", "properties": {"log": {"type": "integer",
            "description": "Id of the log"}}, "required": ["log"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"log": {"type": "integer"},
            "columns": {"type": "array", "items": {"type": "object", "properties": {
                "id": {"type": "string"}, "title": {"type": "string"}, "kind": {"type": "string"},
                "checks": {"type": "array", "items": {"type": "string"}},
                "time": {"type": "string"}, "unitsPerSecond": {"type": "integer"},
                "values": {"type": "array", "items": {"type": "string"}}},
                "required": ["id", "title", "kind", "checks"]}}}, "required": ["log", "columns"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) {
            auto args = Arguments(arguments, ["log"]);
            const info = logs.info(cast(uint) args.integer("log", 1, uint.max));
            auto result = columnsResult(info);
            logs.markSaid(result, info);
            return result;
        },
    };
    return [openLog, listLogs, closeLog, getColumns];
}

//! @returns the summary of a log as the model reads it: what it is, how far it loaded, its
//!   columns
string summaryText(in LogInfo info)
{
    import std.algorithm.iteration : map;
    import std.format : format;
    import std.path : baseName;
    import utils.ui_text : english;

    auto text = format!"Log %s: %s (%s), %s, format %s (%s)"(info.id.toInt, info.path.baseName, info.path,
        bytesText(info.state.totalBytes), info.format.name, info.format.id);
    if (info.state.sourceLost)
        text ~= "\nLost: the file can't be read any more";
    else if (!info.state.error.empty)
        text ~= "\nFailed: " ~ english(info.state.error);
    else if (goesOn(info))
        text ~= "\nStream: " ~ grouped(info.state.records) ~ " records so far, more may come";
    else if (info.state.loaded)
        text ~= "\nLoaded: " ~ grouped(info.state.records) ~ " records";
    else
    {
        text ~= format!"\nLoading: %s%%, %s records so far, %s elapsed"(cast(int)(loadProgress(info) * 100),
            grouped(info.state.records), secondsText(info.elapsed.total!"msecs" / 1000.0));
        const left = secondsLeft(info);
        if (left >= 0)
            text ~= ", about " ~ secondsText(left) ~ " left";
    }
    if (info.state.firstRecord > 0)
        text ~= "\n" ~ goneText(info.state.firstRecord);
    if (info.columns.length)
        text ~= format!"\nColumns: %-(%s, %) (get_columns describes them)"(info.columns.map!(c => c.id));
    if (info.state.attachments)
        text ~= format!"\nAttachments: %s (list_attachments lists them)"(info.state.attachments);
    return text;
}

// Adds to the summary `result` of the log `info` the zone given to its file, if one was
private void tellZone(ref ToolResult result, const ref LogInfo info, LogZones zones)
{
    import std.format : format;

    const zone = zones is null ? Nullable!int.init : zones.of(info.path);
    if (zone.isNull)
        return;
    const minutes = zone.get, magnitude = minutes < 0 ? -minutes : minutes;
    result.text ~= format!"\nTime zone: UTC%s%02d:%02d, given in this session by a program (setTimeZone)"(minutes < 0 ? '-' : '+',
        magnitude / 60, magnitude % 60);
    result.structured["timeZoneMinutes"] = minutes;
}

// The output schema of a log summary
// The data of list_logs: the logs of the session, the tabs of the user while shared
private JSONValue listSchema()
{
    import std.json : parseJSON;

    auto schema = parseJSON(`{"type": "object", "properties": {"tabs": {"type": "array", "items": {}}},
        "required": ["logs"]}`);
    schema["properties"]["logs"] = JSONValue(["type": JSONValue("array"), "items": logSchema]);
    auto tab = logSchema;
    tab["properties"]["active"] = JSONValue(["type": "boolean"]);
    tab["properties"]["filter"] = JSONValue(["type": "object"]);
    tab["properties"]["markers"] = JSONValue(["type": "array"]);
    tab["properties"]["search"] = JSONValue(["type": "object"]);
    tab["properties"]["selected"] = parseJSON(`{"type": "array", "items": {"type": "array", "items": {"type": "integer"}}}`);
    tab["properties"]["selectedCount"] = JSONValue(["type": "integer"]);
    schema["properties"]["tabs"]["items"] = tab;
    return schema;
}

// A tab of the user as the model reads it: its log, then what the user has in it
private string tabText(const ref TabInfo tab)
{
    import mcp.query : chipsQuery, markersQuery, rulesQuery;
    import std.format : format;
    import utils.interval_set : intervalsText;

    auto text = "Tab: " ~ summaryText(tab.info) ~ (tab.tab.active ? "\nShown: the tab the user looks at" : "");
    const filter = rulesQuery(tab.info.columns, tab.tab.filters);
    text ~= filter.isNull ? "\nFilter: none, every record shown"
        : "\nFilter (the records the tab shows; give it to search as filter): " ~ filter.toString;
    foreach (marker; markersQuery(tab.info.columns, tab.tab.filters).array)
        text ~= format!"\nMarker %s (%s): %s"(marker["name"].str, marker["color"].str, marker["conditions"].toString);
    const search = chipsQuery(tab.info.columns, tab.tab.search);
    if (!search.isNull)
        text ~= "\nSearch of the tab (give it to search as filter): " ~ search.toString;
    if (tab.tab.selected.length)
    {
        text ~= format!"\nSelected: %s (%s records)"(intervalsText(tab.tab.selected), grouped(tab.tab.selectedCount));
        if (tab.tab.selectedCount > countOf(tab.tab.selected))
            text ~= ", the first of them shown";
    }
    return text;
}

private size_t countOf(const(Interval)[] intervals)
{
    size_t count;
    foreach (i; intervals)
        count += i.length;
    return count;
}

private JSONValue tabData(const ref TabInfo tab)
{
    import mcp.query : chipsQuery, markersQuery, rulesQuery;

    auto data = logData(tab.info);
    data["active"] = tab.tab.active;
    const filter = rulesQuery(tab.info.columns, tab.tab.filters);
    if (!filter.isNull)
        data["filter"] = filter;
    const markers = markersQuery(tab.info.columns, tab.tab.filters);
    if (markers.array.length)
        data["markers"] = markers;
    const search = chipsQuery(tab.info.columns, tab.tab.search);
    if (!search.isNull)
        data["search"] = search;
    JSONValue[] selected;
    foreach (i; tab.tab.selected)
        selected ~= JSONValue([JSONValue(cast(long) i.first), JSONValue(cast(long) i.last)]);
    data["selected"] = selected;
    data["selectedCount"] = cast(long) tab.tab.selectedCount;
    return data;
}

private JSONValue logSchema()
{
    import std.json : parseJSON;

    return parseJSON(`{"type": "object", "properties": {
        "log": {"type": "integer"}, "name": {"type": "string"}, "path": {"type": "string"},
        "bytes": {"type": "integer"},
        "format": {"type": "object", "properties": {"id": {"type": "string"}, "name": {"type": "string"}}},
        "status": {"type": "string", "enum": ["loading", "loaded", "lost", "failed"]},
        "progress": {"type": "number"}, "records": {"type": "integer"},
        "live": {"type": "boolean"}, "goneBefore": {"type": "integer"},
        "elapsedSeconds": {"type": "number"}, "remainingSeconds": {"type": "number"},
        "timeZoneMinutes": {"type": "integer"},
        "error": {"type": "string"},
        "columns": {"type": "array", "items": {"type": "string"}},
        "attachments": {"type": "integer"}, "renumbered": {"type": "boolean"},
        "notes": {"type": "array", "items": {"type": "string"}}},
        "required": ["log", "path", "status", "records"]}`);
}

// The summary of a log as data (logSchema). Numbers go in as signed integers: std.json makes
// unsigned ones another type, which a reader asking for an integer doesn't take
private JSONValue logData(const ref LogInfo info)
{
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.path : baseName;
    import utils.ui_text : english;

    JSONValue data = ["log": cast(long) info.id.toInt];
    data["name"] = info.path.baseName;
    data["path"] = info.path;
    data["bytes"] = cast(long) info.state.totalBytes;
    data["format"] = ["id": info.format.id, "name": info.format.name];
    data["status"] = info.state.sourceLost ? "lost" : !info.state.error.empty ? "failed"
        : info.state.loaded ? "loaded" : "loading";
    data["progress"] = loadProgress(info);
    data["records"] = cast(long) info.state.records;
    if (goesOn(info))
        data["live"] = true;
    if (info.state.firstRecord > 0)
        data["goneBefore"] = cast(long) info.state.firstRecord;
    data["elapsedSeconds"] = info.elapsed.total!"msecs" / 1000.0;
    const left = secondsLeft(info);
    if (!info.state.loaded && left >= 0)
        data["remainingSeconds"] = left;
    if (!info.state.error.empty)
        data["error"] = english(info.state.error);
    data["columns"] = info.columns.map!(c => JSONValue(c.id)).array;
    data["attachments"] = cast(long) info.state.attachments;
    return data;
}

// The columns of a log, as text and data
private ToolResult columnsResult(const ref LogInfo info)
{
    import log_core.log_format : ColumnKind, columnKindName;
    import log_core.log_message : TimeKind, timeKindName;
    import log_core.rule_filter : checksOf, levelNames;
    import mcp.session : ToolResult;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.conv : to;
    import std.format : format;
    import std.uni : toLower;

    auto text = format!"Log %s (%s), %s columns:"(info.id.toInt, info.format.name, info.columns.length);
    JSONValue[] items;
    foreach (const ref column; info.columns)
    {
        const checks = checksOf(column.kind).map!(c => c.to!string.toLower).array;
        JSONValue item = ["id": column.id, "title": column.title, "kind": columnKindName(column.kind)];
        item["checks"] = checks;
        string what;
        final switch (column.kind)
        {
        case ColumnKind.Time:
            what = timeText(column);
            item["time"] = timeKindName(column.timeKind);
            break;
        case ColumnKind.Level:
            what = format!"level: %-(%s, %) (1 = fatal to 6 = verbose: a range is by these numbers)"(levelNames[1 .. $]);
            item["values"] = levelNames[1 .. $].dup;
            break;
        case ColumnKind.Payload:
            what = "the text of the record";
            break;
        case ColumnKind.Text:
            what = "text";
            break;
        case ColumnKind.Integer:
            what = "integer";
            break;
        case ColumnKind.Hex:
            what = "integer, written in hex";
            break;
        case ColumnKind.Duration:
            what = column.timeKind == TimeKind.SinceBoot // the timestamp of DLT: of each ECU its own
                ? format!"seconds since its device started (to 1/%s s), of each device its own"(column.unitsPerSecond)
                : format!"duration in seconds (to 1/%s s)"(column.unitsPerSecond);
            item["unitsPerSecond"] = column.unitsPerSecond;
            break;
        case ColumnKind.Enum:
            what = format!"one of: %-(%s, %)"(column.labels);
            item["values"] = column.labels.dup;
            break;
        }
        text ~= format!"\n%s (%s): %s; "(column.id, column.title, what);
        text ~= checks.length ? format!"checks: %-(%s, %)"(checks) : "can't be filtered";
        items ~= item;
    }
    return ToolResult(text, JSONValue(["log": JSONValue(cast(long) info.id.toInt), "columns": JSONValue(items)]));
}

private string timeText(const ref ColumnInfo column)
{
    import log_core.log_message : TimeKind;

    final switch (column.timeKind)
    {
    case TimeKind.None:
        return "time";
    case TimeKind.Absolute:
        return "date and time, local with the UTC offset";
    case TimeKind.Local:
        return "date and time as the log wrote them, zone unknown";
    case TimeKind.LocalNoYear:
        return "date and time as the log wrote them, without the year, zone unknown";
    case TimeKind.SinceBoot:
        return "seconds since the device started";
    }
}

// 97412 → "97,412"
private string grouped(ulong n)
{
    import std.format : format;

    return format!"%,d"(n);
}

//! @returns the shortest text of `x` that reads back as it
string realText(double x)
{
    import std.conv : to;
    import std.format : format;

    foreach (precision; 1 .. 18)
    {
        const text = format!"%.*g"(precision, x);
        if (text.to!double == x)
            return text;
    }
    return format!"%.17g"(x);
}

// A size in bytes as people read it: "95.4 MB"
package string bytesText(ulong bytes)
{
    import std.format : format;

    static immutable units = ["bytes", "KB", "MB", "GB", "TB"];
    if (bytes < 1024)
        return format!"%s bytes"(bytes);
    double size = bytes;
    size_t unit;
    // 1023.95 KB would be written 1024.0 KB: a unit up as soon as the rounded size reaches 1024
    while (size >= 1023.95 && unit + 1 < units.length)
    {
        size /= 1024;
        unit++;
    }
    return format!"%.1f %s"(size, units[unit]);
}

version (unittest)
{
    import mcp.agent_scans : AgentScans;
    import mcp.jobs : JobWork, Jobs;
    import mcp.session : CallContext, ToolResult;

    private ToolResult call(Tool[] tools, string name, string arguments = `{}`)
    {
        import std.json : parseJSON;

        foreach (tool; tools)
            if (tool.name == name)
                return tool.run(parseJSON(arguments), CallContext.init);
        assert(false, "no tool " ~ name);
    }

    private string writeLog(string name, const(ubyte)[] bytes)
    {
        import std.conv : to;
        import std.file : mkdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : thisProcessID;

        const folder = buildPath(tempDir, "mcp_log_tools_test_" ~ thisProcessID.to!string);
        mkdirRecurse(folder);
        const path = buildPath(folder, name);
        write(path, bytes);
        return path;
    }

    private ubyte[] testDlt(size_t messageCount)
    {
        import formats.dlt.testing_utils : buildDltMessage;

        ubyte[] data;
        foreach (i; 0 .. messageCount)
            data ~= buildDltMessage("ECU1", cast(uint) i, 0, 0, cast(ubyte) i, [0xAA, 0xBB]);
        return data;
    }

    private struct Fixture
    {
        import domain.document_store : DocumentStore;
        import mcp.app_state : AppState;

        DocumentStore store;
        SessionLogs logs;
        Jobs jobs;
        LogZones zones;
        Tool[] tools;

        static Fixture make(AppState state = null)
        {
            import domain.document : Document;
            import domain.log_document : LogDocument;
            import log_core.log_format : FormatChoice;
            import mcp.store_thread : DirectStoreThread;

            Fixture f;
            f.store = new DocumentStore;
            f.logs = new SessionLogs(f.store, new DirectStoreThread,
                (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice), null, state);
            f.jobs = new Jobs(new AgentScans(1));
            f.zones = new LogZones;
            f.tools = logTools(f.logs, f.jobs, "/home/u", null, f.zones);
            return f;
        }

        // Pumps the events of the store until the log `id` is loaded
        void waitLoaded(uint id)
        {
            import core.thread : Thread;
            import core.time : MonoTime, msecs;

            const deadline = MonoTime.currTime + 3000.msecs;
            while (!logs.info(id).state.loaded && MonoTime.currTime < deadline)
            {
                store.dispatchEvents();
                Thread.sleep(1.msecs);
            }
        }
    }
}

@("summaryText: a log loading, with its progress and the time left")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;
    import log_core.log_format : ColumnInfo, ColumnKind, FormatInfo;

    LogInfo info;
    info.id = DocumentId(3);
    info.path = "/logs/case2.dlt";
    info.format = FormatInfo("dlt", "DLT", "DLT");
    info.columns = [ColumnInfo("time", "Time", ColumnKind.Time), ColumnInfo("payload", "Payload", ColumnKind.Payload)];
    info.state = DocumentState(loadedBytes: 37_000_000, totalBytes: 100_000_000, records: 97_412);
    info.state.attachments = 1;
    info.elapsed = 12.seconds;
    assert(summaryText(info) == "Log 3: case2.dlt (/logs/case2.dlt), 95.4 MB, format DLT (dlt)\n"
        ~ "Loading: 37%, 97,412 records so far, 12 s elapsed, about 20 s left\n"
        ~ "Columns: time, payload (get_columns describes them)\n"
        ~ "Attachments: 1 (list_attachments lists them)");
}

@("summaryText: a log loaded, lost or failed")
unittest
{
    import std.algorithm.searching : canFind;
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;
    import log_core.log_format : FormatInfo;
    import utils.ui_text : uiText;

    LogInfo info;
    info.id = DocumentId(4);
    info.path = "/logs/a.log";
    info.format = FormatInfo("text", "Plain text", "TXT");
    info.state = DocumentState(loadedBytes: 2048, totalBytes: 2048, records: 263_384, loaded: true);
    assert(summaryText(info).canFind("\nLoaded: 263,384 records"));
    assert(summaryText(info).canFind("2.0 KB"));
    assert(!summaryText(info).canFind("Attachments"));

    info.state.loaded = false; // every byte split, an open message still held back
    info.state.loadedBytes = info.state.totalBytes;
    assert(summaryText(info).canFind("\nLoading: 99%,"));
    assert(summaryText(LogInfo(info.id, "/a", info.format, null, DocumentState(0, 1_048_550))).canFind("1.0 MB"));
    info.state.loaded = true;
    info.state.sourceLost = true;
    assert(summaryText(info).canFind("\nLost: the file can't be read any more"));
    info.state.sourceLost = false;
    info.state.error = uiText("the disk failed");
    assert(summaryText(info).canFind("\nFailed: the disk failed"));
}

@("open_log and list_logs: the summary of a log as text and as data")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    const path = writeLog("a.log", cast(const(ubyte)[]) "one\ntwo\nthree\n");
    scope (exit)
        rmdirRecurse(path.dirName);

    const opened = call(f.tools, "open_log", `{"path": "` ~ path ~ `"}`);
    assert(!opened.isError && opened.text.canFind("a.log (" ~ path ~ ")"));
    const id = opened.structured["log"].integer;
    assert(opened.structured["path"].str == path);
    f.waitLoaded(cast(uint) id);

    const listed = call(f.tools, "list_logs");
    assert(listed.text.canFind("\nLoaded: 3 records"));
    auto log = listed.structured["logs"][0];
    assert(log["log"].integer == id && log["status"].str == "loaded" && log["records"].integer == 3);
    assert(log["progress"].floating == 1 && log["format"]["id"].str.length && log["columns"].array.length);
}

@("open_log: the zone given to the file of a log in the session, none if none was")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;
    import std.typecons : Nullable;

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    const path = writeLog("zoned.log", cast(const(ubyte)[]) "one\n");
    scope (exit)
        rmdirRecurse(path.dirName);
    const plain = call(f.tools, "open_log", `{"path": "` ~ path ~ `"}`);
    assert(!plain.text.canFind("Time zone") && "timeZoneMinutes" !in plain.structured.object, plain.text);
    f.zones.give(path, Nullable!int(-150));
    const opened = call(f.tools, "open_log", `{"path": "` ~ path ~ `"}`);
    assert(opened.text.canFind("\nTime zone: UTC-02:30, given in this session by a program (setTimeZone)"), opened.text);
    assert(opened.structured["timeZoneMinutes"].integer == -150);
}

@("list_logs: the zone given to the file of each log in the session")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;
    import std.typecons : Nullable;

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    const path = writeLog("zoned.log", cast(const(ubyte)[]) "one\n");
    scope (exit)
        rmdirRecurse(path.dirName);
    call(f.tools, "open_log", `{"path": "` ~ path ~ `"}`);
    f.zones.give(path, Nullable!int(330));
    const listed = call(f.tools, "list_logs");
    assert(listed.text.canFind("Time zone: UTC+05:30") && listed.structured["logs"][0]["timeZoneMinutes"].integer == 330,
        listed.text);
}

@("list_logs and close_log: no logs, a log closed")
unittest
{
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    const empty = call(f.tools, "list_logs");
    assert(empty.text == "No logs are open; open one with open_log" && empty.structured["logs"].array.length == 0);

    const path = writeLog("b.log", cast(const(ubyte)[]) "one\n");
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = call(f.tools, "open_log", `{"path": "` ~ path ~ `"}`).structured["log"].integer;
    const closed = call(f.tools, "close_log", `{"log": ` ~ id.to!string ~ `}`);
    assert(closed.text == "Log " ~ id.to!string ~ " closed" && f.logs.list.length == 0);
}

@("open_log, close_log: wrong arguments are tool errors")
unittest
{
    import mcp.session : ToolError;
    import std.algorithm.searching : canFind;
    import std.exception : collectException;

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    assert(collectException!ToolError(call(f.tools, "open_log", `{"path": "logs/a.log"}`)).msg.canFind("relative"));
    assert(collectException!ToolError(call(f.tools, "open_log", `{}`)).msg == `missing argument "path"`);
    assert(collectException!ToolError(call(f.tools, "close_log", `{"log": 9}`)).msg.canFind("no log with id 9"));
}

@("get_columns: each column with its kind, values and the checks a filter can make on it")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    const path = writeLog("c.dlt", testDlt(10));
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = call(f.tools, "open_log", `{"path": "` ~ path ~ `"}`).structured["log"].integer;

    const columns = call(f.tools, "get_columns", `{"log": ` ~ id.to!string ~ `}`);
    assert(!columns.isError);
    assert(columns.text.canFind("\necu (Ecu): text; checks: equals, contains, regex"));
    assert(columns.text.canFind("\nlevel (Level): level: fatal, error, warn, info, debug, verbose"));
    assert(columns.text.canFind("\ntime (Time): date and time, local with the UTC offset; can't be filtered"));
    assert(columns.text.canFind("\npayload (Payload): the text of the record; checks: equals, contains, regex"));
    assert(columns.text.canFind("\ntimestamp (Timestamp): seconds since its device started (to 1/10000 s), "
        ~ "of each device its own"), columns.text);

    auto items = columns.structured["columns"].array;
    assert(columns.structured["log"].integer == id && items.length > 5);
    assert(items[0]["id"].str == "time" && items[0]["kind"].str == "time" && items[0]["checks"].array.length == 0);
    bool sawLevel;
    foreach (item; items)
        if (item["id"].str == "level")
        {
            sawLevel = true;
            assert(item["values"].array.length == 6 && item["checks"].array.length == 2);
        }
    assert(sawLevel);
}

@("close_log: the jobs of the log are cancelled")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import mcp.jobs : Release;
    import std.conv : to;
    import std.parallelism : TaskPool;

    static final class Endless : JobWork
    {
        shared bool sawCancel;

        void run(TaskPool pool, scope bool delegate() cancelled)
        {
            while (!cancelled())
                Thread.sleep(1.msecs);
            atomicStore(sawCancel, true);
        }

        void close()
        {
        }

        bool closing()
        {
            return false;
        }

        bool yields()
        {
            return false;
        }
    }

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    const id = call(f.tools, "open_log", `{"path": "` ~ writeLog("jobs.dlt", testDlt(3)) ~ `"}`).structured["log"].integer;
    auto work = new Endless;
    f.jobs.release(f.jobs.start("k", cast(uint) id, f.logs.info(cast(uint) id).generation, work, (JobWork w) => true),
        Release.keep);
    call(f.tools, "close_log", `{"log": ` ~ id.to!string ~ `}`);
    assert(f.jobs.length == 0);
    foreach (_; 0 .. 3000)
        if (!atomicLoad(work.sawCancel))
            Thread.sleep(1.msecs);
    assert(atomicLoad(work.sawCancel));
    f.jobs.end();
}

@("close_log: whom the session tells of a log closed is told, after its jobs are cancelled")
unittest
{
    import std.conv : to;

    auto f = Fixture.make();
    scope (exit)
        f.store.closeAll();
    uint[] told;
    size_t jobsThen = size_t.max;
    auto tools = logTools(f.logs, f.jobs, "/home/u", (uint log) {
        told ~= log;
        jobsThen = f.jobs.length;
    });
    const id = call(tools, "open_log", `{"path": "` ~ writeLog("told.dlt", testDlt(3)) ~ `"}`).structured["log"].integer;
    call(tools, "close_log", `{"log": ` ~ id.to!string ~ `}`);
    assert(told == [cast(uint) id] && jobsThen == 0);
    f.jobs.end();
}

@("list_logs: the tabs of the user while shared: their logs, filters and search as a query, the records selected; a hint while not")
unittest
{
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import log_core.rule_filter : Check, Condition, FilterRule, FilterSet, RuleKind;
    import log_core.search_filter : SearchChip;
    import mcp.app_state : SharedTab, TestAppState;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto state = new TestAppState;
    auto f = Fixture.make(state);
    scope (exit)
        f.store.closeAll();
    const path = writeLog("tab.log", cast(const(ubyte)[]) "one\ntwo\nthree\n");
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = f.store.add(new LogDocument(path, FormatChoice.init), path);
    const id = tab.docId.toInt;
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs;

        const deadline = MonoTime.currTime + 3000.msecs; // the tab's document loads
        while (!f.store.doc(tab.docId).state.loaded && MonoTime.currTime < deadline)
        {
            f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    }
    auto crash = Condition("payload", Check.Contains, "crash", 0, 0, true);
    state.all = [SharedTab(id, path, true, [FilterSet("mine", "", true, [FilterRule("drop", RuleKind.Exclude, true,
        "", [crash]), FilterRule("mark", RuleKind.Marker, true, "#00ff00", [crash])])], [SearchChip("two")],
        [Interval(1, 2)], 2)];

    const hidden = call(f.tools, "list_logs");
    assert(hidden.text.canFind("The user's tabs are not shared with you") && hidden.text.canFind("MCP Server page"));
    assert(!("tabs" in hidden.structured.object) && !hidden.text.canFind(path), "nothing of the tabs told");

    state.share(true);
    const listed = call(f.tools, "list_logs");
    assert(listed.text.canFind("Tabs of the user (shared by the user):\nTab: Log " ~ id.to!string ~ ": tab.log"),
        listed.text);
    assert(listed.text.canFind("\nShown: the tab the user looks at"));
    assert(listed.text.canFind(`"exclude":[[{"check":"contains","column":"payload","ignore_case":true,"value":"crash"}]]`));
    assert(listed.text.canFind("\nMarker mark (#00ff00): "));
    assert(listed.text.canFind(`Search of the tab (give it to search as filter): {"include":[[{"check":"contains"`));
    assert(listed.text.canFind("\nSelected: 1-2 (2 records)"), listed.text);
    auto data = listed.structured["tabs"][0];
    assert(data["log"].integer == id && data["active"].boolean && data["records"].integer == 3);
    assert(data["filter"]["exclude"].array.length == 1 && data["markers"].array.length == 1);
    assert(data["search"]["include"].array.length == 1 && data["selected"][0][1].integer == 2
        && data["selectedCount"].integer == 2);
    assert(listed.structured["logs"].array.length == 0, "listing doesn't take the tab");

    const read = call(f.tools, "get_columns", `{"log": ` ~ id.to!string ~ `}`);
    assert(!read.isError, "its id is a log of the session: " ~ read.text);
}

@("summaryText: a stream goes on once its first pass is over, its records gone are said")
unittest
{
    import std.algorithm.searching : canFind;
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;

    LogInfo info;
    info.id = DocumentId(4);
    info.path = "tcp://host:1";
    info.state = DocumentState(loadedBytes: 2048, totalBytes: 2048, records: 5000, loaded: true);
    info.state.expectsMore = true;
    assert(summaryText(info).canFind("\nStream: 5,000 records so far, more may come"), summaryText(info));
    assert(logData(info)["live"].boolean && "goneBefore" !in logData(info).object);
    info.state.firstRecord = 1200;
    assert(summaryText(info).canFind("\nRecords before #1200 are gone: the stream keeps only its latest ones"));
    assert(logData(info)["goneBefore"].integer == 1200);
    info.state.expectsMore = false; // it ended
    assert(summaryText(info).canFind("\nLoaded: 5,000 records") && "live" !in logData(info).object);
}

@("list_logs: the user stops sharing the tabs while it runs: no error, at whatever moment")
unittest
{
    import core.atomic : atomicFetchSub, atomicLoad, atomicStore;
    import mcp.app_state : AppState, SharedTab;

    // Shared for the first `times` looks
    static final class Flipping : AppState
    {
        shared int times;

        bool sharing() nothrow
        {
            return atomicFetchSub(times, 1) > 0;
        }

        SharedTab[] tabs(bool selection)
        {
            return null;
        }

        uint rememberedLog(string path)
        {
            return 0;
        }
    }

    auto state = new Flipping;
    auto f = Fixture.make(state);
    scope (exit)
        f.store.closeAll();
    foreach (times; 0 .. 6)
    {
        atomicStore(state.times, times);
        const listed = call(f.tools, "list_logs");
        assert(!listed.isError, listed.text);
    }
}

@("realText: the shortest text of a fraction that reads back as it")
unittest
{
    assert(realText(2.5) == "2.5" && realText(0.1) == "0.1" && realText(-3) == "-3");
    assert(realText(174_884.86010742188) == "174884.86010742188");
}
