// What the user chooses to see by a legend of the statistics, see resources/statistics-choice.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { noValue, others, StatisticsChoice } from "../../resources/statistics-choice.js";

const legend = ["A", "B", noValue, others];

test("items hidden and shown again are no change, whatever the order; no value is hidden as any other", () => {
    const choice = new StatisticsChoice;
    assert.deepEqual([choice.changed, choice.filter], [false, {}]);
    choice.setShown("B", false, legend);
    choice.setShown(noValue, false, legend);
    assert.deepEqual([choice.changed, choice.filter], [true, { hidden: ["", "B"] }]);
    assert.deepEqual(legend.map(key => choice.shows(key)), [true, false, false, true]);
    choice.setShown("B", true, legend);
    choice.setShown(noValue, true, legend);
    assert.deepEqual([choice.changed, choice.filter], [false, {}]);
});

test("those hidden stand till others are chosen; dropped, the choice goes back to them", () => {
    const choice = new StatisticsChoice;
    choice.take({ hidden: ["debug"] });
    assert.deepEqual([choice.filter, choice.changed], [{ hidden: ["debug"] }, false]);
    choice.setShown("debug", false, []);
    assert.equal(choice.changed, false, "hidden already");
    choice.setShown("info", false, []);
    assert.deepEqual([choice.filter, choice.changed], [{ hidden: ["debug", "info"] }, true]);
    choice.drop();
    assert.deepEqual([choice.filter, choice.changed], [{ hidden: ["debug"] }, false]);
});

test("the others hidden: the values shown are named, a new one is hidden; shown again, those hidden are", () => {
    const choice = new StatisticsChoice;
    choice.setShown("B", false, legend);
    choice.setShown(others, false, legend);
    assert.deepEqual(choice.filter, { only: ["", "A"] });
    assert.deepEqual([...legend, "new"].map(key => choice.shows(key)), [true, false, true, false, false]);
    choice.setShown("A", false, legend);
    assert.deepEqual(choice.filter, { only: [""] });
    choice.setShown("A", true, legend);
    choice.setShown(others, true, legend);
    assert.deepEqual(choice.filter, { hidden: ["B"] });
});

test("a choice stays while the same filter is told, whatever its order, and goes when another is", () => {
    const choice = new StatisticsChoice;
    choice.take({ hidden: ["B", ""] });
    choice.setShown("A", false, legend);
    choice.take({ hidden: ["", "B"] });
    assert.equal(choice.changed, true, "the same one");
    choice.take({});
    assert.deepEqual([choice.changed, choice.filter], [false, {}], "changed on the Filters page");
});
