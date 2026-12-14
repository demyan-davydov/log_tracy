// Measures the memory the passes of run_script programs take on big logs (macOS): each scenario in
// a process of its own (`log_tracy --mcp --headless` of an optimized build with the debug code, over stdio), its logs
// opened and loaded, the footprint of the process sampled before and while one program runs
// (`footprint`: phys_footprint, the dirty memory without the clean pages of the mapped log).
// The plan and the results: docs/experiments/2026-12-04-script-passes-memory.md; the programs P* that give
// what the counting tools gave (gone since; the pairs measured: docs/experiments/2026-12-11-count-tools-vs-programs.md).
// `node scripts/utils/script-passes.mjs --help` for the options.
import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { BuildError, targetPath } from "../build.mjs";
import { programName } from "./screenshot.mjs";

const usage = `Measures the memory of the passes of run_script programs on big logs (macOS).

  node scripts/utils/script-passes.mjs [options] [scenario...]

  --log1 <file>  the first log (default: build/bench/passes-1.dlt)
  --log2 <file>  the second log, of the programs across logs (default: build/bench/passes-2.dlt)
  --program <f>  the program (default: build/<platform>-<arch>-plain/log_tracy: an optimized build
                 with the debug code, where --mcp --headless is; see the experiment note)
  --repeat <n>   runs each scenario n times (default 1): the median of the seconds and of the pass
  --list         the scenarios
  --help         this text

Takes the program as it is: build it first (the experiment note tells how). No scenario named: all.
The table goes to stdout and to build/script-passes.md, the stderr of the processes to
build/script-passes.log, the answer of each scenario (its last run) to build/script-passes/<id>.json.`;

// The scenarios: a program (logs(1), logs(2) are the two logs: of a build of open_log, or fields of the investigation)
// and the logs it needs
const scenarios = [
    { id: "C1", logs: 1, script: `return logs(1).records().where(text(re("zzzz_none"))).count();`, what: "a pass, nothing built" },
    { id: "A1", logs: 1, script: `return logs(1).records().groupBy("payload").count();`, what: "groupBy of payload" },
    { id: "A2", logs: 1, script: `return logs(1).records().topMessages(10).count();`, what: "topMessages" },
    { id: "A3", logs: 1, script: `return logs(1).records().histogram(1).count();`, what: "histogram of 1 ms" },
    { id: "A4", logs: 1, script: `return logs(1).records().distinct("app").count();`, what: "distinct of app" },
    { id: "A5", logs: 1, script: `return logs(1).records().slice(0, 900000).groupBy("payload").count();`,
        what: "groupBy of payload below the limit of groups" },
    { id: "A6", logs: 1, script: `return logs(1).records().slice(0, 900000).distinct("payload").count();`,
        what: "distinct of payload below the limit of groups" },
    // The programs that give what the counting tools gave (count_by, top_messages: gone since; their pairs were measured
    // in the experiment note)
    { id: "P1-script", logs: 1, script: `return logs(1).records().groupBy("app");`, what: "groupBy of app" },
    { id: "P2-script", logs: 1, script: `return logs(1).records().groupBy("level");`, what: "groupBy of level" },
    { id: "P3-script", logs: 1, script: `return logs(1).records().where(col("level").eq("error")).groupBy("app");`,
        what: "groupBy of app of the errors" },
    { id: "P4-script", logs: 1, script: `return logs(1).records().histogram(1000, {origin: 0});`, what: "histogram of 1 s" },
    { id: "P5-script", logs: 1, script: `return logs(1).records(0, 900000).topMessages(10);`, what: "topMessages of [0, 900000)" },
    { id: "P6-script", logs: 1, script: `return logs(1).records(0, 900000).topMessages(10, {per: "app"});`,
        what: "topMessages per app of [0, 900000)" },
    { id: "T1", logs: 1, script: `return logs(1).records().around(0, 1).count();`, what: "around" },
    { id: "T2", logs: 2, script: `return logs(2).records().within(logs(1).records().around(1000, 1000)).count();`, what: "within across logs" },
    { id: "T3", logs: 2, script: `return logs(1).records().notFollowedBy(logs(2).records(), 1000).count();`, what: "notFollowedBy" },
    { id: "T4", logs: 2, script: `return logs(1).records().clockOffsets(logs(2).records()).count();`, what: "clockOffsets" },
    { id: "S1", logs: 1, script: `return logs(1).records().gapRuns(0).count();`, what: "gapRuns(0)" },
    { id: "S2", logs: 1, script: `return logs(1).records().blocks(col("level").eq("info"), col("level").eq("debug")).count();`,
        what: "blocks of frequent conditions" },
    { id: "S3", logs: 1, script: `return logs(1).records().blocks(text(re("a")), text(re("e")), {key: "app"}).count();`,
        what: "blocks by a key" },
];

/// A client of the process over its stdio
class Client {
    constructor(child) {
        this.child = child;
        this.pending = new Map();
        this.nextId = 0;
        child.stdout.setEncoding("utf8");
        let buffer = "";
        child.stdout.on("data", (chunk) => {
            buffer += chunk;
            let end;
            while ((end = buffer.indexOf("\n")) >= 0) {
                const line = buffer.slice(0, end);
                buffer = buffer.slice(end + 1);
                let message;
                try {
                    message = JSON.parse(line);
                } catch {
                    continue;
                }
                const waiting = this.pending.get(message.id);
                if (waiting) {
                    this.pending.delete(message.id);
                    waiting(message);
                }
            }
        });
    }

    notify(method, params = {}) {
        this.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n");
    }

    failAll(reason) {
        for (const waiting of this.pending.values()) waiting({ error: { message: reason } });
        this.pending.clear();
    }

    ask(method, params = {}, timeoutMs = 15 * 60000) {
        const id = this.nextId++;
        return new Promise((done, fail) => {
            const timer = setTimeout(() => fail(new Error(`no answer to ${method} in ${timeoutMs / 1000} s`)), timeoutMs);
            this.pending.set(id, (message) => {
                clearTimeout(timer);
                if (message.error) fail(new Error(`${method}: ${message.error.message}`));
                else done(message.result);
            });
            this.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
        });
    }

    /// The answer of a tool: its text, its data, whether it is an error (not thrown: a refusal is a result)
    async call(name, args) {
        const result = await this.ask("tools/call", { name, arguments: args });
        return { text: result.content.map((c) => c.text).join("\n"), data: result.structuredContent, error: !!result.isError };
    }
}

/// The phys_footprint of the process `pid` in bytes, or null if it is gone
function footprint(pid) {
    try {
        const out = execFileSync("footprint", ["-p", String(pid)], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
        const m = out.match(/phys_footprint:\s+([\d.]+)\s+(B|KB|MB|GB)/);
        if (!m) return null;
        return Number(m[1]) * { B: 1, KB: 1024, MB: 1024 ** 2, GB: 1024 ** 3 }[m[2]];
    } catch {
        return null;
    }
}

const mb = (bytes) => (bytes / 1024 ** 2).toFixed(0);

/// Runs `scenario` in a process of its own: a row of the table
async function measure(program, scenario, paths, logStream) {
    const child = spawn(program, ["--mcp", "--headless"], { stdio: ["pipe", "pipe", "pipe"] });
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (chunk) => logStream.push(`[${scenario.id}] ${chunk}`));
    const client = new Client(child);
    const ended = new Promise((done) => child.on("exit", (code, signal) => {
        client.failAll(`the process ended ${signal ? `by ${signal}` : `with ${code}`}`);
        done();
    }));
    child.stdin.on("error", () => {});
    try {
        await client.ask("initialize", { protocolVersion: "2025-06-18", capabilities: {},
            clientInfo: { name: "script-passes", version: "1" } });
        client.notify("notifications/initialized");
        // A program runs in an investigation, or a task before the rename of docs/stories/mcp-stateless.md (stage 3), of a
        // build that has them: `object` is the program's name of it
        const tools = await client.ask("tools/list", {});
        const has = (name) => tools.tools.some((tool) => tool.name === name);
        const [create, object] = has("create_investigation") ? ["create_investigation", "investigation"]
            : has("create_task") ? ["create_task", "task"] : [null, "investigation"];
        const scoped = create ? { [object]: "passes" } : {}; // the argument of run_script that names it
        if (create) await client.call(create, { name: "passes", goal: "the memory of the passes of programs" });
        let records = [];
        const needed = paths.slice(0, scenario.logs);
        // A build of open_log opens the logs by the tool; a later one by a program, kept in fields of the investigation
        const byTool = tools.tools.some((tool) => tool.name === "open_log");
        const program = (script, more = {}) => client.call("run_script", { ...scoped, script, ...more });
        if (byTool) {
            for (const path of needed) {
                const opened = await client.call("open_log", { path });
                if (opened.error) throw new Error(opened.text);
            }
        } else {
            const opened = await program(needed.map((path, i) => `${object}.l${i + 1} = openLog(${JSON.stringify(path)});`)
                .join(" ") + " return 1;");
            if (opened.error) throw new Error(opened.text);
        }
        const loading = Date.now();
        for (;;) { // how far each has loaded
            records = [];
            let loaded = true;
            if (byTool) {
                for (const path of needed) {
                    const again = await client.call("open_log", { path }); // the same path again tells it
                    loaded &&= again.data.status === "loaded";
                    records.push(again.data.records);
                }
            } else {
                const logs = needed.map((_, i) => `${object}.l${i + 1}`);
                const waited = await program(`return [${logs.join(", ")}].every((l) => l.waitLoaded());`);
                loaded = waited.data?.flag === true;
                if (loaded) {
                    const counted = await program(`return [${logs.map((l) => `${l}.count()`).join(", ")}];`);
                    records = counted.data.parts;
                }
            }
            if (loaded) break;
            if (Date.now() - loading > 10 * 60000) throw new Error("the logs didn't load in 10 minutes");
            await new Promise((done) => setTimeout(done, 250));
        }
        const loadSeconds = (Date.now() - loading) / 1000;
        await new Promise((done) => setTimeout(done, 1000)); // the threads of the load settle
        const before = footprint(child.pid);
        let peak = before;
        let sampling = true;
        const sampler = (async () => {
            while (sampling) {
                const now = footprint(child.pid);
                if (now !== null && now > peak) peak = now;
                await new Promise((done) => setTimeout(done, 100));
            }
        })();
        const started = Date.now();
        // logs(n) of a scenario: of the build of open_log itself, else the log of the investigation's field
        const script = byTool ? scenario.script
            : `const logs = (n) => [${needed.map((_, i) => `${object}.l${i + 1}`).join(", ")}][n - 1];\n${scenario.script}`;
        const answer = await client.call("run_script", { ...scoped, script });
        const seconds = (Date.now() - started) / 1000;
        sampling = false;
        await sampler;
        const after = footprint(child.pid);
        if (after !== null && after > peak) peak = after;
        const said = answer.error ? `refused: ${answer.text.split("\n")[0]}`
            : answer.data?.value !== undefined ? String(answer.data.value) : answer.text.split("\n")[0];
        return { id: scenario.id, what: scenario.what, records: records.join(" + "), load: loadSeconds,
            before: before, peak: peak, pass: peak - before, seconds, said, chars: answer.text.length, answer };
    } finally {
        child.stdin.end();
        const killer = setTimeout(() => child.kill("SIGKILL"), 30000);
        await ended;
        clearTimeout(killer);
    }
}

async function main() {
    const argv = process.argv.slice(2);
    if (argv.includes("--help")) return console.log(usage);
    if (argv.includes("--list")) return scenarios.forEach((s) => console.log(`${s.id}  ${s.what}: ${s.script}`));
    const root = resolve(fileURLToPath(import.meta.url), "../../..");
    const paths = [resolve("build/bench/passes-1.dlt"), resolve("build/bench/passes-2.dlt")];
    let program = null;
    let repeat = 1;
    const named = [];
    for (let i = 0; i < argv.length; i++) {
        if (argv[i] === "--log1") paths[0] = resolve(argv[++i]);
        else if (argv[i] === "--log2") paths[1] = resolve(argv[++i]);
        else if (argv[i] === "--program") program = resolve(argv[++i]);
        else if (argv[i] === "--repeat") repeat = Math.max(1, Number(argv[++i]) || 1);
        else if (argv[i].startsWith("--")) throw new BuildError(`unknown option ${argv[i]}: see --help`);
        else named.push(argv[i]);
    }
    if (process.platform !== "darwin") throw new BuildError("footprint is of macOS");
    process.chdir(root);
    program ??= join(targetPath({ release: false, arch: null }).replace(/-debug\/?$/, "-plain"),
        programName(process.platform));
    const chosen = named.length ? scenarios.filter((s) => named.includes(s.id)) : scenarios;
    mkdirSync("build/script-passes", { recursive: true });
    const log = [];
    const head = "| | What | Records | Load s | Before MB | Peak MB | Pass MB | Seconds | Chars | Answer |\n|---|---|---|---|---|---|---|---|---|---|";
    const median = (values) => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)];
    console.log(head);
    const rows = [];
    for (const scenario of chosen) {
        let row;
        try {
            const runs = [];
            for (let k = 0; k < repeat; k++) runs.push(await measure(program, scenario, paths, log));
            const r = runs[runs.length - 1];
            const seconds = runs.map((x) => x.seconds);
            const spread = repeat > 1 ? ` (${seconds.map((x) => x.toFixed(1)).join(", ")})` : "";
            row = `| ${r.id} | ${r.what} | ${r.records} | ${median(runs.map((x) => x.load)).toFixed(1)} | ${mb(r.before)} `
                + `| ${mb(median(runs.map((x) => x.peak)))} | ${mb(median(runs.map((x) => x.pass)))} `
                + `| ${median(seconds).toFixed(1)}${spread} | ${r.chars} | ${r.said} |`;
            writeFileSync(`build/script-passes/${scenario.id}.json`, JSON.stringify(r.answer, null, 1));
        } catch (e) {
            row = `| ${scenario.id} | ${scenario.what} | | | | | | | | FAILED: ${e.message} |`;
        }
        console.log(row);
        rows.push(row);
        writeFileSync("build/script-passes.md", [head, ...rows].join("\n") + "\n");
        writeFileSync("build/script-passes.log", log.join(""));
    }
}

main().catch((e) => {
    console.error(e instanceof BuildError ? e.message : `FAILED: ${e.message}`);
    process.exit(1);
});
