// scripts/utils/failed-log.mjs: the output of a failed run of the tests is kept in a file of its own.
// Run: node --test "tests/js/*.test.mjs"
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { runKeepingLog } from "../../scripts/utils/failed-log.mjs";

// Runs `code` in node, its log kept in a folder of the test's own: what it returned, what it showed and the files left
async function kept(code, options = {}) {
    const dir = mkdtempSync(join(tmpdir(), "failed-log-"));
    const shown = { out: "", err: "" };
    try {
        const result = await runKeepingLog(process.execPath, ["-e", code], {
            dir,
            now: () => new Date(2026, 11, 25, 1, 2, 3),
            stdout: { write: chunk => { shown.out += chunk; } },
            stderr: { write: chunk => { shown.err += chunk; } },
            ...(options.whole !== undefined && { whole: writtenWhole(dir, options.whole) }),
        });
        const files = readdirSync(dir).filter(name => name !== "whole.log");
        return { ...result, shown, files, text: result.kept && readFileSync(result.kept, "utf8") };
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
}

function writtenWhole(dir, text) {
    const file = join(dir, "whole.log");
    writeFileSync(file, text);
    return file;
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

test("with a whole log of its own (--brief), that one is kept, and after it what was shown", async () => {
    // the script's own errors are only shown, no step writes them to the whole log
    const run = await kept("console.error('no such module'); process.exitCode = 1", { whole: "all the steps said\n" });
    assert.equal(run.text, "all the steps said\nno such module\n");
});
