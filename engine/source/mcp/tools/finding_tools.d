//! The tools of the findings of a server over their store (mcp/findings; docs/stories/mcp.md, «Находки»;
//! docs/stories/mcp-stateless.md, stage 5): add_finding, list_findings and remove_finding. The investigation a finding
//! names is checked as it is added. A finding is of a log of an investigation or of a tab of the user, and takes no
//! hold of the log, but is added before the log can be let go (InvestigationLogs.look); closed or read anew, the list says so (InvestigationLogs.numbering). The
//! records are read as models write them too: a pair [from, to] as [from, to), a JSON array of pairs, a text quoted
//! once more (intervalText). remove_finding says which results of investigations name the finding removed. The
//! errors of the store (its limits, a missing id) are passed on as they are.
module mcp.tools.finding_tools;

import mcp.findings : Finding, FindingLog, Findings;
import mcp.investigation_results : InvestigationResults;
import mcp.investigations : Investigations, investigationNameSchema, quoted;
import mcp.logs : InvestigationLogs, LogInfo;
import mcp.tools.record_range : rangesData, recordsText;
import mcp.tool_texts : toolText;
import mcp.caller : ClientInfo, clientText;
import mcp.tool : notedResult, Tool, ToolResult;
import mcp.tool_error : ToolError;
import mcp.time_text : wallTimeText;
import std.json : JSONValue;
import utils.interval_set : Interval;

//! @returns the tools over the findings `findings` of the server whose logs are `logs`, its investigations
//!   `investigations`; `results`, their results, for remove_finding to say which of them name the finding
Tool[] findingTools(InvestigationLogs logs, Investigations investigations, Findings findings,
    InvestigationResults results)
{
    import mcp.tool : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    Tool add = {
        name: "add_finding", title: "Note records of a log",
        description: toolText!"add_finding",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "investigation": ` ~ investigationNameSchema("Name of the investigation the finding is of, if any")
            ~ `,
            "logId": {"type": "integer", "description": "Id of the log: of an investigation (log.id() of a program) or of a tab of the user (list_tabs)"},
            "records": {"type": ["string", "integer"],
                "description": "Record numbers and intervals [from, to), to excluded: 1300, or [1300, 1301] for the one record #1300; as the data of the answers writes them"},
            "comment": {"type": "string", "maxLength": 4000,
                "description": "What the records show, in the language of your conversation with the user"}},
            "required": ["logId", "records", "comment"]}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"id": {"type": "integer"},
            "logId": {"type": "integer"}, "records": {"type": "array", "items": {"type": "array",
                "items": {"type": "integer"}}}, "count": {"type": "integer"}, "renumbered": {"type": "boolean"},
                "goneBefore": {"type": "integer"},
                "notes": {"type": "array", "items": {"type": "string"}}},
            "required": ["id", "logId", "records", "count"]}`),
        annotations: ToolAnnotations(false, false, false),
        run: (const JSONValue arguments, CallContext context) => addFinding(logs, findings, investigations,
            arguments, context.caller.client),
    };
    Tool list = {
        name: "list_findings", title: "List the findings",
        description: toolText!"list_findings",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "id": {"type": "integer", "minimum": 1, "description": "Only this finding: its id, as the user names it. Alone: not with logId, nor with after (0 aside)"},
            "logId": {"type": "integer", "description": "Only the findings of this log"},
            "after": {"type": "integer", "minimum": 0, "description": "Only the findings after this id: to go on"}}}`),
        outputSchema: parseJSON(`{"type": "object", "properties": {"findings": {"type": "array", "items": {
            "type": "object", "properties": {"id": {"type": "integer"}, "logId": {"type": "integer"},
                "records": {"type": "array", "items": {"type": "array", "items": {"type": "integer"}}},
                "count": {"type": "integer"}, "comment": {"type": "string"}, "investigation": {"type": "string"},
                "addedBy": {"type": "string"}, "added": {"type": "string"},
                "logClosed": {"type": "boolean"},
                "goneBefore": {"type": "integer"},
                "renumbered": {"type": "boolean"}}, "required": ["id", "logId", "records", "count", "comment"]}},
            "next": {"type": "integer"}, "notes": {"type": "array", "items": {"type": "string"}}},
            "required": ["findings"]}`),
        annotations: ToolAnnotations(true, false, true),
        run: (const JSONValue arguments, CallContext context) => listFindings(logs, findings, arguments),
    };
    Tool remove = {
        name: "remove_finding", title: "Remove a finding",
        description: toolText!"remove_finding",
        inputSchema: parseJSON(`{"type": "object", "properties": {"id": {"type": "integer",
            "description": "Id of the finding"}}, "required": ["id"]}`),
        annotations: ToolAnnotations(false, false, true),
        run: (const JSONValue arguments, CallContext context) {
            import mcp.investigation_results : namesFinding;
            import mcp.investigations : quotedNames;
            import mcp.tools.arguments : Arguments;
            import std.algorithm.iteration : filter, map;
            import std.array : array;
            import std.format : format;

            auto args = Arguments(arguments, ["id"]);
            const id = cast(uint) args.integer("id", 1, uint.max);
            findings.remove(id);
            auto text = format!"Finding %s removed"(id);
            const naming = results.list.filter!(r => r.content.namesFinding(id)).map!(r => r.investigation).array;
            if (naming.length)
                text ~= format!"; the result of investigation %s names it: set it again with set_investigation_result if it no longer holds"(
                    quotedNames(naming));
            return ToolResult(text);
        },
    };
    return [add, list, remove];
}

// The answer of add_finding. The finding is added under the lock of the logs, that of the findings (a leaf) under it, never
// the other way (docs/stories/mcp.md, «Потоки: правила»): the log let go between the look at it and the finding would
// take the copy of a file sent in a log with it, the finding leading nowhere
private ToolResult addFinding(InvestigationLogs logs, Findings findings, Investigations investigations,
    const JSONValue arguments, ClientInfo client)
{
    import std.datetime.systime : Clock;

    import mcp.tools.arguments : Arguments;
    import mcp.log_texts : endedText, goneText, loadStatus, markGone, markRenumbered;
    import std.algorithm.comparison : among;
    import std.format : format;
    import std.json : JSONType;
    import utils.interval_set : IntervalSet, IntervalTextException;

    auto args = Arguments(arguments, ["logId", "records", "comment", "investigation"]);
    const log = cast(uint) args.integer("logId", 1, uint.max);
    const comment = args.text("comment");
    const investigation = args.has("investigation") ? args.text("investigation") : null;
    if (investigation.length)
        cast(void) investigations.idOf(investigation); // one there is: its name as the model knows it
    IntervalSet records;
    if (args.has("records") && among(arguments["records"].type, JSONType.integer, JSONType.uinteger, JSONType.float_))
        records.add(cast(size_t) args.integer("records", 0, long.max));
    else
    {
        const sent = args.text("records"), read = intervalText(sent);
        try
            records = IntervalSet.parse(read);
        catch (IntervalTextException e) // of the text read: what was sent too, when it was read in another form
            throw new ToolError(`argument "records": ` ~ e.msg.idup ~ (read == sent ? ""
                : format!` (sent as "%s", read as "%s")`(sent, read)));
    }
    if (records.empty)
        throw new ToolError(`argument "records" names no records: give numbers or intervals [from, to), to excluded, like [1200, 1211), 1300`);

    Finding finding;
    size_t left; // the first record of a stream whose head went; 0 otherwise
    bool goneAsked;
    // Of an investigation or a tab of the user: a finding takes no log
    const info = logs.look(log, underLock: (in LogInfo now) {
        const available = now.state.records;
        left = now.state.firstRecord;
        const last = records.intervals[$ - 1].last;
        if (last >= available)
        {
            if (now.state.loadGoesOn)
                throw new ToolError(format!"log %s has %,d records loaded so far (%s): #%s is not loaded yet"(log,
                    available, loadStatus(now), last));
            throw new ToolError((available > left ? format!"log %s has %,d records: %s"(log, available - left,
                recordsText(left, available)) : format!"log %s has no records"(log)) ~ endedText(now));
        }
        goneAsked = records.intervals[0].first < left;
        if (goneAsked)
        {
            if (last < left)
                throw new ToolError(goneText(left));
            records = records.from(left);
        }
        finding = findings.add(FindingLog(log, now.generation, now.path, now.choice, now.stamp),
            cast(immutable(Interval)[]) records.intervals, comment, investigation, client, Clock.currTime);
    });
    auto text = format!"Finding %s: log %s, %s"(finding.id, log, findingRecordsText(finding));
    if (investigation.length)
        text ~= format!" (investigation %s)"(quoted(investigation));
    auto result = ToolResult(text, JSONValue(["id": JSONValue(cast(long) finding.id), "logId": JSONValue(cast(long) log),
        "records": rangesData(finding.records), "count": JSONValue(cast(long) finding.count)]));
    if (goneAsked)
        markGone(result, left);
    markRenumbered(result, info); // the numbers may be of an earlier reading of the log
    logs.renumberedSaid(info);
    return result;
}

// The answer of list_findings; it stops before the finding that would pass the budget
private ToolResult listFindings(InvestigationLogs logs, Findings findings, const JSONValue arguments)
{
    import mcp.tools.arguments : Arguments;
    import mcp.tool : answerBudget;
    import std.format : format;

    auto args = Arguments(arguments, ["id", "logId", "after"]);
    const ofLog = args.has("logId") ? cast(uint) args.integer("logId", 1, uint.max) : 0;
    const after = cast(uint) args.integer("after", 0, 0, uint.max);
    Finding[] chosen;
    if (args.has("id"))
    {
        if (args.has("logId") || after)
            throw new ToolError(`argument "id" names one finding: give it without "logId" and "after"`);
        chosen = [findings.get(cast(uint) args.integer("id", 1, uint.max))];
    }
    else
        foreach (ref f; findings.list)
            if (f.id > after && (ofLog == 0 || f.log.id == ofLog))
                chosen ~= f;
    uint[] ids;
    foreach (ref f; chosen)
        ids ~= f.log.id;
    const seen = logs.numbering(ids); // whoever holds them: a tab, an investigation
    if (chosen.length == 0)
    {
        const text = after ? format!"No findings after %s"(after) : ofLog ? format!"No findings of log %s"(ofLog)
            : "No findings yet: add_finding adds one";
        return notedResult(text, null, null, JSONValue(["findings": JSONValue(JSONValue[].init)]));
    }

    string[] lines;
    JSONValue[] items;
    size_t used;
    uint next;
    foreach (ref f; chosen)
    {
        const now = f.log.id in seen;
        const closed = now is null, renumbered = !closed && now.generation != f.log.generation;
        auto line = format!"Finding %s: log %s, %s"(f.id, f.log.id, findingRecordsText(f));
        if (closed)
            line ~= format!" (log %s is closed)"(f.log.id);
        else if (renumbered)
            line ~= format!" (numbered before log %s was read anew)"(f.log.id);
        const left = closed || renumbered ? 0 : now.firstRecord;
        const gone = f.records[0].first < left;
        if (gone)
            line ~= f.records[$ - 1].last < left ? " (gone: the stream keeps only its latest records)"
                : format!" (those before #%s are gone)"(left);
        if (f.investigation.length)
            line ~= format!" (investigation %s)"(quoted(f.investigation));
        const by = clientText(f.client);
        line ~= ", added " ~ (by.length ? "by " ~ by ~ " " : "") ~ "at " ~ wallTimeText(f.added);
        line ~= ": " ~ f.comment;
        if (items.length && used + line.length > answerBudget)
        {
            next = cast(uint) items[$ - 1]["id"].integer;
            break;
        }
        used += line.length;
        lines ~= line;
        JSONValue item = ["id": JSONValue(cast(long) f.id), "logId": JSONValue(cast(long) f.log.id),
            "records": rangesData(f.records), "count": JSONValue(cast(long) f.count), "comment": JSONValue(f.comment)];
        if (f.investigation.length)
            item["investigation"] = f.investigation;
        item["added"] = wallTimeText(f.added);
        if (by.length)
            item["addedBy"] = by;
        if (closed)
            item["logClosed"] = true;
        if (renumbered)
            item["renumbered"] = true;
        if (gone)
            item["goneBefore"] = cast(long) left;
        items ~= item;
    }
    auto text = format!"%s finding%s"(chosen.length, chosen.length == 1 ? "" : "s");
    if (next)
        text ~= format!", shown %s"(items.length);
    string rows, tail;
    foreach (line; lines)
        rows ~= "\n" ~ line;
    JSONValue data = ["findings": JSONValue(items)];
    if (next)
    {
        tail = format!"\nMore: after=%s (the answer reached its size limit)"(next);
        data["next"] = JSONValue(cast(long) next);
    }
    return notedResult(text, rows, tail, data);
}

// The records of a finding as text: `record 19`, `records [3, 6), 12 (4 records)`
private string findingRecordsText(in Finding f)
{
    import std.format : format;
    import utils.interval_set : intervalsText;

    const list = intervalsText(f.records);
    return f.count == 1 ? "record " ~ list : format!"records %s (%,d records)"(list, f.count);
}

version (unittest)
{
    import mcp.caller : Caller;
    import mcp.tool : CallContext;
    import mcp.store_thread : StoreThread, StoreUnavailable;
    import mcp.tool_testing : ToolFixture, errorOf;
    import std.json : parseJSON;

    private struct Fixture
    {
        ToolFixture f;
        Findings findings;
        Investigations investigations;
        InvestigationResults results;
        Tool[] tools;

        static Fixture make(string name, StoreThread thread = null)
        {
            Fixture x;
            x.f = ToolFixture.make(name, thread);
            import mcp.investigation_fields : InvestigationFields;

            x.findings = x.f.findings;
            x.investigations = new Investigations(new InvestigationFields, null);
            x.results = new InvestigationResults;
            x.tools = findingTools(x.f.logs, x.investigations, x.findings, x.results);
            return x;
        }

        ToolResult call(string name, string arguments)
        {
            return callAs(Caller.init, name, arguments);
        }

        ToolResult callAs(Caller caller, string name, string arguments)
        {
            foreach (tool; tools)
                if (tool.name == name)
                    return tool.run(parseJSON(arguments), CallContext.from(caller));
            assert(false, name);
        }
    }

    // `text` of list_findings without the times the findings were added, by no client named: ", added at <time>"
    private string withoutTimes(string text)
    {
        import std.regex : regex, replaceAll;

        return text.replaceAll(regex(`, added at \d{4}-\d\d-\d\dT[\d:.]+(Z|[+-]\d\d:\d\d)`), "");
    }
}

@("add_finding: records as text or a number, checked against the log")
unittest
{
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("add_finding");
    scope (exit)
        x.f.close();
    const log = x.f.openText(20);
    const r = x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "#12, [3, 6)", "comment": "Сбой здесь"}`);
    assert(r.text == "Finding 1: log " ~ log ~ ", records [3, 6), 12 (4 records)", r.text);
    assert(r.structured["id"].integer == 1 && r.structured["count"].integer == 4);
    assert(x.findings.list[0].comment == "Сбой здесь");
    {
        import std.conv : to;
        import utils.file_stamp : fileStamp;

        const info = x.f.logs.info(log.to!uint);
        const where = x.findings.list[0].log;
        assert(where == FindingLog(log.to!uint, info.generation, info.path, info.choice, info.stamp),
            "what finds the reading again");
        assert(where.path.length && where.choice.id.length && where.stamp == fileStamp(where.path));
    }
    const n = x.call("add_finding", `{"logId": ` ~ log ~ `, "records": 19, "comment": "last"}`);
    assert(n.text == "Finding 2: log " ~ log ~ ", record 19", n.text);

    const past = errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "[18, 21)", "comment": "x"}`); });
    assert(past.canFind("log " ~ log ~ " ") && past.canFind("20 records") && past.canFind("[#0, #20)"), past);
    assert(errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "a", "comment": "x"}`); })
        .canFind(`argument "records"`));
    assert(errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "", "comment": "x"}`); })
        .canFind("no records"));
    const pairs = errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "[[5, 9], [12]]", "comment": "x"}`); });
    assert(pairs.canFind(`"[[5, 9], [12]]"`), "the refusal quotes what was sent, not the form it was read as: " ~ pairs);
    const empty = errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "[5, 5)", "comment": "x"}`); });
    assert(empty.canFind("names no records") && empty.canFind("[1200, 1211), 1300"),
        "an empty interval names none; the hint is in the form the tool reads: " ~ empty);
    assert(errorOf({ x.call("add_finding", `{"logId": 99, "records": "1", "comment": "x"}`); })
        .canFind("no log with id 99"));
    assert(x.findings.list.length == 2, "nothing added by the errors");
}

@("add_finding: past the records loaded, the error tells how far the load has got")
unittest
{
    import mcp.log_texts : loadStatus;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto x = Fixture.make("add_finding_loading");
    scope (exit)
        x.f.close();
    const log = x.f.openLoading(10);
    const e = errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "100000", "comment": "x"}`); });
    assert(e.canFind("#100000") && e.canFind(loadStatus(x.f.logs.info(log.to!uint))), e);
}

@("add_finding: past the records of a log lost while loading, the error says no more will load and which there are")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto x = Fixture.make("add_finding_lost");
    scope (exit)
        x.f.close();
    const log = x.f.openGrowing(10);
    x.f.loseSource(log.to!uint);
    const e = errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "100000", "comment": "x"}`); });
    assert(e.canFind("10 records") && e.canFind("file"), e);
    assert(!e.canFind("yet") && !e.canFind("loading") && !e.canFind("%"), "nothing to wait for: " ~ e);
}

@("list_findings: all or of a log, a closed log said, the rest after the budget")
unittest
{
    import mcp.tool : answerBudget;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto x = Fixture.make("list_findings");
    scope (exit)
        x.f.close();
    const none = x.call("list_findings", `{}`);
    assert(none.text.canFind("add_finding") && none.structured["findings"].array.length == 0, none.text);
    const first = x.f.openText(20), second = x.f.open("second.log", cast(const(ubyte)[]) "a\nb\n").to!string;
    x.call("add_finding", `{"logId": ` ~ first ~ `, "records": "[1, 3)", "comment": "one\ntwo"}`);
    x.call("add_finding", `{"logId": ` ~ second ~ `, "records": "0", "comment": "other"}`);
    const all = x.call("list_findings", `{}`);
    assert(withoutTimes(all.text) == "2 findings\nFinding 1: log " ~ first ~ ", records [1, 3) (2 records): one\ntwo\n"
        ~ "Finding 2: log " ~ second ~ ", record 0: other", all.text);
    assert(all.structured["findings"].array.length == 2);
    assert(all.structured["findings"][0]["records"].array[0].array[1].integer == 3, "[from, to): to excluded");
    const ofSecond = x.call("list_findings", `{"logId": ` ~ second ~ `}`);
    assert(ofSecond.structured["findings"].array.length == 1 && ofSecond.text.canFind("Finding 2"));

    x.f.logs.letGoForTest(second.to!uint);
    const closed = x.call("list_findings", `{}`);
    assert(withoutTimes(closed.text).canFind("record 0 (log " ~ second ~ " is closed): other"), closed.text);
    assert(closed.structured["findings"][1]["logClosed"].boolean);

    foreach (i; 0 .. answerBudget / 1000 + 1) // comments of 1000 characters: past the budget
        x.call("add_finding", `{"logId": ` ~ first ~ `, "records": "3", "comment": "` ~ 'x'.repeat(1000) ~ `"}`);
    const cut = x.call("list_findings", `{}`);
    assert(cut.text.canFind("More: after="), "the answer stops at its budget");
    const after = cut.structured["next"].integer;
    const rest = x.call("list_findings", `{"after": ` ~ after.to!string ~ `}`);
    assert(rest.structured["findings"][0]["id"].integer == after + 1);
}

@("list_findings: the client that added each finding and when")
unittest
{
    import mcp.caller : Caller, ClientInfo;
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("findings_client");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5);
    x.callAs(Caller(ClientInfo("codex", "0.9"), 1), "add_finding", `{"logId": ` ~ log ~ `, "records": "1", "comment": "c"}`);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "2", "comment": "of none named"}`);
    const listed = x.call("list_findings", `{}`);
    const items = listed.structured["findings"].array;
    assert(listed.text.canFind("added by codex 0.9 at ") && items[0]["addedBy"].str == "codex 0.9"
        && items[0]["added"].str.length, listed.text);
    assert("addedBy" !in items[1].object && items[1]["added"].str.length);
    assert(x.findings.list[0].client == ClientInfo("codex", "0.9"));
}

@("add_finding: of an investigation named, one there is; list_findings says it")
unittest
{
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("findings_investigation");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5);
    x.investigations.create("boot", "the restarts", Caller.init);
    const wrong = errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "1", "comment": "c",`
        ~ ` "investigation": "net"}`); });
    assert(wrong.canFind(`"net"`) && x.findings.list.length == 0, wrong);
    const added = x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "1", "comment": "c", "investigation": "boot"}`);
    assert(!added.isError && added.text.canFind(`(investigation "boot")`), added.text);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "2", "comment": "of none"}`);
    const listed = x.call("list_findings", `{}`);
    assert(listed.structured["findings"][0]["investigation"].str == "boot"
        && "investigation" !in listed.structured["findings"][1].object, listed.text);
    assert(x.findings.list[0].investigation == "boot" && x.findings.list[1].investigation.length == 0);
}

@("add_finding and list_findings: numbers of a log read anew are said")
unittest
{
    import domain.document_id : DocumentId;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.path : buildPath;

    auto x = Fixture.make("findings_renumbered");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "1", "comment": "before"}`);
    const docId = DocumentId(log.to!uint);
    auto old = x.f.store.replace(docId, new LogDocument(buildPath(x.f.folder, "text.log"), FormatChoice.init)); // Retry
    destroy(old);
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs;

        const deadline = MonoTime.currTime + 3000.msecs; // the new reading loads apart
        while (!x.f.logs.info(log.to!uint).state.loaded && MonoTime.currTime < deadline)
        {
            x.f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    }

    const added = x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "2", "comment": "after"}`);
    assert(added.text.canFind("read anew") && added.structured["renumbered"].boolean, added.text);
    const listed = x.call("list_findings", `{}`);
    assert(withoutTimes(listed.text).canFind("record 1 (numbered before log " ~ log ~ " was read anew): before"), listed.text);
    assert(withoutTimes(listed.text).canFind("record 2: after"), "added after the reading");
    assert(listed.structured["findings"][0]["renumbered"].boolean);
}

@("remove_finding: removes it; an unknown id names those there are")
unittest
{
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("remove_finding");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "1", "comment": "a"}`);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "2", "comment": "b"}`);
    assert(x.call("remove_finding", `{"id": 1}`).text == "Finding 1 removed");
    assert(x.findings.list.length == 1 && x.findings.list[0].id == 2);
    const gone = errorOf({ x.call("remove_finding", `{"id": 1}`); });
    assert(gone.canFind("no finding 1"), gone);
}

@("remove_finding: the investigations whose results name it are said")
unittest
{
    import mcp.investigation_results : Conclusion, Confidence, InvestigationResult, Outcome, ResultContent;
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("remove_finding_result");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "1", "comment": "a"}`);
    x.results.set(InvestigationResult("boot", "a goal", ResultContent("q", Outcome.found, "a",
        [Conclusion("s", Confidence.proven, [1])])));
    const removed = x.call("remove_finding", `{"id": 1}`);
    assert(removed.text.canFind(`"boot"`) && removed.text.canFind("set_investigation_result"), removed.text);
}

@("list_findings: one finding by its id, the number the user names; one there isn't is said")
unittest
{
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("list_finding_id");
    scope (exit)
        x.f.close();
    const log = x.f.openText(5);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "1", "comment": "a"}`);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "2", "comment": "b"}`);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "3", "comment": "c"}`);
    x.call("remove_finding", `{"id": 1}`);
    const one = x.call("list_findings", `{"id": 2}`);
    assert(withoutTimes(one.text) == "1 finding\nFinding 2: log " ~ log ~ ", record 2: b", one.text);
    assert(one.structured["findings"].array.length == 1 && one.structured["findings"][0]["id"].integer == 2);
    const gone = errorOf({ x.call("list_findings", `{"id": 1}`); });
    assert(gone.canFind("no finding 1") && gone.canFind("2, 3"), gone);
    assert(errorOf({ x.call("list_findings", `{"id": 2, "logId": ` ~ log ~ `}`); }).canFind(`without "logId" and "after"`));
    assert(x.call("list_findings", `{"id": 2, "after": 0}`).structured["findings"].array.length == 1,
        "after 0 is no after: a client may send it as a default");
    assert(errorOf({ x.call("list_findings", `{"id": 2, "after": 1}`); }).canFind(`without "logId" and "after"`));
}

version (unittest) private string repeat(char c, size_t n)
{
    import std.array : replicate;

    return [c].replicate(n).idup;
}

@("list_findings: the data says in notes how many there are and why none")
unittest
{
    import mcp.tool_testing : notesOf;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto x = Fixture.make("finding_notes");
    scope (exit)
        x.f.close();
    const none = notesOf(x.call("list_findings", `{}`));
    assert(none.length == 1 && none[0].canFind("add_finding"), none.to!string);
    const log = x.f.openText(10);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": 3, "comment": "here"}`);
    const one = notesOf(x.call("list_findings", `{}`));
    assert(one.length == 1 && one[0].canFind("1") && !one[0].canFind("add_finding"), one.to!string);
}

@("add_finding, list_findings: of a stream, the records gone are left out, refused alone, and said")
unittest
{
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : canFind, startsWith;
    import std.array : array;
    import std.string : splitLines;

    auto x = Fixture.make("findings_trimmed");
    scope (exit)
        x.f.close();
    const id = x.f.openStream(20);
    string add(string records) => `{"logId": ` ~ id ~ `, "records": "` ~ records ~ `", "comment": "c"}`;
    x.call("add_finding", add("[2, 4)"));
    x.call("add_finding", add("[4, 9)"));
    x.call("add_finding", add("10"));
    assert(x.f.trimStream(id, 5) == 5);

    auto listed = x.call("list_findings", "{}");
    const lines = listed.text.splitLines.filter!(l => l.startsWith("Finding ")).array;
    assert(lines.length == 3, listed.text);
    // The first gone whole, the second its head, up to the first left
    assert(lines[0].canFind("[2, 4)") && lines[0].canFind("gone") && !lines[0].canFind("#5"), listed.text);
    assert(lines[1].canFind("[4, 9)") && lines[1].canFind("before #5") && lines[1].canFind("gone"), listed.text);
    assert(!lines[2].canFind("gone"), listed.text);
    const items = listed.structured["findings"].array;
    assert(items[0]["goneBefore"].integer == 5 && items[1]["goneBefore"].integer == 5 && "goneBefore" !in items[2].object);

    const added = x.call("add_finding", add("[3, 7)"));
    assert(added.structured["count"].integer == 2 && added.text.canFind("records [5, 7)"), added.text);
    assert(added.text.canFind("Records before #5 are gone"));
    assert(errorOf({ x.call("add_finding", add("[1, 4)")); }).canFind("Records before #5 are gone"));
    assert(errorOf({ x.call("add_finding", add("30")); }).canFind("[#5, #20)"));
}

// The text of records as utils/interval_set reads it, of what a model writes for it: the text quoted once more (a
// string of a string, "\"[5, 9)\""), a JSON array of pairs ("[[5, 9], [12, 14]]"), and a pair [from, to] alone. A
// pair is [from, to): the data of the answers writes an interval so (mcp/tools/record_range.rangesData), and a model
// copies it; the measurement that showed it is in docs/stories/script-api.md
private const(char)[] intervalText(const(char)[] text)
{
    import std.algorithm.searching : count, startsWith;
    import std.string : indexOfAny, strip;

    auto rest = text.strip;
    if (rest.length >= 2 && (rest[0] == '"' || rest[0] == '\'') && rest[$ - 1] == rest[0])
        rest = rest[1 .. $ - 1].strip;
    if (rest.length >= 2 && rest[0] == '[' && rest[$ - 1] == ']' && rest[1 .. $].strip.startsWith("["))
        rest = rest[1 .. $ - 1].strip;
    // A pair [from, to] as [from, to); a number or a list in brackets stays, for its refusal to quote what was sent
    char[] read;
    for (size_t at = 0; at < rest.length; )
    {
        const end = rest[at] == '[' ? rest[at + 1 .. $].indexOfAny("[])") : -1;
        if (end < 0)
        {
            read ~= rest[at++];
            continue;
        }
        const close = at + 1 + end;
        const item = rest[at .. close];
        read ~= item;
        if (rest[close] == '[') // a bracket inside: it opens the next item
        {
            at = close;
            continue;
        }
        read ~= rest[close] == ']' && item.count(',') == 1 ? ')' : rest[close];
        at = close + 1;
    }
    return read;
}

@("add_finding: a record number written 13.0 is read as 13, as every integer argument")
unittest
{
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("add_real");
    scope (exit)
        x.f.close();
    const id = x.f.openText(20);
    const added = x.call("add_finding", `{"logId": ` ~ id ~ `, "records": 13.0, "comment": "c"}`);
    assert(added.text.canFind("13") && !added.text.canFind("13.0"), added.text);
    const refused = errorOf({ x.call("add_finding", `{"logId": ` ~ id ~ `, "records": 13.5, "comment": "c"}`); });
    assert(refused.canFind(`"records"`), refused);
}

@("add_finding: records in quotes of their own, as a model writes a string of a string, are read without them")
unittest
{
    import utils.interval_set : IntervalSet;

    assert(IntervalSet.parse(intervalText(`"[1960090, 1960091)"`)).toString == "1960090");
    assert(IntervalSet.parse(intervalText(` "[3, 6), 9" `)).toString == "[3, 6), 9");
    assert(IntervalSet.parse(intervalText(`'7'`)).toString == "7");
}

@("add_finding: records as a JSON array of pairs, as a model writes intervals, are read as intervals [from, to)")
unittest
{
    import utils.interval_set : IntervalSet;

    assert(IntervalSet.parse(intervalText("[[597037, 597038]]")).toString == "597037");
    assert(IntervalSet.parse(intervalText(" [ [3, 6], [8,10] ] ")).toString == "[3, 6), [8, 10)");
    assert(IntervalSet.parse(intervalText(`"[[0, 4]]"`)).toString == "[0, 4)");
    assert(IntervalSet.parse(intervalText("[5, 9), 12")).toString == "[5, 9), 12", "the text of a set as it is");
}

@("add_finding: a pair [from, to] of records, as the data of the answers writes it, is read as [from, to)")
unittest
{
    import utils.interval_set : IntervalSet;

    assert(IntervalSet.parse(intervalText("[625093, 625094]")).toString == "625093", "one record");
    assert(IntervalSet.parse(intervalText("[1200, 1211]")).toString == "[1200, 1211)");
    assert(IntervalSet.parse(intervalText(`"[3, 6], 9, [10, 12)"`)).toString == "[3, 6), [9, 12)");
}

@("add_finding: only a pair in brackets is read as [from, to): a number or a list in them reaches the refusal as sent")
unittest
{
    assert(intervalText("[1300]") == "[1300]");
    assert(intervalText("[1, 2, 3]") == "[1, 2, 3]");
    assert(intervalText("[1, 2], [3], 4") == "[1, 2), [3], 4");
    assert(intervalText("[1, 2, [5, 9]") == "[1, 2, [5, 9)", "a bracket inside opens the next item");
}

@("add_finding: the copy of a file sent in a log stays while a finding names it, past the log let go and the server's end; without one it goes")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.conv : to;
    import std.file : exists;
    import utils.file_stamp : fileStamp;

    auto x = Fixture.make("finding_copy");
    scope (exit)
        x.f.close();
    const parent = x.f.open("outer.dlt", nestedLog(buildDltMessage() ~ buildDltMessage()));
    const noted = x.f.logs.openAttachedLog(parent, 0, null, x.f.owner);
    const other = x.f.logs.openAttachedLog(parent, 0, "dlt", x.f.owner); // another format: a copy of its own
    assert(noted.path != other.path && exists(noted.path) && exists(other.path));
    x.f.waitLoaded(noted.id.toInt);
    x.call("add_finding", `{"logId": ` ~ noted.id.toInt.to!string ~ `, "records": "0", "comment": "here"}`);

    x.f.logs.release(x.f.owner, "q");
    assert(exists(noted.path), "the finding leads to it");
    assert(fileStamp(noted.path) == x.findings.list[0].log.stamp, "as it was read");
    assert(!exists(other.path), "nothing leads to it");
    x.f.logs.closeAll();
    assert(exists(noted.path), "the server restarted: the findings outlive it");
}

@("add_finding: a finding added while the log let go waits for the store's thread keeps the copy")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.findings : FindingLog;
    import mcp.tool_testing : nestedLog;
    import std.datetime.systime : SysTime;
    import std.file : exists;

    // Runs every work at once, till it is busy: a work to run later waits for pump then
    static final class BusyThread : StoreThread
    {
        bool busy;
        private void delegate() nothrow[] _later;

        void run(scope void delegate() work, scope bool delegate() refused = null)
        {
            if (busy)
                throw new StoreUnavailable;
            work();
        }

        void later(void delegate() nothrow work) nothrow
        {
            _later ~= work;
        }

        void pump()
        {
            foreach (work; _later)
                work();
            _later = null;
        }
    }

    auto thread = new BusyThread;
    auto x = Fixture.make("finding_copy_later", thread);
    scope (exit)
        x.f.close();
    const parent = x.f.open("outer.dlt", nestedLog(buildDltMessage()));
    const log = x.f.logs.openAttachedLog(parent, 0, null, x.f.owner);
    thread.busy = true;
    x.f.logs.release(x.f.owner, "q");
    x.findings.add(FindingLog(log.id.toInt, log.generation, log.path, log.choice, log.stamp), [Interval(0, 0)], "here",
        null, ClientInfo.init, SysTime.init);
    thread.pump();
    assert(!x.f.store.isOpen(log.id), "let go");
    assert(exists(log.path), "asked as the file would go, not as the log was let go");
}

@("add_finding: its log isn't let go between the look at it and the finding added")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.conv : to;
    import std.file : exists;

    auto x = Fixture.make("finding_race");
    scope (exit)
        x.f.close();
    const parent = x.f.open("outer.dlt", nestedLog(buildDltMessage()));
    const copy = x.f.logs.openAttachedLog(parent, 0, null, x.f.owner);
    x.f.waitLoaded(copy.id.toInt);
    // Another thread closes the investigation as the finding is added: the lock of the logs is recursive, this thread
    // would pass it
    shared bool releasing, released;
    bool releasedMeanwhile;
    Thread closing;
    scope (exit) // before the logs close: it works over them, whatever failed here
        if (closing !is null)
            closing.join();
    x.findings.onChanged = (const(Finding)[]) nothrow {
        try
        {
            closing = new Thread({
                atomicStore(releasing, true);
                x.f.logs.release(x.f.owner, "q");
                atomicStore(released, true);
            });
            closing.start();
            foreach (_; 0 .. 5000) // the time given to the release counts from its start: a busy machine starts it late
                if (!atomicLoad(releasing))
                    Thread.sleep(1.msecs);
            foreach (_; 0 .. 50)
                if (!atomicLoad(released))
                    Thread.sleep(1.msecs);
            releasedMeanwhile = atomicLoad(released);
        }
        catch (Exception)
        {
        }
    };
    x.call("add_finding", `{"logId": ` ~ copy.id.toInt.to!string ~ `, "records": "0", "comment": "here"}`);
    x.findings.onChanged = null;
    assert(closing !is null, "the finding was added");
    closing.join();
    assert(!releasedMeanwhile && atomicLoad(released));
    assert(exists(copy.path));
}

@("remove_finding: removes no file: the log of the user stays, the copy of a file sent in a log too, till the owner's end")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog;
    import std.conv : to;
    import std.file : exists;

    auto x = Fixture.make("finding_removed");
    scope (exit)
        x.f.close();
    const parent = x.f.open("outer.dlt", nestedLog(buildDltMessage()));
    const outer = x.f.logs.info(parent).path;
    const copy = x.f.logs.openAttachedLog(parent, 0, null, x.f.owner);
    x.f.waitLoaded(copy.id.toInt);
    foreach (id; [parent, copy.id.toInt])
        x.call("add_finding", `{"logId": ` ~ id.to!string ~ `, "records": "0", "comment": "here"}`);
    x.f.logs.release(x.f.owner, "q");
    foreach (id; ["1", "2"])
        x.call("remove_finding", `{"id": ` ~ id ~ `}`);
    assert(exists(outer) && exists(copy.path));
}
