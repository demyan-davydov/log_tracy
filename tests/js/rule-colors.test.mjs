// The color of a text on a rule's color, see resources/rule-colors.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { contrastText } from "../../resources/rule-colors.js";

test("contrastText: black on a light color, white on a dark one", () => {
    assert.equal(contrastText("#ffffff"), "#000000");
    assert.equal(contrastText("#ffff00"), "#000000", "yellow");
    assert.equal(contrastText("#00ff00"), "#000000", "green");
    assert.equal(contrastText("#ff9999"), "#000000", "pink");
    assert.equal(contrastText("#000000"), "#ffffff");
    assert.equal(contrastText("#0000ff"), "#ffffff", "blue");
    assert.equal(contrastText("#800000"), "#ffffff", "dark red");
});

// WCAG 2 gives black the higher ratio on these, though white reads better
test("contrastText: white on a saturated color of middle lightness", () => {
    assert.equal(contrastText("#ff0000"), "#ffffff", "red");
    assert.equal(contrastText("#2e8f5e"), "#ffffff", "dark green");
    assert.equal(contrastText("#8b708c"), "#ffffff", "grayish mauve");
    assert.equal(contrastText("#3681c8"), "#ffffff", "blue");
    assert.equal(contrastText("#ff6600"), "#ffffff", "orange");
});

test("contrastText: the case of the hex digits doesn't matter", () => {
    assert.equal(contrastText("#FFFF00"), contrastText("#ffff00"));
    assert.equal(contrastText("#0000FF"), "#ffffff");
});

test("contrastText: a color as a style of an element may give it, rgb() too", () => {
    assert.equal(contrastText("rgb(255, 255, 0)"), "#000000");
    assert.equal(contrastText("rgba(128,0,0,1)"), "#ffffff");
    assert.equal(contrastText("rgb(46 143 94)"), contrastText("#2e8f5e"));
    assert.equal(contrastText("#ffff00ff"), "#000000", "with its opacity");
});
