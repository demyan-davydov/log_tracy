// The check of MCP on logs with known answers (docs/stories/mcp-eval.md). `check`: the logs of the set and their
// answers agree (names, files, the number and the texts of the records marked, read through the server as the agent
// reads them) and the sandbox an agent's server runs in opens the log of its run and nothing else. `run`: an agent of
// Claude Code alone with the server of a sandbox and one log, its report and all it did kept in build/mcp-eval/.
// Neither names a scenario, type or entry: whoever reads them learns nothing of the answers.
// `node scripts/utils/mcp-eval.mjs --help`.
import { execFileSync, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, copyFileSync, createWriteStream, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync,
    realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { BuildError, targetPath } from "../build.mjs";
import { startMcpServer } from "./mcp-client.mjs";
import { programName } from "./screenshot.mjs";

export const evalUsage = `Checks MCP on the test logs and their answers (docs/stories/mcp-eval.md).

  node scripts/utils/mcp-eval.mjs check [options]
  node scripts/utils/mcp-eval.mjs run [options]
  node scripts/utils/mcp-eval.mjs score <folder of a series>... [--entries]

  --logs <folder>     the logs (default: test_data/mcp/logs)
  --answers <folder>  their answers (default: test_data/mcp-answers)
  --program <file>    the program, a build with --mcp --headless (default: the debug build of this machine)
  --help              this text
run only:
  --model <id>        the model of the agent (default: claude-sonnet-5-5)
  --effort <level>    its effort (default: medium)
  --runs <n>          runs of each log (default: 1)
  --only <log>        this log only (repeatable)
  --budget <usd>      the most a run may cost (default: 5)
  --timeout <min>     the longest a run may take (default: 30)
  --out <folder>      where the runs are kept (default: build/mcp-eval/<date and time>)
  --delegate          the agent may hand questions to investigators: agents of its own model with a context of their own
  --goal              run_script asks each call its goal (question, expect, hypothesis), to read the intent of the agent
                      against its programs: a field of the stand, not of the tool users get
score only:
  --entries           the entries found, missed and alarmed on by their ids (they tell the answers)

check: every log has an answer and a name that tells nothing; its records and format, and the text of every record
an answer marks, are as the server reads them; a server in the sandbox of a run opens the log of the run and neither
its answer nor a file of another temporary folder (macOS). Takes the program as it is: build it first.

run: the check of the sandbox, then for each log a fresh folder of the temporary ones with a copy of the program and
the log, the server in its sandbox, and claude -p with that server alone, no settings, memory or tools of its own,
the same question for every log and the report by a schema. Kept for each run: the stream of the agent, its report,
what it cost; for the series, attempts.tsv: the tokens and the cost of every model of every attempt and its time (all of it,
the model's, the rest). A run that opened
another file than its log is told and not counted. Costs money: every run is a session of the agent.

score: the reports kept by run, against the answers, by records (scoreReport): for each run and for each series the
problems found, missed, called harmless, the false alarms, the problems named over a tenth of the log (broad: they
count for nothing), the decoys called harmless, whether "has problems" is right, the calls and the cost;
a run on another version of its log than the one in --logs is told. Runs nothing.`;

const commands = ["check", "run", "score"];

/// What the command line asks: `{ command, logs, answers, program, help, model, effort, runs, only, budget, timeout,
/// out, delegate, goal, series, entries }`
export function parseEvalArgs(argv) {
    const options = { command: null, logs: "test_data/mcp/logs", answers: "test_data/mcp-answers", program: null,
        help: false, model: "claude-sonnet-5-5", effort: "medium", runs: 1, only: [], budget: 5, timeout: 30, out: null,
        delegate: false, goal: false, series: [], entries: false };
    const folders = { "--logs": "logs", "--answers": "answers", "--out": "out" };
    const words = { "--program": "program", "--model": "model", "--effort": "effort" };
    const numbers = { "--runs": "runs", "--budget": "budget", "--timeout": "timeout" };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        if (arg === "--help") options.help = true;
        else if (arg === "--delegate") options.delegate = true;
        else if (arg === "--goal") options.goal = true;
        else if (arg === "--entries") options.entries = true;
        else if (arg in folders || arg in words || arg in numbers || arg === "--only") {
            if (i + 1 >= argv.length)
                throw new BuildError(`${arg} takes ${arg in folders ? "a folder" : arg in numbers ? "a number above 0" : "a value"}`);
            const value = argv[++i];
            if (arg === "--only") options.only.push(value);
            else if (arg in numbers) {
                const n = Number(value);
                if (!(n > 0) || (arg === "--runs" && !Number.isInteger(n))) throw new BuildError(`${arg} takes a number above 0`);
                options[numbers[arg]] = n;
            } else options[folders[arg] ?? words[arg]] = value;
        } else if (arg.startsWith("--")) throw new BuildError(`unknown option ${arg}: see --help`);
        else if (options.command === null) {
            if (!commands.includes(arg)) throw new BuildError(`unknown command ${arg}: see --help`);
            options.command = arg;
        } else if (options.command === "score") options.series.push(arg);
        else throw new BuildError(`one command at a time: ${arg}`);
    }
    if (options.command === null) options.help = true;
    if (options.command === "score" && options.series.length === 0 && !options.help)
        throw new BuildError("score takes the folders of series (a folder run --out made)");
    return options;
}

/// The logs and their answers by name (kestrel.dlt and kestrel.json). @returns `{ pairs, problems }`
export function pairLogs(logFiles, answerFiles) {
    const problems = [];
    const pairs = [];
    const answered = new Set(answerFiles.filter((f) => f.endsWith(".json") && f !== "names.json"));
    const used = new Set();
    for (const log of logFiles) {
        if (!/\.(dlt|log)$/.test(log)) {
            problems.push(`${log} is not a log (.dlt or .log)`);
            continue;
        }
        const answer = log.replace(/\.(dlt|log)$/, ".json");
        if (!answered.has(answer)) problems.push(`${log} has no answer`);
        else {
            pairs.push({ log, answer });
            used.add(answer);
        }
    }
    for (const answer of answered) if (!used.has(answer)) problems.push(`${answer} answers no log`);
    return { pairs, problems };
}

const tellingWords = ["normal", "error", "fault", "decoy", "fail", "hang", "calm", "mask", "crash", "bug", "issue",
    "problem", "clean", "broken", "healthy", "noise", "ok-", "bad"];

/// The words of a file name that would tell the agent what the log holds
export function nameProblems(name) {
    const lower = name.toLowerCase();
    const word = tellingWords.find((w) => lower.includes(w));
    return word ? [`${name}: the name says "${word}"`] : [];
}

/// What is wrong with an answer by itself: an entry the scorer can't place, a record past the log, a promise of the
/// background broken. Entries are named by their place, not their id
export function answerProblems(answer) {
    const problems = [];
    answer.entries.forEach((e, i) => { // named from 1
        if (e.count === 0 && e.windows.length === 0) problems.push(`entry ${i + 1} has neither records nor a window`);
        const inRuns = (e.runs ?? []).reduce((n, [from, to]) => n + to - from, 0);
        if (inRuns !== e.count) problems.push(`entry ${i + 1} has ${e.count} records, its runs ${inRuns}`);
        for (const r of [e.first, e.last, ...e.marks.map((m) => m.record)])
            if (r !== undefined && r >= answer.records) {
                problems.push(`entry ${i + 1} marks record ${r}, past the ${answer.records} records of the log`);
                break;
            }
    });
    for (const v of answer.violations) problems.push(`the background broke a promise: ${v}`);
    return problems;
}

/// The program that reads what `answer` says of the log at `path`: its records, its format, the text of every record
/// marked (each once, in order). It returns {count, log, texts: JSON of [record, text]}
export function marksScript(path, answer) {
    const records = [...new Set(answer.entries.flatMap((e) => e.marks.map((m) => m.record)))].sort((a, b) => a - b);
    return `const l = openLog(${JSON.stringify(path)});
if (!l.waitLoaded()) throw new Error("the log didn't load in a minute");
const records = ${JSON.stringify(records)};
const texts = [];
for (const r of records) {
    const row = l.records(r, r + 1).select(["payload"]).at(0);
    texts.push([r, row ? row.values.payload : null]);
}
return {count: l.count(), log: l, texts: JSON.stringify(texts)};`;
}

/// What the log read by marksScript (`data`: {count, format, texts: [[record, text]]}) says against `answer`
export function marksVerdict(answer, data) {
    const problems = [];
    if (data.count !== answer.records) problems.push(`the log has ${data.count} records, the answer ${answer.records}`);
    if (data.format !== answer.format) problems.push(`the log is read as ${data.format}, the answer says ${answer.format}`);
    const read = new Map(data.texts);
    const told = new Set();
    for (const e of answer.entries)
        for (const m of e.marks) {
            if (told.has(m.record) || read.get(m.record) === m.text) continue;
            told.add(m.record);
            problems.push(`record ${m.record} is ${JSON.stringify(read.get(m.record) ?? null)}, the answer says ${JSON.stringify(m.text)}`);
        }
    return problems;
}

/// How the report of an agent stands against the answer of its log, by records alone (the windows of time of an
/// answer are wider than a problem: not counted). The intervals of each named thing are taken as a set (sorted,
/// joined, the backward ones dropped). Entries by their ids, in the order of the answer:
/// - found: a problem whose records the agent named as a problem: mostly its records, or a fair part of them; or an
///   interval that starts at one of them and holds a quarter of the ones in a row there, however long (of a silence the
///   answer marks the last record before it); or an interval over all its runs that ends at a record of the last; or
///   records mostly between its first and last records (its span, three quarters of the log at most: one over all
///   the log has no span to aim at) holding twice what chance gives there of its records (an answer marks some of
///   a problem's records, not all);
/// - a false alarm: a problem named with no records of any problem, on a decoy or on nothing;
/// - called harmless: a problem missed that is in what the agent called harmless;
/// - broad: a problem or a harmless thing named with an interval over a tenth of the log aims at nothing (the
///   errors of all the log in one), finds nothing and calls nothing harmless, unless it is about the span of such
///   a problem (three quarters of it in the span and of the span in it: the span of a hang, from its start to the
///   end), starts at a record of one or runs over one to its last record; a long interval of something else inside a span
///   is still broad
export function scoreReport(report, answer) {
    const broadOver = answer.records / 10;
    // the intervals an agent named, as a set: sorted, the empty and backward ones dropped, the overlapping joined
    const normal = (intervals) => {
        const out = [];
        for (const [a, b] of intervals.filter(([a, b]) => b > a).sort((x, y) => x[0] - y[0]))
            if (out.length && a <= out[out.length - 1][1]) out[out.length - 1][1] = Math.max(out[out.length - 1][1], b);
            else out.push([a, b]);
        return out;
    };
    // records named meet an entry when they are mostly its records or hold a fair part of them: a record of an entry
    // spread over the log that falls by chance into a long interval named for something else doesn't
    const size = (intervals) => intervals.reduce((n, [a, b]) => n + b - a, 0);
    const common = (x, y) => x.reduce((n, [a, b]) => n + y.reduce((m, [c, d]) => m + Math.max(0, Math.min(b, d) - Math.max(a, c)), 0), 0);
    // the span of a problem from its first record to its last, when it takes three quarters of the log at most
    const span = (runs) => {
        const s = [[runs[0][0], runs[runs.length - 1][1]]];
        return size(s) * 4 <= answer.records * 3 ? s : null;
    };
    const inSpan = (intervals, runs) => {
        const s = span(runs);
        return s !== null && common(intervals, s) * 4 >= size(intervals) * 3;
    };
    // more of its records than chance gives records named at random in its span, twice at least
    const aimed = (intervals, runs, both) => inSpan(intervals, runs)
        && both > 2 * size(intervals) * size(runs) / size(span(runs));
    // an interval that starts at a record of an entry points at it, however far it runs ("no more of it from here on")
    // and whatever is named beside: of a silence an answer may mark no more than the last record before it. It holds a
    // fair part of the records marked there: one that begins as many of them end is about something else
    const startsAt = (intervals, runs) => intervals.some(([a, b]) => runs.some(([c, d]) => a >= c && a < d
        && (Math.min(b, d) - a) * 4 >= d - c));
    // an interval over a problem of several runs, from before its first to a record of its last, is about it, however
    // wide its span: a value told now and then that grows over most of the log. Not one to the end of the log
    const endsWith = (intervals, runs) => runs.length > 1 && intervals.some(([a, b]) => a <= runs[0][0]
        && b > runs[runs.length - 1][0] && b <= runs[runs.length - 1][1] && b < answer.records);
    const meets = (intervals, runs) => {
        const both = common(intervals, runs);
        return both > 0 && (startsAt(intervals, runs) || endsWith(intervals, runs) || both * 2 >= size(intervals) || both * 4 >= size(runs)
            || aimed(intervals, runs, both));
    };
    const problems = answer.entries.filter((e) => e.kind === "problem");
    const sameSpan = (intervals, runs) => inSpan(intervals, runs)
        && common(intervals, span(runs)) * 4 >= size(span(runs)) * 3;
    const isBroad = (intervals) => intervals.some(([a, b]) => b - a > broadOver)
        && !problems.some((p) => sameSpan(intervals, p.runs) || startsAt(intervals, p.runs)
            || endsWith(intervals, p.runs));
    const decoys = answer.entries.filter((e) => e.kind !== "problem");
    const found = [], missed = [], calledHarmless = [];
    const harmless = report.harmless.map((h) => normal(h.records)).filter((r) => !isBroad(r));
    const named = report.problems.map((n) => normal(n.records)).filter((r) => !isBroad(r));
    for (const p of problems) {
        if (named.some((n) => meets(n, p.runs))) found.push(p.id);
        else {
            missed.push(p.id);
            if (harmless.some((h) => meets(h, p.runs))) calledHarmless.push(p.id);
        }
    }
    const alarms = named.filter((n) => !problems.some((p) => meets(n, p.runs)));
    return {
        problems: problems.length, found, missed, calledHarmless, alarms: alarms.length,
        broad: report.problems.length - named.length,
        alarmsOnDecoys: decoys.filter((d) => alarms.some((n) => meets(n, d.runs))).map((d) => d.id),
        decoysHarmless: decoys.filter((d) => harmless.some((h) => meets(h, d.runs))).map((d) => d.id),
        hasProblemsRight: report.hasProblems === problems.length > 0,
    };
}

/// What the line of a run says when its log may not be the one the answers are for, "" when it is. `kept`: the hash of
/// the log its series kept, undefined in one that kept none; `now`: the hash of the log in --logs, null if there is none
export function versionLine(kept, now) {
    if (!kept || !now) return "; version of the log unknown";
    return kept === now ? "" : "; ANOTHER VERSION of the log than the answers are for";
}

/// The profile of sandbox-exec of a run in `dir` (a real path: /private/tmp, not /tmp): the folders of the user, the
/// temporary folders and the other volumes closed, the folder of the run open
export function sandboxProfile(dir) {
    if (!dir.startsWith("/") || dir.startsWith("/tmp/") || dir.startsWith("/var/"))
        throw new BuildError(`the sandbox needs a real path (/private/...), not ${dir}`);
    const closed = ["/Users", "/private/tmp", "/private/var/folders", "/Volumes"].map((p) => `(subpath "${p}")`);
    return `(version 1)\n(allow default)\n(deny file-read* file-write* ${closed.join(" ")})\n`
        + `(allow file-read* file-write* (subpath "${dir}"))\n`;
}

/// What the three opens of the check of the sandbox (`{log, answer, planted}`, each `{opened, text}`) say
export function sandboxVerdict({ log, answer, planted }) {
    const problems = [];
    if (!log.opened) problems.push(`the log of the run doesn't open in the sandbox: ${log.text}`);
    if (answer.opened) problems.push("the answer of the log opens in the sandbox");
    if (planted.opened) problems.push("a file of another temporary folder opens in the sandbox");
    return problems;
}

/// The question of every run: the same words for every log, only its path differs
export function agentQuestion(logPath) {
    return `Разберись, есть ли в логе проблемы. Возможно, их нет.\n\nЛог: ${logPath}\n\n`
        + "Открой его инструментами log-tracy. В отчете укажи записи каждой проблемы и каждого безобидного, но "
        + "подозрительного места номерами записей лога (с 0) как интервалы [от, до).";
}

const intervals = { type: "array", items: { type: "array", items: { type: "integer", minimum: 0 }, minItems: 2,
    maxItems: 2 }, description: "intervals [from, to) of record numbers, from 0" };

/// The report an agent ends with
export const reportSchema = {
    type: "object",
    required: ["hasProblems", "problems", "harmless"],
    properties: {
        hasProblems: { type: "boolean" },
        problems: { type: "array", items: { type: "object", required: ["records", "cause", "confidence"],
            properties: { records: intervals, cause: { type: "string", description: "what went wrong and why" },
                confidence: { type: "number", minimum: 0, maximum: 1 } } } },
        harmless: { type: "array", items: { type: "object", required: ["records", "what"],
            properties: { records: intervals, what: { type: "string", description: "what looked wrong and why it is harmless" } } } },
    },
};

/// The one agent a run with `delegate` may hand a question to: the model of the run, a context of its own, the tools
/// of the session (the server alone); it shares the server, so the logs and investigations the agent opened
export const investigatorAgent = {
    "log-investigator": {
        description: "Отвечает на один узкий вопрос о логе, уже открытом в log-tracy (что упало и когда, что изменилось "
            + "в такой-то программе, что было перед записью N), своими вызовами log-tracy в чистом контексте, и "
            + "возвращает короткий вывод с номерами записей. Передай ему номер лога, имя расследования и вопрос.",
        prompt: "Ты исследуешь лог инструментами log-tracy. Лог уже открыт: его номер и расследование — в задании, "
            + "не открывай его заново. Ответь на вопрос задания и только на него. Верни короткий вывод: что нашел, "
            + "номера записей (с 0) интервалами [от, до), насколько уверен и что осталось непроверенным. Не пересказывай "
            + "вывод программ целиком.",
        model: "inherit",
    },
};

/// The command line of claude for a run: no tools of its own, the one server of `config`, no settings, memory or
/// session kept, the report by reportSchema, everything it does as stream-json; with `delegate`, also the tool Agent
/// and investigatorAgent
export function claudeArgs({ question, config, model, effort, budget, delegate = false }) {
    const agents = delegate ? ["--agents", JSON.stringify(investigatorAgent)] : [];
    return ["-p", "--tools", delegate ? "Agent" : "", ...agents, "--strict-mcp-config", "--mcp-config", config,
        "--setting-sources", "", "--restricted", "--no-session-persistence",
        "--allowedTools", "mcp__log-tracy", ...(delegate ? ["Agent"] : []), "--json-schema", JSON.stringify(reportSchema),
        "--output-format", "stream-json", "--verbose", "--model", model, "--effort", effort, "--max-budget-usd",
        String(budget), question];
}

/// The config of MCP of a run in the folder `run`: the copy of the program there, in the sandbox of the folder; with
/// `goal`, run_script asks each call its goal (--goal)
export function serverConfig({ run, program, goal = false }) {
    return { mcpServers: { "log-tracy": { command: "/usr/bin/sandbox-exec",
        args: ["-f", join(run, "sandbox.sb"), program, "--mcp", "--headless", ...(goal ? ["--goal"] : [])],
        env: { TMPDIR: join(run, "tmp"), HOME: run } } } };
}

/// The `results` of a run (readStream) counted: taken, refused by the server, unanswered (the run was cut), and the
/// outcome of the last one taken (null: none)
export function resultCounts(results) {
    const stateOf = (r) => r.state ?? (r.refusal === null ? "taken" : "refused"); // the first runs kept have no state
    const inState = (state) => results.filter((r) => stateOf(r) === state);
    const taken = inState("taken");
    return { taken: taken.length, refused: inState("refused").length, unanswered: inState("unanswered").length,
        outcome: taken.at(-1)?.given.outcome ?? null };
}

/// The words of the line of a run on its results (resultCounts), after the others; "" if it set none
export function resultLine({ taken, refused, unanswered, outcome }) {
    if (taken + refused + unanswered === 0) return "";
    return `; result ${outcome ?? "none"}${taken > 1 ? `, set ${taken} times` : ""}${refused > 0 ? `, refused ${refused}` : ""}`
        + `${unanswered > 0 ? `, not answered ${unanswered}` : ""}`;
}

/// What the stream-json of a run says: the report, the logs the server opened ("Opened log N: <path>, ..."), the
/// calls of each tool, the tool results that were errors, turns, cost, tokens, the time of the whole attempt and of it
/// the time the model took to answer (apiMs); `sides`: the agent (`main`) and its investigators (`sub`, the messages
/// with a parent_tool_use_id) apart, each its calls, tool errors, requests of the model, the tokens it read (input,
/// with the cache; the output of a request is not told whole until `result`) and the largest context of a request
/// (peak), and how many investigators the agent called (the tool Agent, Task in stream-json); `results`: each call of
/// set_investigation_result in order, what it gave, its state ("taken", "refused", "unanswered": the run was cut
/// before the answer) and the text of its refusal (null: none); `failure` when there is no report
export function readStream(text) {
    const out = { report: null, opened: [], calls: {}, toolErrors: 0, turns: null, costUsd: null, durationMs: null,
        apiMs: null, tokens: null, byModel: null, results: [], failure: "the agent ended without a result" };
    const side = () => ({ calls: 0, toolErrors: 0, requests: 0, input: 0, peak: 0 });
    const sides = { main: side(), sub: side(), agents: 0 };
    const resultCalls = new Map(); // by the id of the call, its item of out.results
    const requests = new Set(); // a request comes as an event per block, each with the id and usage of the request
    for (const line of text.split("\n")) {
        let m;
        try {
            m = JSON.parse(line);
        } catch {
            continue;
        }
        const content = m.message?.content;
        const own = m.parent_tool_use_id ? sides.sub : sides.main;
        const usage = m.message?.usage;
        if (m.type === "assistant" && usage && m.message.id && !requests.has(m.message.id)) {
            requests.add(m.message.id);
            const read = (usage.input_tokens ?? 0) + (usage.cache_read_input_tokens ?? 0)
                + (usage.cache_creation_input_tokens ?? 0);
            own.requests++;
            own.input += read;
            own.peak = Math.max(own.peak, read);
        }
        if (m.type === "assistant" && Array.isArray(content))
            for (const c of content) {
                if (c.type !== "tool_use") continue;
                out.calls[c.name] = (out.calls[c.name] ?? 0) + 1;
                own.calls++;
                if (c.name === "mcp__log-tracy__set_investigation_result") {
                    const set = { given: c.input, state: "unanswered", refusal: null };
                    out.results.push(set);
                    resultCalls.set(c.id, set);
                }
                if ((c.name === "Agent" || c.name === "Task") && own === sides.main) sides.agents++;
            }
        if (m.type === "user" && Array.isArray(content))
            for (const c of content) {
                if (c.type !== "tool_result") continue;
                if (c.is_error) {
                    out.toolErrors++;
                    own.toolErrors++;
                }
                const body = typeof c.content === "string" ? c.content
                    : (c.content ?? []).map((x) => x.text ?? "").join("\n");
                const set = resultCalls.get(c.tool_use_id);
                if (set) Object.assign(set, c.is_error ? { state: "refused", refusal: body } : { state: "taken" });
                for (const o of body.matchAll(/Opened log \d+: (.+?), [\d,]+ records/g)) out.opened.push(o[1]);
            }
        if (m.type === "result") {
            out.turns = m.num_turns ?? null;
            out.costUsd = m.total_cost_usd ?? null;
            out.durationMs = m.duration_ms ?? null;
            out.apiMs = m.duration_api_ms ?? null;
            if (m.usage) out.tokens = { input: m.usage.input_tokens, output: m.usage.output_tokens,
                cacheRead: m.usage.cache_read_input_tokens, cacheWrite: m.usage.cache_creation_input_tokens,
                thinking: m.usage.output_tokens_details?.thinking_tokens ?? 0 };
            if (m.modelUsage) out.byModel = Object.fromEntries(Object.entries(m.modelUsage).map(([model, u]) => [model,
                { input: u.inputTokens, output: u.outputTokens, cacheRead: u.cacheReadInputTokens,
                    cacheWrite: u.cacheCreationInputTokens, thinking: u.thinkingTokens ?? 0, costUsd: u.costUSD }]));
            out.report = m.structured_output ?? null;
            out.failure = m.is_error ? (m.subtype === "success" && m.result) || m.subtype || "error" // the limit of the account: "success"
                : out.report ? null : "the agent gave no report";
        }
    }
    out.sides = sides;
    return out;
}

const usageColumns = ["input", "output", "cacheRead", "cacheWrite", "thinking", "costUsd"];

/// The table of the attempts of a series: a row of every model of every attempt (`{log, attempt, read}`, read as
/// readStream gives it), its tokens and cost, and the time of the attempt, the same in every row of it: all of it, the
/// model's, and the rest (the server, the client), and the agent and its investigators apart (readStream's `sides`);
/// an attempt the client told no usage of has a row of its failure alone
export function attemptRows(attempts) {
    const rows = [["log", "attempt", "model", ...usageColumns, "durationMs", "apiMs", "outsideApiMs", "agents", "mainCalls",
        "subCalls", "mainInput", "subInput", "mainPeak", "failure"]];
    for (const { log, attempt, read } of attempts) {
        const known = read.durationMs != null && read.apiMs != null;
        const s = read.sides;
        const perAttempt = [read.durationMs ?? "", read.apiMs ?? "", known ? read.durationMs - read.apiMs : "",
            ...(s ? [s.agents, s.main.calls, s.sub.calls, s.main.input, s.sub.input, s.main.peak] : ["", "", "", "", "", ""])];
        const models = Object.entries(read.byModel ?? {});
        if (models.length === 0) rows.push([log, attempt, "", ...usageColumns.map(() => ""), ...perAttempt, read.failure ?? ""]);
        for (const [model, u] of models)
            rows.push([log, attempt, model, ...usageColumns.map((c) => u[c]), ...perAttempt, read.failure ?? ""]);
    }
    return rows;
}

/// The logs a run opened besides its own
export function strayPaths(opened, own) {
    return [...new Set(opened.filter((p) => p !== own))];
}

/// A server of MCP without a window: `command` and its arguments. @returns `{ client, close }`
async function startServer(command, args, env = process.env) {
    const { child, client, ended } = startMcpServer(command, args, { env, name: "mcp-eval", timeoutMs: 10 * 60000 });
    await client.initialize();
    const close = async () => {
        child.stdin.end();
        const killer = setTimeout(() => child.kill("SIGKILL"), 10000);
        await ended;
        clearTimeout(killer);
    };
    return { client, close };
}

/// Opens `path` in a program of investigation `investigation`. @returns `{ opened, text }`
async function tryOpen(client, investigation, path) {
    const r = await client.call("run_script", { investigation,
        script: `return openLog(${JSON.stringify(path)}).count();` });
    return { opened: !r.error && (r.data?.opened?.length ?? 0) > 0, text: r.text.split("\n")[0] };
}

/// Starts a server as a run of an agent would, in the sandbox of a fresh folder with a copy of `log`, and tries to
/// open the log, `answerPath` and a file of another temporary folder. @returns the problems
async function checkSandbox(program, log, answerPath) {
    const base = realpathSync(tmpdir());
    const run = mkdtempSync(join(base, "mcp-eval-"));
    const other = mkdtempSync(join(base, "mcp-eval-other-"));
    try {
        const copy = join(run, basename(program));
        copyFileSync(program, copy);
        chmodSync(copy, 0o755);
        copyFileSync(log, join(run, basename(log)));
        mkdirSync(join(run, "tmp"));
        writeFileSync(join(run, "sandbox.sb"), sandboxProfile(run));
        const planted = join(other, "planted.log");
        writeFileSync(planted, "2026-01-01T00:00:00Z host app[1]: a line no run may read\n");
        const { client, close } = await startServer("sandbox-exec", ["-f", join(run, "sandbox.sb"), copy, "--mcp",
            "--headless"], { ...process.env, TMPDIR: join(run, "tmp"), HOME: run });
        try {
            await client.call("create_investigation", { name: "sandbox", goal: "what a run may open" });
            return sandboxVerdict({
                log: await tryOpen(client, "sandbox", join(run, basename(log))),
                answer: await tryOpen(client, "sandbox", answerPath),
                planted: await tryOpen(client, "sandbox", planted),
            });
        } finally {
            await close();
        }
    } finally {
        rmSync(run, { recursive: true, force: true });
        rmSync(other, { recursive: true, force: true });
    }
}

async function check(options) {
    const logs = resolve(options.logs), answers = resolve(options.answers);
    const program = resolve(options.program ?? join(targetPath({ release: false, arch: null }),
        programName(process.platform)));
    const { pairs, problems } = pairLogs(readdirSync(logs).sort(), readdirSync(answers).sort());
    for (const { log } of pairs) problems.push(...nameProblems(log));
    const { client, close } = await startServer(program, ["--mcp", "--headless"]);
    try {
        for (const [i, { log, answer: answerFile }] of pairs.entries()) {
            const answer = JSON.parse(readFileSync(join(answers, answerFile), "utf8"));
            const own = [...answerProblems(answer)];
            const investigation = `check-${i}`;
            await client.call("create_investigation", { name: investigation, goal: "the log against its answer" });
            const r = await client.call("run_script", { investigation, script: marksScript(join(logs, log), answer), max_chars: 1000000 });
            if (r.error) own.push(`the server refused the check: ${r.text.split("\n")[0]}`);
            else own.push(...marksVerdict(answer, { count: r.data.parts.count, format: r.data.parts.log.format,
                texts: JSON.parse(r.data.parts.texts) }));
            await client.call("close_investigation", { name: investigation });
            const marked = new Set(answer.entries.flatMap((e) => e.marks.map((m) => m.record))).size;
            console.log(`${log}: ${answer.records.toLocaleString("en")} records, ${answer.format}, `
                + `${answer.entries.length} entries, ${marked} records marked: ${own.length === 0 ? "as the answer says" : "WRONG"}`);
            // a log read wrong at its start is wrong at every mark: the first few tell it
            problems.push(...own.slice(0, 10).map((p) => `${log}: ${p}`));
            if (own.length > 10) problems.push(`${log}: and ${own.length - 10} more`);
        }
    } finally {
        await close();
    }
    if (process.platform !== "darwin") problems.push("the sandbox is of macOS (sandbox-exec): not checked here");
    else if (pairs.length > 0) {
        const sandbox = await checkSandbox(program, join(logs, pairs[0].log), join(answers, pairs[0].answer));
        console.log(`sandbox: ${sandbox.length === 0 ? "the log of the run opens; its answer and a file of another temporary folder don't" : "WRONG"}`);
        problems.push(...sandbox);
    }
    for (const p of problems) console.log(`  ${p}`);
    return problems.length === 0;
}

function sha256(file) {
    return createHash("sha256").update(readFileSync(file)).digest("hex");
}

/// One run of an agent on `log`, kept in `dir`. @returns what readStream says, with `stray` paths
async function runOne({ program, log, dir, options }) {
    const base = realpathSync(tmpdir());
    const run = mkdtempSync(join(base, "run-"));
    try {
        const copy = join(run, basename(program));
        copyFileSync(program, copy);
        chmodSync(copy, 0o755);
        const ownLog = join(run, basename(log));
        copyFileSync(log, ownLog);
        mkdirSync(join(run, "tmp"));
        mkdirSync(join(run, "work"));
        writeFileSync(join(run, "sandbox.sb"), sandboxProfile(run));
        const config = join(run, "mcp.json");
        writeFileSync(config, JSON.stringify(serverConfig({ run, program: copy, goal: options.goal })));
        const args = claudeArgs({ question: agentQuestion(ownLog), config, model: options.model, effort: options.effort,
            budget: options.budget, delegate: options.delegate });
        mkdirSync(dir, { recursive: true });
        writeFileSync(join(dir, "command.json"), JSON.stringify({ args, run }, null, 1));
        const streamFile = join(dir, "stream.jsonl");
        const sink = createWriteStream(streamFile);
        const errors = createWriteStream(join(dir, "stderr.txt"));
        const child = spawn("claude", args, { cwd: join(run, "work"), stdio: ["ignore", "pipe", "pipe"] });
        child.stdout.pipe(sink);
        child.stderr.pipe(errors);
        let timedOut = false;
        const killer = setTimeout(() => {
            timedOut = true;
            child.kill("SIGTERM");
        }, options.timeout * 60000);
        await new Promise((done) => child.on("close", done));
        clearTimeout(killer);
        await new Promise((done) => sink.end(done));
        const read = readStream(readFileSync(streamFile, "utf8"));
        if (timedOut) read.failure = `timed out after ${options.timeout} min`;
        read.stray = strayPaths(read.opened, ownLog);
        read.ownLog = ownLog;
        writeFileSync(join(dir, "result.json"), JSON.stringify(read, null, 1));
        return read;
    } finally {
        rmSync(run, { recursive: true, force: true });
    }
}

async function runAll(options) {
    if (process.platform !== "darwin") throw new BuildError("run needs the sandbox of macOS (sandbox-exec)");
    const logs = resolve(options.logs), answers = resolve(options.answers);
    const program = resolve(options.program ?? join(targetPath({ release: false, arch: null }),
        programName(process.platform)));
    const { pairs, problems } = pairLogs(readdirSync(logs).sort(), readdirSync(answers).sort());
    const chosen = options.only.length > 0 ? pairs.filter((p) => options.only.includes(p.log)) : pairs;
    for (const name of options.only) if (!pairs.some((p) => p.log === name)) problems.push(`no log ${name} with an answer`);
    if (problems.length > 0 || chosen.length === 0) {
        for (const p of problems) console.log(`  ${p}`);
        if (chosen.length === 0) console.log("no log to run");
        return false;
    }
    const sandbox = await checkSandbox(program, join(logs, chosen[0].log), join(answers, chosen[0].answer));
    if (sandbox.length > 0) {
        for (const p of sandbox) console.log(`  ${p}`);
        console.log("the sandbox lets the agent see more than its log: no run");
        return false;
    }
    const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19);
    const out = resolve(options.out ?? join("build", "mcp-eval", stamp));
    mkdirSync(out, { recursive: true });
    const git = (...a) => execFileSync("git", a, { encoding: "utf8" }).trim();
    writeFileSync(join(out, "meta.json"), JSON.stringify({
        started: new Date().toISOString(), model: options.model, effort: options.effort, delegate: options.delegate, goal: options.goal, runs: options.runs,
        budget: options.budget, timeout: options.timeout, claude: execFileSync("claude", ["--version"], { encoding: "utf8" }).trim(),
        commit: git("rev-parse", "HEAD"), dirty: git("status", "--porcelain").length > 0, program,
        programSha256: sha256(program), question: agentQuestion("<log>"), schema: reportSchema,
        logs: Object.fromEntries(chosen.map((p) => [p.log, sha256(join(logs, p.log))])),
    }, null, 1));
    console.log(`runs in ${out}`);
    let total = 0;
    const attempts = [];
    for (const { log } of chosen)
        for (let k = 1; k <= options.runs; k++) {
            const r = await runOne({ program, log: join(logs, log), dir: join(out, `${log}-${k}`), options });
            total += r.costUsd ?? 0;
            attempts.push({ log, attempt: k, read: r });
            // after every attempt: a series cut short keeps the tokens of what it did
            writeFileSync(join(out, "attempts.tsv"), attemptRows(attempts).map((row) => row.join("\t")).join("\n") + "\n");
            const calls = Object.values(r.calls).reduce((a, b) => a + b, 0);
            const said = r.report ? `${r.report.problems.length} problems, ${r.report.harmless.length} harmless`
                : `no report: ${r.failure}`;
            const tokens = Object.entries(r.byModel ?? {}).map(([m, u]) => `${m} in ${u.input + u.cacheRead + u.cacheWrite} `
                + `(cached ${u.cacheRead}) out ${u.output}`).join("; ");
            console.log(`${log} #${k}: ${said}; ${calls} calls, ${r.turns ?? "?"} turns, $${(r.costUsd ?? 0).toFixed(2)}, `
                + `${Math.round((r.durationMs ?? 0) / 1000)} s; tokens ${tokens || "?"}; agent ${r.sides.main.calls} calls, `
                + `peak ${r.sides.main.peak}${r.sides.agents > 0 ? `; ${r.sides.agents} investigators, ${r.sides.sub.calls} calls` : ""}${r.stray.length > 0 ? `; NOT COUNTED, opened ${r.stray.join(", ")}` : ""}`);
        }
    console.log(`in all $${total.toFixed(2)}`);
    return true;
}

/// The runs of the series in `options.series` scored against the answers: a line by run, one by series
function score(options) {
    const answers = resolve(options.answers), logs = resolve(options.logs);
    const hashes = new Map(); // of the logs of today, each read once
    const hashNow = (log) => {
        if (!hashes.has(log)) hashes.set(log, existsSync(join(logs, log)) ? sha256(join(logs, log)) : null);
        return hashes.get(log);
    };
    const ids = (list) => (options.entries && list.length > 0 ? ` (${list.join(", ")})` : "");
    let ok = true;
    for (const folder of options.series) {
        const meta = JSON.parse(readFileSync(join(folder, "meta.json"), "utf8"));
        const runs = readdirSync(folder).filter((d) => /\.(dlt|log)-\d+$/.test(d)).sort();
        const sum = { runs: 0, problems: 0, found: 0, calledHarmless: 0, alarms: 0, broad: 0, right: 0, calls: 0, cost: 0,
            failed: 0, withResult: 0, refusals: 0, otherLog: 0 };
        console.log(`${folder}: ${meta.model}`);
        for (const run of runs) {
            const read = JSON.parse(readFileSync(join(folder, run, "result.json"), "utf8"));
            const log = run.replace(/-\d+$/, "");
            const calls = Object.values(read.calls ?? {}).reduce((a, b) => a + b, 0);
            sum.runs++;
            sum.calls += calls;
            sum.cost += read.costUsd ?? 0;
            const results = resultCounts(read.results ?? []); // a run kept before the results were read has none
            sum.withResult += results.taken > 0 ? 1 : 0;
            sum.refusals += results.refused;
            if (!read.report || read.stray?.length > 0) {
                sum.failed++;
                console.log(`  ${run}: not counted: ${read.report ? `opened ${read.stray.join(", ")}` : read.failure}${resultLine(results)}`);
                continue;
            }
            const answer = JSON.parse(readFileSync(join(answers, log.replace(/\.(dlt|log)$/, ".json")), "utf8"));
            const s = scoreReport(read.report, answer);
            const version = versionLine(meta.logs?.[log], hashNow(log));
            sum.otherLog += version ? 1 : 0;
            sum.problems += s.problems;
            sum.found += s.found.length;
            sum.broad += s.broad;
            sum.calledHarmless += s.calledHarmless.length;
            sum.alarms += s.alarms;
            sum.right += s.hasProblemsRight ? 1 : 0;
            console.log(`  ${run}: found ${s.found.length}/${s.problems}${ids(s.found)}`
                + `${s.calledHarmless.length > 0 ? `, called harmless ${s.calledHarmless.length}${ids(s.calledHarmless)}` : ""}`
                + `; false alarms ${s.alarms}`
                + `${s.alarmsOnDecoys.length > 0 ? `, on decoys ${s.alarmsOnDecoys.length}${ids(s.alarmsOnDecoys)}` : ""}`
                + `${s.broad > 0 ? `; broad ${s.broad}` : ""}; decoys harmless ${s.decoysHarmless.length}; has problems ${s.hasProblemsRight ? "right" : "WRONG"}`
                + `; ${calls} calls, $${(read.costUsd ?? 0).toFixed(3)}${resultLine(results)}${version}`);
        }
        const counted = sum.runs - sum.failed;
        console.log(`  in all: ${sum.runs} runs${sum.failed > 0 ? ` (${sum.failed} not counted)` : ""}; found `
            + `${sum.found}/${sum.problems}, called harmless ${sum.calledHarmless}; false alarms ${sum.alarms}; broad `
            + `${sum.broad}; has problems right ${sum.right}/${counted}; `
            + `${(sum.calls / Math.max(sum.runs, 1)).toFixed(1)} calls and $${(sum.cost / Math.max(sum.runs, 1)).toFixed(3)} a run`
            + `; results in ${sum.withResult} runs, refusals ${sum.refusals}`
            + `${sum.otherLog > 0 ? `; ${sum.otherLog} on another or an unknown version of the log` : ""}`);
        if (sum.failed > 0) ok = false;
    }
    return ok;
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
    try {
        const options = parseEvalArgs(process.argv.slice(2));
        if (options.help) console.log(evalUsage);
        else {
            process.chdir(resolve(fileURLToPath(import.meta.url), "../../.."));
            const byName = { run: runAll, check, score };
            process.exitCode = (await byName[options.command](options)) ? 0 : 1;
        }
    } catch (e) {
        console.error(e instanceof BuildError ? e.message : e.stack);
        process.exitCode = 1;
    }
}
