// What the statistics of the records on the File Info page shows, see resources/log-statistics.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { cutName, levelItems, stateText, statisticsView, ValueItems } from "../../resources/log-statistics.js";
import { noValue, others, LegendChoice } from "../../resources/legend-choice.js";

const counts = { none: 0, fatal: 0, error: 3, warn: 200, info: 799, debug: 0, verbose: 0 };

const noChoice = new LegendChoice;

test("an item for each level from the gravest, its records and after a comma its share of those counted", () => {
    const items = levelItems({ counts }, noChoice, []);
    assert.deepEqual(items.map(r => r.key), ["fatal", "error", "warn", "info", "debug", "verbose"]);
    assert.deepEqual(items[2], { key: "warn", name: "Warn", count: 200, amount: "200, 19%", color: "level-share-warn" });
    assert.equal(items[1].amount, "3, <1%", "some of them: not none");
    assert.equal(items[0].amount, "0", "none: no share");
});

test("the records with no level have an item of their own, the last, while there are some", () => {
    const items = levelItems({ counts: { ...counts, none: 1_002_000 } }, noChoice, []);
    assert.deepEqual(items.at(-1), { key: "none", name: "No level", count: 1_002_000, amount: "1\u00a0002\u00a0000, 99%", color: "level-share-none" });
    const hidden = new LegendChoice;
    hidden.take({ hidden: ["none"] });
    assert.equal(levelItems({ counts }, hidden, []).at(-1).key, "none", "or while they are hidden: they can be shown again");
});

test("nothing counted yet: the items of the levels with no share", () => {
    const items = levelItems({ counts: { none: 0, fatal: 0, error: 0, warn: 0, info: 0, debug: 0, verbose: 0 } }, noChoice, []);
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
    const choice = new LegendChoice;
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
    const items = new ValueItems, choice = new LegendChoice;
    items.update(column({ A: 5, B: 4 }), false, choice);
    choice.setShown("B", false, ["A", "B", noValue]);
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["A", "B", "C", noValue]);
    choice.drop();
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["A", "C", noValue]);
});

test("the item of no level stays while hiding it waits, though there are none by now", () => {
    const choice = new LegendChoice;
    choice.setShown("none", false, []);
    assert.equal(levelItems({ counts }, choice, []).at(-1).key, "none");
});

test("the item of no level stays while a choice of another level waits, if it was seen", () => {
    const choice = new LegendChoice;
    const shown = levelItems({ counts: { ...counts, none: 1 } }, choice, []);
    choice.setShown("info", false, []);
    const waiting = levelItems({ counts }, choice, shown);
    assert.equal(waiting.at(-1).key, "none", "the last record with no level went");
    assert.equal(levelItems({ counts }, choice, waiting).at(-1).key, "none", "and stays");
    assert.equal(levelItems({ counts }, choice, []).at(-1).key, "verbose", "not seen: it doesn't come");
    choice.drop();
    assert.equal(levelItems({ counts }, choice, waiting).at(-1).key, "verbose", "nothing waits: it goes");
});

test("the others stay too while a choice waits, though there are none by now", () => {
    const items = new ValueItems, choice = new LegendChoice;
    choice.take({ only: ["A"] });
    const legend = keysOf(items.update(column({ A: 5 }), false, choice));
    choice.setShown(others, true, legend);
    assert.ok(keysOf(items.update(column({ A: 6 }), false, choice)).includes(others), "hidden, chosen to be shown");
    choice.take({});
    assert.ok(!keysOf(items.update(column({ A: 6 }), false, choice)).includes(others), "applied: nothing to choose");
});

test("a value pushed out while a choice waits is not counted twice: what it shows is taken from the others", () => {
    const items = new ValueItems, choice = new LegendChoice;
    items.update(column({ A: 50, X: 10 }, 0, 9), false, choice);
    choice.setShown("A", false, ["A", "X", noValue, others]);
    const countsOf = shown => Object.fromEntries(shown.map(({ key, count }) => [key, count]));
    assert.deepEqual(countsOf(items.update(column({ A: 50, Y: 30 }, 0, 19), false, choice)),
        { A: 50, X: 10, Y: 30, [noValue]: 0, [others]: 9 });
    assert.deepEqual(countsOf(items.update(column({ A: 50, Y: 30 }, 0, 4), false, choice)),
        { A: 50, X: 4, Y: 30, [noValue]: 0, [others]: 0 }, "a ring let records go: never more than there are");
});

test("a value whose records are not known: no number, no share, not told as one of no records; they are among the others", () => {
    const items = new ValueItems, choice = new LegendChoice;
    choice.take({ hidden: ["late"] });
    const told = { values: [{ value: "A", count: 60 }, { value: "late", count: null }], noValue: 10, others: 30 };
    const sum = shown => shown.reduce((all, { count }) => all + (count ?? 0), 0);
    const legend = items.update(told, false, choice);
    const late = legend.find(({ key }) => key === "late");
    assert.equal(late.count, null, "not 0: the item isn't dimmed");
    assert.equal(late.amount, "?");
    assert.ok(late.note, "why, for the tooltip");
    assert.ok(legend.filter(item => item !== late).every(item => !item.note));
    assert.equal(sum(legend), 100);
    assert.equal(legend.find(({ key }) => key === "A").amount, "60, 60%", "the shares are of all the records");

    choice.setShown("late", true, keysOf(legend));
    const gone = items.update({ ...told, values: told.values.slice(0, 1) }, false, choice);
    assert.equal(gone.find(({ key }) => key === "late").amount, "?", "kept while the choice waits, not known still");
    assert.equal(sum(gone), 100);
});

test("nor while the log is counted for the first time; the places are given by frequency once the choice is settled", () => {
    const items = new ValueItems, choice = new LegendChoice;
    items.update(column({ A: 5, B: 4 }), true, choice);
    choice.setShown("B", false, ["A", "B", noValue]);
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), true, choice)), ["A", "B", "C", noValue]);
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["A", "B", "C", noValue], "counted whole meanwhile");
    choice.drop();
    assert.deepEqual(keysOf(items.update(column({ C: 9, A: 5 }), false, choice)), ["C", "A", noValue]);
    assert.deepEqual(keysOf(items.update(column({ A: 20, C: 9 }), false, choice)), ["C", "A", noValue], "from then on they stay");
});

test("a long name is cut in its middle: names that begin the same are told apart by their ends", () => {
    assert.equal(cutName("com.vendor.navigation.service.routing"), "com.vendor.nav…service.routing");
    assert.equal(cutName("com.vendor.navigation.service.traffic"), "com.vendor.nav…service.traffic");
    assert.equal(cutName("a".repeat(30)), "a".repeat(30), "one that has room is whole");
    assert.equal(cutName("😀".repeat(40)), "😀".repeat(14) + "…" + "😀".repeat(15), "no character is cut in two");
});
