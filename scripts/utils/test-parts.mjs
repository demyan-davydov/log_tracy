// Runs the common runner of the D unittests in several processes side by side, a part of the tests each
// (tests/d/test_parts.d, `--part=2/4`), and checks that together they ran every test.
// Tests: tests/js/test-parts.test.mjs.
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

/// How many processes the tests run in on a machine of `cores`: half of them, the tests have threads of their own and
/// wait for them; four at the most, more make the slowest part no shorter.
export function defaultJobs(cores) {
    return Math.min(4, Math.max(1, Math.floor(cores / 2)));
}

/// Runs `program` in `parts` processes at once, `args` given to each after its `--part` (`lead` goes before it: the
/// script, when `program` is node, as in the tests). Each has its own folder for temporary files, removed after it:
/// tests of two parts may give a file one name. `say(text)` is given what they print, part after part: that of the first
/// one still running as it comes, so a test that hangs is seen. Resolves to the results, `{ status, signal, output }`,
/// `output` both streams in the order they came; rejects when `program` can't be started.
export async function runParts(program, parts, args, say, lead = []) {
    const turns = inTurns(parts, say);
    const running = Array.from({ length: parts }, (_, i) =>
        runPart(program, [...lead, `--part=${i + 1}/${parts}`, ...args], (text) => turns.say(i, text)).finally(() => turns.end(i)));
    // a part that can't be started is told once the others are through: none is left running
    const ended = await Promise.allSettled(running);
    const failed = ended.find(({ status }) => status === "rejected");
    if (failed) throw failed.reason;
    return ended.map(({ value }) => value);
}

// One `say` for `count` that speak at once: what the first of them says goes on at once, what a later one says is kept
// till those before it have ended
function inTurns(count, say) {
    const kept = Array(count).fill("");
    const ended = Array(count).fill(false);
    let turn = 0;
    return {
        say(i, text) {
            if (i === turn) say(text);
            else kept[i] += text;
        },
        end(i) {
            ended[i] = true;
            while (ended[turn]) {
                turn++;
                if (kept[turn]) say(kept[turn]);
            }
        },
    };
}

function runPart(program, args, say) {
    const folder = mkdtempSync(join(tmpdir(), "log-tracy-tests-"));
    // a folder that stays (a file held by an antivirus) is no failure of the tests: a line that tells it, or ""
    const remove = () => {
        try {
            rmSync(folder, { recursive: true, force: true, maxRetries: 5 });
            return "";
        } catch (error) {
            return `Can't remove ${folder}: ${error.message}\n`;
        }
    };
    return new Promise((resolve, reject) => {
        let output = "";
        const told = (text) => {
            output += text;
            say(text);
        };
        say(`> ${program} ${args.join(" ")}\n`);
        const child = spawn(program, args, { stdio: ["ignore", "pipe", "pipe"],
            env: { ...process.env, TMPDIR: folder, TMP: folder, TEMP: folder } });
        for (const stream of [child.stdout, child.stderr]) stream.setEncoding("utf8").on("data", told);
        child.on("error", (error) => {
            remove();
            reject(error);
        });
        child.on("close", (status, signal) => {
            const left = remove();
            if (left) told(left);
            resolve({ status, signal, output });
        });
    });
}

// What a part says it was given ("Part 2/4: 1198 of 4790 tests") and what unit-threaded says it ran; null: not said
function countsOf({ output }) {
    const given = /^Part \d+\/\d+: (\d+) of (\d+) tests$/m.exec(output);
    const summary = [...output.matchAll(/(\d+) test\(s\) run, (\d+) failed\./g)].at(-1);
    return {
        given: given && Number(given[1]),
        total: given && Number(given[2]),
        ran: summary ? Number(summary[1]) : null,
        failed: summary ? Number(summary[2]) : null,
    };
}

/// How many tests the parts ran and how many of them failed, as far as they told.
export function partsTotals(results) {
    const counts = results.map(countsOf);
    return { ran: counts.reduce((sum, { ran }) => sum + ran, 0), failed: counts.reduce((sum, { failed }) => sum + failed, 0) };
}

/// What went wrong with the parts, a line each; none when every test ran and passed. A process that died is not taken
/// for a part that passed: each has to have run as many tests as it was given, and together all there are.
export function partsProblems(results) {
    const problems = [];
    results.forEach((result, i) => {
        const part = `Part ${i + 1} of ${results.length}`;
        const { given, ran, failed } = countsOf(result);
        if (failed > 0) problems.push(`${part}: ${failed} test(s) failed`);
        else if (result.signal) problems.push(`${part} was stopped by ${result.signal}`);
        else if (result.status !== 0) problems.push(`${part} exited with code ${result.status}`);
        else if (given === null) problems.push(`${part} didn't tell how many tests it has`);
        else if (given > 0 && ran === null) problems.push(`${part} ended without the summary of its ${given} tests`);
        else if (given > 0 && ran !== given) problems.push(`${part} ran ${ran} of ${given} tests`);
    });
    if (problems.length > 0) return problems;
    const counts = results.map(countsOf);
    const given = counts.reduce((sum, count) => sum + count.given, 0);
    if (given !== counts[0].total) problems.push(`The parts were given ${given} of ${counts[0].total} tests`);
    return problems;
}
