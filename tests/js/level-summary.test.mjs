// The block of the levels of the File Info page, see resources/level-summary.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { blockView, LevelChoice, legendItems, stateText } from "../../resources/level-summary.js";

const counts = { none: 0, fatal: 0, error: 3, warn: 200, info: 799, debug: 0, verbose: 0 };

test("an item for each level from the gravest, its records and after a comma its share of those counted", () => {
    const items = legendItems({ counts, hidden: [] });
    assert.deepEqual(items.map(r => r.level), ["fatal", "error", "warn", "info", "debug", "verbose"]);
    assert.deepEqual(items[2], { level: "warn", name: "Warn", count: 200, amount: "200, 19%" });
    assert.equal(items[1].amount, "3, < 1%", "some of them: not none");
    assert.equal(items[0].amount, "0", "none: no share");
});

test("the records with no level have an item of their own, the last, while there are some", () => {
    const items = legendItems({ counts: { ...counts, none: 1_002_000 }, hidden: [] });
    assert.deepEqual(items.at(-1), { level: "none", name: "No level", count: 1_002_000, amount: "1\u00a0002\u00a0000, 99%" });
    assert.equal(legendItems({ counts, hidden: ["none"] }).at(-1).level, "none", "or while they are hidden: they can be shown again");
});

test("nothing counted yet: the items of the levels with no share", () => {
    const items = legendItems({ counts: { none: 0, fatal: 0, error: 0, warn: 0, info: 0, debug: 0, verbose: 0 }, hidden: [] });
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

test("the levels hidden stand till others are chosen; dropped, the choice goes back to them", () => {
    const choice = new LevelChoice;
    choice.take(["debug"]);
    assert.deepEqual([choice.hidden, choice.changed], [["debug"], false]);
    choice.setShown("none", false);
    choice.setShown("info", false);
    assert.deepEqual([choice.hidden, choice.changed], [["info", "debug", "none"], true], "in the order of the legend");
    choice.drop();
    assert.deepEqual([choice.hidden, choice.changed], [["debug"], false]);
});

test("a level hidden and shown again is no change, whatever the order", () => {
    const choice = new LevelChoice;
    choice.take(["none", "info", "debug"]); // as the backend gives them
    assert.equal(choice.changed, false);
    choice.setShown("info", true);
    choice.setShown("debug", true);
    assert.equal(choice.changed, true);
    choice.setShown("debug", false);
    choice.setShown("info", false);
    assert.equal(choice.changed, false);
    choice.setShown("info", false);
    assert.equal(choice.changed, false, "hidden already");
});

test("a choice not applied yet stays while more records are counted, and goes when the levels hidden change", () => {
    const choice = new LevelChoice;
    choice.take([]);
    choice.setShown("info", false);
    choice.take([]);
    assert.deepEqual(choice.hidden, ["info"], "the same levels hidden");
    choice.take(["warn"]);
    assert.deepEqual([choice.hidden, choice.changed], [["warn"], false], "changed on the Filters page");
});

test("the block: none for a log with no level, a wait while the log is loaded, its levels after", () => {
    assert.equal(blockView(null), "none");
    assert.equal(blockView({ state: "counting", loadProgress: 0, counts, hidden: [] }), "loading", "from the very start");
    assert.equal(blockView({ state: "counting", loadProgress: null, counts, hidden: [] }), "levels", "counted after the load");
});
