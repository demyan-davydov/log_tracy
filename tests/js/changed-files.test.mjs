// The files a branch changed (scripts/utils/changed-files.mjs).
// Run: node --test "tests/js/*.test.mjs"
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { changedFiles } from "../../scripts/utils/changed-files.mjs";

test("the files changed since the base: committed, not committed and new, a moved one under both names", () => {
    const dir = mkdtempSync(join(tmpdir(), "changed-files-"));
    const git = (...args) => {
        const { status, stderr } = spawnSync("git", ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", ...args],
            { cwd: dir, encoding: "utf8" });
        assert.equal(status, 0, stderr);
    };
    try {
        git("init", "-q", "-b", "master");
        mkdirSync(join(dir, "a"));
        mkdirSync(join(dir, "b"));
        for (const file of ["a/moved.d", "committed.d", "edited.d", "same.d"]) writeFileSync(join(dir, file), `// ${file}\n`);
        git("add", ".");
        git("commit", "-qm", "base");
        assert.deepEqual(changedFiles("master", dir), []);

        git("switch", "-qc", "feature");
        writeFileSync(join(dir, "committed.d"), "// changed\n");
        renameSync(join(dir, "a/moved.d"), join(dir, "b/moved.d"));
        git("add", ".");
        git("commit", "-qm", "work");
        writeFileSync(join(dir, "edited.d"), "// changed\n");
        writeFileSync(join(dir, "новый.d"), "");
        assert.deepEqual(changedFiles("master", dir), ["a/moved.d", "b/moved.d", "committed.d", "edited.d", "новый.d"]);

        // what the base got after the branch left it isn't the branch's
        git("stash", "-qu");
        git("switch", "-q", "master");
        writeFileSync(join(dir, "same.d"), "// changed on master\n");
        git("commit", "-qam", "later");
        git("switch", "-q", "feature");
        assert.deepEqual(changedFiles("master", dir), ["a/moved.d", "b/moved.d", "committed.d"]);
        assert.throws(() => changedFiles("no-such-base", dir), /no-such-base/);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});
