//! What the tools say of a log, in English, for the model: its summary as text (summaryText) and as data (logData,
//! logSchema): what it is, its format, how far it loaded, its columns; one line of it for a log inside a structure
//! (logLine); a file sent in another log named as such (attachedText), with where it came from as data
//! (attachedData). And what every tool says of a log besides its own answer: how far it has loaded (loadStatus), or why
//! no more of it will come, lost or failed (whyEnded, the one text of it here; endedText of a line, putLoadState of
//! data; no such log is said to load), that
//! it was read anew (markRenumbered: once, InvestigationLogs.renumberedSaid), that records asked for are gone (markGone);
//! why a file sent in a log still sending is not opened yet (sendingText, in the words of a program: only a program
//! opens one), and why a log has no file asked for, none so far while it loads (noAttachmentText); why an id is no log or tab any more, from what happened to it last (pastText, of mcp/id_history: the
//! texts of NoSuchLog that InvestigationLogs and UserTabs give past that are their own). Also the texts of numbers and sizes the answers share (realText, decimalText, bytesText). The answers of programs
//! (mcp/tools/script_answer), list_tabs (mcp/tools/tab_tools), list_investigations (mcp/tools/investigation_tools), the findings (mcp/tools/finding_tools) and
//! InvestigationLogs (mcp/logs) say them; it knows none of them.
module mcp.log_texts;

import domain.attachments : Attachment;
import mcp.attachment_files : attachedName;
import mcp.id_history : IdEvent;
import mcp.log_info : AttachedFrom, LogInfo;
import mcp.tool : ToolResult;
import std.json : JSONValue;

//! @returns how a log that is a file sent in another is named: `attachment 4 of log 3`, and how much of it there is if
//!   not all: `, incomplete: bytes [0, 6) of 9` with packets missing; `, shorter than told: 6 of 9 bytes` when all came
//!   (log.attachments() calls it complete)
string attachedText(in AttachedFrom from) pure
{
    import std.format : format;

    auto text = format!"attachment %s of log %s"(from.file, from.parent.toInt);
    if (from.complete && !from.whole)
        text ~= format!", shorter than told: %s of %s bytes"(from.bytes, from.size);
    else if (!from.complete)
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
    import mcp.tool : addNote;
    import std.json : JSONType;

    addNote(result, goneText(first));
    if (result.structured.type == JSONType.object)
        result.structured["goneBefore"] = cast(long) first;
}

//! @brief Says in `result`, the answer of a tool of the log of `info`, that the log was read anew if no answer said so yet
//! (renumberedNote, `renumbered` in its data). Called once the answer is made, with InvestigationLogs.renumberedSaid
//! after it: a call that fails says nothing, and the next answer says it
void markRenumbered(ref ToolResult result, in LogInfo info)
{
    import mcp.tool : addNote;
    import std.json : JSONType;

    if (!info.renumbered)
        return;
    addNote(result, renumberedNote(info));
    if (result.structured.type == JSONType.object)
        result.structured["renumbered"] = true;
}

//! @returns why no more of the log will come: its source is lost (said alone, whatever failed with it), its load or a
//!   later pass failed, the bytes of its stream can't be kept; of a log loaded to its end and lost or failed later too.
//!   Null for any other. A clause in the words of a model: `its file can't be read any more` (the window has its own
//!   text, translated: LogIndex.sourceLostText)
string whyEnded(in LogInfo info)
{
    import log_core.stream_address : isStreamAddress;
    import utils.tr_text : english;

    if (info.state.sourceLost)
        return isStreamAddress(info.path) ? "its stream can't be read any more" : "its file can't be read any more";
    if (!info.state.error.empty)
        return english(info.state.error);
    return info.state.spoolFailed ? "the bytes of its stream can't be kept" : null;
}

// The state of a log in a word, `status` of its data. Lost and failed (whyEnded says why) win over loaded: a log loaded,
// then lost, is lost
private string statusOf(in LogInfo info)
{
    return info.state.sourceLost ? "lost" : info.state.doneFor ? "failed" : info.state.loaded ? "loaded" : "loading";
}

//! @returns what a line that names the log and its records adds of one that ended so (whyEnded): `, lost: its file
//!   can't be read any more`; null for another
string endedText(in LogInfo info)
{
    const why = whyEnded(info);
    return why is null ? null : ", " ~ statusOf(info) ~ ": " ~ why;
}

//! @brief Adds to `data`, the short data of a log, what isn't usual of its load: `loading`: true while it loads, `status`
//! lost or failed for one that whyEnded tells of, loaded before or not; nothing for a log loaded, a stream that goes on
void putLoadState(ref JSONValue data, in LogInfo info)
{
    if (whyEnded(info) !is null)
        data["status"] = statusOf(info);
    else if (info.state.loadGoesOn)
        data["loading"] = true;
}

//! @returns how far a log that is loading (DocumentState.loadGoesOn) has got, for a tool that can't answer all of it:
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

//! @returns the seconds the load may still take, at the pace it had so far; -1 if unknown, or it goes on no more
double secondsLeft(in LogInfo info)
{
    if (!info.state.loadGoesOn || info.state.loadedBytes == 0 || info.state.totalBytes < info.state.loadedBytes)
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

//! @returns `units` of 1/`perUnit` (a power of ten) as a decimal, every digit of it, without trailing zeros: 1500000 of
//!   1/1e6 is 1.5. By whole numbers: a double loses the last digits
string decimalText(long units, long perUnit)
{
    import std.format : format;
    import std.string : stripRight;

    const magnitude = units < 0 ? 0UL - units : ulong(units); // of long.min too
    size_t digits;
    for (long p = perUnit; p > 1; p /= 10)
        ++digits;
    auto fraction = format!"%0*d"(digits, magnitude % perUnit).stripRight("0");
    return format!"%s%s"(units < 0 ? "-" : "", magnitude / perUnit) ~ (fraction.length ? "." ~ fraction : "");
}

//! @returns why the file `a` of the log of `info`, still sending (AttachmentState.sending), isn't opened yet: how much
//!   of it came, and what to wait for: the load of the log, or more of a stream that goes on (it loads never)
string sendingText(in Attachment a, in LogInfo info)
{
    import std.format : format;

    const came = a.packets ? format!"%,d of %,d packets"(a.inTurn, a.packets) : format!"%,d packets"(a.received);
    const log = info.id.toInt;
    const wait = info.state.streamGoesOn ? format!"a stream sends the rest later: log.waitRecords(%s) waits for more of it, then try again"(
        a.lastRecord + 2) : "log.waitLoaded() first";
    return format!"attachment %s of log %s is still sending: %s so far; %s"(a.id, log, came, wait);
}

//! @returns why the log of `info` has no file `file`: its files are [first, first + count). While it loads, or a stream
//!   goes on, it has none such so far: a file comes in turn with the records that carry it, so the text says what to
//!   wait for; of a log that loaded in part and will no further (whyEnded), that it is of that part
string noAttachmentText(size_t file, in LogInfo info, size_t first, size_t count)
{
    import std.format : format;

    const log = info.id.toInt;
    const name = count ? format!"log %s has no attachment %s"(log, file) : format!"log %s has no attachments"(log);
    const listed = count ? format!"its attachments: [%s, %s)"(first, first + count) : "";
    const loading = info.state.loadGoesOn;
    if (!loading && !info.state.streamGoesOn)
    {
        const why = info.state.loaded ? null : whyEnded(info); // read whole: it has none
        return name ~ (why is null ? "" : " in the part of it that loaded (no more will: " ~ why ~ ")")
            ~ (count ? "; " ~ listed : "");
    }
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
    import std.string : capitalize;

    // A file sent in a log: by where it came from, not the file it was written to
    const attached = info.attachedFrom.isSet;
    auto text = format!"Log %s: %s (%s), %s, format %s (%s)"(info.id.toInt, attached ? attachedText(info.attachedFrom)
        : info.path.baseName, attached ? attachedName(info.path) : info.path, bytesText(info.state.totalBytes),
        info.format.name, info.format.id);
    if (const why = whyEnded(info))
        text ~= "\n" ~ statusOf(info).capitalize ~ ": " ~ why;
    else if (info.state.streamGoesOn)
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
    if (info.state.damaged)
        text ~= "\nDamaged: its bytes differ from those archived (the checksum of the archive), some records may be wrong";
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
        "live": {"type": "boolean"}, "damaged": {"type": "boolean"}, "goneBefore": {"type": "integer"},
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

    JSONValue data = ["kind": JSONValue("log"), "logId": JSONValue(cast(long) info.id.toInt)];
    data["name"] = info.attachedFrom.isSet ? attachedText(info.attachedFrom) : info.path.baseName;
    data["path"] = info.path;
    if (info.attachedFrom.isSet)
        data["attachmentOf"] = attachedData(info.attachedFrom);
    data["bytes"] = cast(long) info.state.totalBytes;
    data["format"] = ["id": info.format.id, "name": info.format.name];
    data["status"] = statusOf(info);
    data["progress"] = loadProgress(info);
    data["records"] = cast(long) info.state.records;
    if (info.state.streamGoesOn)
        data["live"] = true;
    if (info.state.damaged)
        data["damaged"] = true;
    if (info.state.firstRecord > 0)
        data["goneBefore"] = cast(long) info.state.firstRecord;
    data["elapsedSeconds"] = info.elapsed.total!"msecs" / 1000.0;
    const left = secondsLeft(info);
    if (left >= 0)
        data["remainingSeconds"] = left;
    if (const why = whyEnded(info))
        data["error"] = why;
    data["columns"] = info.columns.map!(c => JSONValue(c.id)).array;
    data["attachments"] = cast(long) info.state.attachments;
    return data;
}

//! @returns one line of the log `info`, for a log inside a structure: its id, name, format and records, and why no more
//!   of them will load if it ended so (endedText)
string logLine(in LogInfo info)
{
    import std.format : format;
    import std.path : baseName;

    return format!"log %s: %s, format %s, %s records%s"(info.id.toInt, info.attachedFrom.isSet
        ? attachedText(info.attachedFrom) : info.path.baseName, info.format.id, grouped(info.state.records),
        info.state.loadGoesOn ? " so far" : endedText(info));
}

//! @returns where a log that is a file sent in another came from, as data: `{logId, id, whole}`, the pair of attachedText
JSONValue attachedData(in AttachedFrom from)
{
    return JSONValue(["logId": JSONValue(cast(long) from.parent.toInt), "id": JSONValue(cast(long) from.file),
        "whole": JSONValue(from.whole)]);
}


//! @returns the short data of the log `info`, the pair of logLine: its id, path, format, records, and how it stands
//!   (putLoadState)
JSONValue logLineData(in LogInfo info)
{
    JSONValue data = ["logId": JSONValue(cast(long) info.id.toInt), "path": JSONValue(info.path),
        "format": JSONValue(info.format.id), "records": JSONValue(cast(long) info.state.records)];
    putLoadState(data, info);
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
    import std.conv : ConvException, to;
    import std.format : format;

    foreach (precision; 1 .. 18)
    {
        const text = format!"%.*g"(precision, x);
        try
            if (text.to!double == x)
                return text;
        catch (ConvException)
            continue; // rounded past the largest double: 2e+308 of 1.797e+308
    }
    return format!"%.17g"(x);
}

//! @returns a size in bytes as people read it: "95.4 MB" (utils/byte_size: the rule the log table shows a size by too)
string bytesText(ulong bytes)
{
    import utils.byte_size : byteSizeText, UnitGap;

    return byteSizeText(bytes, "bytes", UnitGap.space).text.idup;
}

@("summaryText: a log loading, with its progress and the time left")
unittest
{
    import core.time : seconds;
    import std.algorithm.searching : canFind;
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
    const text = summaryText(info);
    foreach (part; ["Log 3", "case2.dlt", "(/logs/case2.dlt)", "95.4 MB", "format DLT (dlt)", "\nLoading: 37%", "97,412 records",
            "12 s elapsed", "20 s left", "\nColumns: time, payload", "log.columns()", "\nAttachments: 1", "log.attachments()"])
        assert(text.canFind(part), part ~ " in: " ~ text);
}

@("summaryText: a log loaded, lost or failed")
unittest
{
    import std.algorithm.searching : canFind;
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;
    import log_core.log_format : FormatInfo;
    import utils.tr_text : trText;

    LogInfo info;
    info.id = DocumentId(4);
    info.path = "/logs/a.log";
    info.format = FormatInfo("text", "Plain text", "TXT");
    info.state = DocumentState(loadedBytes: 2048, totalBytes: 2048, records: 263_384, loaded: true);
    assert(summaryText(info).canFind("\nLoaded: 263,384 records"));
    assert(summaryText(info).canFind("2.0 KB"));
    assert(!summaryText(info).canFind("Attachments") && !summaryText(info).canFind("Damaged"));
    info.state.damaged = true;
    assert(summaryText(info).canFind("\nLoaded: 263,384 records") && summaryText(info).canFind("\nDamaged: "));
    info.state.damaged = false;

    info.state.loaded = false; // every byte split, an open message still held back
    info.state.loadedBytes = info.state.totalBytes;
    assert(summaryText(info).canFind("\nLoading: 99%,"));
    assert(summaryText(LogInfo(info.id, "/a", info.format, null, DocumentState(0, 1_048_550))).canFind("1.0 MB"));
    info.state.loaded = true;
    info.state.sourceLost = true;
    assert(summaryText(info).canFind("\nLost:"));
    info.state.sourceLost = false;
    info.state.error = trText("the disk failed");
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
    assert(summaryText(info).canFind("\nStream: 5,000 records"), summaryText(info));
    assert(logData(info)["live"].boolean && "goneBefore" !in logData(info).object);
    info.state.firstRecord = 1200;
    assert(summaryText(info).canFind("before #1200") && summaryText(info).canFind("gone"), summaryText(info));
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
    import std.algorithm.searching : canFind;

    LogInfo info;
    info.id = DocumentId(4);
    info.path = "/logs/a.dlt";
    info.format = FormatInfo("dlt", "DLT", "DLT");
    info.state = DocumentState(loadedBytes: 10, totalBytes: 20, records: 1500);
    const data = logData(info);
    assert(data["kind"].str == "log" && data["logId"].integer == 4 && "log" !in data.object);
    void named(string line)
    {
        foreach (part; ["log 4", "a.dlt", "format dlt", "1,500 records"])
            assert(line.canFind(part), part ~ " in: " ~ line);
    }

    named(logLine(info));
    assert(logLine(info).canFind("so far"), logLine(info));
    info.state.loaded = true;
    named(logLine(info));
    assert(!logLine(info).canFind("so far"), "loaded: " ~ logLine(info));
    assert("damaged" !in logData(info).object);
    info.state.damaged = true;
    assert(logData(info)["damaged"].boolean && logData(info)["status"].str == "loaded", "read whole all the same");
}

@("realText: the shortest text of a fraction that reads back as it")
unittest
{
    assert(realText(2.5) == "2.5" && realText(0.1) == "0.1" && realText(-3) == "-3");
    assert(realText(174_884.86010742188) == "174884.86010742188");
    // Its first digits alone round past the largest double, which to!double refuses to read
    assert(realText(double.max) == "1.7976931348623157e+308" && realText(-double.max) == "-1.7976931348623157e+308");
}

@("logLine: a log that is a file sent in another is named so, and how much of it there is")
unittest
{
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind, endsWith;

    LogInfo info;
    info.id = DocumentId(7);
    info.path = "/tmp/log-tracy-attachments/1/0/0-inner.dlt";
    info.attachedFrom = AttachedFrom(DocumentId(3), 1, 4, true, 9, 9);
    assert(logLine(info).canFind("log 7: attachment 4 of log 3, format"), logLine(info));
    assert(logLineData(info)["attachmentOf"]["logId"].integer == 3);
    info.attachedFrom.bytes = 6; // of 9 told, though every packet came: its list calls it complete
    const shorter = attachedText(info.attachedFrom);
    assert(shorter == "attachment 4 of log 3, shorter than told: 6 of 9 bytes", shorter);
    assert(!attachedData(info.attachedFrom)["whole"].boolean);
    info.attachedFrom.complete = false;
    info.attachedFrom.bytes = 6;
    const sized = attachedText(info.attachedFrom);
    assert(sized.canFind("attachment 4 of log 3") && sized.canFind("incomplete") && sized.canFind("[0, 6)")
        && sized.endsWith("9"), sized);
    info.attachedFrom.size = 0;
    const unsized = attachedText(info.attachedFrom);
    assert(unsized.canFind("attachment 4 of log 3") && unsized.canFind("incomplete") && unsized.endsWith("[0, 6)"),
        unsized);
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

@("logData, logLine, summaryText: a log whose load ended before its end is no log loading: lost or failed, and why")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;
    import std.algorithm.searching : canFind;
    import utils.tr_text : trText;

    LogInfo info;
    info.path = "/logs/a.log";
    info.elapsed = 43.seconds;
    const going = DocumentState(loadedBytes: 43, totalBytes: 100, records: 1500);
    void ended(string status, string why, int line = __LINE__)
    {
        import std.conv : to;

        const where = " (line " ~ line.to!string ~ "): ";
        const data = logData(info), item = logLineData(info), said = logLine(info), summary = summaryText(info);
        assert(data["status"].str == status && "remainingSeconds" !in data.object, where ~ data.toString);
        assert(data["error"].str.canFind(why), where ~ data.toString);
        assert("loading" !in item.object && item["status"].str == status, where ~ item.toString);
        assert(said.canFind("1,500 records") && !said.canFind("so far") && said.canFind(status) && said.canFind(why),
            where ~ said);
        assert(!summary.canFind("Loading") && summary.canFind(why), where ~ summary);
    }

    info.state = going;
    assert(logData(info)["status"].str == "loading" && logData(info)["remainingSeconds"].floating == 57);
    assert(logLineData(info)["loading"].boolean && "status" !in logLineData(info).object);
    info.state.sourceLost = true;
    ended("lost", "file");
    info.path = "tcp://host:1";
    ended("lost", "stream");
    info.path = "/logs/a.log";
    info.state = going;
    info.state.error = trText("the disk failed");
    ended("failed", "the disk failed");
    info.state = going;
    info.state.spoolFailed = true; // no error: the bytes of its stream can't be kept
    ended("failed", "can't be kept");
    info.state.loaded = true; // in its first pass or after it
    ended("failed", "can't be kept");
    info.state.spoolFailed = false;
    info.state.expectsMore = true; // a stream another document follows still
    info.state.error = trText("the disk failed");
    ended("failed", "the disk failed");
    assert("live" !in logData(info).object, logData(info).toString);
    info.state = going;
    info.state.loaded = true;
    assert("status" !in logLineData(info).object && "loading" !in logLineData(info).object, "nothing to say of one loaded");
    assert("error" !in logData(info).object);
}

@("loadStatus: the part loaded and the time left at the pace so far")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;
    import std.algorithm.searching : canFind;

    LogInfo info;
    info.state = DocumentState(loadedBytes: 43, totalBytes: 100, records: 5000);
    info.elapsed = 43.seconds;
    assert(loadStatus(info).canFind("43%") && loadStatus(info).canFind("57 s"), loadStatus(info));
    info.state.loadedBytes = 0;
    assert(loadStatus(info) == "loading 0%");
    assert(secondsText(0.42) == "0.4 s" && secondsText(200) == "3 min 20 s");
}

@("noAttachmentText: a file a log doesn't have; while it loads, that it has none so far and what to wait for")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind, startsWith;
    import std.conv : to;

    LogInfo info;
    info.id = DocumentId(2);
    // What the text of the file `file` of log 2, of `count` files, names; `wait`: the call it says to wait by,
    // null: it says of none
    void says(size_t file, size_t count, string wait, string[] parts = null, int line = __LINE__)
    {
        const said = noAttachmentText(file, info, 0, count);
        const where = " (line " ~ line.to!string ~ "): " ~ said;
        foreach (part; ["log 2", count ? "attachment " ~ file.to!string : "no attachments"] ~ parts)
            assert(said.canFind(part), part ~ where);
        assert(count ? said.canFind("[0, " ~ count.to!string ~ ")") : !said.canFind("[0,"), "the list" ~ where);
        foreach (call; ["log.waitLoaded()", "log.waitRecords("])
            assert(said.canFind(call) == (wait !is null && wait.startsWith(call)), call ~ where);
        assert(wait is null || said.canFind(wait), "the call whole, with its number" ~ where);
    }

    info.state = DocumentState(loaded: true, records: 40);
    says(0, 0, null);
    says(9, 4, null);

    info.state = DocumentState(loadedBytes: 99, totalBytes: 100, records: 40);
    info.elapsed = 99.seconds;
    says(0, 0, "log.waitLoaded()", ["so far", "99%", "1 s"]);
    says(9, 4, "log.waitLoaded()", ["so far", "99%", "1 s"]);

    info.state = DocumentState(loaded: true, expectsMore: true, records: 40); // a stream that goes on
    says(0, 0, "log.waitRecords(41)", ["so far"]);

    info.state = DocumentState(sourceLost: true, records: 40); // lost while loading: the rest was never read
    says(0, 0, null, ["part", whyEnded(info)]);
    says(9, 4, null, ["part", whyEnded(info)]);
    info.state = DocumentState(sourceLost: true, records: 40, loaded: true); // read whole, lost later
    assert(!noAttachmentText(0, info, 0, 0).canFind("part"), noAttachmentText(0, info, 0, 0));
    info.state = DocumentState(sourceLost: true, records: 40, loaded: true, expectsMore: true);
    says(0, 0, null);
}

@("pastText: a log let go by close_log, of a file, of a file sent in a log")
unittest
{
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind;

    IdEvent closed = {kind: IdEvent.Kind.closed, investigation: "boot", path: "/logs/a.dlt"};
    const ofFile = pastText(3, closed, true);
    assert(ofFile.canFind("log 3") && ofFile.canFind("close_log") && ofFile.canFind(`"boot"`) && ofFile.canFind("path")
        && !ofFile.canFind("openAttachment"), ofFile);
    closed.from = AttachedFrom(parent: DocumentId(2), generation: 1, file: 0, complete: true);
    const attached = pastText(3, closed, true);
    assert(attached.canFind("log 3") && attached.canFind("close_log") && attached.canFind(`"boot"`)
        && attached.canFind("attachment 0 of log 2") && attached.canFind("openLogById(2).openAttachment(0)"), attached);
}

@("sendingText: how much of a file still sending came")
unittest
{
    import domain.document : DocumentState;
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind;

    Attachment a;
    a.id = 2;
    a.inTurn = 32_590;
    a.received = 32_590;
    a.packets = 116_681;
    LogInfo info;
    info.id = DocumentId(3);
    const loading = sendingText(a, info);
    assert(loading.canFind("attachment 2 of log 3") && loading.canFind("32,590 of 116,681")
        && loading.canFind("log.waitLoaded()") && !loading.canFind("log.waitRecords("), loading);
    a.packets = 0; // its start is not in the log
    a.received = 3;
    const unsized = sendingText(a, info);
    assert(unsized.canFind("3 packets") && !unsized.canFind("116,681") && unsized.canFind("log.waitLoaded()"), unsized);
    a.lastRecord = 40;
    info.state = DocumentState(loaded: true, expectsMore: true);
    const stream = sendingText(a, info);
    assert(stream.canFind("attachment 2 of log 3") && stream.canFind("3 packets") && stream.canFind("log.waitRecords(42)")
        && !stream.canFind("log.waitLoaded()"), stream);
}

@("decimalText: every digit, below zero too, no trailing zeros")
unittest
{
    assert(decimalText(20_000, 10_000) == "2" && decimalText(0, 10_000) == "0" && decimalText(7, 1) == "7");
    assert(decimalText(123_456_789, 10_000) == "12345.6789" && decimalText(10_050, 10_000) == "1.005");
    assert(decimalText(-15_000, 10_000) == "-1.5" && decimalText(-5_000, 10_000) == "-0.5");
    assert(decimalText(long.min, 10_000) == "-922337203685477.5808");
}
