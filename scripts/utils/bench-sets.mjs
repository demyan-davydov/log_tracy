// Compares two builds of the app on programs of run_script that join record sets with `where`s
// (docs/experiments/2026-12-10-set-joins.md): both are started with --mcp --headless over one log, which it makes if
// there is none, and each program is run by them in turns. Prints a line a program, the slowest against the first
// build first: the median times, their ratio, and the answers if the two differ. A build keeps the sets in the fields
// of an investigation (create_investigation, investigation.x), of a task before (create_task, task.x), or older still
// by name (saved("x")): either build may be of any of them (scopeOf).
import { spawn } from "node:child_process";
import { closeSync, existsSync, mkdirSync, openSync, writeSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const usage = `node scripts/utils/bench-sets.mjs <before binary> <after binary> [--reps N] [--only regex]
  A binary is the app built with the headless MCP server and optimized:
    DFLAGS="-O3 -release -boundscheck=off -d-debug" dub build --compiler=ldc2
  (copy the folder it makes away before the next build).
  --reps N      runs of each program (7)
  --only regex  the programs whose name matches`;

const args = process.argv.slice(2);
const option = (name, otherwise) => {
    const at = args.indexOf(name);
    return at < 0 ? otherwise : args.splice(at, 2)[1];
};
const reps = Number(option("--reps", 7));
const only = new RegExp(option("--only", ""));
if (args.length !== 2) {
    console.log(usage);
    process.exit(args.includes("--help") ? 0 : 1);
}

// 2 million lines: three say "RARE MARK", every seventh of the rest "seven", the others "common"
const log = resolve(dirname(fileURLToPath(import.meta.url)), "../../build/bench/sets.log");
if (!existsSync(log)) {
    mkdirSync(dirname(log), { recursive: true });
    const file = openSync(log, "w");
    let text = "";
    for (let i = 0; i < 2_000_000; ++i) {
        const tail = i === 100 || i === 1_000_000 || i === 1_999_000 ? "RARE MARK" : i % 7 === 0 ? "seven" : "common";
        text += `line ${i} of the test log ${tail}\n`;
        if (text.length > 1 << 20) {
            writeSync(file, text);
            text = "";
        }
    }
    writeSync(file, text);
    closeSync(file);
}

// The scope a program of a build runs in, by its tools: an investigation, a task (before the rename of
// docs/stories/mcp-stateless.md, stage 3) or none (a set kept by name); its tool, its argument and its object
function scopeOf(tools) {
    if (tools.some((tool) => tool.name === "create_investigation"))
        return { create: "create_investigation", argument: "investigation", object: "investigation" };
    if (tools.some((tool) => tool.name === "create_task"))
        return { create: "create_task", argument: "task", object: "task" };
    return null;
}

// A set kept as `name`, read by a build of the scope `scope` (scopeOf)
const keptAs = (scope, name) => scope ? `${scope.object}.${name}` : `saved("${name}")`;

// The sets kept before the programs: a few records, many, and sets held as two runs and as 285 thousand; K stands
// for a set kept, given its name
const kept = {
    known: `const L = logs(1); return L.records(100, 101).union(L.records(1000000, 1000001))
        .union(L.records(1999000, 1999001)).snapshot();`,
    big: `return logs(1).records().where(text(re("common"))).snapshot();`,
    f200: `return logs(1).records().where(text(re("0000 of"))).snapshot();`,
    sevens: `return logs(1).records().where(text(re("seven"))).snapshot();`,
    runs: `const L = logs(1); return L.records(0, 500000).union(L.records(1500000, 1600000)).snapshot();`,
    many: `return logs(1).records().difference(K("sevens")).snapshot();`,
};
const headOf = (scope) => `const L = logs(1).records(), K = ${keptAs(scope, "known")}, B = ${keptAs(scope, "big")},
    F = ${keptAs(scope, "f200")}, S = ${keptAs(scope, "sevens")}, RU = ${keptAs(scope, "runs")},
    R100 = L.records(500000, 500100), RB = L.records(0, 1999990),
    r = text(re("RARE")), q = text(re("MARK")), c = text(re("common")), s = text(re("seven")),
    e = text(re("line 1")), W = (p) => L.where(p); `;

// A program: [name, an expression of a set, which is counted] or [name, "return ..."]
const programs = [];
for (const [n, x] of Object.entries({ K: "K", F200: "F", R100: "R100", RUNS: "RU", SEVENS: "S", BIG: "B",
    RBIG: "RB", MANY: "M" })) {
    programs.push(
        [`${n} & W(r)`, `${x}.intersection(W(r))`], [`W(r) & ${n}`, `W(r).intersection(${x})`],
        [`${n} - W(r)`, `${x}.difference(W(r))`], [`W(r) - ${n}`, `W(r).difference(${x})`],
        [`${n} | W(r)`, `${x}.union(W(r))`], [`W(c) & ${n}`, `W(c).intersection(${x})`],
        [`${n}.where(c).where(s)`, `${x}.where(c).where(s)`],
        [`W(c)&W(r)&${n}`, `W(c).intersection(W(r)).intersection(${x})`],
        [`${n} & (W(r)|W(q))`, `${x}.intersection(W(r).union(W(q)))`],
        [`${n} - (W(r)|W(q))`, `${x}.difference(W(r).union(W(q)))`],
        [`(W(c)-W(s)) & ${n}`, `W(c).difference(W(s)).intersection(${x})`],
        [`${n} - W(c)`, `${x}.difference(W(c))`], [`${n} & W(c).where(e)`, `${x}.intersection(W(c).where(e))`]);
}
const loop = (start, times, step) => `(() => { let a = ${start}; for (let i = 0; i < ${times}; i++) a = ${step};
    return a; })()`;
programs.push(
    ["W(r)", "W(r)"], ["W(c)", "W(c)"], ["W(c).where(s)", "W(c).where(s)"],
    ["W(c).where(e).where(q)", "W(c).where(e).where(q)"],
    ["W(c) & W(r)", "W(c).intersection(W(r))"], ["W(r) & W(c)", "W(r).intersection(W(c))"],
    ["W(c) & W(e)", "W(c).intersection(W(e))"], ["W(c) - W(r)", "W(c).difference(W(r))"],
    ["W(r) - W(c)", "W(r).difference(W(c))"], ["W(c) - W(s)", "W(c).difference(W(s))"],
    ["W(c) | W(s)", "W(c).union(W(s))"], ["W(r) | W(q)", "W(r).union(W(q))"],
    ["W(c)&W(s)&W(e)", "W(c).intersection(W(s)).intersection(W(e))"],
    ["(W(c)|W(s)) - (W(e)&W(c))", "W(c).union(W(s)).difference(W(e).intersection(W(c)))"],
    ["((W(c)-K)&W(e))|W(r)", "W(c).difference(K).intersection(W(e)).union(W(r))"],
    ["(RB & W(c)) - (S | W(r))", "RB.intersection(W(c)).difference(S.union(W(r)))"],
    ["W(c).after(1000000)", "W(c).after(1000000)"], ["W(c).before(1000)", "W(c).before(1000)"],
    ["shared w x12 & K", `(() => { const w = W(r); return ${loop("K.intersection(w)", 12, "a.union(K.intersection(w))")}; })()`],
    ["shared w x2 & B", "(() => { const w = W(r); return w.intersection(B).union(B.difference(w)); })()"],
    ["eighth & shared, 40 times", `(() => { const w = W(c), E = logs(1).records(0, 250000);
        for (let i = 0; i < 40; i++) E.intersection(w).count(); return E.intersection(w); })()`],
    ["deep (W&W) - K x200", loop("W(c).intersection(W(s))", 200, "a.difference(K)")],
    ["deep and-where x30 & F", loop("F", 30, 'a.intersection(W(text(re("of"))))')],
    ["W | K x200", loop("W(r)", 200, "a.union(K)")],
    ["31 filters in a union", loop("W(r)", 30, 'a.union(W(text(re("line " + i + "9999 "))))')],
    ["self-union x20", loop("W(s)", 20, "a.union(a.where(e))")],
    ["union and intersection by turns x5", loop("W(c)", 5, "a.union(F.slice(i, 1)).intersection(B)")],
    ["union and intersection by turns x60", loop("W(c)", 60, "a.union(F.slice(i, 1)).intersection(B)")],
    ["K & MANY .where(r)", "K.intersection(M).where(r)"],
    ["20 counts of MANY & K .where", `(() => { for (let i = 0; i < 20; i++) M.intersection(K).where(r).count();
        return K.intersection(M); })()`],
    ["two sets of many runs", "M.intersection(L.difference(F).snapshot()).where(r)"],
    ["LIST F & W(c)", "return F.intersection(W(c));"],
    ["SLICE (W(c)-W(s)) 10", "return W(c).difference(W(s)).slice(0, 10);"],
    ["FIRST B.first(s,5)", "return B.difference(W(r)).first(s, 5);"],
    ["LAST RB-W(r) last(c,5)", "return RB.difference(W(r)).last(c, 5);"],
    ["SLICE MANY.where(c) 10", "return M.where(c).slice(0, 10);"]);

// A build running as an MCP server over the log, with the sets kept
async function start(binary) {
    const child = spawn(binary, ["--mcp", "--headless"], { stdio: ["pipe", "pipe", "pipe"] });
    const waiting = new Map();
    // A build that ends or never starts answers nothing: say which, instead of waiting for it
    let errors = "", gone;
    const lost = (why) => {
        gone = new Error(`${binary} ${why}${errors && `:\n${errors}`}`);
        for (const { fail } of waiting.values())
            fail(gone);
        waiting.clear();
    };
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (chunk) => { errors = (errors + chunk).slice(-2000); });
    child.on("error", (e) => lost(`didn't start: ${e.message}`));
    child.on("close", (code, signal) => lost(`ended with ${signal ?? `code ${code}`}`));
    child.stdin.on("error", () => {}); // told by "close"
    let buffer = "", id = 0;
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
        buffer += chunk;
        for (let end; (end = buffer.indexOf("\n")) >= 0; buffer = buffer.slice(end + 1)) {
            const message = JSON.parse(buffer.slice(0, end));
            waiting.get(message.id)?.done(message);
            waiting.delete(message.id);
        }
    });
    const ask = (method, params) => new Promise((done, fail) => {
        if (gone)
            return fail(gone);
        waiting.set(++id, { done, fail });
        child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    });
    const call = async (name, argumentsOf) => (await ask("tools/call", { name, arguments: argumentsOf })).result;
    await ask("initialize", { protocolVersion: "2025-06-18", capabilities: {},
        clientInfo: { name: "bench-sets", version: "1" } });
    const listed = (await ask("tools/list", {})).result.tools;
    const scope = scopeOf(listed);
    if (scope)
        await call(scope.create, { name: "bench", goal: "the times of programs that join sets" });
    // A build of open_log opens the log by the tool, logs(1) of the programs its own; a later one by a program, the
    // log a field of its scope that logs(1) gives
    const byTool = listed.some((tool) => tool.name === "open_log");
    if (!byTool && !scope)
        throw new Error("a build without open_log keeps its logs in fields: it needs an investigation or a task");
    const prefix = byTool ? "" : `const logs = () => ${scope.object}.log;\n`;
    const run = async (script, more = {}) => {
        const result = await call("run_script", { script: prefix + script, ...(scope ? { [scope.argument]: "bench" } : {}),
            ...more });
        return (result.isError ? "ERROR " : "") + result.content[0].text.split("\n")[0].slice(0, 60);
    };
    if (byTool)
        await call("open_log", { path: log });
    else if ((await run(`${scope.object}.log = openLog(${JSON.stringify(log)}); return 1;`)).startsWith("ERROR"))
        throw new Error("openLog: " + log);
    await run(`const L = logs(1); L.waitLoaded(); return L.count();`);
    for (const [name, body] of Object.entries(kept)) {
        // The value returned kept: in a field of its scope, or by name
        const script = body.replace(/K\("(\w+)"\)/g, (_, of) => keptAs(scope, of));
        const answer = scope ? await run(script.replace(/return (?![\s\S]*return )/, `return ${scope.object}.${name} = `))
            : await run(script, { name });
        if (answer.startsWith("ERROR"))
            throw new Error(name + ": " + answer);
    }
    return { run, scope, stop: () => child.stdin.end() };
}

const median = (times) => times.sort((a, b) => a - b)[times.length >> 1];
const builds = await Promise.all(args.map(start));
const rows = [];
for (const [name, program] of programs) {
    if (!only.test(name))
        continue;
    // Read only where used: reading a set of many runs takes milliseconds, which would hide the rest
    const scriptOf = (scope) => headOf(scope) + (/\bM\b/.test(program) ? `const M = ${keptAs(scope, "many")}; ` : "")
        + (program.startsWith("return") ? program : `return (${program}).count();`);
    const times = [[], []], answers = [];
    for (let i = 0; i < reps; i++)
        for (const k of i % 2 ? [1, 0] : [0, 1]) {
            const from = performance.now();
            answers[k] = await builds[k].run(scriptOf(builds[k].scope));
            times[k].push(performance.now() - from);
        }
    const [before, after] = times.map(median);
    rows.push({ name, before, after, ratio: after / before,
        differs: answers[0] === answers[1] ? "" : `  ANSWERS DIFFER: ${answers.join(" | ")}` });
}
for (const row of rows.sort((a, b) => b.ratio - a.ratio))
    console.log(`${row.name.padEnd(38)} ${row.before.toFixed(1).padStart(8)} ${row.after.toFixed(1).padStart(8)}  `
        + `x${row.ratio.toFixed(2)}${row.differs}`);
const count = (test) => rows.filter(test).length;
console.log(`${rows.length} programs: ${count((r) => r.ratio > 1.1)} slower by more than 10 %, `
    + `${count((r) => r.ratio <= 0.5)} at least twice faster, ${count((r) => r.differs)} with other answers`);
builds.forEach((build) => build.stop());
