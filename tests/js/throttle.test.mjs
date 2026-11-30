// The calls kept to one in a period, see resources/throttle.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { Throttle } from "../../resources/throttle.js";

function fakeTimers() {
    const timers = new Map();
    let next = 1;
    return {
        set(fn, ms) { timers.set(next, { fn, ms }); return next++; },
        clear(id) { timers.delete(id); },
        pending() { return [...timers.values()]; },
        fire() { const all = [...timers.values()]; timers.clear(); for (const t of all) t.fn(); },
    };
}

test("Throttle: the first call runs at once", () => {
    const timers = fakeTimers();
    let runs = 0;
    const throttle = new Throttle(() => runs++, 250, timers);
    throttle.call();
    assert.equal(runs, 1);
    assert.equal(timers.pending().length, 1, "the period it starts");
    assert.equal(timers.pending()[0].ms, 250);
});

test("Throttle: the calls of a period run once at its end, the last one never lost", () => {
    const timers = fakeTimers();
    let runs = 0;
    const throttle = new Throttle(() => runs++, 250, timers);
    throttle.call();
    throttle.call();
    throttle.call();
    assert.equal(runs, 1, "not in the period");
    timers.fire();
    assert.equal(runs, 2, "once at its end");
    assert.equal(timers.pending().length, 1, "which starts another period");
    timers.fire();
    assert.equal(runs, 2, "a period with no call runs nothing");
    assert.equal(timers.pending().length, 0, "and starts none");
    throttle.call();
    assert.equal(runs, 3, "the next call runs at once again");
});

test("Throttle: cancel drops a call waiting, and the next one runs at once", () => {
    const timers = fakeTimers();
    let runs = 0;
    const throttle = new Throttle(() => runs++, 250, timers);
    throttle.call();
    throttle.call();
    throttle.cancel();
    assert.equal(timers.pending().length, 0);
    assert.equal(runs, 1);
    throttle.call();
    assert.equal(runs, 2);
});
