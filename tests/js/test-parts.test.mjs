// The D unittests run in several processes (scripts/utils/test-parts.mjs).
// Run: node --test "tests/js/*.test.mjs"
import { test } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { defaultJobs, partsProblems, partsTotals, runParts } from "../../scripts/utils/test-parts.mjs";

const told = (part, parts, given, total, ran = given, failed = 0) =>
    ({ status: failed ? 1 : 0, signal: null, output: `Part ${part}/${parts}: ${given} of ${total} tests\n\n${ran} test(s) run, ${failed} failed.\n` });

test("half the cores, four processes at the most, one at least", () => {
    assert.deepEqual([1, 2, 3, 4, 8, 10, 64].map(defaultJobs), [1, 1, 1, 2, 4, 4, 4]);
});

test("parts that ran every test have no problems", () => {
    assert.deepEqual(partsProblems([told(1, 2, 3, 5), told(2, 2, 2, 5)]), []);
    const empty = { status: 0, signal: null, output: "Part 2/2: 0 of 1 tests\n" };
    assert.deepEqual(partsProblems([told(1, 2, 1, 1), empty]), [], "a part of no tests has no summary");
});

test("a part that died, failed or didn't run what it was given is told, whatever its exit code", () => {
    assert.match(partsProblems([told(1, 2, 3, 5), told(2, 2, 2, 5, 2, 1)])[0], /part 2 of 2.*1 .*failed/i);
    const killed = { status: null, signal: "SIGSEGV", output: "Part 2/2: 2 of 5 tests\n" };
    assert.match(partsProblems([told(1, 2, 3, 5), killed])[0], /part 2 of 2.*SIGSEGV/i);
    const gone = { status: 0, signal: null, output: "Part 2/2: 2 of 5 tests\n" };
    assert.match(partsProblems([told(1, 2, 3, 5), gone])[0], /part 2 of 2.*summary/i);
    assert.match(partsProblems([told(1, 2, 3, 5, 2), told(2, 2, 2, 5)])[0], /part 1 of 2.*2 of 3/i);
    assert.match(partsProblems([told(1, 2, 3, 6), told(2, 2, 2, 6)])[0], /5 of 6/, "tests no part was given");
    assert.match(partsProblems([{ status: 0, signal: null, output: "" }])[0], /part 1 of 1/i);
});

test("the totals of the parts", () => {
    assert.deepEqual(partsTotals([told(1, 2, 3, 5), told(2, 2, 2, 5, 2, 1)]), { ran: 5, failed: 1 });
    assert.deepEqual(partsTotals([{ status: null, signal: "SIGSEGV", output: "" }]), { ran: 0, failed: 0 });
});

test("the parts run side by side, each with a folder of its own for temporary files, told in their order", async () => {
    const dir = mkdtempSync(join(tmpdir(), "test-parts-"));
    try {
        const script = join(dir, "runner.mjs");
        // the first part ends last
        writeFileSync(script, `const part = Number(/--part=(\\d+)/.exec(process.argv[2])[1]);
            await new Promise((r) => setTimeout(r, part === 1 ? 300 : 0));
            console.log(JSON.stringify({ args: process.argv.slice(2), tmp: [process.env.TMPDIR, process.env.TMP, process.env.TEMP] }));`);
        let seen = "";
        const results = await runParts(process.execPath, 3, ["--root=source"], (text) => seen += text, [script]);
        const said = results.map(({ output }) => JSON.parse(output));
        assert.deepEqual(said.map(({ args }) => args), [1, 2, 3].map((part) => [`--part=${part}/3`, "--root=source"]));
        assert.equal(new Set(said.map(({ tmp }) => tmp[0])).size, 3);
        for (const { tmp } of said) {
            assert.ok(tmp.every((path) => path === tmp[0]));
            assert.ok(!existsSync(tmp[0]), "removed after the part");
        }
        assert.equal(seen, results.map(({ output }, i) => `> ${process.execPath} ${script} --part=${i + 1}/3 --root=source\n${output}`).join(""));
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});

test("what a part says is told as it comes, once the parts before it have ended: a test that hangs is seen", async () => {
    const dir = mkdtempSync(join(tmpdir(), "test-parts-"));
    try {
        const script = join(dir, "runner.mjs");
        const go = join(dir, "go");
        // each part tells its test and hangs in it: the first till it is told, the second till the first one's test was seen
        writeFileSync(script, `import { existsSync } from "node:fs";
            const part = /--part=(\\d+)/.exec(process.argv[2])[1];
            console.log("test of " + part);
            const end = Date.now() + 10000; // not told: the test fails, it doesn't hang
            while (!existsSync(${JSON.stringify(go)} + part) && Date.now() < end) await new Promise((r) => setTimeout(r, 5));
            console.log("end of " + part);`);
        let seen = "";
        const order = [];
        await runParts(process.execPath, 2, [], (text) => {
            seen += text;
            for (const part of [1, 2])
                if (seen.includes(`test of ${part}`) && !order.includes(part)) {
                    order.push(part);
                    assert.ok(!seen.includes(`end of ${part}`), "told while it runs");
                    writeFileSync(go + part, "");
                }
        }, [script]);
        assert.deepEqual(order, [1, 2]);
        assert.match(seen, /test of 1\nend of 1\n[^]*test of 2\nend of 2\n$/);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});

test("a folder that can't be removed is told, the part keeps its result", { skip: process.platform === "win32" }, async () => {
    const script = `const fs = require("fs"), kept = process.env.TMPDIR + "/kept";
        fs.mkdirSync(kept); fs.writeFileSync(kept + "/a", ""); fs.chmodSync(kept, 0o555); console.log(process.env.TMPDIR);`;
    const [{ status, output }] = await runParts(process.execPath, 1, [], () => {}, ["-e", script, "--"]);
    const folder = output.split("\n")[0];
    try {
        assert.equal(status, 0);
        assert.ok(output.split("\n")[1].startsWith(`Can't remove ${folder}: `), output);
    } finally {
        chmodSync(join(folder, "kept"), 0o755);
        rmSync(folder, { recursive: true });
    }
});

test("a runner that can't be started is an error, not a part that passed", async () => {
    await assert.rejects(runParts(join(tmpdir(), "no-such-runner"), 2, [], () => {}), /ENOENT/);
});
