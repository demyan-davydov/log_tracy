// Drives the MCP adapter of a debug build (`log_tracy --mcp --headless`, docs/mcp-debug.md) through
// stdio as a client would: initialize, the list of tools, a task, a log opened by a program and waited for till it
// loads, programs of run_script over it (a number, a record set, a time, a table, fields of a task kept and read again, a zone given to a log, a chain of sets of one log, a table of groups kept and read, a histogram, windows of time and the records within them, runs by gaps as spans kept and read again, the task listed and closed), the end of the input. Checks that the process writes nothing to stdout but JSON-RPC
// messages, one a line, and that it ends at the end of its input. A check of the whole
// process by hand; the session over pipes is tested in `build.mjs test` (mcp/headless).
// `node scripts/utils/mcp-smoke.mjs --help` for the options.
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { BuildError, build, targetPath } from "../build.mjs";
import { programName } from "./screenshot.mjs";

export const smokeUsage = `Checks the MCP adapter of a debug build over stdio, as a client would.

  node scripts/utils/mcp-smoke.mjs [options]

  --log <file>   the log to open (default: build/mcp-smoke.dlt, generated once by gen-log)
  --no-build     take the debug build as it is
  --help         this text

The log of the process (its stderr) goes to build/mcp-smoke.log.`;

/// What the command line asks: `{ log, build, help }`
export function parseSmokeArgs(argv) {
    const options = { log: null, build: true, help: false };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        if (arg === "--help") options.help = true;
        else if (arg === "--no-build") options.build = false;
        else if (arg === "--log") {
            if (i + 1 >= argv.length) throw new BuildError("--log takes a file");
            options.log = argv[++i];
        } else throw new BuildError(`unknown option ${arg}: see --help`);
    }
    return options;
}

/// The lines of the stdout of the process that are not a JSON-RPC 2.0 message: what would
/// break a client. An empty last line (the end of the last message) is no line
export function strayLines(text) {
    const lines = text.split("\n");
    if (lines.at(-1) === "") lines.pop();
    return lines.filter((line) => {
        try {
            const message = JSON.parse(line);
            return typeof message !== "object" || message === null || message.jsonrpc !== "2.0";
        } catch {
            return true;
        }
    });
}

/// A client of the process over its stdio: ask() sends a request and waits for its answer
class Client {
    constructor(child) {
        this.child = child;
        this.stdout = "";
        this.pending = new Map();
        this.nextId = 0;
        child.stdout.setEncoding("utf8");
        let buffer = "";
        child.stdout.on("data", (chunk) => {
            this.stdout += chunk;
            buffer += chunk;
            let end;
            while ((end = buffer.indexOf("\n")) >= 0) {
                const line = buffer.slice(0, end);
                buffer = buffer.slice(end + 1);
                let message;
                try {
                    message = JSON.parse(line);
                } catch {
                    continue; // told by strayLines at the end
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

    /// Fails every request still waiting: the process ended
    failAll(reason) {
        for (const waiting of this.pending.values()) waiting({ error: { message: reason } });
        this.pending.clear();
    }

    ask(method, params = {}, timeoutMs = 30000) {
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

    async call(name, args) {
        const result = await this.ask("tools/call", { name, arguments: args });
        const text = result.content.map((c) => c.text).join("\n");
        if (result.isError) throw new Error(`${name}: ${text}`);
        return { text, data: result.structuredContent };
    }
}

async function main(options) {
    const root = resolve(fileURLToPath(import.meta.url), "../../..");
    const given = options.log ? resolve(options.log) : null; // of the folder the script was called from
    process.chdir(root);
    const folder = options.build ? build({ release: false, arch: null }) : targetPath({ release: false, arch: null });
    const program = join(folder, programName(process.platform));
    mkdirSync("build", { recursive: true });
    let log = given;
    if (!log) {
        log = resolve("build/mcp-smoke.dlt");
        if (!existsSync(log)) {
            console.log("Generating build/mcp-smoke.dlt...");
            const gen = spawn(process.execPath, ["scripts/build.mjs", "gen-log", log, "--format", "dlt", "--size", "20M"],
                { stdio: "inherit" });
            const code = await new Promise((done) => gen.on("exit", done));
            if (code !== 0) throw new BuildError("gen-log failed");
        }
    }

    const child = spawn(program, ["--mcp", "--headless"], { stdio: ["pipe", "pipe", "pipe"] });
    let stderr = "";
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (chunk) => (stderr += chunk));
    const client = new Client(child);
    const exited = new Promise((done) => {
        child.on("error", (e) => {
            client.failAll(`can't run ${program}: ${e.message}`);
            done({ code: null, signal: null, error: e });
        });
        child.on("exit", (code, signal) => {
            client.failAll(`the process ended ${signal ? `by ${signal}` : `with ${code}`}`);
            done({ code, signal });
        });
    });
    child.stdin.on("error", () => {}); // a write after the process ended: told by its exit
    try {
        const init = await client.ask("initialize", {
            protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "mcp-smoke", version: "1" },
        });
        console.log(`initialize: ${init.serverInfo.name} ${init.serverInfo.version}, protocol ${init.protocolVersion}`);
        client.notify("notifications/initialized");
        const tools = await client.ask("tools/list");
        console.log(`tools/list: ${tools.tools.map((t) => t.name).join(", ")}`);

        const made = await client.call("create_task", { name: "smoke", goal: "a smoke test of the programs" });
        if (made.data.name !== "smoke") throw new Error(`create_task made no task: ${made.text}`);
        const script = (args) => client.call("run_script", { task: "smoke", ...args });
        const opened = await script({ script: `return task.log = openLog(${JSON.stringify(log)});` });
        if (opened.data.kind !== "log") throw new Error(`openLog answered no log: ${opened.text}`);
        const id = opened.data.logId;
        console.log(opened.text.split("\n")[0]);
        const started = Date.now();
        const loaded = await script({ script: `for (let i = 0; i < 2; ++i) if (task.log.waitLoaded()) return true; return false;` });
        if (loaded.data.flag !== true) throw new Error(`the log didn't load in 2 minutes: ${loaded.text}`);
        console.log(`loaded in ${((Date.now() - started) / 1000).toFixed(1)} s`);
        const listedLogs = await client.call("list_tasks", {});
        if (!listedLogs.data.tasks.find((t) => t.name === "smoke")?.logs.some((l) => l.logId === id))
            throw new Error(`list_tasks doesn't show the log of the task: ${listedLogs.text}`);
        const number = await script({ script: `return openLogById(${id}).records().where(text(re("error", "i"))).count();` });
        if (number.data.kind !== "number") throw new Error(`run_script answered no number: ${number.text}`);
        console.log(`run_script, a count: ${number.text.split("\n")[0]}`);
        const set = await script({ script: `return openLogById(${id}).records().where(col("level").eq("error"));`, limit: 2 });
        if (set.data.kind !== "records") throw new Error(`run_script answered no record set: ${set.text}`);
        console.log(`run_script, a set: ${set.text.split("\n")[0]}`);
        const named = await script({ script: `return task.errors = openLogById(${id}).records().where(col("level").eq("error"));`, limit: 2 });
        if (!named.data.saved?.fields.includes("errors")) throw new Error(`run_script kept no field errors: ${named.text}`);
        const again = await script({ script: `return task.errors.count();` });
        if (again.data.kind !== "number" || again.data.value !== set.data.count) throw new Error(`task.errors.count() is ${again.text}, expected ${set.data.count}`);
        const page = await script({ script: `return task.errors.slice(1, 1);`, limit: 1 });
        if (page.data.kind !== "records" || page.data.count !== Math.min(1, set.data.count - 1)) throw new Error(`the page of task.errors is wrong: ${page.text}`);
        console.log(`run_script, saved: ${again.text.split("\n")[0]} records, a page of ${page.data.count}`);
        const start = await script({ script: `return task.start = openLogById(${id}).records().firstTimeUtc();` });
        if (start.data.kind !== "time" || !start.data.saved?.fields.includes("start")) throw new Error(`firstTimeUtc() kept no time: ${start.text}`);
        const span = await script({ script: `return openLogById(${id}).records().lastTimeUtc() - task.start;` });
        if (span.data.kind !== "number" || !(span.data.value >= 0)) throw new Error(`lastTimeUtc() - task.start is ${span.text}`);
        const rows = await script({ script: `return task.rows = openLogById(${id}).records().slice(0, 5).materialize(["level"]);`, limit: 2 });
        if (rows.data.kind !== "table" || rows.data.count !== 5 || !rows.data.saved?.fields.includes("rows")) throw new Error(`materialize kept no table: ${rows.text}`);
        const rest = await script({ script: `return task.rows.slice(2, 3);` });
        if (rest.data.kind !== "table" || rest.data.count !== 3) throw new Error(`the rest of task.rows is wrong: ${rest.text}`);
        console.log(`run_script, a time and a table: ${start.text.split("\n")[0]}, ${span.data.value} ms to the last, ${rows.data.count} rows`);
        const zoned = await script({ script: `openLogById(${id}).setTimeZone(-60); return openLogById(${id}).records().firstTimeUtc() - task.start;` });
        if (zoned.data.kind !== "number" || Math.round(zoned.data.value) !== 3600000) throw new Error(`a zone of UTC-1 moved the first time by ${zoned.text} ms, not an hour`);
        const zone = await script({ script: `return openLogById(${id}).timeZone();` });
        if (zone.data.value !== -60) throw new Error(`timeZone() after setTimeZone(-60) is ${zone.text}`);
        const reset = await script({ script: `openLogById(${id}).setTimeZone(null); return openLogById(${id}).timeZone();` });
        if (reset.data.value !== 0) throw new Error(`timeZone() of a log of UTC after setTimeZone(null) is ${reset.text}`);
        console.log(`run_script, a zone: UTC-1 moves the first time by ${Math.round(zoned.data.value)} ms, null gives back ${reset.text}`);
        const chain = await script({ script: `const all = openLogById(${id}).records();
            return all.timeRange(all.firstTimeUtc(), +all.lastTimeUtc() + 0.001).after(0).first(col("level").eq("error"), 2)
                .union(all.records(0, 1));`, limit: 3 });
        if (chain.data.kind !== "records") throw new Error(`run_script answered no record set of a chain: ${chain.text}`);
        console.log(`run_script, sets of one log: ${chain.text.split("\n")[0]}`);
        const groups = await script({ script: `const t = openLogById(${id}).records().groupBy("level").sortBy("count", {descending: true});
            if (t.at(0).records.count() !== t.at(0).count) throw new Error("the records of a group are not its count");
            return task.levels = t;`, limit: 3 });
        if (groups.data.kind !== "table" || !groups.data.saved?.fields.includes("levels")) throw new Error(`run_script kept no table of groups: ${groups.text}`);
        const group = await script({ script: `return task.levels.at(0).records.count();` });
        if (group.data.kind !== "number" || group.data.value !== groups.data.rows[0].count) throw new Error(`run_script read no group kept: ${group.text}`);
        const histogram = await script({ script: `return openLogById(${id}).records().histogram(60000);` });
        if (histogram.data.kind !== "table") throw new Error(`run_script answered no histogram: ${histogram.text}`);
        console.log(`run_script, tables: ${groups.text.split("\n")[1]}; a histogram of ${histogram.data.count} minutes`);
        const windows = await script({ script: `return openLogById(${id}).records().where(col("level").eq("error")).around(1000, 1000);`, limit: 1 });
        if (windows.data.kind !== "windows") throw new Error(`run_script answered no windows of time: ${windows.text}`);
        const near = await script({ script: `const all = openLogById(${id}).records(), errors = all.where(col("level").eq("error"));
            const within = all.within(errors.around(1000, 1000)).count(), alone = errors.notPrecededBy(all.difference(errors), 1000).count();
            if (alone > errors.count() || within < errors.count()) throw new Error("records near errors: " + within + ", errors alone: " + alone);
            return within;` });
        if (near.data.kind !== "number") throw new Error(`run_script answered no count of records by time: ${near.text}`);
        console.log(`run_script, by time: ${windows.data.count} windows around errors, ${near.data.value} records in them`);
        const runs = await script({ script: `return task.runs = openLogById(${id}).records().gapRuns(1000);`, limit: 1 });
        if (runs.data.kind !== "spans" || !runs.data.saved?.fields.includes("runs")) throw new Error(`run_script kept no spans: ${runs.text}`);
        const inRuns = await script({ script: `const s = task.runs;
            if (s.count() !== ${runs.data.count}) throw new Error("spans kept: " + s.count());
            return openLogById(${id}).records().within(s).count() + openLogById(${id}).records().within(s.windows()).count() - s.starts().count();` });
        if (inRuns.data.kind !== "number") throw new Error(`run_script answered no count of records in spans: ${inRuns.text}`);
        console.log(`run_script, spans: ${runs.text.split("\n")[0]}`);
        const listed = await client.call("list_tasks", {});
        const fields = listed.data.tasks.find((t) => t.name === "smoke")?.fields ?? [];
        if (!fields.some((f) => f.name === "errors" && f.count === set.data.count)) throw new Error(`list_tasks doesn't show errors: ${listed.text}`);
        // close_log: a log two tasks hold stays the other's; let go by its last task, it is no log any more
        await client.call("create_task", { name: "other", goal: "a smoke test of close_log" });
        const taken = await client.call("run_script", { task: "other", script: `return openLogById(${id}).id();` });
        if (taken.data.value !== id) throw new Error(`openLogById took no log: ${taken.text}`);
        const kept = await client.call("close_log", { task: "other", logId: id });
        if (kept.data.letGo !== false || !kept.data.heldBy?.includes("smoke")) throw new Error(`close_log let go a log another task holds: ${kept.text}`);
        const still = await script({ script: `return openLogById(${id}).id();` });
        if (still.data.value !== id) throw new Error(`the log close_log left to task smoke can't be taken: ${still.text}`);
        await client.call("create_task", { name: "own", goal: "a log of its own" });
        const own = await client.call("run_script", { task: "own", script: `task.n = openLog(${JSON.stringify(log)}, "text").records().count(); return openLog(${JSON.stringify(log)}, "text").id();` });
        const ownId = own.data.value;
        const letGo = await client.call("close_log", { task: "own", logId: ownId });
        if (letGo.data.letGo !== true) throw new Error(`close_log kept the log: ${letGo.text}`);
        let gone = null;
        try {
            await client.call("run_script", { task: "own", script: `return openLogById(${ownId});` });
        } catch (e) {
            gone = e.message;
        }
        if (!gone || !gone.includes("close_log")) throw new Error(`a log let go by close_log was taken, or the refusal is wrong: ${gone}`);
        console.log(`close_log: ${kept.text.split("\n")[0]}; ${letGo.text.split("\n")[0]}`);
        const deleted = await script({ script: `delete task.errors; return Object.keys(task).includes("errors");` });
        if (deleted.data.kind !== "boolean" || deleted.data.flag !== false || !deleted.data.saved?.deleted.includes("errors")) throw new Error(`delete task.errors kept it: ${deleted.text}`);
        const closed = await client.call("close_task", { name: "smoke" });
        if (closed.data.closed !== true) throw new Error(`close_task kept the task: ${closed.text}`);
        if (!closed.data.logs?.includes(id)) throw new Error(`close_task let the log of the task stay: ${closed.text}`);
        let refused = null;
        try {
            await script({ script: `return 1;` });
        } catch (e) {
            refused = e.message; // call() throws the answer of a failed call
        }
        if (!refused || !refused.includes("create_task")) throw new Error(`a program ran in a task closed, or the refusal is wrong: ${refused}`);
        console.log(`list_tasks, delete, close_task: ${closed.text.split("\n")[0]}`);
    } finally {
        child.stdin.end(); // the client is done: the session ends
    }

    const timeout = setTimeout(() => child.kill(), 10000);
    const { code, signal, error } = await exited;
    if (error) throw new Error(`can't run ${program}: ${error.message}`);
    clearTimeout(timeout);
    writeFileSync("build/mcp-smoke.log", stderr);
    const stray = strayLines(client.stdout);
    if (stray.length) throw new Error(`stdout has ${stray.length} line(s) that are not JSON-RPC, the first: ${stray[0].slice(0, 200)}`);
    if (signal || code !== 0) throw new Error(`the process ended ${signal ? `by ${signal}` : `with ${code}`} (log: build/mcp-smoke.log)`);
    console.log("OK: stdout held JSON-RPC only, the process ended with the input (log: build/mcp-smoke.log)");
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
    try {
        const options = parseSmokeArgs(process.argv.slice(2));
        if (options.help) console.log(smokeUsage);
        else await main(options);
    } catch (e) {
        console.error(e instanceof BuildError ? e.message : `FAILED: ${e.message}`);
        process.exit(1);
    }
}
