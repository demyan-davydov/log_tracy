import assert from "node:assert/strict";
import { test } from "node:test";
import { cases, coldCase, median, parseArgs, parseOutput, table, temperatures, usage } from "../../scripts/utils/bench-lazy.mjs";

test("parseArgs: the defaults, and the repeats of a cold run", () => {
    const hot = parseArgs([]);
    const cold = parseArgs(["--cold"]).reps;
    assert.ok(cold > 0 && cold < hot.reps, "a cold repeat costs more: fewer of them");
    assert.ok(usage.includes(`(${hot.reps}; cold: ${cold})`), "told by the usage");
    assert.equal(hot.cold, false);
    assert.deepEqual(hot.series, ["chains", "calls", "queue"]);
    assert.equal(parseArgs(["--cold", "--reps", "1"]).reps, 1);
    assert.deepEqual(parseArgs(["--series", "calls"]).series, ["calls"]);
    assert.throws(() => parseArgs(["--nope"]), /unknown option/);
    assert.throws(() => parseArgs(["--reps"]), /needs a value/);
});

test("cases: only the series asked for, every name of the form kind:...", () => {
    const calls = cases(["calls"]);
    assert.ok(calls.length > 0 && calls.every((c) => c.series === "calls" && (c.name.startsWith("call:") || c.name.startsWith("sparse:"))));
    assert.ok(calls.some((c) => c.log === "text") && calls.some((c) => c.log === "dlt"));
    const chains = cases(["chains"]);
    assert.ok(chains.every((c) => c.series === "chains"));
    assert.ok(chains.some((c) => c.name === "chain:first5:late"));
    // the levels are of the logs of DLT only
    assert.ok(chains.filter((c) => c.log === "text").every((c) => !c.name.includes("level")));
    assert.equal(new Set(chains.map((c) => `${c.log} ${c.name}`)).size, chains.length, "no case twice");
});

test("cases: the neighbours, by the summary or without it, not in the series by default", () => {
    const neighbours = cases(["neighbours"]);
    assert.ok(neighbours.length > 0 && neighbours.every((c) => c.series === "neighbours" && /^neighbours:e?\d+:\d+:\d+:(summary|none)$/.test(c.name)));
    assert.ok(!cases(parseArgs([]).series).some((c) => c.series === "neighbours"));
});

test("parseOutput: the line of the result and the answer", () => {
    const parsed = parseOutput(
        "result: chain:first5:late threads=5 ms=56.2,56.4,56.1 cpu=282,280,281 read=1376256 peak=1062 loaded=1061\n"
        + "answer: 5 records, last 1360012\n");
    assert.equal(parsed.name, "chain:first5:late");
    assert.deepEqual(parsed.ms, [56.2, 56.4, 56.1]);
    assert.deepEqual(parsed.cpu, [282, 280, 281]);
    assert.equal(parsed.read, 1376256);
    assert.equal(parsed.answer, "5 records, last 1360012");
    assert.equal(parsed.mismatch, false);
    assert.equal(parseOutput("nothing here\n"), null);
    assert.equal(parseOutput("result: x threads=1 ms=1 cpu=1 read=1 peak=1 loaded=1\nanswer MISMATCH: a != b\n").mismatch, true);
});

test("queue cases and temperatures: cold runs of the queue are cold and mixed, the rest cold", () => {
    const queue = cases(["queue"]);
    assert.ok(queue.length > 0 && queue.every((c) => c.series === "queue" && c.name.startsWith("queue:")));
    assert.ok(queue.some((c) => c.name.startsWith("queue:latency:portion:")));
    assert.deepEqual(temperatures(queue[0], false), ["hot"]);
    assert.deepEqual(temperatures(queue[0], true), ["cold", "mixed"]);
    assert.deepEqual(temperatures({ series: "chains" }, true), ["cold"]);
});

test("coldCase: not the calls, the queue with the arrival at 130 ms, a few chains", () => {
    assert.ok(cases(["calls"]).every((c) => !coldCase(c)));
    const queue = cases(["queue"]).filter(coldCase);
    assert.ok(queue.some((c) => c.name === "queue:turns:freq"));
    assert.ok(queue.every((c) => !c.name.includes(":40:") && !c.name.includes(":230:")));
    assert.ok(queue.some((c) => c.name === "queue:real:0:130:freq"), "the real AgentScans, the arrival at 130 ms");
    const chains = cases(["chains"]), kept = chains.filter(coldCase);
    assert.ok(kept.length > 0 && kept.length < chains.length, `some chains, not all: ${kept.length} of ${chains.length}`);
});

test("parseOutput: the metric lines", () => {
    const parsed = parseOutput("result: queue:turns:freq threads=5 ms=900.5 cpu=3000 read=17 peak=2100 loaded=2100\n"
        + "metric: first 400.1\nmetric: second 900.5\nanswer: temp hot\n");
    assert.deepEqual(parsed.metrics, { first: [400.1], second: [900.5] });
});

test("median: the middle, the lower of two", () => {
    assert.equal(median([3, 1, 2]), 2);
    assert.equal(median([4, 1, 3, 2]), 2);
    assert.equal(median([7]), 7);
});

test("table: a line a result, a mismatch told", () => {
    const text = table([{ name: "a", temp: "hot", ms: [10, 12, 11], cpu: [50, 51, 52], read: 2_500_000, peak: 1062, answer: "5 records",
        mismatch: true }]);
    const lines = text.trim().split("\n");
    assert.equal(lines.length, 2);
    assert.match(lines[1], /^a\s+hot\s+11\s+10\s+12\s+51\s+2\.50\s+1062\s+MISMATCH 5 records$/);
});
