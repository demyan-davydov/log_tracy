// The block of the levels of the File Info page, see resources/level-summary.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { LevelChoice, legendItems, stateText } from "../../resources/level-summary.js";

const counts = { none: 0, fatal: 0, error: 3, warn: 200, info: 799, debug: 0, verbose: 0 };
const all = { from: "fatal", to: "verbose" };
const grave = { from: "fatal", to: "warn" };

test("an item for each level from the gravest, its records and after a comma its share of those counted", () => {
    const items = legendItems(counts);
    assert.deepEqual(items.map(r => r.level), ["fatal", "error", "warn", "info", "debug", "verbose"]);
    assert.deepEqual(items[2], { level: "warn", name: "Warn", count: 200, amount: "200, 19%" });
    assert.equal(items[1].amount, "3, < 1%", "some of them: not none");
    assert.equal(items[0].amount, "0", "none: no share");
});

test("the records with no level have an item of their own, the last, only while there are some", () => {
    const items = legendItems({ ...counts, none: 1_002_000 });
    assert.deepEqual(items.at(-1), { level: "none", name: "No level", count: 1_002_000, amount: "1\u00a0002\u00a0000, 99%" });
});

test("nothing counted yet: the items of the levels with no share", () => {
    const items = legendItems({ none: 0, fatal: 0, error: 0, warn: 0, info: 0, debug: 0, verbose: 0 });
    assert.equal(items.length, 6);
    assert.ok(items.every(r => r.amount === "0"));
});

test("whether the numbers are of the whole log is said while they are not", () => {
    const counting = stateText({ state: "counting", counts });
    assert.ok(counting.includes("1\u00a0002"), "how many so far");
    assert.notEqual(stateText({ state: "stopped", counts }), "");
    assert.equal(stateText({ state: "complete", counts }), "");
    const none = Object.fromEntries(Object.keys(counts).map(level => [level, 0]));
    const started = stateText({ state: "counting", counts: none });
    assert.ok(started !== "" && !/\d/.test(started), "no zero before the first of them");
});

test("a log counted whole once and growing since doesn't say it counts: the line would blink", () => {
    assert.equal(stateText({ state: "catchingUp", counts }), "");
});

test("the choice stands at the levels shown till another range is chosen; dropped, it goes back to them", () => {
    const choice = new LevelChoice;
    choice.take(null);
    assert.deepEqual([choice.range, choice.changed], [all, false]);
    choice.choose(grave);
    assert.deepEqual([choice.range, choice.changed, choice.filter], [grave, true, grave]);
    choice.drop();
    assert.deepEqual([choice.range, choice.changed], [all, false]);
});

test("every level chosen is no filter; the range shown chosen again is no change", () => {
    const choice = new LevelChoice;
    choice.take(grave);
    choice.choose(all);
    assert.deepEqual([choice.changed, choice.filter], [true, null]);
    choice.choose(grave);
    assert.equal(choice.changed, false);
});

test("a range not applied yet stays while more records are counted, and goes when the levels shown change", () => {
    const choice = new LevelChoice;
    choice.take(null);
    choice.choose(grave);
    choice.take(null);
    assert.deepEqual(choice.range, grave, "the same levels shown");
    choice.take({ from: "error", to: "error" });
    assert.deepEqual([choice.range, choice.changed], [{ from: "error", to: "error" }, false], "changed on the Filters page");
});
