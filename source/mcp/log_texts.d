//! What the tools say of a log, in English, for the model: its summary as text (summaryText) and as data (logData,
//! logSchema): what it is, its format, how far it loaded, its columns; one line of it for a log inside a structure
//! (logLine); a file sent in another log named as such (attachedText), with where it came from as data
//! (attachedData). And what every tool says of a log besides its own answer: how far it has loaded (loadStatus), that
//! it was read anew (renumberedNote: InvestigationLogs.markSaid says it once), that records asked for are gone (markGone);
//! why a file sent in a log still sending is not opened yet (sendingText, in the words of a program: only a program
//! opens one), and why a log has no file asked for, none so far while it loads (noAttachmentText); why an id is no log or tab any more, from what happened to it last (pastText, of mcp/id_history: the
//! texts of NoSuchLog that InvestigationLogs and UserTabs give past that are their own). Also the texts of numbers and sizes the answers share (realText, bytesText). The answers of programs
//! (mcp/script_answer), list_tabs (mcp/tab_tools), list_investigations (mcp/investigation_tools), the findings and
//! InvestigationLogs (mcp/logs) say them; it knows none of them.
module mcp.log_texts;

import domain.attachments : Attachment;
import mcp.attachment_files : attachedName;
import mcp.id_history : IdEvent;
import mcp.log_info : AttachedFrom, LogInfo;
import mcp.session : ToolResult;
import std.json : JSONValue;

//! @returns how a log that is a file sent in another is named: `attachment 4 of log 3`, and how much of it there is if
//!   not all: `, incomplete: bytes [0, 6) of 9`
string attachedText(in AttachedFrom from) pure
{
    import std.format : format;

    auto text = format!"attachment %s of log %s"(from.file, from.parent.toInt);
    if (!from.whole)
        text ~= from.size ? format!", incomplete: bytes [0, %s) of %s"(from.bytes, from.size)
            : format!", incomplete: bytes [0, %s)"(from.bytes);
    return text;
}

//! @returns what a tool adds to its answer of a log read anew (LogInfo.renumbered): a line
//!   that warns of the numbers of earlier answers; empty otherwise
string renumberedNote(in LogInfo info)
{
    import std.format : format;

    return info.renumbered ? format!("Note: log %s was read anew from its file; its records may be numbered "
        ~ "otherwise than in earlier answers")(info.id.toInt) : null;
}

//! @returns why `id` is no log of the server, from what happened to it last (IdHistory.last); null if nothing did
//! @param sharing - the user's tabs are shared now: a tab no more is told to see list_tabs, else to ask to share them
string pastText(uint id, in IdEvent last, bool sharing)
{
    import log_core.stream_address : isStreamAddress;
    import mcp.app_state : askToShare;
    import std.format : format;

    final switch (last.kind)
    {
    case IdEvent.Kind.none:
        return null;
    case IdEvent.Kind.released:
    case IdEvent.Kind.closed:
        const how = last.kind == IdEvent.Kind.closed ? format!"by close_log of investigation \"%s\""(last.investigation)
            : format!"when investigation \"%s\" was closed"(last.investigation);
        if (last.from.isSet)
            return format!"log %s (%s) was let go %s; open it again from its log: openLogById(%s).openAttachment(%s)"(
                id, attachedText(last.from), how, last.from.parent.toInt, last.from.file);
        return format!"log %s was let go %s; %s"(id, how, isStreamAddress(last.path)
            ? "a stream is taken again from a tab of the user (list_tabs, openLogById)" : "open it again by its path");
    case IdEvent.Kind.ended:
        return format!"log %s was let go: the server stopped (or restarted)"(id);
    case IdEvent.Kind.shown: // a tab no more (reopened in another format, or closed), or the tabs not shared now
        if (!sharing)
            return format!("log %s was the user's tab of %s as list_tabs showed it; the user's tabs are not shared "
                ~ "with you now: to take it, %s")(id, last.path, askToShare);
        return format!"log %s was the user's tab of %s, no longer a tab: see list_tabs"(id, last.path);
    }
}

//! @returns what is said of a stream whose ring let the records before `first` go; they keep
//!   their numbers, the first one left is `first`
string goneText(size_t first)
{
    import std.format : format;

    return format!"Records before #%s are gone: the stream keeps only its latest ones"(first);
}

//! @brief Says in `result` that records asked for are gone (goneText, `goneBefore` in its data):
//! the answer is of those left
void markGone(ref ToolResult result, size_t first)
{
    import mcp.session : addNote;
    import std.json : JSONType;

    addNote(result, goneText(first));
    if (result.structured.type == JSONType.object)
        result.structured["goneBefore"] = cast(long) first;
}

//! @returns true for a stream that goes on: what came is loaded (DocumentState.loaded, its first
//!   pass is over), more may come
bool goesOn(in LogInfo info) pure nothrow @nogc
{
    return info.state.loaded && info.state.expectsMore;
}

//! @returns how far a log that is loading has got, for a tool that can't answer all of it:
//!   `loading 37%, about 16 s left`
string loadStatus(in LogInfo info)
{
    import std.format : format;

    auto text = format!"loading %s%%"(cast(int)(loadProgress(info) * 100));
    const left = secondsLeft(info);
    return left >= 0 ? text ~ ", about " ~ secondsText(left) ~ " left" : text;
}

//! @returns the part of the log loaded, 0 to 1
double loadProgress(in LogInfo info)
{
    import std.algorithm.comparison : min;

    if (info.state.loaded)
        return 1;
    // Below 1 until it is loaded: every byte may be split while records are still held back
    return info.state.totalBytes ? min(0.99, cast(double) info.state.loadedBytes / info.state.totalBytes) : 0;
}

//! @returns the seconds the load may still take, at the pace it had so far; -1 if unknown
double secondsLeft(in LogInfo info)
{
    if (info.state.loaded || info.state.loadedBytes == 0 || info.state.totalBytes < info.state.loadedBytes)
        return -1;
    const elapsed = info.elapsed.total!"msecs" / 1000.0;
    return elapsed * (info.state.totalBytes - info.state.loadedBytes) / info.state.loadedBytes;
}

//! @returns seconds as people read them: "12 s", "0.4 s", "3 min 20 s"
string secondsText(double seconds)
{
    import std.format : format;
    import std.math : round;

    if (seconds < 1)
        return format!"%.1f s"(seconds);
    const whole = cast(long) round(seconds);
    return whole < 60 ? format!"%s s"(whole) : format!"%s min %s s"(whole / 60, whole % 60);
}

//! @returns why the file `a` of the log `log`, still sending while the log loads, isn't opened yet: how much of it came,
//!   and what to wait for: the load of the log, or more of a `stream` (it loads never)
string sendingText(in Attachment a, uint log, bool stream = false)
{
    import std.format : format;

    const came = a.packets ? format!"%,d of %,d packets"(a.inTurn, a.packets) : format!"%,d packets"(a.received);
    const wait = stream ? format!"a stream sends the rest later: log.waitRecords(%s) waits for more of it, then try again"(
        a.lastRecord + 2) : "log.waitLoaded() first";
    return format!"attachment %s of log %s is still sending: %s so far; %s"(a.id, log, came, wait);
}

//! @returns why the log `log` (`info`) has no file `file`: its files are [first, first + count). While it loads, or a
//!   stream goes on, it has none such so far: a file comes in turn with the records that carry it, so the text says
//!   what to wait for
string noAttachmentText(size_t file, uint log, size_t first, size_t count, in LogInfo info)
{
    import std.format : format;

    const name = count ? format!"log %s has no attachment %s"(log, file) : format!"log %s has no attachments"(log);
    const listed = count ? format!"its attachments: [%s, %s)"(first, first + count) : "";
    const loading = !info.state.loaded && !info.state.sourceLost && info.state.error.empty;
    if (!loading && !goesOn(info))
        return count ? name ~ "; " ~ listed : name;
    const soFar = name ~ " so far" ~ (count ? ", " ~ listed : "") ~ ": ";
    return loading ? soFar ~ "it is " ~ loadStatus(info) ~ "; log.waitLoaded() first" : soFar
        ~ format!"a stream sends more later: log.waitRecords(%s) waits for more of it, then try again"(
            info.state.records + 1);
}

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

@("loadStatus: the part loaded and the time left at the pace so far")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;

    LogInfo info;
    info.state = DocumentState(loadedBytes: 43, totalBytes: 100, records: 5000);
    info.elapsed = 43.seconds;
    assert(loadStatus(info) == "loading 43%, about 57 s left");
    info.state.loadedBytes = 0;
    assert(loadStatus(info) == "loading 0%");
    assert(secondsText(0.42) == "0.4 s" && secondsText(200) == "3 min 20 s");
}

@("noAttachmentText: a file a log doesn't have; while it loads, that it has none so far and what to wait for")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;

    LogInfo info;
    info.state = DocumentState(loaded: true, records: 40);
    assert(noAttachmentText(0, 2, 0, 0, info) == "log 2 has no attachments");
    assert(noAttachmentText(9, 2, 0, 4, info) == "log 2 has no attachment 9; its attachments: [0, 4)");

    info.state = DocumentState(loadedBytes: 99, totalBytes: 100, records: 40);
    info.elapsed = 99.seconds;
    assert(noAttachmentText(0, 2, 0, 0, info) == "log 2 has no attachments so far: it is loading 99%, about 1 s "
        ~ "left; log.waitLoaded() first", noAttachmentText(0, 2, 0, 0, info));
    assert(noAttachmentText(9, 2, 0, 4, info) == "log 2 has no attachment 9 so far, its attachments: [0, 4): it is "
        ~ "loading 99%, about 1 s left; log.waitLoaded() first", noAttachmentText(9, 2, 0, 4, info));

    info.state = DocumentState(loaded: true, expectsMore: true, records: 40); // a stream that goes on
    assert(noAttachmentText(0, 2, 0, 0, info) == "log 2 has no attachments so far: a stream sends more later: "
        ~ "log.waitRecords(41) waits for more of it, then try again", noAttachmentText(0, 2, 0, 0, info));

    info.state = DocumentState(sourceLost: true, records: 40); // lost while loading: nothing more comes
    assert(noAttachmentText(0, 2, 0, 0, info) == "log 2 has no attachments");
}

@("pastText: a log let go by close_log, of a file, of a file sent in a log")
unittest
{
    import domain.document_id : DocumentId;

    IdEvent closed = {kind: IdEvent.Kind.closed, investigation: "boot", path: "/logs/a.dlt"};
    assert(pastText(3, closed, true) == `log 3 was let go by close_log of investigation "boot"; open it again by its path`,
        pastText(3, closed, true));
    closed.from = AttachedFrom(parent: DocumentId(2), generation: 1, file: 0, whole: true);
    assert(pastText(3, closed, true) == `log 3 (attachment 0 of log 2) was let go by close_log of investigation "boot"; open `
        ~ `it again from its log: openLogById(2).openAttachment(0)`, pastText(3, closed, true));
}

@("sendingText: how much of a file still sending came")
unittest
{
    Attachment a;
    a.id = 2;
    a.inTurn = 32_590;
    a.received = 32_590;
    a.packets = 116_681;
    assert(sendingText(a, 3) == "attachment 2 of log 3 is still sending: 32,590 of 116,681 packets so far; "
        ~ "log.waitLoaded() first", sendingText(a, 3));
    a.packets = 0; // its start is not in the log
    a.received = 3;
    assert(sendingText(a, 3) == "attachment 2 of log 3 is still sending: 3 packets so far; log.waitLoaded() first");
    a.lastRecord = 40;
    assert(sendingText(a, 3, true) == "attachment 2 of log 3 is still sending: 3 packets so far; a stream sends "
        ~ "the rest later: log.waitRecords(42) waits for more of it, then try again", sendingText(a, 3, true));
}
