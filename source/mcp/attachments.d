//! The tools over the files sent in a log (docs/stories/mcp.md, «Файлы в логе»):
//! list_attachments lists them, what each is and how much of it the log has (a log of a task or a tab of the user,
//! taken by neither: SessionLogs.attachments, openAttachments);
//! save_attachment writes one to a file, whole or not at all (utils/whole_file). Both read
//! the bytes of a file on the thread of the call, opened on the store's thread
//! (Document.openAttachment: the log held from the start of the file till it is closed).
module mcp.attachments;

import domain.attachments : Attachment, AttachmentBytes, AttachmentState;
import mcp.logs : LogInfo, SessionLogs;
import mcp.session : notedResult, Tool, ToolResult;
import std.json : JSONValue;

//! @returns the tools over the files sent in the logs of `logs`
//! @param home - the home folder of the user, for paths starting with ~
Tool[] attachmentTools(SessionLogs logs, string home)
{
    import mcp.arguments : Arguments;
    import mcp.session : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    Tool list = {
        name: "list_attachments", title: "List the files sent in a log",
        description: "List the files sent inside a log (DLT file transfers: trace archives, core dumps, "
            ~ "pictures): the id of each, its name, size, date, how much of it the log has (complete; "
            ~ "incomplete when packets are missing; sending while the log loads; failed when the sender "
            ~ "reported an error), the record that started it and what kind of file it is. The content is "
            ~ "not shown: save_attachment writes a file to disk.",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "logId": {"type": "integer", "description": "Id of the log: of a task (log.id() of a program) or of a tab of the user (list_tabs)"},
            "start": {"type": "integer", "minimum": 0, "default": 0, "description": "First attachment id to list"},
            "limit": {"type": "integer", "minimum": 1, "maximum": 1000, "default": 100,
                "description": "The most attachments to list"}},
            "required": ["logId"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "logId": {"type": "integer"}, "total": {"type": "integer"}, "loading": {"type": "boolean"},
            "carriesFiles": {"type": "boolean"},
            "attachments": {"type": "array", "items": {"type": "object", "properties": {
                "id": {"type": "integer"}, "name": {"type": "string"}, "date": {"type": "string"},
                "size": {"type": "integer"}, "packets": {"type": "integer"}, "received": {"type": "integer"},
                "inTurn": {"type": "integer"}, "state": {"type": "string"}, "record": {"type": "integer"},
                "serial": {"type": "integer"}, "error": {"type": "integer"}, "osError": {"type": "integer"},
                "kind": {"type": "string"}, "logFormat": {"type": "string"}},
                "required": ["id", "name", "state", "record"]}},
            "next": {"type": "integer"}, "renumbered": {"type": "boolean"},
            "notes": {"type": "array", "items": {"type": "string"}}},
            "required": ["logId", "total", "loading", "carriesFiles", "attachments"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => listAttachments(logs, arguments,
            () => context.cancelled),
    };
    Tool save = {
        name: "save_attachment", title: "Save a file sent in a log",
        description: "Save a file sent inside a log (an id from list_attachments) to disk. path is an absolute "
            ~ "file path (~/ for the home folder) or an existing folder, where the file takes its name from the "
            ~ "log. An existing file is replaced only with overwrite: true. An incomplete file is saved from its "
            ~ "start up to its first missing packet, and the answer says so. A file saved that is a log a program "
            ~ "opens: openLog(path).",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "logId": {"type": "integer", "description": "Id of the log: of a task (log.id() of a program) or of a tab of the user (list_tabs)"},
            "id": {"type": "integer", "minimum": 0, "description": "Id of the attachment (list_attachments)"},
            "path": {"type": "string", "description": "Absolute path of the file to write, or of a folder"},
            "overwrite": {"type": "boolean", "default": false, "description": "Replace a file that exists"}},
            "required": ["logId", "id", "path"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {
            "logId": {"type": "integer"}, "id": {"type": "integer"}, "path": {"type": "string"},
            "bytes": {"type": "integer"}, "whole": {"type": "boolean"}, "size": {"type": "integer"},
            "kind": {"type": "string"}, "logFormat": {"type": "string"}, "renumbered": {"type": "boolean"},
            "notes": {"type": "array", "items": {"type": "string"}}},
            "required": ["logId", "id", "path", "bytes", "whole"]}`),
        annotations: ToolAnnotations(false, true, true),
        run: (const JSONValue arguments, CallContext context) => saveAttachment(logs, home, arguments,
            () => context.cancelled, (double done, double total) { context.progress(done, total); }),
    };
    return [list, save];
}

// The answer of list_attachments; it stops once `cancelled` (each file reads a few packets)
private ToolResult listAttachments(SessionLogs logs, const JSONValue arguments, scope bool delegate() cancelled)
{
    import mcp.session : ToolError;
    import mcp.arguments : Arguments;
    import mcp.logs : loadStatus;
    import std.algorithm.comparison : max, min;
    import std.format : format;

    auto args = Arguments(arguments, ["logId", "start", "limit"]);
    const id = cast(uint) args.integer("logId", 1, uint.max);
    const start = cast(size_t) args.integer("start", 0, 0, long.max);
    const limit = cast(size_t) args.capped("limit", 100, 1, 1000);
    LogInfo info;
    bool carriesFiles;
    const list = logs.attachments(id, info, carriesFiles);
    const total = list.length;
    // By id: the files of a stream whose ring let go of the first ones begin past 0
    const first = total ? list[0].id : 0;

    JSONValue data = ["logId": JSONValue(cast(long) id), "total": JSONValue(cast(long) total),
        "loading": JSONValue(!info.state.loaded || info.state.expectsMore), "carriesFiles": JSONValue(carriesFiles),
        "attachments": JSONValue(JSONValue[].init)];
    string text, rows, tail;
    if (!carriesFiles)
        text = format!"Log %s has no attachments: format %s doesn't carry files"(id, info.format.name);
    else if (total == 0)
        text = format!"Log %s has no attachments"(id);
    else
    {
        const last = first + total;
        const from = max(start, first);
        const end = min(last, from + limit);
        text = format!"Log %s: %s attachment%s"(id, total, total == 1 ? "" : "s");
        if (from > first || end < last)
            text ~= from < end ? format!", shown [#%s, #%s)"(from, end) : format!", none from #%s"(from);
        // Their first bytes tell their kind: each opened, read and closed in turn
        size_t[] ids;
        foreach (i; from .. end)
            ids ~= i;
        string[] refusals;
        auto files = ids.length ? logs.openAttachments(id, ids, refusals) : null;
        scope (exit)
            foreach (file; files)
                if (file !is null)
                    file.close();
        JSONValue[] items;
        foreach (k, i; ids)
        {
            if (cancelled())
                throw new ToolError("the call was cancelled");
            const a = list[i - first];
            const kind = KindOf(a, headOf(files[k]));
            files[k] = null; // closed by headOf
            rows ~= "\n" ~ attachmentLine(a, kind);
            items ~= attachmentData(a, kind);
        }
        data["attachments"] = JSONValue(items);
        if (end < last)
        {
            tail ~= format!"\nMore: start=%s"(end);
            data["next"] = JSONValue(cast(long) end);
        }
    }
    if (!info.state.loaded)
        tail ~= format!"\nThe log is %s: more attachments may come"(loadStatus(info));
    auto result = notedResult(text, rows, tail, data);
    logs.markSaid(result, info);
    return result;
}

// The bytes KindOf looks at: enough for the detectors to tell a format
private enum size_t kindHead = 4096;

// The first kindHead bytes of `file` (closed then), none for a file not opened or not read
private const(ubyte)[] headOf(AttachmentBytes file)
{
    import domain.attachments : readAttachment;
    import utils.ui_text : UiTextException;

    if (file is null)
        return null;
    try
        return readAttachment(file, kindHead);
    catch (UiTextException)
        return null;
}

// What a file sent in a log is: a kind of file (utils/file_kind) and the format of a log
private struct KindOf
{
    string kind; // null if unknown
    string logFormat; // the name of the format that reads it, null if none

    //! @param head - the first bytes of `a` (kindHead at most), none if they can't be read
    this(in Attachment a, const(ubyte)[] head)
    {
        import formats.registry : detectStructuredFormat;
        import utils.file_kind : fileKind, fileKindHead;

        kind = fileKind(head[0 .. (head.length < fileKindHead ? head.length : fileKindHead)], a.name);
        if (auto format = detectStructuredFormat(a.name, head))
            logFormat = format.info.name;
    }
}

// A file as a line of list_attachments: `#0 | name | size | date | state | record #N | kind`
private string attachmentLine(in Attachment a, in KindOf kind)
{
    import std.format : format;

    auto line = format!"#%s | %s | %s | %s | %s | record #%s"(a.id, a.name.length ? a.name
        : format!"name unknown: its start is not in the log (serial %s)"(a.serial),
        a.packets || a.size || a.state == AttachmentState.complete ? format!"%,d bytes"(a.size) : "size unknown",
        trimmed(a.date).length ? trimmed(a.date) : "date unknown", stateText(a), a.record);
    if (kind.logFormat.length)
        line ~= format!" | a %s log: save it and open it with openLog(path)"(kind.logFormat);
    else if (kind.kind.length)
        line ~= " | " ~ kind.kind;
    return line;
}

// How much of a file the log has: `complete, 3 of 3 packets`
private string stateText(in Attachment a)
{
    import std.format : format;

    string came = a.packets || a.state == AttachmentState.complete ? format!"%,d of %,d packets"(a.inTurn, a.packets)
        : a.inTurn ? format!"%,d packets"(a.inTurn)
        : format!"%,d packet%s came, none from the start"(a.received, a.received == 1 ? "" : "s");
    final switch (a.state)
    {
    case AttachmentState.complete:
        return "complete, " ~ came;
    case AttachmentState.sending:
        return "sending, " ~ came ~ " so far";
    case AttachmentState.incomplete:
        return "incomplete, " ~ came;
    case AttachmentState.failed:
        return format!"failed: the sender reported error %s (system error %s), "(a.error, a.osError) ~ came;
    }
}

// The fields of a file in the data of list_attachments
private JSONValue attachmentData(in Attachment a, in KindOf kind)
{
    import std.conv : to;

    JSONValue item = ["id": JSONValue(cast(long) a.id), "name": JSONValue(a.name), "date": JSONValue(trimmed(a.date)),
        "size": JSONValue(cast(long) a.size), "packets": JSONValue(cast(long) a.packets), "received": JSONValue(cast(long) a.received),
        "inTurn": JSONValue(cast(long) a.inTurn), "state": JSONValue(a.state.to!string), "record": JSONValue(cast(long) a.record)];
    if (a.hasSerial)
        item["serial"] = JSONValue(cast(long) a.serial);
    if (a.state == AttachmentState.failed)
    {
        item["error"] = JSONValue(a.error);
        item["osError"] = JSONValue(a.osError);
    }
    if (kind.kind.length)
        item["kind"] = JSONValue(kind.kind);
    if (kind.logFormat.length)
        item["logFormat"] = JSONValue(kind.logFormat);
    return item;
}

// A text the sender wrote, without the spaces and line ends around it
private string trimmed(string text)
{
    import std.string : strip;

    return text.strip;
}

// The answer of save_attachment; the writing stops once `cancelled`, `progress` is told
// of it about once a second
package ToolResult saveAttachment(SessionLogs logs, string home, const JSONValue arguments,
    scope bool delegate() cancelled, scope void delegate(double done, double total) progress)
{
    import core.time : MonoTime, seconds;
    import mcp.arguments : Arguments;
    import mcp.session : ToolError;
    import std.exception : ErrnoException;
    import std.file : exists, FileException, isDir;
    import std.format : format;
    import std.path : buildPath, dirName;
    import utils.ui_text : UiTextException;
    import utils.whole_file : writeWhole;

    auto args = Arguments(arguments, ["logId", "id", "path", "overwrite"]);
    const log = cast(uint) args.integer("logId", 1, uint.max);
    const id = cast(size_t) args.integer("id", 0, long.max);
    auto path = args.path("path", home);
    const overwrite = args.flag("overwrite", false);
    LogInfo info;
    bool carriesFiles;
    const list = logs.attachments(log, info, carriesFiles);
    if (!carriesFiles)
        throw new ToolError(format!"log %s has no attachments: format %s doesn't carry files"(log, info.format.name));
    const first = list.length ? list[0].id : 0;
    if (id < first || id - first >= list.length)
        throw new ToolError(list.length ? format!"log %s has no attachment %s; its attachments: [%s, %s)"(log, id,
            first, first + list.length) : format!"log %s has no attachments"(log));
    const a = list[id - first];
    if (a.state == AttachmentState.sending)
        throw new ToolError(sendingText(a, info));

    if (exists(path) && isDir(path))
        path = buildPath(path, fileNameOf(a));
    else if (!exists(dirName(path)))
        throw new ToolError(format!"the folder %s doesn't exist: give a folder that does"(dirName(path)));
    if (exists(path))
    {
        if (isDir(path))
            throw new ToolError(format!"%s is a folder: give the path of a file, or of the folder to save in"(path));
        if (!overwrite)
            throw new ToolError(format!"%s exists: pass overwrite: true to replace it"(path));
    }

    string[] refusals;
    auto file = logs.openAttachments(log, [id], refusals)[0];
    if (file is null)
        throw new ToolError(format!"can't save attachment %s of log %s: %s"(id, log, refusals[0]));
    scope (exit)
        file.close();
    ulong written;
    ubyte[] head; // its first bytes tell its kind
    auto told = MonoTime.currTime;
    try
        writeWhole(path, (scope write) {
            file.write((const(ubyte)[] bytes) {
                if (head.length < kindHead)
                    head ~= bytes[0 .. (kindHead - head.length < bytes.length ? kindHead - head.length : bytes.length)];
                write(bytes);
                written += bytes.length;
                const now = MonoTime.currTime;
                if (now - told >= 1.seconds)
                {
                    told = now;
                    progress(written, a.size);
                }
            }, cancelled);
            // Stopped before its end: nothing is saved
            if (cancelled())
                throw new ToolError("the call was cancelled");
        });
    catch (UiTextException e)
        throw new ToolError(format!"can't save attachment %s of log %s: %s"(id, log, e.msg));
    catch (FileException e)
        throw new ToolError(format!"can't write %s: %s"(path, e.msg));
    catch (ErrnoException e)
        throw new ToolError(format!"can't write %s: %s"(path, e.msg));

    const whole = a.state == AttachmentState.complete;
    const kind = KindOf(a, head);
    auto text = format!"Saved attachment %s of log %s to %s: "(id, log, path);
    if (whole)
        text ~= format!"%,d bytes, the whole file"(written);
    else
    {
        text ~= a.size ? format!"%,d of %,d bytes: the file is incomplete"(written, a.size)
            : format!"%,d bytes: the file is incomplete"(written);
        if (a.packets > a.inTurn)
            text ~= format!", packets [%s, %s) are not in the log"(a.inTurn + 1, a.packets + 1);
        if (a.state == AttachmentState.failed)
            text ~= format!" (the sender reported error %s)"(a.error);
    }
    if (kind.kind.length)
        text ~= " (" ~ kind.kind ~ ")";
    if (kind.logFormat.length)
        text ~= format!"\nIt is a %s log: a program opens it, openLog(path)"(kind.logFormat);
    JSONValue data = ["logId": JSONValue(cast(long) log), "id": JSONValue(cast(long) id), "path": JSONValue(path),
        "bytes": JSONValue(cast(long) written), "whole": JSONValue(whole)];
    if (a.size)
        data["size"] = JSONValue(cast(long) a.size);
    if (kind.kind.length)
        data["kind"] = JSONValue(kind.kind);
    if (kind.logFormat.length)
        data["logFormat"] = JSONValue(kind.logFormat);
    auto result = notedResult(text, null, null, data); // no rows: all of the text is notes
    logs.markSaid(result, info);
    return result;
}

//! @returns the error of save_attachment for a file still sending while the log loads:
//!   how much of it came, how long the load has left
string sendingText(in Attachment a, in LogInfo info)
{
    import mcp.logs : loadStatus;
    import std.format : format;

    const came = a.packets ? format!"%,d of %,d packets"(a.inTurn, a.packets) : format!"%,d packets"(a.received);
    return format!"attachment %s of log %s is still sending: %s so far; the log is %s: call again once it has loaded"(
        a.id, info.id.toInt, came, loadStatus(info));
}

//! @returns the name of a file the log gave (a path maybe, of any system), fit for a file
//!   of any system: its last part, the characters a file name can't have replaced by `_`,
//!   no dot or space at its end, a device name of Windows behind `_`; `attachment-<id>` if
//!   nothing is left
string fileNameOf(in Attachment a)
{
    import std.format : format;
    import std.string : strip;

    size_t from = a.name.length;
    while (from > 0 && a.name[from - 1] != '/' && a.name[from - 1] != '\\')
        --from;
    char[] name = a.name[from .. $].dup;
    foreach (ref c; name)
        if (c < ' ' || c == 0x7F || c == '<' || c == '>' || c == ':' || c == '"' || c == '|' || c == '?' || c == '*')
            c = '_';
    // Windows: no dot or space at the end, no device name (CON, NUL, COM1, ...) before a dot
    while (name.length && (name[$ - 1] == '.' || name[$ - 1] == ' '))
        name = name[0 .. $ - 1];
    if (name.strip.length == 0)
        return format!"attachment-%s"(a.id);
    if (isDeviceName(name))
        return "_" ~ name.idup;
    return name.idup;
}

// The name is one Windows keeps for a device whatever its extension: `nul`, `COM1.txt`
private bool isDeviceName(const(char)[] name) pure @safe
{
    import std.algorithm.searching : canFind, countUntil;
    import std.uni : toUpper;

    static immutable devices = ["CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7",
        "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"];
    const dot = name.countUntil('.');
    return devices.canFind(toUpper(dot < 0 ? name : name[0 .. dot]));
}

version (unittest)
{
    import formats.dlt.testing_utils : VerboseArgs, buildDltMessage;
    import mcp.session : CallContext, ToolError;
    import mcp.tool_testing : ToolFixture, errorOf;
    import std.json : parseJSON;

    // True if a file being written (utils/whole_file: "<name>.<random>.part") is left in `folder`
    private bool partLeft(string folder)
    {
        import std.algorithm.searching : any, endsWith;
        import std.file : dirEntries, SpanMode;

        return dirEntries(folder, SpanMode.shallow).any!(e => e.name.endsWith(".part"));
    }

    // A DLT log: an LZ4 file of 7 bytes in 3 packets (record 1); a file whose start is not
    // in the log (serial 9); a whole file of no bytes; a file of 3 packets of which 2 came
    private ubyte[] attachmentsLog(string firstName = "logs/a.tar.lz4")
    {
        ubyte[] data = buildDltMessage();
        data ~= VerboseArgs().str("FLST").u32(7).str(firstName).u32(7).str("Mon Nov  3 10:19:51 2025\n").u32(3)
            .u32(3).str("FLST").record();
        data ~= VerboseArgs().str("FLDA").u32(7).u32(1).raw([0x04, 0x22, 0x4D]).str("FLDA").record();
        data ~= buildDltMessage();
        data ~= VerboseArgs().str("FLDA").u32(7).u32(2).raw([0x18, 5, 6]).str("FLDA").record();
        data ~= VerboseArgs().str("FLDA").u32(7).u32(3).raw([7, 0, 0]).str("FLDA").record();
        data ~= VerboseArgs().str("FLFI").u32(7).str("FLFI").record();
        data ~= VerboseArgs(false).str("FLDA").u32(9).u32(5).raw([1]).str("FLDA").record();
        data ~= VerboseArgs().str("FLST").u32(8).str("empty").u32(0).str("today").u32(0).u32(3).str("FLST").record();
        data ~= VerboseArgs().str("FLFI").u32(8).str("FLFI").record();
        data ~= VerboseArgs().str("FLST").u32(6).str("part.bin").u32(9).str("today").u32(3).u32(3).str("FLST").record();
        data ~= VerboseArgs().str("FLDA").u32(6).u32(1).raw([1, 2, 3]).str("FLDA").record();
        data ~= VerboseArgs().str("FLDA").u32(6).u32(2).raw([4, 5, 6]).str("FLDA").record();
        return data;
    }

    private struct Fixture
    {
        ToolFixture f;
        Tool[] tools;

        static Fixture make(string name)
        {
            Fixture x;
            x.f = ToolFixture.make(name);
            x.tools = attachmentTools(x.f.logs, x.f.folder);
            return x;
        }

        ToolResult call(string name, string arguments)
        {
            foreach (tool; tools)
                if (tool.name == name)
                    return tool.run(parseJSON(arguments), CallContext.init);
            assert(false, name);
        }
    }
}

@("list_attachments: each file with its name, size, date, state, record and kind")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto x = Fixture.make("list_attachments");
    scope (exit)
        x.f.close();
    const log = x.f.openComplete("a.dlt", attachmentsLog()).to!string;
    const r = x.call("list_attachments", `{"logId": ` ~ log ~ `}`);
    assert(!r.isError);
    assert(r.text.canFind("Log " ~ log ~ ": 4 attachments"), r.text);
    assert(r.text.canFind("#0 | logs/a.tar.lz4 | 7 bytes | Mon Nov  3 10:19:51 2025 | complete, 3 of 3 packets | record #1 | LZ4 archive"), r.text);
    assert(r.text.canFind("#1 | name unknown: its start is not in the log (serial 9) | size unknown | date unknown | incomplete, 1 packet came, none from the start | record #7"), r.text);
    assert(r.text.canFind("#2 | empty | 0 bytes | today | complete, 0 of 0 packets | record #8"), r.text);
    assert(r.text.canFind("#3 | part.bin | 9 bytes | today | incomplete, 2 of 3 packets | record #10"), r.text);
    const data = r.structured;
    assert(data["total"].integer == 4 && !data["loading"].boolean && data["carriesFiles"].boolean);
    const first = data["attachments"][0];
    assert(first["name"].str == "logs/a.tar.lz4" && first["size"].integer == 7 && first["state"].str == "complete");
    assert(first["record"].integer == 1 && first["kind"].str == "LZ4 archive" && first["date"].str == "Mon Nov  3 10:19:51 2025");
    assert(data["attachments"][1]["serial"].integer == 9);

    const page = x.call("list_attachments", `{"logId": ` ~ log ~ `, "start": 1, "limit": 2}`);
    assert(page.structured["attachments"].array.length == 2 && page.structured["next"].integer == 3);
    assert(page.text.canFind("More: start=3"), page.text);
    assert(!page.text.canFind("#0 |") && page.text.canFind("#2 |") && !page.text.canFind("#3 |"));
}

@("list_attachments: a log whose format carries no files, a log without any")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto x = Fixture.make("list_attachments_none");
    scope (exit)
        x.f.close();
    const text = x.f.openText(3);
    const r = x.call("list_attachments", `{"logId": ` ~ text ~ `}`);
    assert(r.text.canFind("Log " ~ text ~ " has no attachments: format") && r.text.canFind("doesn't carry files"), r.text);
    assert(!r.structured["carriesFiles"].boolean && r.structured["total"].integer == 0);

    const dlt = x.f.open("plain.dlt", buildDltMessage() ~ buildDltMessage()).to!string;
    const none = x.call("list_attachments", `{"logId": ` ~ dlt ~ `}`);
    assert(none.text == "Log " ~ dlt ~ " has no attachments", none.text);
    assert(errorOf({ x.call("list_attachments", `{"logId": 99}`); }).canFind("no log with id 99"));
}

@("save_attachment: to a file, to a folder by its name in the log; an existing file only with overwrite")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : exists, mkdir, read, write;
    import std.path : buildPath;

    auto x = Fixture.make("save_attachment");
    scope (exit)
        x.f.close();
    const log = x.f.openComplete("a.dlt", attachmentsLog()).to!string;
    const target = buildPath(x.f.folder, "out.lz4");
    const r = x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 0, "path": "` ~ target ~ `"}`);
    assert(!r.isError);
    assert(cast(const(ubyte)[]) read(target) == [0x04, 0x22, 0x4D, 0x18, 5, 6, 7]);
    assert(r.text.canFind("Saved attachment 0 of log " ~ log ~ " to " ~ target ~ ": 7 bytes, the whole file (LZ4 archive)"), r.text);
    assert(r.structured["bytes"].integer == 7 && r.structured["whole"].boolean && r.structured["path"].str == target);

    assert(errorOf({ x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 0, "path": "` ~ target ~ `"}`); })
        .canFind("exists: pass overwrite: true to replace it"));
    write(target, "old");
    x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 2, "path": "` ~ target ~ `", "overwrite": true}`);
    assert(read(target).length == 0, "replaced by the file of no bytes");

    const folder = buildPath(x.f.folder, "saved");
    mkdir(folder);
    const intoFolder = x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 0, "path": "` ~ folder ~ `"}`);
    assert(exists(buildPath(folder, "a.tar.lz4")), "named by the last part of its name in the log");
    assert(intoFolder.structured["path"].str == buildPath(folder, "a.tar.lz4"));

    const home = x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 0, "path": "~/home.lz4"}`);
    assert(exists(buildPath(x.f.folder, "home.lz4")), "~ is the home folder");

    assert(errorOf({ x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 0, "path": "rel/a.bin"}`); }).canFind("relative"));
    assert(errorOf({ x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 0, "path": "`
        ~ buildPath(x.f.folder, "no", "such", "a.bin") ~ `"}`); }).canFind("doesn't exist"));
    assert(errorOf({ x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 4, "path": "` ~ target ~ `"}`); })
        .canFind("log " ~ log ~ " has no attachment 4; its attachments: [0, 4)"));
}

@("save_attachment: an incomplete file up to its first missing packet; nothing of a file without its start")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : exists, read;
    import std.path : buildPath;

    auto x = Fixture.make("save_attachment_incomplete");
    scope (exit)
        x.f.close();
    const log = x.f.openComplete("a.dlt", attachmentsLog()).to!string;
    const part = buildPath(x.f.folder, "part.bin");
    const r = x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 3, "path": "` ~ part ~ `"}`);
    assert(cast(const(ubyte)[]) read(part) == [1, 2, 3, 4, 5, 6]);
    assert(r.text.canFind("6 of 9 bytes: the file is incomplete, packets [3, 4) are not in the log"), r.text);
    assert(!r.structured["whole"].boolean && r.structured["size"].integer == 9);

    const none = buildPath(x.f.folder, "none.bin");
    assert(errorOf({ x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 1, "path": "` ~ none ~ `"}`); })
        .canFind("doesn't have the start of this file"));
    assert(!exists(none) && !partLeft(x.f.folder));
}

@("save_attachment: a call cancelled while it writes leaves no file and no .part")
unittest
{
    import std.conv : to;
    import std.file : exists;
    import std.path : buildPath;

    auto x = Fixture.make("save_attachment_cancel");
    scope (exit)
        x.f.close();
    const log = x.f.openComplete("a.dlt", attachmentsLog()).to!string;
    const target = buildPath(x.f.folder, "a.lz4");
    bool cancelled;
    assert(errorOf({
        saveAttachment(x.f.logs, x.f.folder, parseJSON(`{"logId": ` ~ log ~ `, "id": 0, "path": "` ~ target ~ `"}`),
            () => cancelled, (double done, double total) {});
    }) is null);
    assert(exists(target));
    cancelled = true;
    const again = buildPath(x.f.folder, "b.lz4");
    assert(errorOf({
        saveAttachment(x.f.logs, x.f.folder, parseJSON(`{"logId": ` ~ log ~ `, "id": 0, "path": "` ~ again ~ `"}`),
            () => cancelled, (double done, double total) {});
    }) == "the call was cancelled");
    assert(!exists(again) && !partLeft(x.f.folder));
}

@("save_attachment: a log saved from a log is said to open with openLog")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.path : buildPath;

    auto x = Fixture.make("save_attachment_log");
    scope (exit)
        x.f.close();
    // A file whose bytes are a DLT log of one message, in one packet
    const inner = buildDltMessage();
    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(1).str("inner.dlt").u32(cast(uint) inner.length).str("today").u32(1)
        .u32(4096).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(1).u32(1).raw(inner).str("FLDA").record();
    data ~= VerboseArgs().str("FLFI").u32(1).str("FLFI").record();
    const log = x.f.open("outer.dlt", data).to!string;
    const listed = x.call("list_attachments", `{"logId": ` ~ log ~ `}`);
    assert(listed.text.canFind("a DLT log: save it and open it with openLog(path)"), listed.text);
    const r = x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 0, "path": "` ~ x.f.folder ~ `"}`);
    assert(r.text.canFind("It is a DLT log: a program opens it, openLog(path)"), r.text);
}

@("sendingText: how much of the file came and how long the load has left")
unittest
{
    import domain.document_id : DocumentId;
    import std.algorithm.searching : canFind;

    Attachment a;
    a.id = 2;
    a.inTurn = 32_590;
    a.received = 32_590;
    a.packets = 116_681;
    a.state = AttachmentState.sending;
    LogInfo info;
    info.id = DocumentId(3);
    info.state.totalBytes = 400;
    info.state.loadedBytes = 100;
    import core.time : seconds;

    info.elapsed = 4.seconds;
    assert(sendingText(a, info) == "attachment 2 of log 3 is still sending: 32,590 of 116,681 packets so far; "
        ~ "the log is loading 25%, about 12 s left: call again once it has loaded", sendingText(a, info));
    a.packets = 0; // its start is not in the log
    a.inTurn = 0;
    a.received = 3;
    assert(sendingText(a, info).canFind("still sending: 3 packets so far;"), sendingText(a, info));
}

@("fileNameOf: the last part of the name of any system, characters a file can't have replaced")
unittest
{
    Attachment a;
    a.id = 4;
    a.name = "/var/log/trace.tar.lz4";
    assert(fileNameOf(a) == "trace.tar.lz4");
    a.name = `C:\dumps\core.1`;
    assert(fileNameOf(a) == "core.1");
    a.name = "a:b*c?.txt";
    assert(fileNameOf(a) == "a_b_c_.txt");
    a.name = "";
    assert(fileNameOf(a) == "attachment-4");
    a.name = "/tmp/..";
    assert(fileNameOf(a) == "attachment-4");
    a.name = "x\n";
    assert(fileNameOf(a) == "x_");
    a.name = "nul";
    assert(fileNameOf(a) == "_nul", "a device name of Windows");
    a.name = "/tmp/Com1.txt";
    assert(fileNameOf(a) == "_Com1.txt");
    a.name = "report. .";
    assert(fileNameOf(a) == "report", "no dot or space at the end");
    a.name = "console.log";
    assert(fileNameOf(a) == "console.log");
}

@("list_attachments, save_attachment: the data says in notes what the text says besides the files")
unittest
{
    import mcp.tool_testing : notesOf;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.path : buildPath;

    auto x = Fixture.make("attachment_notes");
    scope (exit)
        x.f.close();
    const log = x.f.openComplete("a.dlt", attachmentsLog()).to!string;
    assert(notesOf(x.call("list_attachments", `{"logId": ` ~ log ~ `, "start": 1, "limit": 2}`)) == ["Log " ~ log
        ~ ": 4 attachments, shown [#1, #3)", "More: start=3"]);
    const saved = notesOf(x.call("save_attachment", `{"logId": ` ~ log ~ `, "id": 3, "path": "`
        ~ buildPath(x.f.folder, "part.bin") ~ `"}`));
    assert(saved.length == 1 && saved[0].canFind("the file is incomplete, packets [3, 4) are not in the log"), saved[0]);
}
