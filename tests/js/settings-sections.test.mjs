// The sections of Settings, see resources/settings-sections.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { initialSection, fontSizeMarks, startFontSize } from "../../resources/settings-sections.js";
import { fontSizeRange } from "../../resources/zoom.js";

const sections = ["appearance", "table"];

test("the section the opener asked for", () => {
    assert.equal(initialSection({ section: "table" }, sections), "table");
    assert.equal(initialSection({ section: "appearance" }, sections), "appearance");
});

test("Appearance when none or an unknown one is asked for", () => {
    assert.equal(initialSection({}, sections), "appearance");
    assert.equal(initialSection({ section: "nonsense" }, sections), "appearance");
});

test("a mark at every step of the range of the slider; a labelled one reads its value", () => {
    const { min, max, step } = fontSizeRange;
    const marks = fontSizeMarks();
    assert.equal(marks[0].value, min);
    assert.equal(marks.at(-1).value, max);
    for (let i = 1; i < marks.length; i++)
        assert.equal(marks[i].value - marks[i - 1].value, step);
    const labelled = marks.filter(m => m.label);
    assert.ok(labelled.length > 0);
    for (const m of labelled)
        assert.equal(m.label, `${m.value}%`);
});

test("one mark is told apart as the normal size: the one the dialog starts with when the setting has none", () => {
    const normal = fontSizeMarks().filter(m => m.className.split(" ").includes("normal"));
    assert.deepEqual(normal.map(m => m.value), [startFontSize(undefined)]);
});

test("an impossible font size (edited settings) starts from 100%", () => {
    for (const size of [undefined, 0, -10, NaN, 112.5])
        assert.equal(startFontSize(size), 100);
    assert.equal(startFontSize(135), 135);
});
