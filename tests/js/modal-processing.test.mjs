// What goes on while a modal dialog of the window is open, see resources/modal-processing.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";

const calls = [];
globalThis.Window = { this: { xcall: (...args) => { calls.push(args); } } };
const { processingWhile, processingPeriod } = await import("../../resources/modal-processing.js");

// Timers the test fires by hand: the one set now, none once it is cleared
function handTimers() {
    const timers = { running: null };
    timers.setInterval = (run, period) => { timers.running = { run, period }; return 7; };
    timers.clearInterval = id => { assert.equal(id, 7); timers.running = null; };
    return timers;
}

test("the documents are processed now and then while the dialog is open, not after", () => {
    calls.length = 0;
    const timers = handTimers();
    const closedWith = processingWhile(() => {
        assert.equal(timers.running?.period, processingPeriod);
        timers.running.run();
        timers.running.run();
        return "result";
    }, timers);
    assert.equal(closedWith, "result");
    assert.deepEqual(calls, [["processDocuments"], ["processDocuments"]]);
    assert.equal(timers.running, null, "stopped with the dialog");
});

test("a dialog that throws stops it too", () => {
    const timers = handTimers();
    assert.throws(() => processingWhile(() => { throw new Error("no such page"); }, timers), /no such page/);
    assert.equal(timers.running, null);
});
