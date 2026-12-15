// The sort of a log by time as the window shows it, see resources/time-sort.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { orderChanging, orderEndMessage, orderMenuItems, orderWaitShare, orderWaitText, orderWaitTitle }
    from "../../resources/time-sort.js";

const state = (fields = {}) => ({ shown: "file", asked: "file", phase: "none", unavailable: "none", ...fields });

test("the menu of a tab: the order shown current; off, saying why, while the log can't be sorted yet; none if never", () => {
    assert.deepEqual(orderMenuItems(state()), [
        { order: "byTime", label: "Sort by Time", current: false, enabled: true, why: "" },
        { order: "file", label: "Show in File Order", current: true, enabled: true, why: "" },
    ]);
    assert.deepEqual(orderMenuItems(state({ shown: "byTime" })).map(item => item.current), [true, false]);
    assert.deepEqual(orderMenuItems(state({ unavailable: "loading" })).map(item => [item.enabled, item.why]),
        [[false, "Loading..."], [false, "Loading..."]]);
    assert.deepEqual(orderMenuItems(state({ unavailable: "noTimeRead" })).map(item => item.why),
        ["No record has a time", "No record has a time"]);
    for (const unavailable of ["stream", "noTimeColumn", "lost"])
        assert.deepEqual(orderMenuItems(state({ unavailable })), [], unavailable + ": never, the items hidden");
    assert.deepEqual(orderMenuItems(null), []);
});

test("the wait is titled by the change, its bar shows the share of the sort, none where none is known", () => {
    assert.equal(orderWaitTitle(state({ asked: "byTime", phase: "runs" })), "Sort by Time");
    assert.equal(orderWaitTitle(state({ shown: "byTime", asked: "file", phase: "runs" })), "Show in File Order");
    assert.equal(orderWaitShare(state({ asked: "byTime", phase: "runs", done: 0.25 })), 0.25);
    assert.equal(orderWaitShare(state({ asked: "byTime", phase: "waitsForViews", waitsFor: "filter" })), null);
    assert.equal(orderWaitShare(state({ shown: "byTime", asked: "file", phase: "runs" })), null);
});

test("a change under way while its phase isn't none; none for no log", () => {
    assert.equal(orderChanging(state()), false);
    assert.equal(orderChanging(state({ asked: "byTime", phase: "waitsForViews", waitsFor: "filter" })), true);
    assert.equal(orderChanging(state({ asked: "byTime", phase: "runs", done: 0.5 })), true);
    assert.equal(orderChanging(null), false, "the tab closed meanwhile");
});

test("the wait says what it waits for, or what it does", () => {
    const waits = waitsFor => orderWaitText(state({ asked: "byTime", phase: "waitsForViews", waitsFor }));
    assert.equal(waits("filter"), "Waiting for the filter to finish...");
    assert.equal(waits("search"), "Waiting for the search to finish...");
    assert.equal(waits("otherPass"), "Waiting for the log...");
    assert.equal(orderWaitText(state({ asked: "byTime", phase: "runs", done: 0.2 })), "Sorting by time...");
    assert.equal(orderWaitText(state({ shown: "byTime", asked: "file", phase: "runs" })), "Showing in file order...");
});

test("a change that could not be done is told why; one shown or cancelled says nothing", () => {
    for (const end of ["tooBig", "noMemory", "noTimes"])
        assert.ok(orderEndMessage(end), end);
    assert.notEqual(orderEndMessage("tooBig"), orderEndMessage("noMemory"));
    assert.equal(orderEndMessage("shown"), null);
    assert.equal(orderEndMessage("cancelled"), null);
});
