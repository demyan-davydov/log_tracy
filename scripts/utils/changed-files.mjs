// The files a branch changed: what `node scripts/test.mjs --changed` and review-lenses.mjs choose by.
// Tests: tests/js/changed-files.test.mjs.
import { spawnSync } from "node:child_process";

/// The files changed since the current branch left `base`: by its commits, not committed yet and new ones; on `base`
/// itself the last two only. Sorted paths from `cwd`, the root of the repository, with "/". A moved file is there under
/// both names: it changes the package it left too. Throws when git can't tell.
export function changedFiles(base, cwd = process.cwd()) {
    const git = (...args) => {
        const { status, stdout, stderr, error } = spawnSync("git", ["-c", "core.quotePath=false", ...args],
            { cwd, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
        if (status !== 0) throw new Error(`git ${args.join(" ")}: ${error?.message ?? stderr.trim()}`);
        return stdout.split(/\r?\n/).filter((line) => line !== "");
    };
    const [left] = git("merge-base", "HEAD", base);
    const files = [...git("diff", "--name-only", "--no-renames", left), ...git("ls-files", "--others", "--exclude-standard")];
    return [...new Set(files)].sort();
}
