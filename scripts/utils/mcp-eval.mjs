// The check of MCP on logs with known answers (docs/stories/mcp-eval.md). `check`: the logs of the set and their
// answers agree (names, files, the number and the texts of the records marked, read through the server as the agent
// reads them) and the sandbox an agent's server runs in opens the log of its run and nothing else. `run`: an agent of
// Claude Code alone with the server of a sandbox and one log, its report and all it did kept in build/mcp-eval/.
// Neither names a scenario, type or entry: whoever reads them learns nothing of the answers.
// `node scripts/utils/mcp-eval.mjs --help`.
import { execFileSync, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, copyFileSync, createWriteStream, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync,
    rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { BuildError, targetPath } from "../build.mjs";
import { McpClient } from "./mcp-client.mjs";
import { programName } from "./screenshot.mjs";

export const evalUsage = `Checks MCP on the test logs and their answers (docs/stories/mcp-eval.md).

  node scripts/utils/mcp-eval.mjs check [options]
  node scripts/utils/mcp-eval.mjs run [options]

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

check: every log has an answer and a name that tells nothing; its records and format, and the text of every record
an answer marks, are as the server reads them; a server in the sandbox of a run opens the log of the run and neither
its answer nor a file of another temporary folder (macOS). Takes the program as it is: build it first.

run: the check of the sandbox, then for each log a fresh folder of the temporary ones with a copy of the program and
the log, the server in its sandbox, and claude -p with that server alone, no settings, memory or tools of its own,
the same question for every log and the report by a schema. Kept for each run: the stream of the agent, its report,
what it cost; for the series, attempts.tsv: the tokens and the cost of every model of every attempt and its time (all of it,
the model's, the rest). A run that opened
another file than its log is told and not counted. Costs money: every run is a session of the agent.`;

const commands = ["check", "run"];

/// What the command line asks: `{ command, logs, answers, program, help, model, effort, runs, only, budget, timeout,
/// out }`
export function parseEvalArgs(argv) {
    const options = { command: null, logs: "test_data/mcp/logs", answers: "test_data/mcp-answers", program: null,
        help: false, model: "claude-sonnet-5-5", effort: "medium", runs: 1, only: [], budget: 5, timeout: 30, out: null,
        delegate: false };
    const folders = { "--logs": "logs", "--answers": "answers", "--out": "out" };
    const words = { "--program": "program", "--model": "model", "--effort": "effort" };
    const numbers = { "--runs": "runs", "--budget": "budget", "--timeout": "timeout" };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        if (arg === "--help") options.help = true;
        else if (arg === "--delegate") options.delegate = true;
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
        } else throw new BuildError(`one command at a time: ${arg}`);
    }
    if (options.command === null) options.help = true;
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
    const row = l.records(r, r + 1).materialize(["payload"]).at(0);
    texts.push([r, row ? row["col.payload"] : null]);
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

/// The config of MCP of a run in the folder `run`: the copy of the program there, in the sandbox of the folder
export function serverConfig({ run, program }) {
    return { mcpServers: { "log-tracy": { command: "/usr/bin/sandbox-exec",
        args: ["-f", join(run, "sandbox.sb"), program, "--mcp", "--headless"],
        env: { TMPDIR: join(run, "tmp"), HOME: run } } } };
}

/// What the stream-json of a run says: the report, the logs the server opened ("Opened log N: <path>, ..."), the
/// calls of each tool, the tool results that were errors, turns, cost, tokens, the time of the whole attempt and of it
/// the time the model took to answer (apiMs); `sides`: the agent (`main`) and its investigators (`sub`, the messages
/// with a parent_tool_use_id) apart, each its calls, tool errors, requests of the model, the tokens it read (input,
/// with the cache; the output of a request is not told whole until `result`) and the largest context of a request
/// (peak), and how many investigators the agent called (the tool Agent, Task in stream-json); `failure` when there is no report
export function readStream(text) {
    const out = { report: null, opened: [], calls: {}, toolErrors: 0, turns: null, costUsd: null, durationMs: null,
        apiMs: null, tokens: null, byModel: null, failure: "the agent ended without a result" };
    const side = () => ({ calls: 0, toolErrors: 0, requests: 0, input: 0, peak: 0 });
    const sides = { main: side(), sub: side(), agents: 0 };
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
            out.failure = m.is_error ? m.subtype ?? "error" : out.report ? null : "the agent gave no report";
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
    const child = spawn(command, args, { stdio: ["pipe", "pipe", "pipe"], env });
    let stderr = "";
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (chunk) => (stderr += chunk));
    const client = new McpClient(child, { name: "mcp-eval", timeoutMs: 10 * 60000 });
    const ended = new Promise((done) => {
        child.on("error", (e) => {
            client.failAll(`can't run ${command}: ${e.message}`);
            done();
        });
        child.on("exit", (code, signal) => {
            client.failAll(`the server ended ${signal ? `by ${signal}` : `with ${code}`}: ${stderr.trim().split("\n").at(-1)}`);
            done();
        });
    });
    child.stdin.on("error", () => {});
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
        writeFileSync(config, JSON.stringify(serverConfig({ run, program: copy })));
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
        started: new Date().toISOString(), model: options.model, effort: options.effort, delegate: options.delegate, runs: options.runs,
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

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
    try {
        const options = parseEvalArgs(process.argv.slice(2));
        if (options.help) console.log(evalUsage);
        else {
            process.chdir(resolve(fileURLToPath(import.meta.url), "../../.."));
            process.exitCode = (await (options.command === "run" ? runAll(options) : check(options))) ? 0 : 1;
        }
    } catch (e) {
        console.error(e instanceof BuildError ? e.message : e.stack);
        process.exitCode = 1;
    }
}
