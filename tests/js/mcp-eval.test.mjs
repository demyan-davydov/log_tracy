import { test } from "node:test";
import assert from "node:assert/strict";
import { join } from "node:path";
import { agentQuestion, answerProblems, attemptRows, claudeArgs, evalUsage, investigatorAgent, marksScript, marksVerdict, nameProblems, pairLogs, parseEvalArgs,
    readStream, resultCounts, resultLine, reportSchema, sandboxProfile, scoreReport, sandboxVerdict, serverConfig, strayPaths,
    versionLine } from "../../scripts/utils/mcp-eval.mjs";

// What a run costs and how long it may take: picked by hand and changed with every model, so not pinned here
const { model, effort, budget, timeout } = parseEvalArgs(["run"]);
const defaults = { logs: "test_data/mcp/logs", answers: "test_data/mcp-answers", program: null, help: false,
    model, effort, runs: 1, only: [], budget, timeout, out: null, delegate: false, goal: false, series: [], entries: false };

test("a run is bounded in money and time, by a model and an effort the usage tells", () => {
    assert.ok(budget > 0 && budget < Infinity && timeout > 0 && timeout < Infinity);
    assert.match(model, /^claude-/);
    for (const value of [model, effort, budget, timeout])
        assert.ok(evalUsage.includes(`(default: ${value})`), `(default: ${value})`);
});

test("parseEvalArgs: check with the folders and the program; help; anything else refused", () => {
    assert.deepEqual(parseEvalArgs(["check"]), { ...defaults, command: "check" });
    assert.deepEqual(parseEvalArgs(["check", "--logs", "a", "--answers", "b", "--program", "c"]),
        { ...defaults, command: "check", logs: "a", answers: "b", program: "c" });
    assert.equal(parseEvalArgs(["--help"]).help, true);
    assert.equal(parseEvalArgs(["run", "--goal"]).goal, true);
    assert.equal(parseEvalArgs([]).help, true, "no command: the help");
    assert.throws(() => parseEvalArgs(["rank"]), /unknown command rank/);
    assert.throws(() => parseEvalArgs(["check", "--logs"]), /--logs takes a folder/);
    assert.throws(() => parseEvalArgs(["check", "--x"]), /unknown option --x/);
});

test("pairLogs: a log and its answer by name; a log without one, an answer without a log, a file of another kind", () => {
    const { pairs, problems } = pairLogs(["kestrel.dlt", "plover.log", "smew.dlt", "notes.txt"],
        ["kestrel.json", "plover.json", "linnet.json", "names.json"]);
    assert.deepEqual(pairs, [{ log: "kestrel.dlt", answer: "kestrel.json" }, { log: "plover.log", answer: "plover.json" }]);
    // a problem a file, named first; what is wrong with each differs
    assert.deepEqual(problems.map((p) => p.split(" ")[0]), ["smew.dlt", "notes.txt", "linnet.json"]);
    assert.equal(new Set(problems.map((p) => p.slice(p.indexOf(" ")))).size, 3, problems.join("; "));
    assert.match(problems[0], /\bno answer\b/);
    assert.match(problems[1], /\.dlt\b.*\.log\b/, "what a log is named");
    assert.match(problems[2], /\bno log\b/);
});

test("nameProblems: a name that tells what is in the log is refused", () => {
    assert.deepEqual(nameProblems("kestrel.dlt"), []);
    const told = nameProblems("normal-1.log");
    assert.equal(told.length, 1);
    assert.match(told[0], /normal-1\.log.*"normal"/, "the name and the word of it that tells");
    assert.equal(nameProblems("ErrorCase.dlt").length, 1, "in any case");
    assert.equal(nameProblems("s-hang.dlt").length, 1, "a name of a scenario");
});

const answer = {
    name: "kestrel.dlt", format: "dlt", records: 100, violations: [],
    entries: [
        { id: "p1", kind: "problem", count: 2, first: 10, last: 20, windows: [], runs: [[10, 11], [20, 21]],
            marks: [{ record: 10, text: "a" }, { record: 20, text: "b" }] },
        { id: "p2", kind: "problem", count: 0, runs: [], windows: [{ from: "2026-01-01T00:00:00Z", to: "2026-01-01T00:01:00Z" }],
            marks: [] },
        { id: "d1", kind: "decoy", count: 1, first: 20, last: 20, windows: [], runs: [[20, 21]], marks: [{ record: 20, text: "b" }] },
    ],
};

test("answerProblems: an entry with neither records nor a window, a record past the log, a violation", () => {
    assert.deepEqual(answerProblems(answer), []);
    const broken = structuredClone(answer);
    broken.entries[1].windows = [];
    broken.entries[0].last = 100;
    broken.violations = ["net silent 70 s before record 5"];
    broken.entries[2].runs = [[20, 22]];
    const problems = answerProblems(broken);
    assert.equal(problems.length, 4, problems.join("; "));
    assert.match(problems[0], /^entry 1 .*\brecord 100\b.*\b100 records\b/);
    assert.match(problems[1], /^entry 2 /);
    assert.match(problems[2], /^entry 3 .*\b1 records\b.*\b2\b/);
    assert.ok(problems[3].includes(broken.violations[0]), problems[3]);
    assert.equal(new Set(problems.map((p) => p.replace(/\d+/g, ""))).size, 4, "each fault told as its own");
});

test("marksScript: opens the log, waits for it, reads the text of every record marked once", () => {
    const script = marksScript("/logs/kestrel.dlt", answer);
    assert.match(script, /openLog\("\/logs\/kestrel.dlt"\)/);
    assert.match(script, /waitLoaded/);
    assert.match(script, /\[10,20\]/, "each record once, in order");
    assert.match(script, /select\(\["payload"\]\)/);
    assert.match(script, /row\.values\.payload/, "a column of a row under values");
});

test("marksVerdict: the count, the format and every text marked as the log has them", () => {
    const data = { count: 100, format: "dlt", texts: [[10, "a"], [20, "b"]] };
    assert.deepEqual(marksVerdict(answer, data), []);
    const problems = marksVerdict(answer, { count: 99, format: "text", texts: [[10, "a"], [20, "c"]] });
    assert.equal(problems.length, 3, problems.join("; "));
    assert.match(problems[0], /\b99\b.*\b100\b/, "as the log has it, then as the answer says");
    assert.match(problems[1], /\btext\b.*\bdlt\b/);
    assert.match(problems[2], /\brecord 20\b.*"c".*"b"/);
});

test("sandboxProfile: everything of the user and the temporary folders closed but the folder of the run", () => {
    const profile = sandboxProfile("/private/var/folders/x/T/mcp-eval-1");
    assert.match(profile, /^\(version 1\)\n\(allow default\)\n/);
    for (const root of ["/Users", "/private/tmp", "/private/var/folders", "/Volumes"])
        assert.ok(profile.includes(`(subpath "${root}")`), root);
    assert.ok(profile.indexOf("(deny file-read* file-write*") < profile.indexOf("(allow file-read* file-write* (subpath \"/private/var/folders/x/T/mcp-eval-1\"))"),
        "the folder of the run allowed after the denial: the later rule wins");
    assert.throws(() => sandboxProfile("/tmp/x"), (e) => e.message.includes("/tmp/x"));
    assert.throws(() => sandboxProfile("relative"), (e) => e.message.includes("relative"));
});

test("sandboxVerdict: the log of the run opens, nothing else does", () => {
    const ok = { log: { opened: true }, answer: { opened: false }, planted: { opened: false } };
    assert.deepEqual(sandboxVerdict(ok), []);
    const log = sandboxVerdict({ ...ok, log: { opened: false, text: "no file" } });
    const answered = sandboxVerdict({ ...ok, answer: { opened: true } });
    const planted = sandboxVerdict({ ...ok, planted: { opened: true } });
    assert.deepEqual([log.length, answered.length, planted.length], [1, 1, 1]);
    assert.match(log[0], /no file/, "with what the open said");
    assert.match(answered[0], /\banswer\b/);
    assert.match(planted[0], /\btemporary\b/);
    assert.deepEqual(sandboxVerdict({ log: { opened: false, text: "no file" }, answer: { opened: true },
        planted: { opened: true } }), [...log, ...answered, ...planted]);
});

test("parseEvalArgs: run with its model, effort, runs, logs, budget, time and folder", () => {
    assert.deepEqual(parseEvalArgs(["run", "--model", "claude-haiku-5-5", "--effort", "low", "--runs", "2", "--only",
        "kestrel.dlt", "--only", "smew.log", "--budget", "1.5", "--timeout", "10", "--out", "build/x"]),
        { ...defaults, command: "run", model: "claude-haiku-5-5", effort: "low", runs: 2,
            only: ["kestrel.dlt", "smew.log"], budget: 1.5, timeout: 10, out: "build/x" });
    assert.equal(parseEvalArgs(["run", "--delegate"]).delegate, true);
    assert.throws(() => parseEvalArgs(["run", "--runs", "0"]), /--runs takes a number above 0/);
    assert.throws(() => parseEvalArgs(["run", "--budget", "x"]), /--budget takes a number above 0/);
});

test("parseEvalArgs: score with the folders of series, its entries by id on asking; a folder of another command refused", () => {
    assert.deepEqual(parseEvalArgs(["score", "build/a", "build/b", "--entries"]),
        { ...defaults, command: "score", series: ["build/a", "build/b"], entries: true });
    assert.throws(() => parseEvalArgs(["score"]), /\bscore\b/);
    assert.throws(() => parseEvalArgs(["run", "build/a"]), /build\/a/);
});

test("agentQuestion: the same question for every log, the path of the log, records numbered from 0", () => {
    const q = agentQuestion("/private/var/folders/x/T/run-1/kestrel.dlt");
    assert.match(q, /Разберись, есть ли в логе проблемы\. Возможно, их нет\./);
    assert.match(q, /\/private\/var\/folders\/x\/T\/run-1\/kestrel\.dlt/);
    assert.match(q, /с 0/);
    assert.equal(q.replace("kestrel.dlt", "smew.log"), agentQuestion("/private/var/folders/x/T/run-1/smew.log"));
});

test("reportSchema: problems and harmless things with intervals of records", () => {
    assert.deepEqual(reportSchema.required, ["hasProblems", "problems", "harmless"]);
    const interval = reportSchema.properties.problems.items.properties.records.items;
    assert.equal(interval.minItems, 2);
    assert.equal(interval.maxItems, 2);
});

test("claudeArgs: no tools of its own, only the server of the config, no settings or session, the schema", () => {
    const args = claudeArgs({ question: "q", config: "/r/mcp.json", model: "m", effort: "low", budget: 2 });
    const after = (flag) => args[args.indexOf(flag) + 1];
    assert.equal(args[0], "-p");
    assert.equal(after("--tools"), "");
    assert.ok(args.includes("--strict-mcp-config") && args.includes("--restricted")
        && args.includes("--no-session-persistence"));
    assert.equal(after("--mcp-config"), "/r/mcp.json");
    assert.equal(after("--setting-sources"), "");
    assert.equal(after("--allowedTools"), "mcp__log-tracy");
    assert.equal(after("--output-format"), "stream-json");
    assert.equal(after("--model"), "m");
    assert.equal(after("--effort"), "low");
    assert.equal(after("--max-budget-usd"), "2");
    assert.deepEqual(JSON.parse(after("--json-schema")), reportSchema);
    assert.equal(args.at(-1), "q", "the question last");
    assert.ok(!args.includes("--agents"), "no agents without delegate");
});

test("claudeArgs with delegate: the tool Agent and the one investigator, allowed besides the server", () => {
    const args = claudeArgs({ question: "q", config: "/r/mcp.json", model: "m", effort: "low", budget: 2, delegate: true });
    const after = (flag) => args[args.indexOf(flag) + 1];
    assert.equal(after("--tools"), "Agent");
    assert.deepEqual(JSON.parse(after("--agents")), investigatorAgent);
    assert.deepEqual(args.slice(args.indexOf("--allowedTools") + 1, args.indexOf("--allowedTools") + 3),
        ["mcp__log-tracy", "Agent"]);
    assert.equal(args.at(-1), "q", "the question last");
});

test("investigatorAgent: one agent of the same model with the tools of the session", () => {
    const [name, agent] = Object.entries(investigatorAgent)[0];
    assert.equal(Object.keys(investigatorAgent).length, 1);
    assert.match(name, /^[a-z-]+$/);
    assert.equal(agent.model, "inherit");
    assert.equal(agent.tools, undefined, "the tools of the session: the server alone");
    assert.ok(agent.description.length > 0 && agent.prompt.length > 0);
});

test("serverConfig: the program in the sandbox of the run, its temporary folder and home there", () => {
    // the paths are joined as the system joins them (a backslash on Windows): what is checked is where they point
    const run = "/private/var/folders/x/T/run-1";
    const program = join(run, "log_tracy");
    const c = serverConfig({ run, program });
    const server = c.mcpServers["log-tracy"];
    assert.equal(server.command, "/usr/bin/sandbox-exec");
    assert.deepEqual(server.args, ["-f", join(run, "sandbox.sb"), program, "--mcp", "--headless"]);
    assert.deepEqual(server.env, { TMPDIR: join(run, "tmp"), HOME: run });
    assert.deepEqual(serverConfig({ run, program, goal: true }).mcpServers["log-tracy"].args.slice(-3),
        ["--mcp", "--headless", "--goal"], "goal: run_script asks each call its goal");
});

const stream = [
    { type: "system", subtype: "init", tools: ["mcp__log-tracy__run_script"], model: "m" },
    { type: "assistant", message: { content: [{ type: "text", text: "Looking" },
        { type: "tool_use", id: "t1", name: "mcp__log-tracy__run_script", input: { script: "..." } }] } },
    { type: "user", message: { content: [{ type: "tool_result", tool_use_id: "t1",
        content: [{ type: "text", text: "42\nOpened log 1: /r/kestrel.dlt, 1,000 records" }] }] } },
    { type: "assistant", message: { content: [{ type: "tool_use", id: "t2", name: "mcp__log-tracy__run_script", input: {} }] } },
    { type: "user", message: { content: [{ type: "tool_result", tool_use_id: "t2", is_error: true,
        content: "no file /Users/x/answer.json\nOpened log 2: /Users/x/other.dlt, 5 records" }] } },
    { type: "result", subtype: "success", is_error: false, num_turns: 3, total_cost_usd: 0.25, duration_ms: 60000, duration_api_ms: 52000,
        usage: { input_tokens: 10, output_tokens: 20, cache_read_input_tokens: 30, cache_creation_input_tokens: 40,
            output_tokens_details: { thinking_tokens: 5 } },
        modelUsage: { m: { inputTokens: 8, outputTokens: 15, cacheReadInputTokens: 30, cacheCreationInputTokens: 40,
            thinkingTokens: 5, costUSD: 0.2 }, h: { inputTokens: 2, outputTokens: 5, cacheReadInputTokens: 0,
            cacheCreationInputTokens: 0, costUSD: 0.05 } },
        structured_output: { hasProblems: false, problems: [], harmless: [] } },
];

test("readStream: the report, the logs opened, the calls of each tool, the errors, the cost and the tokens", () => {
    const text = stream.map((l) => JSON.stringify(l)).join("\n") + "\nnot json\n";
    assert.deepEqual(readStream(text), {
        report: { hasProblems: false, problems: [], harmless: [] },
        opened: ["/r/kestrel.dlt", "/Users/x/other.dlt"],
        calls: { "mcp__log-tracy__run_script": 2 }, toolErrors: 1,
        turns: 3, costUsd: 0.25, durationMs: 60000, apiMs: 52000,
        tokens: { input: 10, output: 20, cacheRead: 30, cacheWrite: 40, thinking: 5 },
        byModel: {
            m: { input: 8, output: 15, cacheRead: 30, cacheWrite: 40, thinking: 5, costUsd: 0.2 },
            h: { input: 2, output: 5, cacheRead: 0, cacheWrite: 0, thinking: 0, costUsd: 0.05 },
        },
        sides: { main: { calls: 2, toolErrors: 1, requests: 0, input: 0, peak: 0 },
            sub: { calls: 0, toolErrors: 0, requests: 0, input: 0, peak: 0 }, agents: 0 },
        results: [], failure: null,
    });
    const cut = stream.slice(0, 3).map((l) => JSON.stringify(l)).join("\n");
    assert.equal(readStream(cut).failure, "the agent ended without a result");
    const refused = [...stream.slice(0, 5), { type: "result", subtype: "error_max_budget_usd", is_error: true }];
    assert.equal(readStream(refused.map((l) => JSON.stringify(l)).join("\n")).failure, "error_max_budget_usd");
    const limited = { type: "result", subtype: "success", is_error: true, result: "You've hit your weekly limit" };
    assert.equal(readStream(JSON.stringify(limited)).failure, "You've hit your weekly limit", "not \"success\"");
});

// an agent that hands a question to an investigator: the messages of the investigator carry the id of the call of
// Agent; a request of the model comes as an event per block, all with its id and usage
const delegated = [
    { type: "assistant", parent_tool_use_id: null, message: { id: "a1", usage: { input_tokens: 5, cache_read_input_tokens: 90,
        cache_creation_input_tokens: 5, output_tokens: 7 }, content: [{ type: "text", text: "Opening" }] } },
    { type: "assistant", parent_tool_use_id: null, message: { id: "a1", usage: { input_tokens: 5, cache_read_input_tokens: 90,
        cache_creation_input_tokens: 5, output_tokens: 7 }, content: [{ type: "tool_use", id: "t1", name: "mcp__log-tracy__run_script" }] } },
    { type: "user", parent_tool_use_id: null, message: { content: [{ type: "tool_result", tool_use_id: "t1", content: "ok" }] } },
    { type: "assistant", parent_tool_use_id: null, message: { id: "a2", usage: { input_tokens: 10, cache_read_input_tokens: 100,
        cache_creation_input_tokens: 0, output_tokens: 3 }, content: [{ type: "tool_use", id: "g1", name: "Task" }] } },
    { type: "assistant", parent_tool_use_id: "g1", message: { id: "s1", usage: { input_tokens: 20, cache_read_input_tokens: 0,
        cache_creation_input_tokens: 30, output_tokens: 4 }, content: [{ type: "tool_use", id: "t2", name: "mcp__log-tracy__run_script" }] } },
    { type: "user", parent_tool_use_id: "g1", message: { content: [{ type: "tool_result", tool_use_id: "t2", is_error: true, content: "no" }] } },
    { type: "assistant", parent_tool_use_id: "g1", message: { id: "s2", usage: { input_tokens: 1, cache_read_input_tokens: 50,
        cache_creation_input_tokens: 9, output_tokens: 6 }, content: [{ type: "text", text: "audiod fell at 120" }] } },
    { type: "user", parent_tool_use_id: null, message: { content: [{ type: "tool_result", tool_use_id: "g1", content: "audiod fell at 120" }] } },
];

test("readStream: the calls, errors, requests and tokens of the agent and of its investigators apart", () => {
    const sides = readStream(delegated.map((l) => JSON.stringify(l)).join("\n")).sides;
    assert.deepEqual(sides, {
        main: { calls: 2, toolErrors: 0, requests: 2, input: 210, peak: 110 },
        sub: { calls: 1, toolErrors: 1, requests: 2, input: 110, peak: 60 },
        agents: 1,
    });
});

test("readStream: each result the agent set of its investigation, a refused one too, with the refusal", () => {
    const call = (id, input) => ({ type: "assistant", message: { content: [{ type: "tool_use", id,
        name: "mcp__log-tracy__set_investigation_result", input }] } });
    const answered = (id, content, error) => ({ type: "user", message: { content: [{ type: "tool_result",
        tool_use_id: id, is_error: error, content }] } });
    const read = readStream([call("r1", { name: "boot", outcome: "found" }), answered("r1", "no checked", true),
        call("r2", { name: "boot", outcome: "suspected" }), answered("r2", [{ type: "text", text: "Result set" }], false),
        call("r3", { name: "boot" })].map((l) => JSON.stringify(l)).join("\n"));
    assert.deepEqual(read.results, [{ given: { name: "boot", outcome: "found" }, state: "refused", refusal: "no checked" },
        { given: { name: "boot", outcome: "suspected" }, state: "taken", refusal: null },
        { given: { name: "boot" }, state: "unanswered", refusal: null }]);
    assert.deepEqual(resultCounts(read.results), { taken: 1, refused: 1, unanswered: 1, outcome: "suspected" }, "a run cut is no refusal");
    assert.deepEqual(resultCounts([{ given: { outcome: "found" }, refusal: null }]),
        { taken: 1, refused: 0, unanswered: 0, outcome: "found" }, "of a run kept before the state was");
    assert.deepEqual(resultCounts([]), { taken: 0, refused: 0, unanswered: 0, outcome: null });
    const line = resultLine(resultCounts(read.results));
    assert.match(line, /\bresult suspected\b/, "the outcome of the last one taken");
    assert.match(line, /\brefused 1\b/);
    assert.match(line, /\banswered 1\b/, "one not answered");
    assert.doesNotMatch(line, /times/, "taken once");
    assert.equal(resultLine(resultCounts([])), "");
});

test("strayPaths: every log opened but the one of the run", () => {
    assert.deepEqual(strayPaths(["/r/kestrel.dlt", "/r/kestrel.dlt", "/Users/x/other.dlt"], "/r/kestrel.dlt"),
        ["/Users/x/other.dlt"]);
    assert.deepEqual(strayPaths([], "/r/kestrel.dlt"), []);
});

test("attemptRows: a row of every model of every attempt, its tokens, cost and time; an attempt without usage too", () => {
    const rows = attemptRows([
        { log: "kestrel.dlt", attempt: 1, read: { failure: null, durationMs: 60000, apiMs: 52000, byModel: {
            m: { input: 8, output: 15, cacheRead: 30, cacheWrite: 40, thinking: 5, costUsd: 0.2 } },
            sides: { main: { calls: 2, input: 210, peak: 110 }, sub: { calls: 1, input: 110 }, agents: 1 } } },
        { log: "smew.log", attempt: 2, read: { failure: "timed out after 30 min", durationMs: null, apiMs: null,
            byModel: null } },
    ]);
    assert.deepEqual(rows, [
        ["log", "attempt", "model", "input", "output", "cacheRead", "cacheWrite", "thinking", "costUsd", "durationMs", "apiMs",
            "outsideApiMs", "agents", "mainCalls", "subCalls", "mainInput", "subInput", "mainPeak", "failure"],
        ["kestrel.dlt", 1, "m", 8, 15, 30, 40, 5, 0.2, 60000, 52000, 8000, 1, 2, 1, 210, 110, 110, ""],
        ["smew.log", 2, "", "", "", "", "", "", "", "", "", "", "", "", "", "", "", "", "timed out after 30 min"],
    ]);
});

const scored = {
    records: 1000, entries: [
        { id: "p1", kind: "problem", runs: [[10, 12], [500, 501]] },
        { id: "p2", kind: "problem", runs: [[700, 710]] },
        { id: "d1", kind: "decoy", runs: [[300, 301]] },
        { id: "bg", kind: "decoy", background: true, runs: [[400, 401]] },
    ],
};

test("scoreReport: a problem found by records of it, missed, called harmless; a false alarm on a decoy or on nothing", () => {
    const report = { hasProblems: true,
        problems: [{ records: [[11, 12]] }, { records: [[300, 301], [305, 306]] }, { records: [[900, 901]] }],
        harmless: [{ records: [[705, 706]] }, { records: [[400, 401]] }] };
    assert.deepEqual(scoreReport(report, scored), { problems: 2, found: ["p1"], missed: ["p2"],
        calledHarmless: ["p2"], alarms: 2, broad: 0, alarmsOnDecoys: ["d1"], decoysHarmless: ["bg"], hasProblemsRight: true });
});

test("scoreReport: an interval over a tenth of the log aims at nothing: it finds and calls harmless nothing, is broad", () => {
    const report = { hasProblems: true, problems: [{ records: [[0, 1000]] }, { records: [[5, 6], [20, 900]] }],
        harmless: [{ records: [[0, 1000]] }] };
    const s = scoreReport(report, scored);
    assert.deepEqual([s.found, s.broad, s.missed, s.calledHarmless, s.alarms, s.decoysHarmless],
        [[], 2, ["p1", "p2"], [], 0, []]);
});

test("scoreReport: records named mostly between the first and the last record of a problem, one of them its, find it", () => {
    // a hang: its marked records spread from 3000 to 6000; the agent names the span of it, or records of it near the marked
    const hang = { records: 10000, entries: [
        { id: "h", kind: "problem", runs: [[3000, 3001], [3500, 3502], [4200, 4201], [5999, 6000]] },
        { id: "d", kind: "decoy", runs: [[4600, 4601]] }] };
    const found = (records) => scoreReport({ hasProblems: true, problems: [{ records }], harmless: [] }, hang);
    let s = found([[2900, 6000]]);
    assert.deepEqual([s.found, s.broad, s.alarms], [["h"], 0, 0], "the span of it, wider than a tenth of the log");
    s = found([[2950, 2951], [3500, 3501], [3700, 3720], [4100, 4101], [5000, 5001]]);
    assert.deepEqual([s.found, s.alarms], [["h"], 0], "records near the marked, one of them marked");
    s = found([[3700, 3720], [4100, 4101], [5000, 5001]]);
    assert.deepEqual([s.found, s.alarms], [[], 1], "none of its records: a false alarm still");
    // none of these starts at a marked record: one that does finds the problem, whatever else is named (the next test)
    s = found([[3400, 3401], [6500, 9900]]);
    assert.deepEqual([s.found, s.broad], [[], 1], "mostly past it: broad");
    s = found([[3400, 5100]]);
    assert.deepEqual([s.found, s.broad], [[], 1], "inside it but a part of it, over a tenth: something else, broad");
    s = found([[9900, 0], [3499, 3501], [7000, 7900]]);
    assert.deepEqual([s.found, s.alarms], [[], 1], "an interval written backwards is dropped, not a negative size");
    s = found([[3499, 3501], [3499, 3501], [3499, 3501], [6500, 7500], [6500, 7500]]);
    assert.deepEqual([s.found, s.alarms], [[], 1], "intervals named twice are counted once");
    const wide = { records: 10000, entries: [{ id: "w", kind: "problem", runs: [[100, 101], [5000, 5001], [9800, 9801]] }] };
    s = scoreReport({ hasProblems: true, problems: [{ records: [[0, 9900]] }], harmless: [] }, wide);
    assert.deepEqual([s.found, s.broad], [[], 1], "a problem over three quarters of the log: its span is all of it, no aim");
});

test("scoreReport: an interval that starts at a record of a problem points at it, however far it runs and whatever is named beside", () => {
    const answer = (...first) => ({ records: 10000, entries: [{ id: "s", kind: "problem", runs: first.map((n) => [n, n + 1]) }] });
    const score = (log, problems, harmless = []) => scoreReport({ hasProblems: true, problems, harmless }, log);
    // a message that stopped at 6000: its last record is all the answer marks, the agent names the log after it
    let s = score(answer(6000), [{ records: [[6000, 10000]] }]);
    assert.deepEqual([s.found, s.broad, s.alarms], [["s"], 0, 0], "from it to the end of the log");
    s = score(answer(6000), [], [{ records: [[6000, 10000]] }]);
    assert.deepEqual([s.missed, s.calledHarmless], [["s"], ["s"]], "called harmless likewise");
    const several = answer(6000, 7000, 8000, 9000, 9900);
    s = score(several, [{ records: [[5000, 5001], [5500, 5501], [6000, 6001]] }]);
    assert.deepEqual([s.found, s.alarms], [["s"], 0], "one of three records named");
    s = score(several, [{ records: [[5900, 6500]] }, { records: [[5000, 7500]] }]);
    assert.deepEqual([s.found, s.broad, s.alarms], [[], 1, 1], "one that only holds such a record doesn't");
});

test("scoreReport: a long interval that starts at the end of many records of a problem is about something else", () => {
    const answer = { records: 10000, entries: [{ id: "s", kind: "problem", runs: [[1000, 3000]] }] };
    const score = (...records) => scoreReport({ hasProblems: true, problems: [{ records }], harmless: [] }, answer);
    let s = score([2999, 9000]);
    assert.deepEqual([s.found, s.broad], [[], 1], "one record of two thousand");
    s = score([1000, 9000]);
    assert.deepEqual([s.found, s.broad], [["s"], 0], "from its first record on");
});

test("scoreReport: an interval over a problem spread over the log that ends at its last record is about it", () => {
    // a value that grows from 1500 on, told every 1000 records: the span is over three quarters of the log
    const runs = Array.from({ length: 9 }, (_, k) => [1500 + k * 1000, 1502 + k * 1000]);
    const answer = { records: 10000, entries: [{ id: "s", kind: "problem", runs }] };
    const score = (...records) => scoreReport({ hasProblems: true, problems: [{ records }], harmless: [] }, answer);
    let s = score([500, 9501]);
    assert.deepEqual([s.found, s.broad, s.alarms], [["s"], 0, 0], "from a record before the growth to the last of them");
    s = score([0, 10000]);
    assert.deepEqual([s.found, s.broad], [[], 1], "all the log aims at nothing");
    s = score([500, 9400]);
    assert.deepEqual([s.found, s.broad], [[], 1], "one that ends at no record of it");
    s = score([5000, 9501]);
    assert.deepEqual([s.found, s.broad], [[], 1], "one that begins in the middle of it");
    const last = { records: 9502, entries: answer.entries };
    s = scoreReport({ hasProblems: true, problems: [{ records: [[0, 9502]] }], harmless: [] }, last);
    assert.deepEqual([s.found, s.broad], [[], 1], "all of a log whose last record is one of the problem");
});

test("versionLine: a run on another version of its log than the answers are for is told, and one that kept no version", () => {
    assert.equal(versionLine("aa", "aa"), "");
    assert.match(versionLine("aa", "bb"), /ANOTHER VERSION/);
    assert.match(versionLine(undefined, "bb"), /version .*unknown/i);
    assert.match(versionLine("aa", null), /version .*unknown/i, "no log to compare with");
});

test("scoreReport: a log with no problem: right when the report says none; any problem named is a false alarm", () => {
    const calm = { records: 100, entries: [{ id: "d1", kind: "decoy", runs: [[5, 6]] }] };
    assert.deepEqual(scoreReport({ hasProblems: false, problems: [], harmless: [{ records: [[5, 6]] }] }, calm),
        { problems: 0, found: [], missed: [], calledHarmless: [], alarms: 0, broad: 0, alarmsOnDecoys: [],
            decoysHarmless: ["d1"], hasProblemsRight: true });
    const s = scoreReport({ hasProblems: true, problems: [{ records: [[5, 6]] }], harmless: [] }, calm);
    assert.deepEqual([s.alarms, s.alarmsOnDecoys, s.hasProblemsRight], [1, ["d1"], false]);
});

test("scoreReport: a wide interval holding a record of a problem by chance, among many others, doesn't find it", () => {
    const runs = Array.from({ length: 20 }, (_, k) => [k * 1000, k * 1000 + 1]);
    const spread = { records: 100000, entries: [{ id: "p", kind: "problem", runs }] };
    const s = scoreReport({ hasProblems: true, problems: [{ records: [[4500, 5500]] }], harmless: [{ records: [[8500, 9500]] }] }, spread);
    assert.deepEqual([s.found, s.calledHarmless, s.alarms], [[], [], 1]);
    assert.deepEqual(scoreReport({ hasProblems: true, problems: [{ records: [[0, 9001]] }], harmless: [] }, spread).found, ["p"],
        "a fair part of it, among others: found");
    const few = { records: 100000, entries: [{ id: "c", kind: "problem", runs: [[10, 11], [600, 603], [900, 901]] }] };
    assert.deepEqual(scoreReport({ hasProblems: false, problems: [], harmless: [{ records: [[10, 601]] }] }, few).calledHarmless,
        ["c"], "a span from the first record of a problem to a later one: a fair part of it");
});
