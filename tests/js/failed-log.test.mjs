// scripts/utils/failed-log.mjs: the output of a failed run of the tests is kept in a file of its own.
// Run: node --test "tests/js/*.test.mjs"
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { runKeepingLog } from "../../scripts/utils/failed-log.mjs";

// Runs `code` in node, its log kept in a folder of the test's own: what it returned, what it showed and the files left
async function kept(code) {
    const dir = mkdtempSync(join(tmpdir(), "failed-log-"));
    const shown = { out: "", err: "" };
    try {
        const result = await runKeepingLog(process.execPath, ["-e", code], {
            dir,
            now: () => new Date(2026, 11, 25, 1, 2, 3),
            stdout: { write: chunk => { shown.out += chunk; } },
            stderr: { write: chunk => { shown.err += chunk; } },
            wholeVariable: "WHOLE_LOG",
        });
        const files = readdirSync(dir);
        return { ...result, shown, files, text: result.kept && readFileSync(result.kept, "utf8") };
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
}

test("a failed run keeps what it printed, both streams, under the time it started; it is shown as it was", async () => {
    const run = await kept("console.log('Test a failed.'); console.error('why'); process.exitCode = 3");
    assert.equal(run.status, 3);
    assert.equal(run.files.length, 1);
    assert.match(run.files[0], /^test-failed-20261225-010203-\d+\.log$/);
    assert.match(run.text, /Test a failed\./);
    assert.match(run.text, /why/);
    assert.equal(run.shown.out, "Test a failed.\n");
    assert.equal(run.shown.err, "why\n");
});

test("a run that passed leaves no file", async () => {
    const run = await kept("console.log('ok')");
    assert.equal(run.status, 0);
    assert.equal(run.kept, null);
    assert.deepEqual(run.files, []);
});

test("a run killed by a signal is a failed one", { skip: process.platform === "win32" }, async () => {
    const run = await kept("console.log('so far'); process.kill(process.pid, 'SIGKILL')");
    assert.notEqual(run.status, 0);
    assert.equal(run.files.length, 1);
});

// The run writes its whole log, as the steps of --brief do
const writesWhole = "require('fs').appendFileSync(process.env.WHOLE_LOG, 'all the steps said\\n');";

test("a run that wrote its whole log (--brief) keeps that one, and after it what was shown", async () => {
    // the script's own errors are only shown, no step writes them to the whole log
    const run = await kept(`${writesWhole} console.error('no such module'); process.exitCode = 1`);
    assert.equal(run.text, "all the steps said\nno such module\n");
    assert.equal(run.files.length, 1);
});

test("a run that failed before it wrote a whole log (a mistyped option) keeps what was shown", async () => {
    const run = await kept("console.error('unknown option'); process.exitCode = 1");
    assert.equal(run.text, "unknown option\n");
    assert.equal(run.files.length, 1);
});

test("a run that passed leaves no whole log either", async () => {
    const run = await kept(writesWhole);
    assert.equal(run.status, 0);
    assert.deepEqual(run.files, []);
});
