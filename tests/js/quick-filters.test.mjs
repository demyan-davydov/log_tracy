// The lines of the quick filters on the Filters page, see resources/quick-filters.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { quickLines, withChosen } from "../../resources/quick-filters.js";

test("a line for the levels and for each column, the cross of one leaves the others", () => {
    const quick = { hiddenLevels: ["info"], values: { app: { only: ["A"] }, type: { hidden: ["LOG"] } } };
    const lines = quickLines({ quick, quickColumns: { app: "App", type: "Type" } });
    assert.equal(lines.length, 3);
    assert.ok(lines[0].text.includes("Info") && lines[1].text.includes("App") && lines[2].text.includes("Type"));
    assert.deepEqual(lines.map(line => line.without), [
        { hiddenLevels: [], values: quick.values },
        { hiddenLevels: ["info"], values: { type: quick.values.type } },
        { hiddenLevels: ["info"], values: { app: quick.values.app } },
    ]);
});

test("the cross of a line leaves a filter this page has no line for", () => {
    const quick = { hiddenLevels: ["info"], values: { app: { hidden: ["A"] } }, another: 5 };
    for (const { without } of quickLines({ quick, quickColumns: { app: "App" } }))
        assert.equal(without.another, 5);
});

test("no line for nothing hidden; the values alone have theirs", () => {
    assert.deepEqual(quickLines({ quick: {} }), []);
    assert.deepEqual(quickLines({}), []);
    const [line] = quickLines({ quick: { values: { app: { hidden: ["A"] } } }, quickColumns: { app: "App" } });
    assert.deepEqual(line.without, { hiddenLevels: [], values: {} });
});

test("the words tell what is hidden from what alone is shown, no value and none shown too", () => {
    // The backend gives the values in the order of their texts: no value, which is empty, first
    const texts = [{ hidden: ["", "A"] }, { only: ["", "A"] }, { only: [] }]
        .map(app => quickLines({ quick: { values: { app } }, quickColumns: { app: "App" } })[0].text);
    assert.equal(new Set(texts).size, 3);
    assert.ok(texts.slice(0, 2).every(text => text.includes("A, No value")), "no value stands last, as in the legend");
});

test("what the legends choose takes the place of their own filters, those with no legend stay", () => {
    const quick = { hiddenLevels: ["info"], values: { app: { hidden: ["A"] }, ecu: { only: ["E"] }, type: { hidden: ["LOG"] } }, another: 5 };
    const chosen = withChosen(quick, { hidden: ["debug"] }, { app: { only: ["B"] }, type: {} });
    assert.deepEqual(chosen, { hiddenLevels: ["debug"], values: { app: { only: ["B"] }, ecu: { only: ["E"] } }, another: 5 });
    assert.deepEqual(withChosen({}, {}, { app: {} }), { hiddenLevels: [], values: {} }, "nothing was set, nothing is");
    assert.deepEqual(quick.values.app, { hidden: ["A"] }, "what was given is as it was");
});
