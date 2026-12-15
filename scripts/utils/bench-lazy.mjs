// Runs the cases of scripts/utils/bench_lazy.d (the baseline of the lazy engine, docs/stories/lazy-engine.md,
// stage 0): builds it, runs each case in a process of its own, and prints a table of the numbers (also
// in build/bench-lazy.json). Cold runs (--cold) let the system forget the file before each repeat
// (purge): they ask for sudo once, here, and keep it alive while they run.
// The pure part, tested by tests/js/bench-lazy.test.mjs: the series, what a run prints, the table.

/// What `--help` prints.
export const usage = `Measures the chains, the call per record, the scan queue and the neighbours in time of the engine (scripts/utils/bench_lazy.d).

  node scripts/utils/bench-lazy.mjs [options]

  --series S     chains, calls, queue, neighbours (comma separated; the first three by default)
  --reps N       repeats of a case inside its process (5; cold: 3)
  --threads N    threads of the pool (5, as AgentScans by default: half the cores)
  --cold         every repeat on a file purged from the system cache (needs sudo; asks once)
  --only TEXT    only the cases whose name has the text
  --all          with --cold: every case, not those that read the log (coldCase)
  --list         the cases, no run
  --no-build     use build/tools/bench_lazy as it is
  --out FILE     the numbers as JSON (build/bench-lazy.json)
  --log1 F --log2 F --text F  the logs (build/bench/lazy-1.dlt, lazy-2.dlt, lazy-text.log)
  -h, --help     this text
`;

/// The options of the command line.
export function parseArgs(argv) {
    const options = { series: ["chains", "calls", "queue"], reps: null, threads: 5, cold: false, only: "", list: false, all: false,
        build: true, out: "build/bench-lazy.json", log1: "build/bench/lazy-1.dlt", log2: "build/bench/lazy-2.dlt",
        text: "build/bench/lazy-text.log", help: false };
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i];
        const value = () => {
            if (i + 1 >= argv.length) throw new Error(`${arg} needs a value`);
            return argv[++i];
        };
        if (arg === "--series") options.series = value().split(",");
        else if (arg === "--reps") options.reps = Number(value());
        else if (arg === "--threads") options.threads = Number(value());
        else if (arg === "--cold") options.cold = true;
        else if (arg === "--only") options.only = value();
        else if (arg === "--list") options.list = true;
        else if (arg === "--all") options.all = true;
        else if (arg === "--no-build") options.build = false;
        else if (arg === "--out") options.out = value();
        else if (arg === "--log1") options.log1 = value();
        else if (arg === "--log2") options.log2 = value();
        else if (arg === "--text") options.text = value();
        else if (arg === "-h" || arg === "--help") options.help = true;
        else throw new Error(`unknown option ${arg}`);
    }
    if (options.reps === null) options.reps = options.cold ? 3 : 5;
    return options;
}

/// The cases of the series `series`: { series, log: "dlt" | "text", name } (the name is a case of bench_lazy.d).
/// A predicate is rare (0.01 % of the records), mid (1 %), freq (28 %), regex (59 %), late and none (the fifth
/// hit far away, none: no hit); of a level (DLT only) rare-level 4 %, mid-level 15 %, freq-level 60 %.
export function cases(series) {
    const list = [];
    const add = (s, log, name) => list.push({ series: s, log, name });
    if (series.includes("chains")) {
        for (const p of ["rare", "mid", "freq", "regex"]) {
            for (const kind of ["count-numbers", "count-only", "slice5", "first5", "tree-count", "tree-scan-count", "tree-slice5", "tree-first5"]) add("chains", "dlt", `chain:${kind}:${p}`);
        }
        for (const p of ["rare-level", "mid-level", "freq-level"]) {
            for (const kind of ["count-numbers", "count-only"]) add("chains", "dlt", `chain:${kind}:${p}`);
        }
        for (const p of ["late", "none"]) for (const kind of ["first5", "tree-first5"]) add("chains", "dlt", `chain:${kind}:${p}`);
        for (const [a, b] of [["rare", "freq"], ["mid", "freq"], ["rare", "mid"]]) {
            add("chains", "dlt", `chain:and:${a}:${b}`);
            add("chains", "dlt", `chain:where2:${a}:${b}`);
            add("chains", "dlt", `chain:where2:${b}:${a}`);
            add("chains", "dlt", `chain:tree-where2:${a}:${b}`);
        }
        for (const p of ["rare", "mid", "freq"]) add("chains", "dlt", `chain:branch:${p}:rare:mid`);
        for (const p of ["rare", "mid", "freq"]) {
            for (const kind of ["count-numbers", "count-only", "first5"]) add("chains", "text", `chain:${kind}:${p}`);
        }
        // blocks covering ~2 % (rare to id43) and ~32 % (mid to failed) of the log
        for (const blocks of ["rare:id43:none", "mid:failed:none"]) {
            add("chains", "dlt", `within:blocks:x:${blocks}`);
            for (const p of ["mid", "freq"]) {
                add("chains", "dlt", `within:post:${p}:${blocks}`);
                add("chains", "dlt", `within:pre:${p}:${blocks}`);
                add("chains", "dlt", `within:tree-post:${p}:${blocks}`);
                add("chains", "dlt", `within:tree-pre:${p}:${blocks}`);
            }
        }
    }
    if (series.includes("calls")) {
        const stacks = [["freq"], ["freq", "mid"], ["freq", "mid", "rare"], ["rare", "mid", "freq"], ["regex"]];
        // the cheapest predicates, each narrowing the one before it (levels at most debug 95 %, info 80 %, warn 15 %)
        const levels = [["le-debug"], ["le-debug", "le-info"], ["le-debug", "le-info", "warn+"]];
        for (const log of ["dlt", "text"]) {
            add("calls", log, "call:decode:freq");
            for (const stack of log === "dlt" ? [...stacks, ...levels] : stacks) {
                for (const mode of ["and", "wrap", "stages", "cursor", "batch", "buffered64", "buffered256"]) add("calls", log, `call:${mode}:${stack.join(",")}`);
            }
        }
    }
    if (series.includes("calls")) {
        // N records spread over the log, those of a frequent predicate: by the positions of the base (as a scan does now)
        // and by blocks of record numbers (the plan of stage 2)
        for (const n of [100, 10000, 1000000]) for (const kind of ["base", "axis", "buf64", "buf256", "adapt64", "adapt256"]) add("calls", "dlt", `sparse:${kind}:${n}:freq`);
    }
    if (series.includes("queue")) list.push(...queueCases());
    if (series.includes("neighbours")) {
        // notFollowedBy(x, y, dt): few records of x to many of y (y narrowed to the windows of x) and the reverse
        // (y read whole); x spread over the log (eN: every N-th record) around the threshold of the narrowing
        // (recordsAWindow of log_algebra/time_operations), each record of x a window of its own at 1 ms
        for (const summary of ["summary", "none"]) for (const [x, y] of [[10, 0], [10000, 0], ["e16", 0], ["e33", 0], ["e45", 0],
            ["e64", 0], ["e100", 0], ["e1000", 0], [0, 0], [0, 1000]]) for (const dt of [1_000_000, 1_000_000_000]) add("neighbours", "dlt", `neighbours:${x}:${y}:${dt}:${summary}`);
    }
    return list;
}

/// The cases of the scan queue (queueCase of bench_lazy.d); the predicate is the frequent one (28 %: a scan of
/// the log costs ~0.37 s on 5 threads). The scans of two logs: turns, split, shared; portions of a scan of one log
/// (0: whole); a short scan 40, 130 and 230 ms after a long one began, the long one in turns whole, in portions or free.
export function queueCases() {
    const list = [];
    const add = (name) => list.push({ series: "queue", log: "dlt", name });
    for (const kind of ["turns", "split", "shared"]) add(`queue:${kind}:freq`);
    for (const ms of [0, 10, 25, 50, 100, 200]) add(`queue:portions:${ms}:freq`);
    for (const offset of [40, 130, 230]) {
        add(`queue:latency:all:0:${offset}:freq`);
        add(`queue:latency:free:0:${offset}:freq`);
        for (const ms of [25, 50, 100, 200]) add(`queue:latency:portion:${ms}:${offset}:freq`);
    }
    for (const offset of [40, 130, 230]) for (const ms of [0, 25]) add(`queue:real:${ms}:${offset}:freq`);
    return list;
}

/// The cases a cold run keeps (a cold run costs a purge and a read of the file from the disk a repeat): those that
/// read the log and do not only weigh the CPU (the calls: no), a few of the chains, the queue with one arrival.
export function coldCase(c) {
    if (c.series === "calls") return false;
    if (c.series === "queue") return !/^queue:(latency|real):.*:(40|230):/.test(c.name) && !/^queue:portions:(10|100):/.test(c.name);
    return /^chain:(count-only:(rare|freq)|slice5:freq|first5:(freq|late|none)|where2:(rare:freq|freq:rare)|and:rare:freq)$/.test(c.name)
        || /^within:(post|pre):mid:rare:id43:none$/.test(c.name);
}

/// The temperatures a case is run in: hot files, or with --cold the cold ones (queue cases: cold both, and mixed:
/// the first log hot, the second cold).
export function temperatures(c, cold) {
    if (!cold) return ["hot"];
    return c.series === "queue" ? ["cold", "mixed"] : ["cold"];
}

/// The `result:`, `metric:` and `answer:` lines of a run of bench_lazy: { name, threads, ms: [..], cpu: [..], read, peak,
/// loaded, metrics: { name: [..] }, answer, mismatch }, or null if there is no result line.
export function parseOutput(text) {
    let result = null;
    let answer = null;
    let mismatch = false;
    const metrics = {};
    for (const line of text.split("\n")) {
        const match = /^result: (\S+) (.*)$/.exec(line);
        if (match) {
            result = { name: match[1] };
            for (const pair of match[2].split(" ")) {
                const [key, value] = pair.split("=");
                if (key === "ms" || key === "cpu") result[key] = value.split(",").map(Number);
                else result[key] = Number(value);
            }
        } else if (line.startsWith("metric: ")) {
            const [, name, values] = line.split(" ");
            metrics[name] = values.split(",").map(Number);
        } else if (line.startsWith("answer: ")) answer = line.slice("answer: ".length);
        else if (line.startsWith("answer MISMATCH")) mismatch = true;
    }
    if (result === null) return null;
    return { ...result, metrics, answer, mismatch };
}

/// The median of numbers (the lower of two in the middle).
export function median(values) {
    const sorted = [...values].sort((a, b) => a - b);
    return sorted[Math.floor((sorted.length - 1) / 2)];
}

/// A table of the results, as text.
export function table(results) {
    const header = ["case", "temp", "median ms", "min", "max", "cpu ms", "read M", "peak MB", "answer"];
    const lines = results.map((r) => [r.name, r.temp ?? "hot", median(r.ms).toFixed(0), Math.min(...r.ms).toFixed(0),
        Math.max(...r.ms).toFixed(0), median(r.cpu).toFixed(0), (r.read / 1e6).toFixed(2), String(r.peak),
        (r.mismatch ? "MISMATCH " : "") + (r.answer ?? "")]);
    const widths = header.map((cell, i) => Math.max(cell.length, ...lines.map((line) => line[i].length)));
    const format = (cells) => cells.map((cell, i) => (i === 0 || i === 1 || i === 8) ? cell.padEnd(widths[i])
        : cell.padStart(widths[i])).join("  ").trimEnd();
    return [format(header), ...lines.map(format)].join("\n") + "\n";
}

async function main() {
    const { spawnSync, spawn } = await import("node:child_process");
    const { mkdirSync, writeFileSync } = await import("node:fs");
    const { dirname, resolve } = await import("node:path");
    const { fileURLToPath } = await import("node:url");
    process.chdir(resolve(dirname(fileURLToPath(import.meta.url)), "../.."));
    const options = parseArgs(process.argv.slice(2));
    if (options.help) {
        process.stdout.write(usage);
        return;
    }
    const chosen = cases(options.series).filter((c) => c.name.includes(options.only) && (!options.cold || options.all || coldCase(c)));
    if (options.list) {
        for (const c of chosen) console.log(`${c.series}  ${c.log}  ${c.name}`);
        return;
    }
    const program = "build/tools/bench_lazy";
    if (options.build) {
        const { dubCompilerFlags } = await import("../build.mjs");
        const args = ["-O3", "-release", "-enable-inlining", "-i", ...dubCompilerFlags(), "scripts/utils/bench_lazy.d",
            `-of=${program}`, "-od=build/tools/obj/bench_lazy", "-oq"];
        console.log("Building scripts/utils/bench_lazy.d");
        if (spawnSync("ldc2", args, { stdio: "inherit" }).status !== 0) throw new Error("the build failed");
    }
    let keepAlive = null;
    if (options.cold) {
        if (spawnSync("sudo", ["-v"], { stdio: "inherit" }).status !== 0) throw new Error("no sudo: the cold runs purge the cache");
        keepAlive = setInterval(() => spawn("sudo", ["-n", "-v"], { stdio: "ignore" }), 60_000);
    }
    const logs = { dlt: options.log1, text: options.text };
    const results = [];
    const load = spawnSync("uptime", { encoding: "utf8" }).stdout.trim();
    console.log(`${new Date().toISOString()}  ${load}`);
    for (const c of chosen.flatMap((c) => temperatures(c, options.cold).map((temp) => ({ ...c, temp })))) {
        const args = [logs[c.log], c.name, "--threads", String(options.threads), "--reps", String(options.reps),
            "--log2", options.log2, "--temp", c.temp];
        const started = Date.now();
        const run = spawnSync(program, args, { encoding: "utf8" });
        const parsed = run.status === 0 ? parseOutput(run.stdout) : null;
        if (parsed === null) {
            console.log(`FAILED ${c.name}: ${run.stdout}${run.stderr}`);
            continue;
        }
        results.push({ ...parsed, log: c.log, series: c.series, temp: c.temp });
        console.log(`  ${c.temp} ${c.log} ${c.name}: ${median(parsed.ms).toFixed(0)} ms (${((Date.now() - started) / 1000).toFixed(1)} s)`);
    }
    if (keepAlive !== null) clearInterval(keepAlive);
    console.log("\n" + table(results));
    mkdirSync(dirname(options.out), { recursive: true });
    const out = options.cold ? options.out.replace(/\.json$/, "-cold.json") : options.out;
    writeFileSync(out, JSON.stringify({ at: new Date().toISOString(), load, options, results }, null, 1));
    console.log(`The numbers: ${out}`);
}

import { realpathSync } from "node:fs";
import { fileURLToPath as pathOf } from "node:url";
if (process.argv[1] && pathOf(import.meta.url) === realpathSync(process.argv[1])) {
    main().catch((e) => {
        console.error(e.message);
        process.exit(1);
    });
}
