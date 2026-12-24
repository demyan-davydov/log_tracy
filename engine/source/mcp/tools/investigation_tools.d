//! The tools of the investigations of a server, shared by its clients (docs/stories/scripts.md, the plan of investigations):
//! create_investigation makes the scope the programs of run_script run in, list_investigations tells the investigations
//! with their goals, logs and fields (what each field is, its weight, whether it is stale: its log let go or read
//! anew), close_investigation lets an investigation, its fields and its logs go (Investigations.close; those of a run
//! still going once it ends), close_log one log of an investigation (Investigations.closeLog), naming its fields of the
//! log. list_investigations gives the
//! result of each investigation, by a name the whole of it, of one not open too, and the names of those not open that left one; create_investigation says one is left of
//! the name, close_investigation that none is given or that it may be of the past (InvestigationResults, written by
//! mcp/tools/result_tools). The investigations are Investigations', their fields InvestigationFields', their logs InvestigationLogs'.
module mcp.tools.investigation_tools;

import domain.document_id : DocumentId;
import log_script.script_result : ScriptResult;
import mcp.findings : Findings;
import mcp.investigation_results : InvestigationResult, InvestigationResults;
import mcp.log_info : LogInfo;
import mcp.tool_texts : toolText;
import mcp.logs : InvestigationLogs;
import mcp.tools.result_tools : resultData, resultLine, resultLineData, resultSchema, resultText;
import mcp.tools.script_answer : cutText;
import mcp.time_text : wallTimeText;
import mcp.investigations : checkInvestigationName, LogClosing, quoted, quotedNames, Investigations, investigationNameChars,
    investigationNameSchema;
import mcp.investigation_info : InvestigationInfo;
import mcp.caller : Caller, clientText;
import mcp.tool : CallContext, Tool, ToolResult;
import mcp.investigation_id : InvestigationId;
import mcp.investigation_fields : Released, InvestigationField, InvestigationFields;
import std.datetime.systime : SysTime;
import std.json : JSONValue;

//! The fields of an object list_investigations names, and the characters of each
private enum size_t fieldsListed = 10, fieldChars = 40;

// The investigations not open list_investigations names for the results they left
private enum size_t leftNamed = 10;

//! @returns the tools create_investigation, list_investigations, close_investigation and close_log over
//!   `investigations` and their fields (Investigations.fields), the logs of the server `logs` telling which fields are
//!   no longer of a log there; `results` are what the investigations came to, naming the findings of `findings`
Tool[] investigationTools(InvestigationLogs logs, Investigations investigations, Findings findings,
    InvestigationResults results)
{
    import mcp.call_journal : InvestigationStep;
    import mcp.tool : ToolAnnotations;
    import std.json : parseJSON;

    Tool create = {
        name: "create_investigation", title: "Create an investigation",
        description: toolText!"create_investigation",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "name": ` ~ investigationNameSchema("A short name: " ~ investigationNameChars) ~ `,
            "goal": {"type": "string", "maxLength": 300,
                "description": "What the investigation is to find out, one sentence, in the language of your conversation with the user"}},
            "required": ["name", "goal"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"name": {"type": "string"},
            "goal": {"type": "string"}, "created": {"type": "string"},
            "notes": {"type": "array", "items": {"type": "string"}}}, "required": ["name", "goal"]}`),
        investigationArgument: "name", investigationStep: InvestigationStep.opens,
        annotations: ToolAnnotations(false, false, false),
        run: (const JSONValue arguments, CallContext context) => createInvestigation(investigations, results, arguments,
            context.caller),
    };
    Tool list = {
        name: "list_investigations", title: "List the investigations",
        description: toolText!"list_investigations",
        inputSchema: parseJSON(`{"type": "object", "properties": {"name": {"type": "string",
            "description": "Only this investigation, with the whole of its result; one not open too, while its result is kept"}}}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"investigations": {"type": "array", "items": {
            "type": "object", "properties": {"name": {"type": "string"}, "goal": {"type": "string"},
                "created": {"type": "string"}, "lastRun": {"type": "string"}, "lastCallBy": {"type": "string"},
                "lastCallAt": {"type": "string"}, "bytes": {"type": "integer"},
                "open": {"type": "boolean", "description": "given if false: closed, or no longer remembered by the server; its result is left"},
                "result": ` ~ resultSchema ~ `,
                "logs": {"type": "array", "items": {"type": "object", "properties": {"logId": {"type": "integer"},
                    "path": {"type": "string"}, "format": {"type": "string"}, "records": {"type": "integer"}, "loading": {"type": "boolean"},
                    "status": {"type": "string", "enum": ["lost", "failed"], "description": "given if no more of it will load"}}}},
                "fields": {"type": "array", "items": {"type": "object", "properties": {
                    "name": {"type": "string"}, "kind": {"type": "string"}, "logId": {"type": "integer"},
                    "count": {"type": "integer"}, "value": {"type": "number"},
                    "parts": {"type": "array", "items": {"type": "string"}}, "number": {"type": "integer"},
                    "utc": {"type": "string"}, "bytes": {"type": "integer"}, "stale": {"type": "boolean"},
                    "why": {"type": "string"}, "follows": {"type": "boolean"}},
                    "required": ["name", "kind", "bytes"]}}},
            "required": ["name", "goal", "fields"]}},
            "resultsLeft": {"type": "array", "items": {"type": "string"},
                "description": "names of investigations not open that left a result, the latest first; read one by name"},
            "bytes": {"type": "integer"}, "limit": {"type": "integer"},
            "notes": {"type": "array", "items": {"type": "string"}}}, "required": ["investigations"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => listInvestigations(logs, investigations, findings,
            results, arguments),
    };
    Tool close = {
        name: "close_investigation", title: "Close an investigation",
        description: toolText!"close_investigation",
        inputSchema: parseJSON(`{"type": "object", "properties": {"name": {"type": "string",
            "description": "The name of the investigation"}}, "required": ["name"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"closed": {"type": "boolean"},
            "fields": {"type": "integer"}, "bytes": {"type": "integer"},
            "logs": {"type": "array", "items": {"type": "integer"}},
            "notes": {"type": "array", "items": {"type": "string"}}}, "required": ["closed"]}`),
        investigationArgument: "name", investigationStep: InvestigationStep.closes,
        annotations: ToolAnnotations(false, true, true),
        run: (const JSONValue arguments, CallContext context) => closeInvestigation(investigations, results,
            arguments),
    };
    Tool closeOne = {
        name: "close_log", title: "Close a log of an investigation",
        description: toolText!"close_log",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "investigation": {"type": "string", "description": "The name of the investigation"},
            "logId": {"type": "integer", "description": "Id of the log (log.id() of a program, list_investigations)"}},
            "required": ["investigation", "logId"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"logId": {"type": "integer"},
            "investigation": {"type": "string"}, "letGo": {"type": "boolean"}, "afterRun": {"type": "boolean"},
            "investigationClosed": {"type": "boolean", "description": "the investigation was closed meanwhile: the log goes with it"},
            "takenAgain": {"type": "boolean", "description": "a run of the investigation took the log again"},
            "heldBy": {"type": "array", "items": {"type": "string"}},
            "fields": {"type": "array", "items": {"type": "string"}},
            "notes": {"type": "array", "items": {"type": "string"}}}, "required": ["logId", "investigation"]}`),
        investigationArgument: "investigation",
        annotations: ToolAnnotations(false, true, true),
        run: (const JSONValue arguments, CallContext context) => closeLog(logs, investigations, arguments,
            context.caller),
    };
    return [create, list, close, closeOne];
}

// The answer of create_investigation
private ToolResult createInvestigation(Investigations investigations, InvestigationResults results, const JSONValue arguments,
    Caller caller)
{
    import mcp.tools.arguments : Arguments;
    import mcp.tool : notedResult;
    import std.format : format;

    auto args = Arguments(arguments, ["name", "goal"]);
    // Asked before: the creation forgets the name closed. A creation between the two by another client is told as
    // this one
    const userClosed = investigations.closedByUser(args.text("name"));
    const before = results.find(args.text("name")); // read before the creation marks it as of the past
    const made = investigations.create(args.text("name"), args.text("goal"), caller);
    const name = quoted(made.name);
    JSONValue data = ["name": JSONValue(made.name), "goal": JSONValue(made.goal),
        "created": JSONValue(wallTimeText(made.created))];
    const note = userClosed ? format!"\nThe user closed investigation %s in Log Tracy before: check that the user wants it again"(name) : "";
    const resultNote = before.isNull ? "" : format!"\nAn earlier investigation %s left a result, which stays till you set another: %s"(name,
        resultLine(before.get));
    return notedResult(format!"Investigation %s created: %s"(name, made.goal), "",
        format!"\nRun programs in it: run_script with investigation %s; what a program keeps for the next is a field of it, investigation.<name>"(
            name) ~ "\nAt the end of the investigation you must call set_investigation_result, before you answer: what it came to, what you checked and what you did not"
            ~ note ~ resultNote, data);
}

// The answer of list_investigations
private ToolResult listInvestigations(InvestigationLogs logs, Investigations investigations, Findings findings,
    InvestigationResults results, const JSONValue arguments)
{
    import mcp.log_texts : bytesText, logLine, logLineData;
    import mcp.tool : notedResult;
    import mcp.tools.arguments : Arguments;
    import std.algorithm.comparison : min;
    import std.algorithm.iteration : filter, map;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.datetime.systime : SysTime;
    import std.format : format;

    auto fields = investigations.fields;
    auto args = Arguments(arguments, ["name"]);
    const named = args.text("name", null); // empty: all of them
    // Before the investigations: one made since is then among those open, not among those that left a result
    auto kept = results.list;
    const all = investigations.list.filter!(i => named.length == 0 || i.name == named).array;
    if (named.length && all.length == 0)
        return resultOfNotOpen(investigations, results, findings, named);
    const left = named.length ? null : resultsLeft(kept, all);
    const shownLeft = left[0 .. min($, leftNamed)];
    const leftNote = left.length ? format!"\nResults left by investigations not open (name gives one): %s%s"(quotedNames(shownLeft),
        left.length > leftNamed ? format!" and %s more"(left.length - leftNamed) : "") : "";
    // The answer `data` with the names of those not open
    JSONValue withLeft(JSONValue data)
    {
        if (shownLeft.length)
            data["resultsLeft"] = shownLeft.dup;
        return data;
    }

    auto limit = JSONValue(cast(long) fields.maxBytes);
    if (all.length == 0)
        return notedResult("No investigations: create one with create_investigation (a name and its goal), then run programs in it",
            "", leftNote, withLeft(JSONValue(["investigations": JSONValue(JSONValue[].init), "bytes": JSONValue(0L), "limit": limit])));
    uint[uint] generations; // of the logs open
    const open = logs.list;
    foreach (ref info; open)
        generations[info.id.toInt] = info.generation;
    string rows;
    JSONValue[] items;
    foreach (ref investigation; all)
    {
        JSONValue item = ["name": JSONValue(investigation.name), "goal": JSONValue(investigation.goal),
            "created": JSONValue(wallTimeText(investigation.created))];
        rows ~= format!"\n%s: %s (created %s"(quoted(investigation.name), investigation.goal, wallTimeText(investigation.created));
        if (investigation.lastRun != SysTime.init)
        {
            item["lastRun"] = wallTimeText(investigation.lastRun);
            rows ~= ", last run " ~ wallTimeText(investigation.lastRun);
        }
        // Who called it last: a hint for a client to tell its own among those of others
        const by = clientText(investigation.lastCaller.client);
        item["lastCallAt"] = wallTimeText(investigation.lastCallAt);
        rows ~= "; last call " ~ (by.length ? "by " ~ by ~ " " : "") ~ "at " ~ wallTimeText(investigation.lastCallAt);
        if (by.length)
            item["lastCallBy"] = by;
        rows ~= ")";
        const result = results.find(investigation.name);
        if (!result.isNull)
        {
            // After the result: a finding it names is there, or removed
            const findingIds = named.length ? findings.ids : null;
            item["result"] = named.length ? resultData(result.get, findingIds) : resultLineData(result.get);
            rows ~= "\n  result: " ~ (named.length ? resultText(result.get, findingIds) : resultLine(result.get));
        }
        JSONValue[] held;
        foreach (ref info; open)
            if (info.owners.canFind(investigation.id))
            {
                held ~= logLineData(info);
                rows ~= "\n  " ~ logLine(info);
            }
        item["logs"] = JSONValue(held);
        size_t bytes;
        JSONValue[] described;
        const own = fields.list(investigation.id);
        foreach (ref field; own)
        {
            const one = describeField(field, generations);
            described ~= one.item;
            rows ~= format!"\n  %s: %s, %s"(field.name, one.what, bytesText(field.bytes));
            bytes += field.bytes;
        }
        if (own.length == 0)
            rows ~= "\n  no fields";
        item["fields"] = JSONValue(described);
        item["bytes"] = cast(long) bytes;
        items ~= item;
    }
    const total = fields.bytes;
    return notedResult(format!"%s investigation%s, their fields %s of %s"(all.length, all.length == 1 ? "" : "s",
        bytesText(total), bytesText(fields.maxBytes)), rows, leftNote, withLeft(JSONValue(["investigations": JSONValue(items),
        "bytes": JSONValue(cast(long) total), "limit": limit])));
}

// The names of the investigations that left one of `results` (in the order set) and are not among `open`, the one
// set last first
private string[] resultsLeft(InvestigationResult[] results, in InvestigationInfo[] open)
{
    import std.algorithm.iteration : filter, map;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.range : retro;

    return results.retro.map!(r => r.investigation).filter!(name => !open.canFind!(i => i.name == name)).array;
}

// The answer of list_investigations of the investigation `name` alone, not open (closed, or no longer remembered by the
// server): the result it left, the findings it names looked up in `findings`. Throws ToolError if it left none: why
// it is not there; and if another client made it since the list was taken
private ToolResult resultOfNotOpen(Investigations investigations, InvestigationResults results, Findings findings,
    string name)
{
    import mcp.tool : notedResult;
    import mcp.tool_error : ToolError;
    import std.format : format;

    const result = results.find(name);
    if (result.isNull)
        cast(void) investigations.idOf(name); // throws why there is none
    if (result.isNull || investigations.openId(name) != InvestigationId.init)
        throw new ToolError(format!"investigation %s was made this moment: ask again"(quoted(name)));
    const findingIds = findings.ids; // after the result: one it names is there, or removed
    JSONValue item = ["name": JSONValue(name), "goal": JSONValue(result.get.goal),
        "open": JSONValue(false), "fields": JSONValue(JSONValue[].init),
        "result": resultData(result.get, findingIds)];
    return notedResult(format!"Investigation %s is not open; its result is kept"(quoted(name)),
        "\n  result: " ~ resultText(result.get, findingIds), "", JSONValue(["investigations": JSONValue([item])]));
}

// What close_investigation says of the result of the investigation `name` it closed, a line after a "\n": none, or one
// that may be of the past (wentOn); empty if there is nothing to say. Said, not asked for: a close is never refused for it
private string resultReminder(InvestigationResults results, string name)
{
    const result = results.find(name);
    if (result.isNull)
        return "\nIt has no result for the user: say what it came to with set_investigation_result, taken after the close too";
    return result.get.wentOn ? "\nIts result may be of the past, set before its last programs or before it was made again: if it changed, set it again with set_investigation_result, taken after the close too"
        : "";
}

// The answer of close_investigation: its logs let go now if no run of it goes on, else by the last run as it ends
private ToolResult closeInvestigation(Investigations investigations, InvestigationResults results,
    const JSONValue arguments)
{
    import mcp.investigation_id : InvestigationId;
    import mcp.tools.arguments : Arguments;
    import mcp.log_texts : bytesText;
    import mcp.tool : notedResult;
    import std.algorithm.iteration : map;
    import std.format : format;

    auto args = Arguments(arguments, ["name"]);
    const name = args.text("name");
    checkInvestigationName(name);
    const named = quoted(name);
    const closed = investigations.close(name);
    const released = closed.fieldsReleased;
    if (!closed.found)
    {
        const names = investigations.names;
        return notedResult(format!"There is no investigation %s: nothing to close%s"(named, names.length
            ? format!" (the investigations: %s)"(quotedNames(names)) : ""), "", "", JSONValue(["closed": JSONValue(false)]));
    }
    JSONValue data = ["closed": JSONValue(true), "fields": JSONValue(cast(long) released.fields),
        "bytes": JSONValue(cast(long) released.bytes)];
    auto text = format!"Investigation %s closed: %s field%s, %s let go"(named, released.fields,
        released.fields == 1 ? "" : "s", bytesText(released.bytes));
    if (closed.logsAfterRun)
        text ~= "; its logs are let go once its running program ends";
    else
    {
        const gone = closed.logs;
        JSONValue[] ids;
        foreach (ref info; gone)
            ids ~= JSONValue(cast(long) info.id.toInt);
        data["logs"] = JSONValue(ids);
        if (gone.length)
            text ~= format!"; log%s let go: %-(%s, %)"(gone.length == 1 ? "" : "s", gone.map!(i => i.id.toInt));
    }
    return notedResult(text, "", resultReminder(results, name), data);
}

// The answer of close_log once Investigations.closeLog did `closing` for the investigation `investigation` and its log
// `logId`; `after`: the log as the server has it after that, null if it has it no more. Who holds the log is told as
// `after` says, not as the check before saw: a close_investigation or another close_log may have let it go meanwhile, a
// new run of the investigation may have taken it again. `openInvestigations` and `closingInvestigations` (closed, a run
// of theirs going on: Investigations.closing) name those holding it; `fields`, the investigation's fields of the log,
// are said before it went. The cases, their text and the keys of the data beyond logId and investigation:
// - investigationNotOpen: the investigation was closed since the check (close_investigation), the log goes with it: not
// an error; investigationClosed;
// - afterRun: let go once the run ends; afterRun, fields, stale then unless another investigation holds it;
// - letGo, or released and the log gone: no investigation holds it; letGo, fields, stale now;
// - released and held by the investigation again: a run of it took it; takenAgain, fields (not in the text: still the
// investigation's);
// - released and held by others: their names, a closing one said so; heldBy, fields, readable while another investigation holds it
private ToolResult closeLogAnswer(const InvestigationInfo investigation, uint logId, LogClosing closing, const(LogInfo)* after,
    const InvestigationInfo[] openInvestigations, const InvestigationInfo[] closingInvestigations, const string[] fields)
{
    import mcp.tool : notedResult;
    import std.algorithm.iteration : map;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.format : format;

    const named = quoted(investigation.name);
    JSONValue data = ["logId": JSONValue(cast(long) logId), "investigation": JSONValue(investigation.name)];
    if (closing == LogClosing.investigationNotOpen)
    {
        data["investigationClosed"] = true;
        data["letGo"] = false;
        data["afterRun"] = false;
        return notedResult(format!"Investigation %s was closed meanwhile: log %s goes with its other logs"(named, logId), "", "",
            data);
    }
    const afterRun = closing == LogClosing.afterRun;
    const noneHolds = closing == LogClosing.letGo || (closing == LogClosing.released && after is null);
    const takenAgain = closing == LogClosing.released && after !is null && after.owners.canFind(investigation.id);
    string[] heldBy, closingHolders;
    if (closing == LogClosing.released && after !is null)
    {
        foreach (other; openInvestigations)
            if (other.id != investigation.id && after.owners.canFind(other.id))
                heldBy ~= other.name;
        foreach (other; closingInvestigations)
            if (after.owners.canFind(other.id))
                closingHolders ~= other.name;
    }
    heldBy ~= closingHolders;
    data["letGo"] = noneHolds;
    data["afterRun"] = afterRun;
    data["takenAgain"] = takenAgain;
    data["heldBy"] = heldBy.map!(n => JSONValue(n)).array;
    data["fields"] = fields.map!(n => JSONValue(n)).array;
    string text;
    if (afterRun)
        text = format!"Log %s of investigation %s is let go once its running program ends"(logId, named);
    else if (noneHolds)
        text = format!"Log %s let go by investigation %s: no investigation holds it now"(logId, named);
    else if (takenAgain)
        text = format!"Investigation %s let log %s go, and a run of it took it again"(named, logId);
    else
    {
        // A closing holder holds it till its run ends: said, close_log of it would find no investigation
        const one = closingHolders.length == 1;
        const till = format!"till %s running program%s end%s"(one ? "its" : "their", one ? "" : "s", one ? "s" : "");
        const closingSaid = closingHolders.length == 0 ? "" : closingHolders.length == heldBy.length
            ? format!" (closed, %s)"(till) : format!" (%s closed, %s)"(quotedNames(closingHolders), till);
        text = format!"Investigation %s let log %s go; %s hold%s it still%s"(named, logId, heldBy.length ? format!"investigation%s %s"(
            heldBy.length == 1 ? "" : "s", quotedNames(heldBy)) : "other investigations", heldBy.length == 1 ? "s" : "",
            closingSaid);
    }
    if (fields.length && !takenAgain)
        text ~= format!"; its field%s %-(investigation.%s, %) hold%s it: %s"(fields.length == 1 ? "" : "s", fields,
            fields.length == 1 ? "s" : "", noneHolds ? "stale now"
            : afterRun ? "stale then, unless another investigation holds it" : "readable while another investigation holds it");
    return notedResult(text, "", "", data);
}

// The answer of close_log: the investigation lets one log go, now or once its running program ends
private ToolResult closeLog(InvestigationLogs logs, Investigations investigations, const JSONValue arguments,
    Caller caller)
{
    import mcp.tools.arguments : Arguments;
    import mcp.tool_error : ToolError;
    import std.algorithm.iteration : filter, map;
    import std.algorithm.searching : canFind;
    import std.array : array;
    import std.format : format;

    auto args = Arguments(arguments, ["investigation", "logId"]);
    const name = args.text("investigation");
    const logId = cast(uint) args.integer("logId", 1, uint.max);
    checkInvestigationName(name);
    const investigation = investigations.idOf(name);
    const info = logs.info(logId); // no log of the server: told why
    if (!info.owners.canFind(investigation))
    {
        auto own = logs.list.filter!(l => l.owners.canFind(investigation)).map!(l => l.id.toInt).array;
        throw new ToolError(format!"investigation %s doesn't hold log %s; %s"(quoted(name), logId, own.length
            ? format!"its logs: %-(%s, %)"(own) : "it holds no log"));
    }
    // Its fields of the log, said before it goes: a set, a record or spans of it, or the log itself
    const fields = investigations.fields.list(investigation).filter!(f => isOfLog(f.value, logId)).map!(f => f.name).array;
    const closing = investigations.closeLog(investigation, logId, caller); // the investigation checked, not another made since under its name
    const after = logs.list.filter!(l => l.id.toInt == logId).array; // who holds it after that
    return closeLogAnswer(InvestigationInfo(investigation, name), logId, closing, after.length ? &after[0] : null, investigations.list, investigations.closing,
        fields);
}

//! What a field is, as list_investigations tells it: its item of the data and its words
struct FieldDescription
{
    JSONValue item;
    string what;
}

//! @returns what the field `field` is; `generations`: of the logs open, by id, to tell it stale
FieldDescription describeField(in InvestigationField field, const uint[uint] generations)
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.spans : SpanSet;
    import log_algebra.table : Table;
    import log_algebra.time_windows : TimeWindows;
    import log_algebra.value : Moment, Number, Real, RecordRef, Scalar;
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.range : take;
    import mcp.log_texts : realText;
    import utils.iso_time : isoUtcText;
    import std.format : format;
    import std.sumtype : match;

    JSONValue item = ["name": JSONValue(field.name), "bytes": JSONValue(cast(long) field.bytes)];
    string what;
    const of = field.value.logs; // its numbers are of these logs; logsKept below: the other way (isOfLog)

    void single() { field.value.value.value.match!((const ComputedRecords set) {
        const log = set.reading.log.log.toInt, count = set.numbers.length;
        item["kind"] = "records";
        item["logId"] = cast(long) log;
        item["count"] = cast(long) count;
        what = format!"%,d record%s of log %s"(count, count == 1 ? "" : "s", log);
        if (field.value.follows)
        {
            item["follows"] = true;
            what ~= ", goes on with the log";
        }
    }, (const Scalar s) {
        s.match!((const Number n) {
            item["kind"] = "number";
            item["value"] = n.value;
            what = format!"number %s"(n.value);
        }, (const Real r) {
            item["kind"] = "number";
            item["value"] = r.value;
            what = "number " ~ realText(r.value);
        }, (const Moment m) {
            item["kind"] = "time";
            item["utc"] = isoUtcText(m.ns);
            what = "time " ~ isoUtcText(m.ns);
        }, (const RecordRef r) {
            item["kind"] = "record";
            item["logId"] = cast(long) r.log.log.toInt;
            item["number"] = cast(long) r.record;
            what = format!"record #%s of log %s"(r.record, r.log.log.toInt);
        }, (_) {
            item["kind"] = "null";
            what = "null";
        });
    }, (const Table t) {
        item["kind"] = "table";
        item["count"] = cast(long) t.rowCount;
        what = format!"table of %,d row%s, %s field%s"(t.rowCount, t.rowCount == 1 ? "" : "s", t.fields.length,
            t.fields.length == 1 ? "" : "s");
        if (of.length == 1) // of its sets
        {
            item["logId"] = cast(long) of[0].log.toInt;
            what ~= format!" of log %s"(of[0].log.toInt);
        }
    }, (const SpanSet s) {
        const count = s.spans.length;
        item["kind"] = "spans";
        item["count"] = cast(long) count;
        what = format!"%,d span%s"(count, count == 1 ? "" : "s");
        if (of.length == 1) // of one log, as a set of spans of a program is (SpanSet.onlyLog)
        {
            item["logId"] = cast(long) of[0].log.toInt;
            what ~= format!" of log %s"(of[0].log.toInt);
        }
    }, (const TimeWindows w) {
        item["kind"] = "windows";
        item["count"] = cast(long) w.intervals.length;
        what = format!"%,d window%s of time"(w.intervals.length, w.intervals.length == 1 ? "" : "s");
    }); }

    final switch (field.value.kind)
    {
    case ScriptResult.Kind.value:
        single();
        break;
    case ScriptResult.Kind.text:
        item["kind"] = "text";
        what = "a string";
        break;
    case ScriptResult.Kind.flag:
        item["kind"] = "boolean";
        what = field.value.flag ? "true" : "false";
        break;
    case ScriptResult.Kind.log:
        item["kind"] = "log";
        item["logId"] = cast(long) field.value.log.toInt;
        what = "log " ~ field.value.log.toString;
        break;
    case ScriptResult.Kind.array:
    case ScriptResult.Kind.packedArray:
        const count = field.value.length;
        item["kind"] = "array";
        item["count"] = cast(long) count;
        what = format!"array of %,d"(count);
        break;
    case ScriptResult.Kind.object:
    case ScriptResult.Kind.packedObject:
        item["kind"] = "object";
        item["count"] = cast(long) field.value.names.length;
        auto first = field.value.names.take(fieldsListed).map!(n => cutText(n, fieldChars)).array;
        item["parts"] = JSONValue(first.map!(n => JSONValue(n)).array);
        what = format!"object of %-(%s, %)"(first);
        if (field.value.names.length > first.length)
            what ~= format!", … %,d more"(field.value.names.length - first.length);
        break;
    }
    // Stale: its numbers are of a log closed, or read anew since; of an array or an object, one such number
    // fails the reading of the whole
    // (a packed one is plain, ScriptResult.isPlain: no number of a log in it, never stale)
    const whole = field.value.kind == ScriptResult.Kind.array || field.value.kind == ScriptResult.Kind.object;
    foreach (log; of)
    {
        const now = log.log.toInt in generations;
        if (now !is null && *now == log.generation)
            continue;
        item["stale"] = true;
        item["why"] = now is null ? "the log is closed" : "the log was read anew";
        what ~= format!" (log %s %s: %s)"(log.log.toInt, now is null ? "is closed" : "was read anew",
            whole ? "reading it fails for the whole of it" : now is null ? "its numbers are of nothing"
            : "its numbers no longer hold");
        break;
    }
    // A log kept is stale once closed (read anew it is the same log); one inside fails the reading of the whole
    if ("stale" !in item.object)
        foreach (log; logsKept(field.value))
            if (log.toInt !in generations)
            {
                item["stale"] = true;
                item["why"] = "the log is closed";
                what ~= format!" (log %s is closed: %s)"(log.toInt, whole ? "reading it fails for the whole of it"
                    : "it can't be read");
                break;
            }
    return FieldDescription(item, what);
}

// Whether `value` is of the log `id`: the two ways a value is of a log, the numbers of its values (a set, a record,
// spans: ScriptResult.logs) or a log kept itself (logsKept); describeField reads them apart, as each goes stale
// another way
private bool isOfLog(ref const ScriptResult value, uint id)
{
    import std.algorithm.searching : any, canFind;

    return value.logs.any!(l => l.log.toInt == id) || logsKept(value).canFind!(l => l.toInt == id);
}

// The logs (Kind.log) of `value` and of what it holds
private DocumentId[] logsKept(ref const ScriptResult value)
{
    if (value.kind == ScriptResult.Kind.log)
        return [value.log];
    DocumentId[] all;
    foreach (ref item; value.items)
        all ~= logsKept(item);
    return all;
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.value : Datum, EngineValue = Value, Number, Scalar;
    import mcp.investigation_fields : FieldsCommit, InvestigationWrite;
    import mcp.investigation_id : InvestigationId;
    import mcp.tool_testing : errorOf, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.json : parseJSON;

    private ScriptResult setOf(uint log, uint generation, immutable(uint)[] numbers)
    {
        return ScriptResult.of(EngineValue(Datum(ComputedRecords(LogReading(LogRef(DocumentId(log), generation), 100),
            RecordNumbers.of(numbers)))));
    }

    private ScriptResult numberOf(long n)
    {
        return ScriptResult.of(EngineValue(Datum(Scalar(Number(n)))));
    }

    private struct Fixture
    {
        ToolFixture f;
        InvestigationFields fields;
        Investigations investigations;
        InvestigationResults results;
        Findings findings;
        Tool[] tools;

        static Fixture make(string name)
        {
            Fixture x;
            x.f = ToolFixture.make(name);
            x.fields = new InvestigationFields;
            x.investigations = new Investigations(x.fields, &x.f.logs.release, &x.f.logs.releaseOne);
            x.results = new InvestigationResults;
            x.findings = new Findings;
            x.investigations.onWork = &x.results.markWentOn;
            x.tools = investigationTools(x.f.logs, x.investigations, x.findings, x.results);
            return x;
        }

        ToolResult call(string name, string arguments)
        {
            foreach (tool; tools)
                if (tool.name == name)
                    return tool.run(parseJSON(arguments), CallContext.init);
            assert(false, name);
        }

        // The investigation `name`, made if it is not there
        InvestigationId investigation(string name)
        {
            foreach (info; investigations.list)
                if (info.name == name)
                    return info.id;
            return investigations.create(name, "the goal of " ~ name, Caller.init).id;
        }

        // Writes the field `name` of the investigation `of`
        void put(string of, string name, ScriptResult value)
        {
            assert(fields.commit(investigation(of), FieldsCommit(null, [InvestigationWrite(name, false, value)])).ok);
        }
    }
}

@("investigationTools: each tool names the argument of its investigation, for the journal of the window; list_investigations none")
unittest
{
    auto x = Fixture.make("investigation_arguments");
    scope (exit)
        x.f.close();
    import mcp.call_journal : InvestigationStep;

    string[string] named;
    foreach (tool; x.tools)
        named[tool.name] = tool.investigationArgument ~ (tool.investigationStep != InvestigationStep.none ? ":" ~ tool.investigationStep.to!string : "");
    assert(named == ["create_investigation": "name:opens", "list_investigations": "", "close_investigation": "name:closes", "close_log": "investigation"],
        named.to!string);
}

@("create_investigation: made with its goal, the answer says how to run in it; a name taken is an error")
unittest
{
    auto x = Fixture.make("create_investigation");
    scope (exit)
        x.f.close();
    const made = x.call("create_investigation", `{"name": "boot", "goal": "why the ECU restarts"}`);
    assert(!made.isError && made.text.canFind(`"boot"`) && made.text.canFind("why the ECU restarts")
        && made.text.canFind("run_script") && made.text.canFind("investigation.") && made.structured["name"].str == "boot"
        && made.structured["goal"].str == "why the ECU restarts" && made.structured["created"].str.length, made.text);
    assert(x.investigations.names == ["boot"]);
    assert(made.text.canFind("set_investigation_result"), "how it ends");
    assert(errorOf({ x.call("create_investigation", `{"name": "boot", "goal": "another"}`); }).canFind("taken"));
    assert(errorOf({ x.call("create_investigation", `{"name": "net"}`); }).canFind("goal"));
}

@("create_investigation: of a name the user closed, the answer asks to check that the user wants it again")
unittest
{
    import mcp.investigations : ClosedBy;

    auto x = Fixture.make("create_user_closed");
    scope (exit)
        x.f.close();
    x.call("create_investigation", `{"name": "boot", "goal": "why the ECU restarts"}`);
    x.investigations.close("boot", ClosedBy.user);
    const again = x.call("create_investigation", `{"name": "boot", "goal": "why the ECU restarts"}`);
    assert(!again.isError && again.text.canFind(`"boot"`) && again.text.canFind("user closed")
        && again.text.canFind("user wants"), again.text);
    x.investigations.close("boot");
    assert(!x.call("create_investigation", `{"name": "boot", "goal": "g"}`).text.canFind("user closed"),
        "closed by the model: no note");
}

version (unittest) private InvestigationResult resultOf(string name)
{
    import mcp.investigation_results : Conclusion, Confidence, Outcome, ResultContent;

    return InvestigationResult(name, "the goal of " ~ name, ResultContent("why it restarts", Outcome.found, "The watchdog",
        [Conclusion("audiod hangs", Confidence.proven, [4])], null, ["the restarts: 3"]));
}

@("close_investigation: closed all the same, the answer reminds of a result not given, or of before its last programs")
unittest
{
    auto x = Fixture.make("close_result");
    scope (exit)
        x.f.close();
    x.investigation("boot");
    const none = x.call("close_investigation", `{"name": "boot"}`);
    assert(none.structured["closed"].boolean && none.text.canFind("no result")
        && none.text.canFind("set_investigation_result"), none.text);

    x.investigation("boot");
    x.results.set(resultOf("boot"));
    assert(!x.call("close_investigation", `{"name": "boot"}`).text.canFind("result"), "given: nothing to say");

    x.investigation("boot");
    x.results.set(resultOf("boot"));
    x.investigations.end(x.investigations.begin("boot"));
    const old = x.call("close_investigation", `{"name": "boot"}`);
    assert(old.text.canFind("set_investigation_result") && !old.text.canFind("no result"), "a result there is, older than the last program: reminded, not as none: " ~ old.text);
    assert(!x.call("close_investigation", `{"name": "never"}`).text.canFind("result"), "nothing closed");
}

@("create_investigation: under a name with a result, the answer says it stays till another is set")
unittest
{
    auto x = Fixture.make("create_result");
    scope (exit)
        x.f.close();
    x.results.set(resultOf("boot"));
    const made = x.call("create_investigation", `{"name": "boot", "goal": "g"}`);
    assert(made.text.canFind("The watchdog") && x.results.find("boot").get.wentOn, made.text);
    assert(!made.text.canFind("went on"), "nothing went on yet: " ~ made.text);
    const closed = x.call("close_investigation", `{"name": "boot"}`);
    assert(closed.text.canFind("made again"), "no program ran: " ~ closed.text);
    assert(!x.call("create_investigation", `{"name": "net", "goal": "g"}`).text.canFind("left a result"));
}

@("list_investigations: a result by its line; by a name the whole of it, of an investigation closed too")
unittest
{
    auto x = Fixture.make("list_results");
    scope (exit)
        x.f.close();
    x.investigation("boot");
    x.investigation("net");
    x.results.set(resultOf("boot"));
    const all = x.call("list_investigations", `{}`);
    assert(all.text.canFind("The watchdog") && !all.text.canFind("audiod hangs"), all.text);
    assert("resultsLeft" !in all.structured.object, "its investigation is open");
    const items = all.structured["investigations"].array;
    assert(items[0]["result"]["outcome"].str == "found" && "result" !in items[1].object);

    const one = x.call("list_investigations", `{"name": "boot"}`);
    assert(one.text.canFind("audiod hangs") && one.text.canFind("4 (removed)") && !one.text.canFind(`"net"`), one.text);
    assert(one.structured["investigations"].array.length == 1
        && one.structured["investigations"][0]["result"]["conclusions"].array.length == 1);

    x.investigations.close("boot");
    const closed = x.call("list_investigations", `{"name": "boot"}`);
    assert(closed.text.canFind("is not open") && closed.text.canFind("audiod hangs")
        && !closed.structured["investigations"][0]["open"].boolean, "closed, or forgotten: " ~ closed.text);
    assert(closed.structured["investigations"][0]["goal"].str == "the goal of boot", "not the question of its result");
    const left = x.call("list_investigations", `{}`);
    assert(!left.text.canFind("The watchdog") && left.text.canFind(`"boot"`)
        && left.structured["resultsLeft"].array.length == 1, "one not open by its name alone: " ~ left.text);
    x.investigations.close("net");
    const none = x.call("list_investigations", `{}`);
    assert(none.text.canFind("No investigations") && none.text.canFind(`"boot"`)
        && none.structured["resultsLeft"][0].str == "boot", none.text);
    assert(errorOf({ x.call("list_investigations", `{"name": "never"}`); }).canFind(`no investigation "never"`));
}

@("list_investigations: of the results left by investigations not open the latest are named, the others counted")
unittest
{
    import std.format : format;

    auto x = Fixture.make("list_left");
    scope (exit)
        x.f.close();
    foreach (i; 0 .. leftNamed + 2)
        x.results.set(resultOf(format!"n%s"(i)));
    const none = x.call("list_investigations", `{}`);
    assert(none.text.canFind(format!`"n%s"`(leftNamed + 1)) && none.text.canFind("and 2 more") && !none.text.canFind(`"n1"`), none.text);
    assert(none.structured["resultsLeft"].array.length == leftNamed);
}

@("list_investigations: none says how to create one; each investigation with its goal, times and fields, the weight of all")
unittest
{
    auto x = Fixture.make("list_investigations");
    scope (exit)
        x.f.close();
    const none = x.call("list_investigations", `{}`);
    assert(!none.isError && none.text.canFind("No investigations") && none.text.canFind("create_investigation")
        && none.structured["investigations"].array.length == 0, none.text);
    const log = x.f.openText(20).to!uint;
    const info = x.f.logs.info(log);
    x.put("boot", "errors", setOf(log, info.generation, [1, 2, 3]));
    x.put("boot", "total", numberOf(42));
    x.investigation("net");
    const listed = x.call("list_investigations", `{}`);
    assert(!listed.isError && listed.text.canFind(`"boot": the goal of boot`) && listed.text.canFind("errors: 3 records of log "
        ~ log.to!string) && listed.text.canFind("total: number 42") && listed.text.canFind(`"net": the goal of net`)
        && listed.text.canFind("no fields"), listed.text);
    const investigations = listed.structured["investigations"].array;
    assert(investigations.length == 2 && investigations[0]["name"].str == "boot" && investigations[0]["goal"].str == "the goal of boot"
        && investigations[0]["created"].str.length && "lastRun" !in investigations[0].object && investigations[1]["fields"].array.length == 0);
    const fields = investigations[0]["fields"].array;
    assert(fields.length == 2 && fields[0]["name"].str == "errors" && fields[0]["kind"].str == "records"
        && fields[0]["logId"].integer == log && fields[0]["count"].integer == 3 && fields[0]["bytes"].integer > 0
        && "stale" !in fields[0].object && fields[1]["kind"].str == "number" && fields[1]["value"].integer == 42);
    assert(investigations[0]["bytes"].integer == x.fields.bytes && listed.structured["bytes"].integer == x.fields.bytes
        && listed.structured["limit"].integer == x.fields.maxBytes);
    x.investigations.end(x.investigations.begin("net"));
    assert("lastRun" in x.call("list_investigations", `{}`).structured["investigations"][1].object, "once a program ran in it");
}

@("list_investigations: the client of the last call of each and when, for a client to tell its own; none unknown")
unittest
{
    import mcp.caller : ClientInfo;

    auto x = Fixture.make("list_investigations_callers");
    scope (exit)
        x.f.close();
    x.investigations.create("boot", "a goal", Caller(ClientInfo("codex", "0.9"), 1));
    x.investigations.create("net", "a goal", Caller.init);
    const listed = x.call("list_investigations", `{}`);
    const items = listed.structured["investigations"].array;
    assert(listed.text.canFind("last call by codex 0.9 at ") && items[0]["lastCallBy"].str == "codex 0.9"
        && items[0]["lastCallAt"].str.length, listed.text);
    assert("lastCallBy" !in items[1].object && items[1]["lastCallAt"].str.length, "a client without a name: when alone");
}

@("list_investigations: a set written with its query is said to go on with its log; a list is not")
unittest
{
    import log_algebra.record_node : RecordNode;
    import log_script.script_result : KeptQuery;
    import std.algorithm.searching : find;
    import std.string : splitLines;

    auto x = Fixture.make("list_investigations_follows");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20).to!uint;
    const info = x.f.logs.info(log);
    auto query = setOf(log, info.generation, [1, 2]);
    query.query = KeptQuery(RecordNode.all(LogRef(DocumentId(log), info.generation)), 0, true);
    x.put("t", "errors", query);
    x.put("t", "old", setOf(log, info.generation, [1, 2]));
    const listed = x.call("list_investigations", `{}`);
    const fields = listed.structured["investigations"][0]["fields"].array;
    assert(fields[0]["follows"].boolean && "follows" !in fields[1].object, listed.structured.toString);
    const lines = listed.text.splitLines;
    const errors = lines.find!(l => l.canFind("errors: 2 records of log " ~ log.to!string));
    const old = lines.find!(l => l.canFind("old: 2 records of log " ~ log.to!string));
    assert(errors.length && errors[0].canFind("goes on") && old.length && !old[0].canFind("goes on"), listed.text);
}

@("list_investigations: a set of a log closed or read anew is said to be stale")
unittest
{
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import std.path : buildPath;

    auto x = Fixture.make("list_investigations_stale");
    scope (exit)
        x.f.close();
    const closing = x.f.openText(5).to!uint;
    x.put("t", "closed", setOf(closing, x.f.logs.info(closing).generation, [1]));
    x.f.logs.letGoForTest(closing);
    const reread = x.f.openText(5).to!uint;
    x.put("t", "anew", setOf(reread, x.f.logs.info(reread).generation, [1]));
    auto old = x.f.store.replace(DocumentId(reread), new LogDocument(buildPath(x.f.folder, "text.log"), FormatChoice.init));
    destroy(old);
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs;

        const deadline = MonoTime.currTime + 3000.msecs;
        while (!x.f.logs.info(reread).state.loaded && MonoTime.currTime < deadline)
        {
            x.f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    }
    const listed = x.call("list_investigations", `{}`);
    assert(listed.text.canFind("log " ~ closing.to!string ~ " is closed"), listed.text);
    assert(listed.text.canFind("log " ~ reread.to!string ~ " was read anew"), listed.text);
    foreach (item; listed.structured["investigations"][0]["fields"].array)
        assert(item["stale"].boolean, item["name"].str);
}

@("list_investigations: a log kept, alone or inside an object, is stale once let go; a log open is not")
unittest
{
    auto x = Fixture.make("list_investigations_log_gone");
    scope (exit)
        x.f.close();
    const gone = x.f.openText(5).to!uint;
    x.put("t", "alone", ScriptResult.ofLog(DocumentId(gone)));
    x.put("t", "inside", ScriptResult.objectOf(["l"], [ScriptResult.ofLog(DocumentId(gone))]));
    x.f.logs.letGoForTest(gone);
    const kept = x.f.open("kept.log", cast(const(ubyte)[]) "line\n");
    x.put("t", "open", ScriptResult.ofLog(DocumentId(kept)));
    const listed = x.call("list_investigations", `{}`);
    auto fields = listed.structured["investigations"][0]["fields"].array;
    assert(fields[0]["stale"].boolean && fields[1]["stale"].boolean && "stale" !in fields[2].object, listed.text);
    assert(listed.text.canFind("log " ~ gone.to!string ~ " is closed"), listed.text);
}

@("list_investigations: windows are of no log, so never stale; an object holding a set of a log closed is, as a whole")
unittest
{
    import domain.time_search : TimeInterval;
    import log_algebra.time_windows : TimeWindows;

    auto x = Fixture.make("list_investigations_windows");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5).to!uint;
    const generation = x.f.logs.info(log).generation;
    const reading = LogReading(LogRef(DocumentId(log), generation), 5);
    x.put("t", "windows", ScriptResult.of(EngineValue(Datum(TimeWindows.of([TimeInterval(1, 2)], [reading])))));
    x.put("t", "both", ScriptResult.objectOf(["total", "set"], [numberOf(2), setOf(log, generation, [1])]));
    x.f.logs.letGoForTest(log);
    const listed = x.call("list_investigations", `{}`);
    foreach (item; listed.structured["investigations"][0]["fields"].array)
        assert(("stale" in item.object) is null ? item["name"].str == "windows" : item["name"].str == "both",
            listed.text);
    assert(listed.text.canFind("is closed: reading it fails for the whole of it"), listed.text);
}

@("list_investigations: an object of many fields names the first fieldsListed and how many more, a long name cut")
unittest
{
    import std.algorithm.searching : startsWith;
    import std.array : replicate;
    import std.range : walkLength;

    auto x = Fixture.make("list_investigations_objects");
    scope (exit)
        x.f.close();
    string[] names = ["n".replicate(1000)];
    ScriptResult[] items = [numberOf(0)];
    foreach (i; 1 .. 500)
    {
        names ~= "field" ~ i.to!string;
        items ~= numberOf(i);
    }
    x.put("t", "many", ScriptResult.objectOf(names, items));
    const listed = x.call("list_investigations", `{}`);
    const item = listed.structured["investigations"][0]["fields"][0];
    assert(item["parts"].array.length == fieldsListed && item["count"].integer == 500, item.toString);
    const long_ = item["parts"][0].str; // cut to fieldChars characters and an ellipsis
    assert(long_.startsWith("n".replicate(fieldChars)) && long_.walkLength <= fieldChars + 1, long_);
    assert(!listed.text.canFind("n".replicate(fieldChars + 1)) && listed.text.canFind("field" ~ (fieldsListed - 1).to!string
        ~ ", … " ~ (500 - fieldsListed).to!string ~ " more"), listed.text);
}

@("list_investigations: an array and an object of plain values, kept packed, are named with their items and names in order")
unittest
{
    auto x = Fixture.make("list_investigations_packed");
    scope (exit)
        x.f.close();
    ScriptResult[] items;
    foreach (i; 0 .. 7)
        items ~= ScriptResult.objectOf(["first", "end"], [numberOf(i * 10), numberOf(i * 10 + 3)]);
    x.put("t", "sel", ScriptResult.arrayOf(items));
    x.put("t", "o", ScriptResult.objectOf(["b", "a"], [numberOf(1), numberOf(2)]));
    const listed = x.call("list_investigations", `{}`);
    const fields = listed.structured["investigations"][0]["fields"];
    assert(fields[0]["kind"].str == "array" && fields[0]["count"].integer == 7
        && fields[0]["bytes"].integer < ScriptResult.arrayOf(items).bytes, "packed: " ~ fields.toString);
    assert(fields[1]["kind"].str == "object" && fields[1]["count"].integer == 2
        && fields[1]["parts"][0].str == "b" && fields[1]["parts"][1].str == "a", fields.toString);
    assert(listed.text.canFind("sel: array of 7") && listed.text.canFind("o: object of b, a"), listed.text);
}

@("list_investigations: a table of sets is of the log of its sets, stale when it is closed; spans likewise")
unittest
{
    import log_algebra.key : Key;
    import log_algebra.spans : Span, SpanSet;
    import log_algebra.table : Cell, CellType, Field, TableBuilder;

    auto x = Fixture.make("list_investigations_tables");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20).to!uint;
    const reading = LogReading(LogRef(DocumentId(log), x.f.logs.info(log).generation), 20);
    auto builder = TableBuilder([Field("values.level", CellType.text), Field("count", CellType.integer),
        Field("records", CellType.records)]);
    builder.addRow([Cell("info"), Cell(2L), Cell(ComputedRecords(reading, RecordNumbers.of([1, 3])))]);
    x.put("t", "groups", ScriptResult.of(EngineValue(Datum(builder.build()))));
    x.put("t", "sessions", ScriptResult.of(EngineValue(Datum(SpanSet.of([Span(log: DocumentId(log), from: 0, to: 5),
        Span(log: DocumentId(log), from: 7, to: 10)], [reading], Key.none)))));
    const listed = x.call("list_investigations", `{}`);
    assert(listed.text.canFind("groups: table of 1 row, 3 fields of log " ~ log.to!string)
        && listed.text.canFind("sessions: 2 spans of log " ~ log.to!string), listed.text);
    const fields = listed.structured["investigations"][0]["fields"].array;
    assert(fields[0]["kind"].str == "table" && fields[0]["logId"].integer == log && "stale" !in fields[0].object);
    assert(fields[1]["kind"].str == "spans" && fields[1]["count"].integer == 2 && "stale" !in fields[1].object);
    x.f.logs.letGoForTest(log);
    foreach (item; x.call("list_investigations", `{}`).structured["investigations"][0]["fields"].array)
        assert(item["stale"].boolean, item["name"].str);
}

@("list_investigations: a time, a fraction, a record, a table of values and null, each with what it is")
unittest
{
    import log_algebra.table : Cell, CellType, Field, NoValue, TableBuilder;
    import log_algebra.value : Moment, Real, RecordRef;

    auto x = Fixture.make("list_investigations_kinds");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20).to!uint;
    const ref_ = LogRef(DocumentId(log), x.f.logs.info(log).generation);
    auto builder = TableBuilder([Field("number", CellType.integer), Field("values.payload", CellType.text)]);
    builder.addRow([Cell(1L), Cell("connected")]);
    x.put("t", "start", ScriptResult.of(EngineValue(Datum(Scalar(Moment(1_762_161_591_123_000_000))))));
    x.put("t", "ratio", ScriptResult.of(EngineValue(Datum(Scalar(Real(0.25))))));
    x.put("t", "first", ScriptResult.of(EngineValue(Datum(Scalar(RecordRef(ref_, 4))))));
    x.put("t", "rows", ScriptResult.of(EngineValue(Datum(builder.build()))));
    x.put("t", "none", ScriptResult.of(EngineValue(Datum(Scalar(NoValue())))));
    const listed = x.call("list_investigations", `{}`);
    assert(listed.text.canFind("start: time 2025-11-03T09:19:51.123+00:00") && listed.text.canFind("ratio: number 0.25")
        && listed.text.canFind("first: record #4 of log " ~ log.to!string) && listed.text.canFind("rows: table of 1 row")
        && listed.text.canFind("none: null"), listed.text);
    const fields = listed.structured["investigations"][0]["fields"].array;
    assert(fields[0]["kind"].str == "time" && fields[1]["value"].floating == 0.25 && fields[2]["kind"].str == "record"
        && fields[2]["number"].integer == 4 && fields[4]["kind"].str == "null");
    x.f.logs.letGoForTest(log);
    const later = x.call("list_investigations", `{}`).structured["investigations"][0]["fields"].array;
    assert(later[2]["stale"].boolean && "stale" !in later[3].object, "a table of values is of no log");
}

@("list_investigations, close_investigation: the logs of each investigation; closed, an investigation lets go those no other investigation holds, its run going: once it ends")
unittest
{
    auto x = Fixture.make("investigation_logs");
    scope (exit)
        x.f.close();
    const text = cast(const(ubyte)[]) "one\ntwo\n";
    const shared_ = x.f.open("shared.log", text), own = x.f.open("own.log", text), later = x.f.open("later.log", text);
    x.f.logs.take(shared_, x.investigation("boot"));
    x.f.logs.take(own, x.investigation("boot"));
    x.f.logs.take(shared_, x.investigation("net"));
    x.f.logs.take(later, x.investigation("slow"));
    x.f.logs.release(ToolFixture.owner, "the fixture"); // the investigations alone hold them
    const listed = x.call("list_investigations", `{}`);
    const boot = listed.structured["investigations"][0];
    assert(boot["logs"].array.length == 2 && boot["logs"][0]["logId"].integer == shared_
        && boot["logs"][1]["logId"].integer == own && boot["logs"][0]["format"].str == "text", listed.text);
    assert(listed.text.canFind("\n  log " ~ own.to!string ~ ": "), listed.text);

    const closed = x.call("close_investigation", `{"name": "boot"}`);
    assert(closed.structured["logs"].array.length == 1 && closed.structured["logs"][0].integer == own
        && closed.text.canFind("let go: " ~ own.to!string), closed.text);
    assert(x.f.logs.list.length == 2, "the log net holds stays");

    auto run = x.investigations.begin("slow");
    const going = x.call("close_investigation", `{"name": "slow"}`);
    assert(going.text.canFind("running program") && "logs" !in going.structured.object, going.text);
    assert(x.f.logs.list.length == 2, "its run reads it still");
    x.investigations.end(run);
    assert(x.f.logs.list.length == 1, "the last run lets its logs go");
}

@("close_log: the investigation lets one log go, its other kept; another investigation's hold keeps it; its fields said stale")
unittest
{
    auto x = Fixture.make("close_log");
    scope (exit)
        x.f.close();
    const text = cast(const(ubyte)[]) "one\ntwo\n";
    const big = x.f.open("big.log", text), other = x.f.open("other.log", text), shared_ = x.f.open("shared.log", text);
    x.f.logs.take(big, x.investigation("boot"));
    x.f.logs.take(other, x.investigation("boot"));
    x.f.logs.take(shared_, x.investigation("boot"));
    x.f.logs.take(shared_, x.investigation("net"));
    x.f.logs.release(ToolFixture.owner, "the fixture"); // the investigations alone hold them
    x.put("boot", "errors", setOf(big, 1, [0]));
    x.put("boot", "count", numberOf(2));

    const closed = x.call("close_log", `{"investigation": "boot", "logId": ` ~ big.to!string ~ `}`);
    assert(!closed.isError && closed.structured["letGo"].boolean && !closed.structured["afterRun"].boolean
        && closed.structured["fields"].array.length == 1 && closed.structured["fields"][0].str == "errors", closed.text);
    assert(closed.text.canFind("Log " ~ big.to!string ~ " ") && closed.text.canFind(`"boot"`)
        && closed.text.canFind("investigation.errors"), closed.text);
    const listed = x.call("list_investigations", `{}`);
    assert(listed.structured["investigations"][0]["logs"].array.length == 2, "its other logs kept: " ~ listed.text);
    foreach (field; listed.structured["investigations"][0]["fields"].array)
        assert((field["name"].str == "errors") == ("stale" in field.object && field["stale"].boolean), listed.text);

    const kept = x.call("close_log", `{"investigation": "boot", "logId": ` ~ shared_.to!string ~ `}`);
    assert(!kept.structured["letGo"].boolean && kept.structured["heldBy"].array.length == 1
        && kept.structured["heldBy"][0].str == "net" && kept.text.canFind(`"net" holds it`), kept.text);
    assert(x.f.logs.info(shared_).owners == [x.investigation("net")]);
}

@("close_log: the log let go meanwhile (a close_investigation between the check and the release) is said let go, not held by others")
unittest
{
    auto x = Fixture.make("close_log_meanwhile");
    scope (exit)
        x.f.close();
    // The release of close_log comes after a close_investigation of the investigation: it finds nothing to let go
    bool closeFirst = true;
    x.investigations = new Investigations(x.fields, &x.f.logs.release, (InvestigationId investigation, uint id, string name) {
        if (closeFirst)
        {
            closeFirst = false;
            x.investigations.close(name);
        }
        return x.f.logs.releaseOne(investigation, id, name);
    });
    x.tools = investigationTools(x.f.logs, x.investigations, x.findings, x.results);
    const log = x.f.open("one.log", cast(const(ubyte)[]) "one\ntwo\n");
    x.f.logs.take(log, x.investigation("boot"));
    x.f.logs.release(ToolFixture.owner, "the fixture");
    const closed = x.call("close_log", `{"investigation": "boot", "logId": ` ~ log.to!string ~ `}`);
    assert(!closed.isError && closed.structured["letGo"].boolean && closed.structured["heldBy"].array.length == 0
        && closed.text.canFind("no investigation holds it now") && !closed.text.canFind("still"), closed.text);
}

@("closeLogAnswer: let go, held by others, gone meanwhile, taken again by the investigation, the investigation closed meanwhile, a run going")
unittest
{
    const boot = InvestigationId(1), net = InvestigationId(2);
    const openInvestigations = [InvestigationInfo(boot, "boot"), InvestigationInfo(net, "net")];
    // `held`: who holds the log after the release, `gone`: the server has it no more
    ToolResult answer(LogClosing closing, immutable(InvestigationId)[] held, bool gone = false, string[] fields = null)
    {
        LogInfo after = {owners: held};
        return closeLogAnswer(openInvestigations[0], 4, closing, gone ? null : &after, openInvestigations, null, fields);
    }

    const gone = answer(LogClosing.letGo, null, true, ["errors"]);
    assert(gone.structured["letGo"].boolean && gone.text.canFind("Log 4 ") && gone.text.canFind(`"boot"`)
        && gone.text.canFind("no investigation holds") && gone.text.canFind("investigation.errors")
        && gone.text.canFind("stale now"), gone.text);

    const kept = answer(LogClosing.released, [net]);
    assert(!kept.structured["letGo"].boolean && kept.structured["heldBy"].array.length == 1
        && kept.text.canFind(`"net" holds it`), kept.text);

    const meanwhile = answer(LogClosing.released, null, true);
    assert(meanwhile.structured["letGo"].boolean && meanwhile.text.canFind("no investigation holds"),
        "let go meanwhile (a close_investigation, another close_log): " ~ meanwhile.text);

    const again = answer(LogClosing.released, [boot]);
    assert(!again.structured["letGo"].boolean && again.structured["takenAgain"].boolean
        && again.structured["heldBy"].array.length == 0 && again.text.canFind("again")
        && !again.text.canFind("holds"), "a run of the investigation took it back: " ~ again.text);

    LogInfo heldByNet = {owners: [net]};
    const byClosing = closeLogAnswer(openInvestigations[0], 4, LogClosing.released, &heldByNet, openInvestigations[0 .. 1],
        openInvestigations[1 .. $], null); // net closed, its run going
    assert(byClosing.structured["heldBy"].array.length == 1 && byClosing.structured["heldBy"][0].str == "net"
        && byClosing.text.canFind(`"net" holds it`) && byClosing.text.canFind("closed")
        && byClosing.text.canFind("running program"),
        "an investigation closed while its run goes on holds it till the run ends: " ~ byClosing.text);

    const closed = answer(LogClosing.investigationNotOpen, [boot]);
    assert(!closed.isError && closed.structured["investigationClosed"].boolean && !closed.structured["letGo"].boolean
        && !closed.structured["afterRun"].boolean
        && closed.text.canFind(`"boot"`) && closed.text.canFind("closed") && closed.text.canFind("log 4 "), closed.text);

    const later = answer(LogClosing.afterRun, [boot], false, ["errors"]);
    assert(later.structured["afterRun"].boolean && later.text.canFind("running program")
        && later.text.canFind("investigation.errors") && later.text.canFind("stale then"), later.text);
}

@("close_log: a log the investigation doesn't hold, an investigation not there, an id no log are refused saying why; a run going: once it ends")
unittest
{
    auto x = Fixture.make("close_log_refused");
    scope (exit)
        x.f.close();
    const text = cast(const(ubyte)[]) "one\ntwo\n";
    const mine = x.f.open("mine.log", text), theirs = x.f.open("theirs.log", text);
    x.f.logs.take(mine, x.investigation("boot"));
    x.f.logs.take(theirs, x.investigation("net"));
    x.f.logs.release(ToolFixture.owner, "the fixture");

    const notHeld = errorOf({ x.call("close_log", `{"investigation": "boot", "logId": ` ~ theirs.to!string ~ `}`); });
    assert(notHeld.canFind(`"boot"`) && notHeld.canFind("log " ~ theirs.to!string)
        && notHeld.canFind("logs: " ~ mine.to!string), notHeld);
    assert(errorOf({ x.call("close_log", `{"investigation": "bot", "logId": 1}`); }).canFind("there is no investigation \"bot\""));
    const noLog = errorOf({ x.call("close_log", `{"investigation": "boot", "logId": 999}`); });
    assert(noLog.canFind("999"), noLog);

    auto run = x.investigations.begin("boot");
    const later = x.call("close_log", `{"investigation": "boot", "logId": ` ~ mine.to!string ~ `}`);
    assert(later.structured["afterRun"].boolean && !later.structured["letGo"].boolean
        && later.text.canFind("running program"), later.text);
    assert(x.f.logs.info(mine).owners == [x.investigation("boot")], "its run reads it");
    x.investigations.end(run);
    assert(errorOf({ x.f.logs.info(mine); }).canFind("by close_log of investigation \"boot\""), "let go as the run ended");
}

@("close_investigation: the fields let go with their weight said; a name no investigation has is closed already, not an error")
unittest
{
    auto x = Fixture.make("close_investigation");
    scope (exit)
        x.f.close();
    x.put("boot", "a", numberOf(1));
    x.put("boot", "b", numberOf(2));
    x.put("net", "a", numberOf(3));
    const both = x.fields.bytes;
    const closed = x.call("close_investigation", `{"name": "boot"}`);
    assert(!closed.isError && closed.structured["closed"].boolean && closed.structured["fields"].integer == 2
        && closed.text.canFind(`"boot"`) && closed.text.canFind("2 fields"), closed.text);
    assert(x.fields.bytes == both - closed.structured["bytes"].integer && x.investigations.names == ["net"]);
    const again = x.call("close_investigation", `{"name": "boot"}`);
    assert(!again.isError && !again.structured["closed"].boolean && again.text.canFind("no investigation")
        && again.text.canFind(`(the investigations: "net")`), again.text);
    assert(errorOf({ x.call("close_investigation", `{"name": "no/good"}`); }).canFind("name"));
}
