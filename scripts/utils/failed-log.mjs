// Keeps the output of a failed run of the tests in a file of its own, test-failed-<time>-<pid>.log: no build and
// no later run writes over it (build/brief.log is emptied by the next --brief). Tests: tests/js/failed-log.test.mjs.
import { spawn } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const two = number => String(number).padStart(2, "0");
const stamp = time => `${time.getFullYear()}${two(time.getMonth() + 1)}${two(time.getDate())}-`
    + `${two(time.getHours())}${two(time.getMinutes())}${two(time.getSeconds())}`;

/// Runs a program and shows what it prints as it comes, writing it to a file of `dir` meanwhile. A run that failed
/// keeps the file, one that passed leaves none. A run that shows only a little of its output (--brief) can append all
/// of it to a file of this run alone, whose path the environment variable `wholeVariable` gives it: if it did, that is
/// kept, with what was shown after it. Resolves to `{ status, kept }`, `kept` the path of the file or null.
export function runKeepingLog(program, args, { dir, wholeVariable, env = process.env, now = () => new Date(),
    stdout = process.stdout, stderr = process.stderr }) {
    mkdirSync(dir, { recursive: true });
    const started = now();
    const running = join(dir, `test-run-${process.pid}.log`); // stays if the script itself is killed
    writeFileSync(running, "");
    const whole = join(dir, `test-run-${process.pid}-whole.log`); // made by the run, if it writes it
    rmSync(whole, { force: true });
    return new Promise((resolve, reject) => {
        const child = spawn(program, args, { env: { ...env, [wholeVariable]: whole }, stdio: ["inherit", "pipe", "pipe"] });
        for (const [stream, shown] of [[child.stdout, stdout], [child.stderr, stderr]]) {
            stream.on("data", chunk => {
                appendFileSync(running, chunk);
                shown.write(chunk);
            });
        }
        child.on("error", reject);
        child.on("close", code => {
            const status = code ?? 1; // null: killed by a signal
            if (status === 0) {
                rmSync(running, { force: true });
                rmSync(whole, { force: true });
                resolve({ status, kept: null });
                return;
            }
            const kept = join(dir, `test-failed-${stamp(started)}-${process.pid}.log`);
            if (!existsSync(whole)) renameSync(running, kept);
            else {
                renameSync(whole, kept);
                appendFileSync(kept, readFileSync(running));
                rmSync(running, { force: true });
            }
            resolve({ status, kept });
        });
    });
}
