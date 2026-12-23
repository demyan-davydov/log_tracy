//! What the script reads of the MCP server of the window, as JSON: the MCP section of Settings (settingsJson), the MCP
//! Server page (pageJson, findingsJson, resultsJson, journalJson) and the commands that connect a client (connectJson).
//! The names and units of their members are given here, but those of the settings, which are the ones of their file
//! (ui/app_settings mcpToJson). The answer of a jump to a finding is no data of the page: AppSession.goToMcpFinding
//! writes it. The values come as they are (ui/mcp_control, records of the core), nothing is asked of a server, a
//! document or a file here.
//! A value of an enumeration is told by the name of its member, one of the enumerations of strings of
//! mcp/investigation_results (Outcome, Confidence, HypothesisStatus) by its string: the page compares these words.
//! A time is in ms since 1970, a duration in ms, a client as clientText names it ("" if unnamed).
module ui.mcp_json;

import mcp.call_journal : CallEntry;
import mcp.investigation_results : InvestigationResult;
import std.datetime.systime : SysTime;
import std.json : JSONValue;
import ui.app_settings : McpSettings;
import ui.connect_commands : ConnectCommands;
import ui.finding_jump : FindingJump;
import ui.mcp_control : McpFinding, McpHeldLog, McpInvestigations, McpServerState;

//! The server with its settings: what Settings and the page both show
struct ServerShown
{
    McpSettings settings;
    /// as in effect (mcpEnabled): the settings may leave it to the build; `state.enabled` is what the server was told last
    bool enabled;
    size_t cores; /// of the processor: the choice of threads goes up to them
    McpServerState state;
    string error; /// McpServerState.failure translated, "" if none: what the JSON tells of it
}

//! What the page shows but the findings, the results and the journal, which are asked apart
struct PageShown
{
    ServerShown server;
    const(McpHeldLog)[] logs;
    McpInvestigations investigations;
    ulong journalRevision; /// McpControl.journalRevision
    ulong resultsRevision; /// McpControl.resultsRevision
}

//! A finding with where it leads now
struct FindingShown
{
    McpFinding finding;
    FindingJump jump;
    size_t firstRecord; /// the first record left of the stream it leads to; else 0
}

//! @returns the MCP section of Settings: {"enabled" (as in effect), "port", "token", "agentThreads" ("half", "max" or a
//!   number), "agentPriority" ("low", "normal"), "agentFullSpeed", "cores", "state": {"enabled" (as applied to the
//!   server last: false before the window has one, whatever the settings say), "running", "port" (it serves on, else the
//!   one of the settings applied), "sessions" (open now), "error" (why it doesn't serve though on, translated; else ""), "sharing" (the state of the
//!   app is shared with the AI clients)}}
string settingsJson(const ServerShown server)
{
    import ui.app_settings : mcpToJson;

    auto j = shownSettings(mcpToJson(server.settings), server.enabled, server.cores);
    j.object["state"] = stateValue(server);
    return j.toString;
}

//! @returns the page: {"state" (as in settingsJson), "settings" (as settingsJson, without "token" and "state"), "logs"
//!   (that the investigations hold): [{"id", "path", "name" (as a tab names it), "investigations" (the names of those
//!   that hold it)}], "investigations": {"investigations" (open, then closing): [{"name", "goal", "created",
//!   "lastCallBy", "lastCallAt", "running" (its programs running now), "closing" (closed, a program of it runs still),
//!   "totals"}], "closed": [{"name", "goal", "by" ("model", "idle", "sessionEnded", "user"), "when", "lastCallBy",
//!   "lastCallAt", "totals"}], "clients": [{"client", "lastCall"}]}, "journal", "results" (the revisions of journalJson
//!   and resultsJson)}. "totals", only once a call of the investigation ended: {"spent" (from the start of its first
//!   call to the end of its latest), "busy" (while any of its calls ran), "characters" (the model wrote and read)}
string pageJson(const PageShown page)
{
    import ui.app_settings : mcpWithoutTokenToJson;

    return JSONValue(["state": stateValue(page.server),
        "settings": shownSettings(mcpWithoutTokenToJson(page.server.settings), page.server.enabled, page.server.cores),
        "logs": logsValue(page.logs), "investigations": investigationsValue(page.investigations),
        "journal": JSONValue(page.journalRevision), "results": JSONValue(page.resultsRevision)]).toString;
}

//! @returns the findings, as given: [{"id", "path", "name" (as a tab names its log), "records": [[first, last]], "count",
//!   "comment", "jump" (where it leads: a member of FindingJump), "firstRecord" (FindingShown), "investigation" ("" if
//!   none), "addedBy" (the client), "added"}]
string findingsJson(const FindingShown[] findings)
{
    import log_core.stream_address : sourceDisplayName;
    import std.conv : to;

    JSONValue[] shown;
    foreach (ref f; findings)
    {
        JSONValue[] records;
        foreach (r; f.finding.records)
            records ~= JSONValue([r.first, r.last]);
        shown ~= JSONValue(["id": JSONValue(f.finding.id), "path": JSONValue(f.finding.path),
            "name": JSONValue(sourceDisplayName(f.finding.path)), "records": JSONValue(records),
            "count": JSONValue(f.finding.count), "comment": JSONValue(f.finding.comment),
            "jump": JSONValue(f.jump.to!string), "firstRecord": JSONValue(f.firstRecord),
            "investigation": JSONValue(f.finding.investigation), "addedBy": JSONValue(f.finding.addedBy),
            "added": msecsOf(f.finding.added)]);
    }
    return JSONValue(shown).toString;
}

//! @returns the results of investigations, as given: [{"investigation" (its name), "goal" (of the investigation),
//!   "question" (it answers: the goal, or as made clearer), "outcome" ("found", "suspected", "nothing_found",
//!   "not_enough_data"), "answer", "conclusions": [{"statement", "confidence" ("proven", "likely", "guess"), "findings",
//!   "against" (ids of findings, removed since or not), "doubts"}], "hypotheses" (not taken): [{"statement", "status"
//!   ("rejected", "undecided"), "why"}], "checked", "unchecked" (texts), "client" (that set it), "when", "wentOn" (the
//!   investigation went on since: it may be of the past)}]; texts not given are ""
string resultsJson(const InvestigationResult[] results)
{
    import mcp.caller : clientText;

    JSONValue[] shown;
    foreach (ref r; results)
    {
        JSONValue[] conclusions, hypotheses;
        foreach (ref c; r.content.conclusions)
            conclusions ~= JSONValue(["statement": JSONValue(c.statement), "confidence": JSONValue(cast(string) c.confidence),
                "findings": JSONValue(c.findings.dup), "against": JSONValue(c.against.dup), "doubts": JSONValue(c.doubts)]);
        foreach (ref h; r.content.hypotheses)
            hypotheses ~= JSONValue(["statement": h.statement, "status": cast(string) h.status, "why": h.why]);
        shown ~= JSONValue(["investigation": JSONValue(r.investigation), "goal": JSONValue(r.goal),
            "question": JSONValue(r.content.question), "outcome": JSONValue(cast(string) r.content.outcome),
            "answer": JSONValue(r.content.answer), "conclusions": JSONValue(conclusions),
            "hypotheses": JSONValue(hypotheses), "checked": JSONValue(r.content.checked.dup),
            "unchecked": JSONValue(r.content.unchecked.dup), "client": JSONValue(clientText(r.client)),
            "when": msecsOf(r.when), "wentOn": JSONValue(r.wentOn)]);
    }
    return JSONValue(shown).toString;
}

//! @returns the calls of the journal, as given: [{"id", "tool", "client" (who called), "investigation" (the name of the
//!   one it is of, "" if none), "investigationStep" (what it did to it: "none", "opens", "closes", "concludes"),
//!   "arguments" (short, without the investigation and the code), "code" (what it ran, "" if none), "started", "took",
//!   "state" ("running", "done", "failed", "cancelled"), "error", "errorLine", "errorColumn" (where its script failed,
//!   from 1; 0: not told), "task" (what became of its task of MCP: "none", "running", "waiting", "fetched", "dropped"),
//!   "keptUntil" (only of one waiting)}]. Up to megabytes with the code: written once, never parsed again in D
string journalJson(const CallEntry[] calls)
{
    import mcp.call_journal : CallTask;
    import std.conv : to;

    JSONValue[] shown;
    foreach (ref c; calls)
    {
        JSONValue j = ["id": JSONValue(c.id), "tool": JSONValue(c.tool), "client": JSONValue(c.client),
            "investigation": JSONValue(c.investigation),
            "investigationStep": JSONValue(c.investigationStep.to!string), "arguments": JSONValue(c.arguments),
            "code": JSONValue(c.code), "started": msecsOf(c.started), "took": JSONValue(c.took.total!"msecs"),
            "state": JSONValue(c.state.to!string), "error": JSONValue(c.error),
            "errorLine": JSONValue(c.errorPlace.line), "errorColumn": JSONValue(c.errorPlace.column),
            "task": JSONValue(c.task.to!string)];
        if (c.task == CallTask.waiting)
            j.object["keptUntil"] = msecsOf(c.keptUntil);
        shown ~= j;
    }
    return JSONValue(shown).toString;
}

//! @returns the commands, by the names of ConnectCommands: {"stdio", "codex", "gemini", "vscode", "opencode", "json",
//!   "http"}
string connectJson(const ConnectCommands commands)
{
    return JSONValue(["stdio": commands.stdio, "codex": commands.codex, "gemini": commands.gemini,
        "vscode": commands.vscode, "opencode": commands.opencode, "json": commands.json, "http": commands.http]).toString;
}

// `settings` (mcpToJson, with the token or without) with `enabled`, as in effect, in place of its own, and `cores` added
private JSONValue shownSettings(JSONValue settings, bool enabled, size_t cores)
{
    settings.object["enabled"] = JSONValue(enabled);
    settings.object["cores"] = JSONValue(cores);
    return settings;
}

private JSONValue stateValue(const ServerShown server)
{
    const state = server.state;
    return JSONValue(["enabled": JSONValue(state.enabled), "running": JSONValue(state.running),
        "port": JSONValue(state.port), "sessions": JSONValue(state.sessions), "error": JSONValue(server.error),
        "sharing": JSONValue(state.sharing)]);
}

private JSONValue logsValue(const McpHeldLog[] logs)
{
    import log_core.stream_address : sourceDisplayName;

    JSONValue[] shown;
    foreach (ref log; logs)
        shown ~= JSONValue(["id": JSONValue(log.id), "path": JSONValue(log.path),
            "name": JSONValue(sourceDisplayName(log.path)), "investigations": JSONValue(log.investigations.dup)]);
    return JSONValue(shown);
}

private JSONValue investigationsValue(const McpInvestigations investigations)
{
    import mcp.caller : clientText;
    import mcp.investigation_id : InvestigationId;
    import mcp.investigation_info : InvestigationInfo;
    import std.conv : to;

    JSONValue withTotals(JSONValue j, InvestigationId id)
    {
        if (const c = id in investigations.costs)
            j.object["totals"] = JSONValue(["spent": JSONValue((c.last - c.first).total!"msecs"),
                "busy": JSONValue(c.busy.total!"msecs"), "characters": JSONValue(c.characters)]);
        return j;
    }

    JSONValue going(const InvestigationInfo i, bool closing)
    {
        return withTotals(JSONValue(["name": JSONValue(i.name), "goal": JSONValue(i.goal), "created": msecsOf(i.created),
            "lastCallBy": JSONValue(clientText(i.lastCaller.client)), "lastCallAt": msecsOf(i.lastCallAt),
            "running": JSONValue(i.running), "closing": JSONValue(closing)]), i.id);
    }

    JSONValue[] shown, closed, clients;
    foreach (ref i; investigations.open)
        shown ~= going(i, false);
    foreach (ref i; investigations.closing)
        shown ~= going(i, true);
    foreach (ref c; investigations.closed)
        closed ~= withTotals(JSONValue(["name": JSONValue(c.name), "goal": JSONValue(c.goal), "by": JSONValue(c.by.to!string),
            "when": msecsOf(c.when), "lastCallBy": JSONValue(clientText(c.lastCaller.client)),
            "lastCallAt": msecsOf(c.lastCallAt)]), c.id);
    foreach (ref c; investigations.clients)
        clients ~= JSONValue(["client": JSONValue(c.client), "lastCall": msecsOf(c.lastCall)]);
    return JSONValue(["investigations": JSONValue(shown), "closed": JSONValue(closed), "clients": JSONValue(clients)]);
}

private JSONValue msecsOf(SysTime time)
{
    import utils.iso_time : unixMsecs;

    return JSONValue(unixMsecs(time));
}

version (unittest)
{
    import std.json : parseJSON;

    // `json` is `expected`, however its members are ordered
    private void same(string json, string expected, size_t line = __LINE__)
    {
        import core.exception : AssertError;

        if (parseJSON(json) != parseJSON(expected))
            throw new AssertError(json ~ "\nis not\n" ~ expected, __FILE__, line);
    }

    // The time of `msecs` since 1970
    private SysTime at(long msecs)
    {
        import core.time : dur;
        import std.datetime.timezone : UTC;

        return SysTime.fromUnixTime(0, UTC()) + dur!"msecs"(msecs);
    }

    private ServerShown shownServer()
    {
        import ui.app_settings : McpAgents, McpEnabled;
        import utils.tr_text : trText;

        return ServerShown(McpSettings(McpEnabled.byBuild, 50_000, "secret", McpAgents.init), true, 8,
            McpServerState(true, false, 50_001, 2, trText("Not translated"), true), "Busy");
    }
}

@("settingsJson: the settings with the token, on as in effect, the state of the server with its error translated")
unittest
{
    same(settingsJson(shownServer), `{"enabled": true, "port": 50000, "token": "secret", "agentThreads": "half",
        "agentPriority": "low", "agentFullSpeed": true, "cores": 8, "state": {"enabled": true, "running": false,
        "port": 50001, "sessions": 2, "error": "Busy", "sharing": true}}`);

    import ui.app_settings : McpAgents, McpAgentThreads;

    ServerShown chosen;
    chosen.settings.agents = McpAgents(McpAgentThreads.max, 0, false);
    const most = parseJSON(settingsJson(chosen));
    assert(most["agentThreads"].str == "max" && most["agentPriority"].str == "normal", most.toString);
    chosen.settings.agents = McpAgents(McpAgentThreads.count, 3);
    assert(parseJSON(settingsJson(chosen))["agentThreads"].integer == 3);
}

@("pageJson: a server not given yet: off, nothing held, no revision")
unittest
{
    same(pageJson(PageShown.init), `{"state": {"enabled": false, "running": false, "port": 0, "sessions": 0, "error": "",
        "sharing": false}, "settings": {"enabled": false, "port": 47231, "agentThreads": "half", "agentPriority": "low",
        "agentFullSpeed": true, "cores": 0}, "logs": [], "investigations": {"investigations": [], "closed": [],
        "clients": []}, "journal": 0, "results": 0}`);
}

@("pageJson: the state, the settings without the token, the logs, the investigations open, closing and closed with what their calls came to, the clients, the revisions")
unittest
{
    import core.time : msecs;
    import mcp.caller : Caller, ClientInfo;
    import mcp.closed_names : ClosedBy, ClosedName;
    import mcp.investigation_costs : InvestigationCost;
    import mcp.investigation_id : InvestigationId;
    import mcp.investigation_info : InvestigationInfo;
    import mcp.work_journal : ClientSeen;
    import std.algorithm.searching : canFind;

    PageShown page;
    page.server = shownServer;
    page.logs = [McpHeldLog(4, "/logs/a.log", ["boot", "net"])];
    page.journalRevision = 7;
    page.resultsRevision = 3;
    const codex = Caller(ClientInfo("codex", "0.9"));
    InvestigationInfo boot = {id: InvestigationId(1), name: "boot", goal: "why", created: at(1000), lastCaller: codex,
        lastCallAt: at(2000), running: 2};
    InvestigationInfo net = {id: InvestigationId(2), name: "net", goal: "lost", created: at(3000), lastCallAt: at(4000),
        running: 1};
    ClosedName old = {id: InvestigationId(3), name: "old", goal: "g", by: ClosedBy.idle, when: at(6000), lastCaller: codex,
        lastCallAt: at(5000)};
    ClosedName unused = {id: InvestigationId(4), name: "unused", goal: "u", by: ClosedBy.user, when: at(8000),
        lastCallAt: at(7000)};
    auto costs = [InvestigationId(1): InvestigationCost(at(1000), at(2500), 700.msecs, 42),
        InvestigationId(3): InvestigationCost(at(4000), at(5000), 10.msecs, 5)];
    page.investigations = McpInvestigations([boot], [net], [old, unused], [ClientSeen("codex 0.9", at(9000))], costs);

    const json = pageJson(page);
    same(json, `{"state": {"enabled": true, "running": false, "port": 50001, "sessions": 2, "error": "Busy", "sharing": true},
        "settings": {"enabled": true, "port": 50000, "agentThreads": "half", "agentPriority": "low", "agentFullSpeed": true,
            "cores": 8},
        "logs": [{"id": 4, "path": "/logs/a.log", "name": "a.log", "investigations": ["boot", "net"]}],
        "investigations": {
            "investigations": [
                {"name": "boot", "goal": "why", "created": 1000, "lastCallBy": "codex 0.9", "lastCallAt": 2000, "running": 2,
                    "closing": false, "totals": {"spent": 1500, "busy": 700, "characters": 42}},
                {"name": "net", "goal": "lost", "created": 3000, "lastCallBy": "", "lastCallAt": 4000, "running": 1,
                    "closing": true}],
            "closed": [
                {"name": "old", "goal": "g", "by": "idle", "when": 6000, "lastCallBy": "codex 0.9", "lastCallAt": 5000,
                    "totals": {"spent": 1000, "busy": 10, "characters": 5}},
                {"name": "unused", "goal": "u", "by": "user", "when": 8000, "lastCallBy": "", "lastCallAt": 7000}],
            "clients": [{"client": "codex 0.9", "lastCall": 9000}]},
        "journal": 7, "results": 3}`);
    assert(!json.canFind("secret"), "the token is not the page's: " ~ json);
}

@("findingsJson: the finding with its records, the name of its log and where it leads")
unittest
{
    import utils.interval_set : Interval;

    McpFinding f;
    f.id = 5;
    f.path = "/logs/a.log";
    f.records = [Interval(1, 2), Interval(7, 7)];
    f.count = 3;
    f.comment = "here";
    f.investigation = "boot";
    f.addedBy = "codex 0.9";
    f.added = at(1500);
    same(findingsJson([FindingShown(f, FindingJump.tab, 1)]), `[{"id": 5, "path": "/logs/a.log", "name": "a.log",
        "records": [[1, 2], [7, 7]], "count": 3, "comment": "here", "jump": "tab", "firstRecord": 1, "investigation": "boot",
        "addedBy": "codex 0.9", "added": 1500}]`);
    same(findingsJson(null), "[]");
}

@("resultsJson: the result with its conclusions and hypotheses; what is not given is empty")
unittest
{
    import mcp.caller : ClientInfo;
    import mcp.investigation_results : Conclusion, Confidence, Hypothesis, HypothesisStatus, Outcome, ResultContent;

    const content = ResultContent("q", Outcome.nothingFound, "none", [Conclusion("s", Confidence.likely, [1, 2], [3], "d")],
        [Hypothesis("h", HypothesisStatus.undecided, "w")], ["all"], ["the rest"]);
    same(resultsJson([InvestigationResult("boot", "why", content, ClientInfo("codex", "0.9"), at(1500), true)]),
        `[{"investigation": "boot", "goal": "why", "question": "q", "outcome": "nothing_found", "answer": "none",
        "conclusions": [{"statement": "s", "confidence": "likely", "findings": [1, 2], "against": [3], "doubts": "d"}],
        "hypotheses": [{"statement": "h", "status": "undecided", "why": "w"}], "checked": ["all"], "unchecked": ["the rest"],
        "client": "codex 0.9", "when": 1500, "wentOn": true}]`);
    ResultContent bare;
    bare.outcome = Outcome.found;
    same(resultsJson([InvestigationResult("boot", null, bare, ClientInfo.init, at(0), false)]),
        `[{"investigation": "boot", "goal": "", "question": "", "outcome": "found", "answer": "", "conclusions": [],
        "hypotheses": [], "checked": [], "unchecked": [], "client": "", "when": 0, "wentOn": false}]`);
    same(resultsJson(null), "[]");
}

@("journalJson: the call with where its script failed; until when its result is kept only while it waits")
unittest
{
    import core.time : msecs;
    import mcp.call_journal : CallState, CallTask, ErrorPlace, InvestigationStep;

    CallEntry failed = {id: 1, tool: "run_script", client: "codex 0.9", investigation: "boot", arguments: "a: 1",
        started: at(1000), took: 250.msecs, state: CallState.failed, error: "no", errorPlace: ErrorPlace(3, 9), code: "x()"};
    CallEntry waits = {id: 2, tool: "close_investigation", started: at(2000), state: CallState.done,
        investigationStep: InvestigationStep.closes, task: CallTask.waiting, keptUntil: at(9000)};
    same(journalJson([failed, waits]), `[
        {"id": 1, "tool": "run_script", "client": "codex 0.9", "investigation": "boot", "investigationStep": "none",
            "arguments": "a: 1", "code": "x()", "started": 1000, "took": 250, "state": "failed", "error": "no",
            "errorLine": 3, "errorColumn": 9, "task": "none"},
        {"id": 2, "tool": "close_investigation", "client": "", "investigation": "", "investigationStep": "closes",
            "arguments": "", "code": "", "started": 2000, "took": 0, "state": "done", "error": "", "errorLine": 0,
            "errorColumn": 0, "task": "waiting", "keptUntil": 9000}]`);
    same(journalJson(null), "[]");
}

@("connectJson: each command by its name")
unittest
{
    same(connectJson(ConnectCommands("a", "b", "c", "d", "e", "f", "g")), `{"stdio": "a", "codex": "b", "gemini": "c",
        "vscode": "d", "opencode": "e", "json": "f", "http": "g"}`);
}

@("mcp_json: the words of the enumerations the page compares, of every member: one changed in D changes the JSON")
unittest
{
    import mcp.call_journal : CallState, CallTask, InvestigationStep;
    import mcp.closed_names : ClosedBy, ClosedName;
    import mcp.investigation_results : Conclusion, Confidence, Hypothesis, HypothesisStatus, Outcome;
    import std.traits : EnumMembers;

    // The word of each member of E, as `word` finds it in the JSON
    string[] words(E)(string delegate(E) word)
    {
        string[] all;
        foreach (member; [EnumMembers!E])
            all ~= word(member);
        return all;
    }

    string ofCall(CallEntry call, string name) => parseJSON(journalJson([call]))[0][name].str;
    JSONValue ofResult(InvestigationResult result) => parseJSON(resultsJson([result]))[0];

    assert(words((CallState s) { CallEntry c = {state: s}; return ofCall(c, "state"); })
        == ["running", "done", "failed", "cancelled"]);
    assert(words((CallTask t) { CallEntry c = {task: t}; return ofCall(c, "task"); })
        == ["none", "running", "waiting", "fetched", "dropped"]);
    assert(words((InvestigationStep s) { CallEntry c = {investigationStep: s}; return ofCall(c, "investigationStep"); })
        == ["none", "opens", "closes", "concludes"]);
    assert(words((ClosedBy by) {
        ClosedName closed = {by: by};
        PageShown page;
        page.investigations.closed = [closed];
        return parseJSON(pageJson(page))["investigations"]["closed"][0]["by"].str;
    }) == ["model", "idle", "sessionEnded", "user"]);
    assert(words((FindingJump jump) => parseJSON(findingsJson([FindingShown(McpFinding.init, jump)]))[0]["jump"].str)
        == ["tab", "open", "formatDiffers", "fileChanged", "fileMissing", "streamClosed", "trimmed"]);
    assert(words((Outcome outcome) {
        InvestigationResult r;
        r.content.outcome = outcome;
        return ofResult(r)["outcome"].str;
    }) == ["found", "suspected", "nothing_found", "not_enough_data"]);
    assert(words((Confidence confidence) {
        Conclusion c = {confidence: confidence};
        InvestigationResult r;
        r.content.conclusions = [c];
        return ofResult(r)["conclusions"][0]["confidence"].str;
    }) == ["proven", "likely", "guess"]);
    assert(words((HypothesisStatus status) {
        Hypothesis h = {status: status};
        InvestigationResult r;
        r.content.hypotheses = [h];
        return ofResult(r)["hypotheses"][0]["status"].str;
    }) == ["rejected", "undecided"]);
}
