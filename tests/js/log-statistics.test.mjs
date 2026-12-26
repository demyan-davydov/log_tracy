// What the statistics of the records on the File Info page shows, see resources/log-statistics.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { levelItems, stateText, statisticsView, ValueItems } from "../../resources/log-statistics.js";
import { noValue, others, StatisticsChoice } from "../../resources/statistics-choice.js";

const counts = { none: 0, fatal: 0, error: 3, warn: 200, info: 799, debug: 0, verbose: 0 };

const noChoice = new StatisticsChoice;

test("an item for each level from the gravest, its records and after a comma its share of those counted", () => {
    const items = levelItems({ counts, quick: {} }, noChoice);
    assert.deepEqual(items.map(r => r.key), ["fatal", "error", "warn", "info", "debug", "verbose"]);
    assert.deepEqual(items[2], { key: "warn", name: "Warn", count: 200, amount: "200, 19%", color: "level-share-warn" });
    assert.equal(items[1].amount, "3, <1%", "some of them: not none");
    assert.equal(items[0].amount, "0", "none: no share");
});

test("the records with no level have an item of their own, the last, while there are some", () => {
    const items = levelItems({ counts: { ...counts, none: 1_002_000 }, quick: {} }, noChoice);
    assert.deepEqual(items.at(-1), { key: "none", name: "No level", count: 1_002_000, amount: "1\u00a0002\u00a0000, 99%", color: "level-share-none" });
    assert.equal(levelItems({ counts, quick: { hiddenLevels: ["none"] } }, noChoice).at(-1).key, "none", "or while they are hidden: they can be shown again");
});

test("nothing counted yet: the items of the levels with no share", () => {
    const items = levelItems({ counts: { none: 0, fatal: 0, error: 0, warn: 0, info: 0, debug: 0, verbose: 0 }, quick: {} }, noChoice);
    assert.equal(items.length, 6);
    assert.ok(items.every(r => r.amount === "0"));
});

test("whether the numbers are of the whole log is said while they are not", () => {
    const counting = stateText({ state: "counting", counts });
    assert.ok(counting.includes("1\u00a0002"), "how many so far");
    assert.notEqual(stateText({ state: "stopped", counts }), "");
    assert.equal(stateText({ state: "complete", counts }), "");
    const nothing = Object.fromEntries(Object.keys(counts).map(level => [level, 0]));
    const started = stateText({ state: "counting", counts: nothing });
    assert.ok(started !== "" && !/\d/.test(started), "no zero before the first of them");
});

test("a log counted whole once and growing since doesn't say it counts: the line would blink", () => {
    assert.equal(stateText({ state: "catchingUp", counts }), "");
});

test("the statistics: nothing for a log with no level, a wait while the log is loaded, the counts after", () => {
    assert.equal(statisticsView(null), "nothing");
    assert.equal(statisticsView({ state: "counting", loadProgress: 0, counts, quick: {} }), "loading", "from the very start");
    assert.equal(statisticsView({ state: "counting", loadProgress: null, counts, quick: {} }), "counts", "counted after the load");
});

const column = (values, missing = 0, rest = 0) =>
    ({ values: Object.entries(values).map(([value, count]) => ({ value, count })), noValue: missing, others: rest });
const keysOf = items => items.map(item => item.key);
const colorsOf = items => Object.fromEntries(items.map(item => [item.key, item.color]));

test("the values as the backend orders them, then no value though no record is without one, then the others while there are some", () => {
    const items = new ValueItems().update(column({ B: 600, A: 300 }, 0, 100), false, noChoice);
    assert.deepEqual(keysOf(items), ["B", "A", noValue, others]);
    assert.deepEqual(items.map(item => item.amount), ["600, 60%", "300, 30%", "0", "100, 10%"]);
    assert.deepEqual(keysOf(new ValueItems().update(column({ B: 6 }), false, noChoice)), ["B", noValue]);
});

test("the others hidden have their item though there are none: to be shown again", () => {
    const choice = new StatisticsChoice;
    choice.take({ only: ["A"] });
    assert.ok(keysOf(new ValueItems().update(column({ A: 1 }), false, choice)).includes(others));
});

test("the places are by the counts of now till the log is counted whole, and by those it ended with", () => {
    const items = new ValueItems;
    items.update(column({ A: 100, B: 90 }), true, noChoice);
    assert.deepEqual(keysOf(items.update(column({ B: 110, A: 100 }), true, noChoice)), ["B", "A", noValue]);
    const whole = items.update(column({ A: 200, B: 150 }), false, noChoice);
    assert.deepEqual(keysOf(whole), ["A", "B", noValue], "the same values, another order at the end");
    assert.equal(colorsOf(whole).A, "value-share-1");
});

test("a growing log: places and colors stay whatever the counts, a new value stands at the end", () => {
    const items = new ValueItems;
    const first = colorsOf(items.update(column({ A: 5, B: 4 }), false, noChoice));
    const later = items.update(column({ C: 20, B: 9, A: 5 }, 0, 3), false, noChoice);
    assert.deepEqual(keysOf(later), ["A", "B", "C", noValue, others]);
    assert.deepEqual([colorsOf(later).A, colorsOf(later).B], [first.A, first.B]);
    assert.equal(new Set(later.map(item => item.color)).size, later.length);
});

test("a value that pushed another out takes its place and color, the others don't move", () => {
    const items = new ValueItems;
    const first = colorsOf(items.update(column({ A: 5, B: 4, C: 3 }), false, noChoice));
    const later = items.update(column({ D: 9, C: 6, A: 5 }, 0, 4), false, noChoice);
    assert.deepEqual(keysOf(later), ["A", "D", "C", noValue, others]);
    assert.equal(colorsOf(later).D, first.B);
    assert.deepEqual(keysOf(items.update(column({ D: 9, C: 6 }), false, noChoice)), ["D", "C", noValue], "gone, nobody new: its place is closed");
});

test("the places are given again to a log opened anew and to one counted from the start", () => {
    const items = new ValueItems;
    items.update(column({ A: 5, B: 4 }), false, noChoice);
    items.reset();
    assert.deepEqual(keysOf(items.update(column({ B: 9, A: 5 }), false, noChoice)), ["B", "A", noValue]);
    assert.deepEqual(keysOf(items.update(column({ A: 7, B: 2 }), true, noChoice)), ["A", "B", noValue]);
});

test("no item goes while a choice waits to be applied", () => {
    const items = new ValueItems, choice = new StatisticsChoice;
    items.update(column({ A: 5, B: 4 }), false, choice);
    choice.setShown("B", false, ["A", "B", noValue]);
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["A", "B", "C", noValue]);
    choice.drop();
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["A", "C", noValue]);
});

test("the item of no level stays while hiding it waits, though there are none by now", () => {
    const choice = new StatisticsChoice;
    choice.setShown("none", false, []);
    assert.equal(levelItems({ counts, quick: {} }, choice).at(-1).key, "none");
});

test("the others stay too while a choice waits, though there are none by now", () => {
    const items = new ValueItems, choice = new StatisticsChoice;
    choice.take({ only: ["A"] });
    const legend = keysOf(items.update(column({ A: 5 }), false, choice));
    choice.setShown(others, true, legend);
    assert.ok(keysOf(items.update(column({ A: 6 }), false, choice)).includes(others), "hidden, chosen to be shown");
    choice.take({});
    assert.ok(!keysOf(items.update(column({ A: 6 }), false, choice)).includes(others), "applied: nothing to choose");
});

test("a value pushed out while a choice waits is not counted twice: what it shows is taken from the others", () => {
    const items = new ValueItems, choice = new StatisticsChoice;
    items.update(column({ A: 50, X: 10 }, 0, 9), false, choice);
    choice.setShown("A", false, ["A", "X", noValue, others]);
    const countsOf = shown => Object.fromEntries(shown.map(({ key, count }) => [key, count]));
    assert.deepEqual(countsOf(items.update(column({ A: 50, Y: 30 }, 0, 19), false, choice)),
        { A: 50, X: 10, Y: 30, [noValue]: 0, [others]: 9 });
    assert.deepEqual(countsOf(items.update(column({ A: 50, Y: 30 }, 0, 4), false, choice)),
        { A: 50, X: 4, Y: 30, [noValue]: 0, [others]: 0 }, "a ring let records go: never more than there are");
});

test("nor while the log is counted for the first time; the places are given by frequency once the choice is settled", () => {
    const items = new ValueItems, choice = new StatisticsChoice;
    items.update(column({ A: 5, B: 4 }), true, choice);
    choice.setShown("B", false, ["A", "B", noValue]);
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), true, choice)), ["A", "B", "C", noValue]);
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["A", "B", "C", noValue], "counted whole meanwhile");
    choice.drop();
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["C", "A", noValue]);
    assert.deepEqual(keysOf(items.update(column({ A: 20, C: 9 }), false, choice)), ["C", "A", noValue], "from then on they stay");
});
