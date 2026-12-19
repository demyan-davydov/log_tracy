//! The findings of a server (docs/stories/mcp.md, «Находки»; docs/stories/mcp-stateless.md, stage 5): records of a log
//! the model notes with a comment, for the user to go to, shared by every session of the server; the owner of the
//! server keeps them (LogServer.findings: the window over a restart of its server). Findings keeps them, thread-safe
//! (its lock a leaf: nothing is called under it); the tools add_finding, list_findings and remove_finding over it. A
//! finding may name the investigation it is of (given by the model, checked as it is added). A finding is of a log of
//! an investigation or of a tab of the user, and
//! takes none (InvestigationLogs.look). It outlives the log it names: closed or read anew, the list says so
//! (InvestigationLogs.numbering); it keeps what finds that reading again (FindingLog) for the user to go to it after the log
//! is let go. Its id is the number the user sees in the app and names to the model ("5."); kept in memory only,
//! the ids start again with Log Tracy.
module mcp.findings;

import mcp.investigations : Investigations, investigationNameSchema, quoted;
import mcp.logs : InvestigationLogs;
import mcp.record_range : rangesData, recordsText;
import mcp.tool_texts : toolText;
import mcp.session : ClientInfo, clientText, notedResult, Tool, ToolError, ToolResult;
import mcp.time_text : wallTimeText;
import std.datetime.systime : SysTime;
import log_core.log_format : FormatChoice;
import std.json : JSONValue;
import utils.file_stamp : FileStamp;
import utils.interval_set : Interval;

//! The log of a finding: the reading of a file its numbers are of
struct FindingLog
{
    uint id; // of the log: the id of its document, as the model knows it (InvestigationLogs)
    uint generation; // of its document when the finding was added
    string path;
    FormatChoice choice; // the format it was read in
    FileStamp stamp; // of the file when it was opened
}

//! A finding of the server
struct Finding
{
    uint id; // from 1, never reused while Log Tracy runs: the number the user sees and names to the model
    FindingLog log;
    immutable(Interval)[] records; // ascending, disjoint
    size_t count; // of the records
    string comment;
    string investigation; // the name of the investigation it is of, as the model gave it; empty: none given
    ClientInfo client; // of the call that added it
    SysTime added;
}

//! The findings of a server, in the order they were added. Thread-safe
final class Findings
{
    import core.sync.mutex : Mutex;

    //! The most findings of a server, and characters of a comment: more is an error
    enum size_t maxFindings = 1000, maxComment = 4000;

    private Mutex _lock;
    private Finding[] _findings;
    private uint _lastId;

    //! Told the findings after each add or remove, outside the lock; null: none
    void delegate(const(Finding)[] findings) nothrow onChanged;

    this()
    {
        _lock = new Mutex;
    }

    //! @brief Adds a finding of the records `records` (ascending, disjoint), of the investigation `investigation` (its
    //!   name; null: none), by `client` at `when`
    //! @returns it, with its id
    //! @throws ToolError past the most findings or with a comment too long or empty
    Finding add(in FindingLog log, immutable(Interval)[] records, string comment, string investigation,
        ClientInfo client, SysTime when)
    {
        import std.algorithm.iteration : map, sum;

        import std.format : format;
        import std.range.primitives : walkLength;
        import std.utf : byDchar;
        import std.string : strip;

        if (comment.strip.length == 0)
            throw new ToolError("the comment is empty: say what the records show");
        const characters = comment.byDchar.walkLength; // an invalid sequence counts as one, never throws
        if (characters > maxComment)
            throw new ToolError(format!"the comment has %s characters: write at most %s characters"(characters,
                maxComment));
        Finding added;
        const(Finding)[] now;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            if (_findings.length >= maxFindings)
                throw new ToolError(format!"there are %s findings, the most kept: remove some with remove_finding"(
                    maxFindings));
            _findings ~= Finding(++_lastId, log, records, records.map!(i => i.length).sum, comment, investigation,
                client, when);
            added = _findings[$ - 1];
            now = _findings.dup;
        }
        tell(now);
        return added;
    }

    private void tell(const(Finding)[] now) nothrow
    {
        if (onChanged !is null)
            onChanged(now);
    }

    //! @returns the findings, in the order they were added
    Finding[] list()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _findings.dup;
    }

    //! @brief Removes the finding `id`
    //! @throws ToolError if there is none, naming those there are
    void remove(uint id)
    {
        import std.algorithm.mutation : remove;

        const(Finding)[] now;
        bool removed;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            foreach (i, ref f; _findings)
                if (f.id == id)
                {
                    _findings = _findings.remove(i);
                    now = _findings.dup;
                    removed = true;
                    break;
                }
            if (!removed)
                throw new ToolError(missingText(id, _findings));
        }
        tell(now);
    }

    //! @returns the finding `id`
    //! @throws ToolError if there is none, naming those there are
    Finding get(uint id)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (ref f; _findings)
            if (f.id == id)
                return f;
        throw new ToolError(missingText(id, _findings));
    }

    // Why there is no finding `id` among `findings`, and those there are (past `listed`, their count and the first and
    // last id): the numbers start again with Log Tracy, the user may name one of an earlier run
    private static string missingText(uint id, const(Finding)[] findings)
    {
        import std.algorithm.iteration : map;
        import std.format : format;

        enum listed = 10;
        const why = format!"no finding %s: removed, or Log Tracy was restarted since (the numbers start again)"(id);
        if (findings.length == 0)
            return why ~ "; there are no findings";
        if (findings.length <= listed)
            return format!"%s; the findings: %-(%s, %)"(why, findings.map!(f => f.id));
        return format!"%s; there are %s findings, %s to %s"(why, findings.length, findings[0].id, findings[$ - 1].id);
    }
}

//! @returns the tools over the findings `findings` of the server whose logs are `logs`, its investigations
//!   `investigations`
Tool[] findingTools(InvestigationLogs logs, Findings findings, Investigations investigations)
{
    import mcp.session : CallContext, ToolAnnotations;
    import std.json : parseJSON;

    Tool add = {
        name: "add_finding", title: "Note records of a log",
        description: toolText!"add_finding",
        inputSchema: parseJSON(`{"type": "object", "properties": {
            "investigation": ` ~ investigationNameSchema("Name of the investigation the finding is of, if any")
            ~ `,
            "logId": {"type": "integer", "description": "Id of the log: of an investigation (log.id() of a program) or of a tab of the user (list_tabs)"},
            "records": {"type": ["string", "integer"],
                "description": "A record number, or records and intervals [from, to), to excluded: [1200, 1211), 1300, as the answer of a record set of run_script gives them"},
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
            import mcp.arguments : Arguments;
            import std.format : format;

            auto args = Arguments(arguments, ["id"]);
            const id = cast(uint) args.integer("id", 1, uint.max);
            findings.remove(id);
            return ToolResult(format!"Finding %s removed"(id));
        },
    };
    return [add, list, remove];
}

// The answer of add_finding. The log is read before the finding is added, never under the
// lock of the findings (docs/stories/mcp.md, «Потоки: правила»)
private ToolResult addFinding(InvestigationLogs logs, Findings findings, Investigations investigations,
    const JSONValue arguments, ClientInfo client)
{
    import std.datetime.systime : Clock;

    import mcp.arguments : Arguments;
    import mcp.log_texts : goneText, loadStatus, markGone;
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
    if (args.has("records") && arguments["records"].type == JSONType.integer)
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

    const info = logs.look(log); // of an investigation or a tab of the user: a finding takes no log
    const available = info.state.records;
    const left = info.state.firstRecord; // of a stream whose head went; 0 otherwise
    const last = records.intervals[$ - 1].last;
    if (last >= available)
    {
        if (!info.state.loaded)
            throw new ToolError(format!"log %s has %,d records loaded so far (%s): #%s is not loaded yet"(log,
                available, loadStatus(info), last));
        throw new ToolError(available > left ? format!"log %s has %,d records: %s"(log, available - left, recordsText(left,
            available)) : format!"log %s has no records"(log));
    }
    const goneAsked = records.intervals[0].first < left;
    if (goneAsked)
    {
        if (last < left)
            throw new ToolError(goneText(left));
        records = records.from(left);
    }
    const intervals = cast(immutable(Interval)[]) records.intervals;
    const finding = findings.add(FindingLog(log, info.generation, info.path, info.choice, info.stamp), intervals,
        comment, investigation, client, Clock.currTime);
    auto text = format!"Finding %s: log %s, %s"(finding.id, log, findingRecordsText(finding));
    if (investigation.length)
        text ~= format!" (investigation %s)"(quoted(investigation));
    auto result = ToolResult(text, JSONValue(["id": JSONValue(cast(long) finding.id), "logId": JSONValue(cast(long) log),
        "records": rangesData(finding.records), "count": JSONValue(cast(long) finding.count)]));
    if (goneAsked)
        markGone(result, left);
    logs.markSaid(result, info); // the numbers may be of an earlier reading of the log
    return result;
}

// The answer of list_findings; it stops before the finding that would pass the budget
private ToolResult listFindings(InvestigationLogs logs, Findings findings, const JSONValue arguments)
{
    import mcp.arguments : Arguments;
    import mcp.session : answerBudget;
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
    import mcp.session : CallContext, Caller;
    import mcp.tool_testing : ToolFixture, errorOf;
    import std.json : parseJSON;

    private struct Fixture
    {
        ToolFixture f;
        Findings findings;
        Investigations investigations;
        Tool[] tools;

        static Fixture make(string name)
        {
            Fixture x;
            x.f = ToolFixture.make(name);
            import mcp.investigation_fields : InvestigationFields;

            x.findings = new Findings;
            x.investigations = new Investigations(new InvestigationFields, null);
            x.tools = findingTools(x.f.logs, x.findings, x.investigations);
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

@("Findings: added with ids from 1 never reused, listed in order, removed")
unittest
{
    import std.algorithm.searching : canFind;

    auto findings = new Findings;
    immutable(Interval)[] one = [Interval(5, 5)];
    const a = findings.add(FindingLog(3, 1), one, "first", null, ClientInfo.init, SysTime.init);
    const b = findings.add(FindingLog(3, 1), one, "second", null, ClientInfo.init, SysTime.init);
    assert(a.id == 1 && b.id == 2 && a.log.id == 3 && a.comment == "first");
    findings.remove(1);
    const c = findings.add(FindingLog(4, 2), one, "third", null, ClientInfo.init, SysTime.init);
    assert(c.id == 3, "an id is never reused");
    const list = findings.list;
    assert(list.length == 2 && list[0].id == 2 && list[1].id == 3 && list[1].log.generation == 2);
    assert(errorOf({ findings.remove(1); }) == "no finding 1: removed, or Log Tracy was restarted since (the numbers "
        ~ "start again); the findings: 2, 3");
    findings.remove(2);
    findings.remove(3);
    assert(errorOf({ findings.remove(3); }) == "no finding 3: removed, or Log Tracy was restarted since (the numbers "
        ~ "start again); there are no findings");
    assert(new Findings().add(FindingLog(3, 1), [Interval(5, 7), Interval(9, 9)], "four", null, ClientInfo.init,
        SysTime.init).count == 4, "counted from the records");

    const(Finding)[][] told;
    auto watched = new Findings;
    watched.onChanged = (const(Finding)[] list) nothrow { told ~= list; };
    watched.add(FindingLog(3, 1, "/a.log"), one, "a", null, ClientInfo.init, SysTime.init);
    watched.add(FindingLog(3, 1, "/a.log"), one, "b", null, ClientInfo.init, SysTime.init);
    watched.remove(1);
    assert(told.length == 3 && told[1].length == 2 && told[2].length == 1 && told[2][0].comment == "b"
        && told[2][0].log.path == "/a.log", "the whole list after each change");
}

@("Findings: the most findings and characters of a comment; an empty comment")
unittest
{
    import std.algorithm.searching : canFind;
    import std.array : replicate;

    auto findings = new Findings;
    immutable(Interval)[] one = [Interval(5, 5)];
    assert(errorOf({ findings.add(FindingLog(3, 1), one, "x".replicate(Findings.maxComment + 1), null, ClientInfo.init, SysTime.init); })
        .canFind("at most 4000 characters"));
    assert(errorOf({ findings.add(FindingLog(3, 1), one, " ", null, ClientInfo.init, SysTime.init); }).canFind("comment is empty"));
    findings.add(FindingLog(3, 1), one, "ä".replicate(Findings.maxComment), null, ClientInfo.init, SysTime.init); // characters, not bytes
    foreach (i; 1 .. Findings.maxFindings)
        findings.add(FindingLog(3, 1), one, "x", null, ClientInfo.init, SysTime.init);
    assert(errorOf({ findings.add(FindingLog(3, 1), one, "x", null, ClientInfo.init, SysTime.init); }).canFind("1000 findings"));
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

    assert(errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "[18, 21)", "comment": "x"}`); })
        == "log " ~ log ~ " has 20 records: [#0, #20)");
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
    import std.algorithm.searching : canFind;

    auto x = Fixture.make("add_finding_loading");
    scope (exit)
        x.f.close();
    const log = x.f.openLoading(10);
    const e = errorOf({ x.call("add_finding", `{"logId": ` ~ log ~ `, "records": "100000", "comment": "x"}`); });
    assert(e.canFind("records loaded so far") && e.canFind("loading"), e);
}

@("list_findings: all or of a log, a closed log said, the rest after the budget")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto x = Fixture.make("list_findings");
    scope (exit)
        x.f.close();
    assert(x.call("list_findings", `{}`).text == "No findings yet: add_finding adds one");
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

    foreach (i; 0 .. 50) // 50,000 characters: past the budget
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
    import mcp.session : Caller, ClientInfo;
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
    assert(errorOf({ x.call("remove_finding", `{"id": 1}`); }).canFind("no finding 1: removed, or Log Tracy was restarted"));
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
    assert(gone == "no finding 1: removed, or Log Tracy was restarted since (the numbers start again); the findings: 2, 3",
        gone);
    assert(errorOf({ x.call("list_findings", `{"id": 2, "logId": ` ~ log ~ `}`); }).canFind(`without "logId" and "after"`));
    assert(x.call("list_findings", `{"id": 2, "after": 0}`).structured["findings"].array.length == 1,
        "after 0 is no after: a client may send it as a default");
    assert(errorOf({ x.call("list_findings", `{"id": 2, "after": 1}`); }).canFind(`without "logId" and "after"`));
}

@("Findings: one missing names a few there are, of many their count and range")
unittest
{
    auto findings = new Findings;
    immutable(Interval)[] one = [Interval(5, 5)];
    foreach (i; 0 .. 30)
        findings.add(FindingLog(3, 1), one, "x", null, ClientInfo.init, SysTime.init);
    findings.remove(7);
    assert(errorOf({ findings.get(7); }) == "no finding 7: removed, or Log Tracy was restarted since (the numbers "
        ~ "start again); there are 29 findings, 1 to 30");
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
    import std.conv : to;

    auto x = Fixture.make("finding_notes");
    scope (exit)
        x.f.close();
    assert(notesOf(x.call("list_findings", `{}`)) == ["No findings yet: add_finding adds one"]);
    const log = x.f.openText(10);
    x.call("add_finding", `{"logId": ` ~ log ~ `, "records": 3, "comment": "here"}`);
    assert(notesOf(x.call("list_findings", `{}`)) == ["1 finding"]);
}

@("add_finding, list_findings: of a stream, the records gone are left out, refused alone, and said")
unittest
{
    import std.algorithm.searching : canFind;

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
    assert(listed.text.canFind("record") && listed.text.canFind("[2, 4) (2 records) (gone: the stream keeps only its latest records)"),
        listed.text);
    assert(listed.text.canFind("[4, 9) (5 records) (those before #5 are gone)"), listed.text);
    const items = listed.structured["findings"].array;
    assert(items[0]["goneBefore"].integer == 5 && items[1]["goneBefore"].integer == 5 && "goneBefore" !in items[2].object);

    const added = x.call("add_finding", add("[3, 7)"));
    assert(added.structured["count"].integer == 2 && added.text.canFind("records [5, 7)"), added.text);
    assert(added.text.canFind("Records before #5 are gone"));
    assert(errorOf({ x.call("add_finding", add("[1, 4)")); }).canFind("Records before #5 are gone"));
    assert(errorOf({ x.call("add_finding", add("30")); }).canFind("[#5, #20)"));
}

// The text of records as utils/interval_set reads it, of what a model writes for it: the text quoted once more (a
// string of a string, "\"[5, 9)\""), a JSON array of pairs ("[[5, 9], [12, 14]]", each [from, to))
private const(char)[] intervalText(const(char)[] text)
{
    import std.algorithm.searching : startsWith;
    import std.array : replace;
    import std.string : strip;

    auto rest = text.strip;
    if (rest.length >= 2 && (rest[0] == '"' || rest[0] == '\'') && rest[$ - 1] == rest[0])
        rest = rest[1 .. $ - 1].strip;
    if (rest.length >= 2 && rest[0] == '[' && rest[$ - 1] == ']' && rest[1 .. $].strip.startsWith("["))
        rest = rest[1 .. $ - 1].strip.replace("]", ")");
    return rest;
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
