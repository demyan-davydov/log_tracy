// The levels of a log and their places on a range slider, see resources/levels.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { levelAt, levelsText, levelTitle, knobsOfRange, levelSlider, rangeOfKnobs } from "../../resources/levels.js";

test("the levels of a row on the slider: verbose at the left, fatal at the right", () => {
    assert.deepEqual(knobsOfRange({ from: "fatal", to: "verbose" }), [0, 5]);
    assert.deepEqual(knobsOfRange({ from: "error", to: "info" }), [2, 4]);
    assert.deepEqual(knobsOfRange({ from: "warn", to: "warn" }), [3, 3]);
});

test("the levels of the slider for a row: the left knob is the least severe level, its to", () => {
    assert.deepEqual(rangeOfKnobs([0, 5]), { from: "fatal", to: "verbose" });
    assert.deepEqual(rangeOfKnobs([2, 4]), { from: "error", to: "info" });
});

test("the names of the places of the slider: verbose at the left, fatal at the right", () => {
    assert.equal(levelAt(0), "Verbose");
    assert.equal(levelAt(3), "Warn");
    assert.equal(levelAt(5), "Fatal");
    assert.equal(levelTitle("error"), "Error", "as the table writes it");
});

test("a slider of the levels has a place for each of them", () => {
    assert.deepEqual([levelSlider.min, levelSlider.max, levelSlider.marks.length], [0, 5, 6]);
    assert.deepEqual(rangeOfKnobs([levelSlider.min, levelSlider.max]), { from: "fatal", to: "verbose" });
});

test("some levels in words: three and more in a row as the first and the last, no level after them", () => {
    assert.equal(levelsText(["none", "info", "debug", "verbose"]), "Info – Verbose, No level");
    assert.equal(levelsText(["warn", "fatal", "error", "verbose"]), "Fatal – Warn, Verbose");
    assert.equal(levelsText(["info", "debug"]), "Info, Debug");
    assert.equal(levelsText(["none"]), "No level");
});
