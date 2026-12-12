//! The summary of a log as the model reads it (summaryText) and as data (logData, logSchema): what it is, its
//! format, how far it loaded, its columns; one line of it for a log inside a structure (logLine), a file sent in
//! another log named as such (log_info.attachedText), with where it came from as data (attachedData). The answers of
//! programs that return a log (mcp/script_answer) and list_tabs (mcp/tab_tools) give it; also the texts of numbers
//! and sizes the answers share (realText, bytesText). In English, for the model.
module mcp.log_summary;

import mcp.logs : AttachedFrom, attachedName, attachedText, goesOn, goneText, LogInfo, loadProgress, secondsLeft, secondsText;
import std.json : JSONValue;

//! @returns the summary of a log as the model reads it: what it is, how far it loaded, its
//!   columns
string summaryText(in LogInfo info)
{
    import std.algorithm.iteration : map;
    import std.format : format;
    import std.path : baseName;
    import utils.ui_text : english;

    // A file sent in a log: by where it came from, not the file it was written to
    const attached = info.attachedFrom.isSet;
    auto text = format!"Log %s: %s (%s), %s, format %s (%s)"(info.id.toInt, attached ? attachedText(info.attachedFrom)
        : info.path.baseName, attached ? attachedName(info.path) : info.path, bytesText(info.state.totalBytes),
        info.format.name, info.format.id);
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
        text ~= format!"\nColumns: %-(%s, %) (log.columns() describes them)"(info.columns.map!(c => c.id));
    if (info.state.attachments)
        text ~= format!"\nAttachments: %s (log.attachments() lists them)"(info.state.attachments);
    return text;
}

//! @returns the output schema of the summary of a log (logData)
JSONValue logSchema()
{
    import std.json : parseJSON;

    return parseJSON(`{"type": "object", "properties": {
        "kind": {"type": "string", "const": "log"},
        "logId": {"type": "integer"}, "name": {"type": "string"}, "path": {"type": "string"},
        "bytes": {"type": "integer"},
        "format": {"type": "object", "properties": {"id": {"type": "string"}, "name": {"type": "string"}}},
        "status": {"type": "string", "enum": ["loading", "loaded", "lost", "failed"]},
        "progress": {"type": "number"}, "records": {"type": "integer"},
        "live": {"type": "boolean"}, "goneBefore": {"type": "integer"},
        "elapsedSeconds": {"type": "number"}, "remainingSeconds": {"type": "number"},
        "error": {"type": "string"},
        "columns": {"type": "array", "items": {"type": "string"}},
        "attachments": {"type": "integer"}, "renumbered": {"type": "boolean"},
        "attachmentOf": {"type": "object", "properties": {"logId": {"type": "integer"}, "id": {"type": "integer"},
            "whole": {"type": "boolean"}}},
        "notes": {"type": "array", "items": {"type": "string"}}},
        "required": ["kind", "logId", "path", "status", "records"]}`);
}

//! @returns the summary of a log as data (logSchema). Numbers go in as signed integers: std.json makes
//!   unsigned ones another type, which a reader asking for an integer doesn't take
JSONValue logData(const ref LogInfo info)
{
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.path : baseName;
    import utils.ui_text : english;

    JSONValue data = ["kind": JSONValue("log"), "logId": JSONValue(cast(long) info.id.toInt)];
    data["name"] = info.attachedFrom.isSet ? attachedText(info.attachedFrom) : info.path.baseName;
    data["path"] = info.path;
    if (info.attachedFrom.isSet)
        data["attachmentOf"] = attachedData(info.attachedFrom);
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

//! @returns one line of the log `info`, for a log inside a structure: its id, name, format and records
string logLine(in LogInfo info)
{
    import std.format : format;
    import std.path : baseName;

    return format!"log %s: %s, format %s, %s records%s"(info.id.toInt, info.attachedFrom.isSet
        ? attachedText(info.attachedFrom) : info.path.baseName, info.format.id, grouped(info.state.records),
        info.state.loaded ? "" : " so far");
}

//! @returns where a log that is a file sent in another came from, as data: `{logId, id, whole}`, the pair of attachedText
JSONValue attachedData(in AttachedFrom from)
{
    return JSONValue(["logId": JSONValue(cast(long) from.parent.toInt), "id": JSONValue(cast(long) from.file),
        "whole": JSONValue(from.whole)]);
}


//! @returns the short data of the log `info`, the pair of logLine: its id, path, format, records, and loading while
//!   it loads
JSONValue logLineData(in LogInfo info)
{
    JSONValue data = ["logId": JSONValue(cast(long) info.id.toInt), "path": JSONValue(info.path),
        "format": JSONValue(info.format.id), "records": JSONValue(cast(long) info.state.records)];
    if (!info.state.loaded)
        data["loading"] = true;
    if (info.attachedFrom.isSet)
        data["attachmentOf"] = attachedData(info.attachedFrom);
    return data;
}

// 97412 → "97,412"
package string grouped(ulong n)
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

//! @returns a size in bytes as people read it: "95.4 MB"
string bytesText(ulong bytes)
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
        ~ "Columns: time, payload (log.columns() describes them)\n"
        ~ "Attachments: 1 (log.attachments() lists them)");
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

@("logData, logLine: a log as data is of kind log with its id; a line of it names its format and records")
unittest
{
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;
    import log_core.log_format : FormatInfo;

    LogInfo info;
    info.id = DocumentId(4);
    info.path = "/logs/a.dlt";
    info.format = FormatInfo("dlt", "DLT", "DLT");
    info.state = DocumentState(loadedBytes: 10, totalBytes: 20, records: 1500);
    const data = logData(info);
    assert(data["kind"].str == "log" && data["logId"].integer == 4 && "log" !in data.object);
    assert(logLine(info) == "log 4: a.dlt, format dlt, 1,500 records so far", logLine(info));
    info.state.loaded = true;
    assert(logLine(info) == "log 4: a.dlt, format dlt, 1,500 records");
}

@("realText: the shortest text of a fraction that reads back as it")
unittest
{
    assert(realText(2.5) == "2.5" && realText(0.1) == "0.1" && realText(-3) == "-3");
    assert(realText(174_884.86010742188) == "174884.86010742188");
}

@("logLine: a log that is a file sent in another is named so, and how much of it there is")
unittest
{
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind;

    LogInfo info;
    info.id = DocumentId(7);
    info.path = "/tmp/log-tracy-attachments/1/0/0-inner.dlt";
    info.attachedFrom = AttachedFrom(DocumentId(3), 1, 4, true, 9, 9);
    assert(logLine(info).canFind("log 7: attachment 4 of log 3, format"), logLine(info));
    assert(logLineData(info)["attachmentOf"]["logId"].integer == 3);
    info.attachedFrom.whole = false;
    info.attachedFrom.bytes = 6;
    assert(attachedText(info.attachedFrom) == "attachment 4 of log 3, incomplete: bytes [0, 6) of 9");
    info.attachedFrom.size = 0;
    assert(attachedText(info.attachedFrom) == "attachment 4 of log 3, incomplete: bytes [0, 6)");
}

@("summaryText, logData: a log that is a file sent in another is named so, not by the file it was written to")
unittest
{
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind, startsWith;

    LogInfo info;
    info.id = DocumentId(7);
    info.path = "/tmp/log-tracy-attachments-501/1/0/12-inner.dlt";
    info.attachedFrom = AttachedFrom(DocumentId(3), 1, 4, true, 9, 9);
    const text = summaryText(info);
    assert(text.startsWith("Log 7: attachment 4 of log 3 (inner.dlt), ") && !text.canFind("/tmp/"), text);
    const data = logData(info);
    assert(data["name"].str == "attachment 4 of log 3" && data["attachmentOf"]["id"].integer == 4, data.toString);
}
