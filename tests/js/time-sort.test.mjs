// The sort of a log by time as the window shows it, see resources/time-sort.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { OrderWatch, orderChanging, orderEndMessage, orderMenuItems, orderPollPeriod, orderStrip, orderStripDelay }
    from "../../resources/time-sort.js";

const state = (fields = {}) => ({ shown: "file", asked: "file", phase: "none", unavailable: "none", ...fields });

test("the menu of a tab: the order shown checked and off; off, saying why, while the log can't be sorted yet", () => {
    assert.deepEqual(orderMenuItems(state()), [
        { order: "byTime", label: "Sort by Time", checked: false, enabled: true, why: "" },
        { order: "file", label: "Show in File Order", checked: true, enabled: false, why: "" },
    ]);
    assert.deepEqual(orderMenuItems(state({ shown: "byTime" })).map(item => [item.checked, item.enabled]),
        [[true, false], [false, true]]);
    assert.deepEqual(orderMenuItems(state({ unavailable: "loading" })).map(item => [item.enabled, item.why]),
        [[false, "Loading..."], [false, "Loading..."]]);
    assert.deepEqual(orderMenuItems(state({ unavailable: "noTimeRead" })).map(item => [item.checked, item.why]),
        [[false, "No record has a time"], [true, "No record has a time"]]);
    assert.deepEqual(orderMenuItems(state({ unavailable: "alreadyByTime" })).map(item => [item.enabled, item.checked, item.why]),
        [[false, true, "The records are already in time order"], [false, true, "The records are already in time order"]],
        "in time order already: the file's order shown is by time too");
    for (const unavailable of ["stream", "noTimeColumn", "lost"])
        assert.deepEqual(orderMenuItems(state({ unavailable })), [], unavailable + ": never, the items hidden");
    assert.deepEqual(orderMenuItems(null), []);
});

test("the menu of a tab while the order changes or waits: both items off, the strip's text saying why", () => {
    assert.deepEqual(orderMenuItems(state({ asked: "byTime", phase: "runs", done: 0.42 })).map(item => [item.enabled, item.why]),
        [[false, "Sorting by time... 42%"], [false, "Sorting by time... 42%"]]);
    assert.deepEqual(orderMenuItems(state({ asked: "byTime", phase: "waitsForPass", waitsFor: "filter" }))
        .map(item => [item.enabled, item.why]), [[false, "Sorting by time: waiting"], [false, "Sorting by time: waiting"]]);
    assert.deepEqual(orderMenuItems(state({ shown: "byTime", asked: "file", phase: "runs" })).map(item => item.why),
        ["Showing in file order...", "Showing in file order..."]);
});

test("the way back to the order of the file that waits says so, not sorting", () => {
    assert.deepEqual(orderStrip(state({ shown: "byTime", asked: "file", phase: "waitsForPass", waitsFor: "filter" })),
        { text: "Showing in file order: waiting", share: null, waiting: true });
});

test("a change under way while its phase isn't none; none for no log", () => {
    assert.equal(orderChanging(state()), false);
    assert.equal(orderChanging(state({ asked: "byTime", phase: "waitsForPass", waitsFor: "filter" })), true);
    assert.equal(orderChanging(state({ asked: "byTime", phase: "runs", done: 0.5 })), true);
    assert.equal(orderChanging(null), false, "the tab closed meanwhile");
});

test("the strip of a change says that it waits, or what it does; its bar only with a share", () => {
    const waits = waitsFor => orderStrip(state({ asked: "byTime", phase: "waitsForPass", waitsFor }));
    for (const waitsFor of ["filter", "search", "otherPass"])
        assert.deepEqual(waits(waitsFor), { text: "Sorting by time: waiting", share: null, waiting: true }, waitsFor);
    assert.deepEqual(orderStrip(state({ asked: "byTime", phase: "runs", done: 0.42 })),
        { text: "Sorting by time... 42%", share: 0.42, waiting: false });
    assert.deepEqual(orderStrip(state({ shown: "byTime", asked: "file", phase: "runs" })),
        { text: "Showing in file order...", share: null, waiting: false });
    assert.equal(orderStrip(state()), null, "no change: no strip");
    assert.equal(orderStrip(null), null, "the tab closed");
});

// Timers the test fires by hand
function handTimers() {
    const timers = { next: 1, pending: new Map() };
    const add = (kind, run, ms) => { const id = timers.next++; timers.pending.set(id, { kind, run, ms }); return id; };
    timers.setTimeout = (run, ms) => add("timeout", run, ms);
    timers.setInterval = (run, ms) => add("interval", run, ms);
    timers.clearTimeout = timers.clearInterval = id => { timers.pending.delete(id); };
    // Fires every timer pending once (a timeout is gone after it)
    timers.fire = () => {
        for (const [id, timer] of [...timers.pending]) {
            if (timer.kind === "timeout") timers.pending.delete(id);
            timer.run();
        }
    };
    return timers;
}

function watchOf(states) {
    const shown = [];
    const timers = handTimers();
    const watch = new OrderWatch({ state: docId => states[docId], show: (docId, strip) => shown.push([docId, strip]), timers });
    return { watch, shown, timers };
}

test("a change that takes long shows its strip after the delay and polls it until it ends", () => {
    const states = { 1: state({ asked: "byTime", phase: "runs", done: 0.1 }) };
    const { watch, shown, timers } = watchOf(states);
    watch.watch(1);
    assert.deepEqual(shown, [], "nothing at once");
    assert.equal([...timers.pending.values()][0].ms, orderStripDelay);
    timers.fire();
    assert.deepEqual(shown, [[1, { text: "Sorting by time... 10%", share: 0.1, waiting: false }]]);
    assert.equal([...timers.pending.values()][0].ms, orderPollPeriod);
    states[1] = state({ asked: "byTime", phase: "runs", done: 0.5 });
    timers.fire();
    assert.deepEqual(shown.at(-1), [1, { text: "Sorting by time... 50%", share: 0.5, waiting: false }]);
    states[1] = state({ shown: "byTime", asked: "byTime" });
    timers.fire();
    assert.deepEqual(shown.at(-1), [1, null], "ended: the strip hidden");
    assert.equal(timers.pending.size, 0, "no more polls");
});

test("a change done before the delay shows no strip; one asked again is watched once; a stop hides it at once", () => {
    const states = { 1: state({ asked: "byTime", phase: "runs" }), 2: state({ asked: "byTime", phase: "runs" }) };
    const { watch, shown, timers } = watchOf(states);
    watch.watch(1);
    states[1] = state({ shown: "byTime", asked: "byTime" });
    timers.fire();
    assert.equal(timers.pending.size, 0);
    assert.ok(shown.every(([, strip]) => strip === null), "never shown");
    watch.watch(2);
    watch.watch(2);
    assert.equal(timers.pending.size, 1, "one watch for a document");
    timers.fire();
    watch.stop(2);
    assert.deepEqual(shown.at(-1), [2, null]);
    assert.equal(timers.pending.size, 0);
    watch.stop(3); // never watched: nothing
});

test("the end of a change cancelled leaves the strip of the one asked right after it", () => {
    const states = { 1: state({ asked: "byTime", phase: "waitsForPass" }) }; // the second one, while the first winds up
    const { watch, shown, timers } = watchOf(states);
    watch.watch(1);
    states[1] = state({ asked: "byTime", phase: "runs", done: 0.1 });
    watch.ended(1); // the first one, cancelled
    timers.fire();
    assert.deepEqual(shown.at(-1), [1, { text: "Sorting by time... 10%", share: 0.1, waiting: false }]);
    states[1] = state({ shown: "byTime", asked: "byTime" });
    watch.ended(1);
    assert.deepEqual(shown.at(-1), [1, null]);
    assert.equal(timers.pending.size, 0);
});

test("a change that could not be done is told why; one shown or cancelled says nothing", () => {
    assert.ok(orderEndMessage("noTimes"));
    assert.equal(orderEndMessage("shown"), null);
    assert.equal(orderEndMessage("cancelled"), null);
    assert.equal(orderEndMessage("inOrder"), "The records are already in time order", "nothing moved: said so");
});
