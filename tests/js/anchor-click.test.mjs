import test from "node:test";
import assert from "node:assert/strict";
import { anchorNotice, isAnchorClick } from "../../resources/anchor-click.js";

const click = { id: 7, anchored: false };

test("a refusal has a notice by the cell, if the cell is known and the refusal has a text; nothing else has one", () => {
    const withRect = { id: 7, anchored: false, rect: [1, 2, 24, 16] };
    const limit = { refused: "limit", max: 16 };
    assert.deepEqual(anchorNotice(withRect, limit, answer => `${answer.max} at most`), { rect: [1, 2, 24, 16], text: "16 at most" });
    assert.equal(anchorNotice(click, limit, () => "16 at most"), null, "no cell: nowhere to show it");
    assert.equal(anchorNotice(withRect, limit), null, "no text");
    assert.equal(anchorNotice(withRect, { refused: null }, () => "x"), null, "done: nothing to say");
    assert.equal(anchorNotice(withRect, { refused: null, pending: true }, () => "x"), null);
});

test("only a click on a cell of the anchor column with its message is an anchor click", () => {
    const click = { type: "click", kind: "cell", column: "anchor", row: 3, id: 7, anchored: false };
    assert.equal(isAnchorClick(click), true);
    assert.equal(isAnchorClick({ ...click, type: "enter" }), false, "an enter");
    assert.equal(isAnchorClick({ ...click, kind: "header" }), false, "the title of the column");
    assert.equal(isAnchorClick({ ...click, column: "payload" }), false, "another column");
    const { id, ...gone } = click;
    assert.equal(isAnchorClick(gone), false, "no message: not taken");
});
