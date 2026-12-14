// What the headers / the tables say / the numbers / a document, see resources/view-counts.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { mainNote, searchNote } from "../../resources/view-counts.js";

const counts = { total: 100000, filtered: false, shown: 100000, searched: true, found: 300 };

test("the main table: the total, or what the filter shows / it", () => {
    assert.equal(mainNote(counts), "Total: 100 000");
    assert.equal(mainNote({ ...counts, filtered: true, shown: 2500 }), "2 500 / 100 000, 2%");
    assert.equal(mainNote({ ...counts, filtered: true, shown: 300 }), "300 / 100 000, < 1%");
    assert.equal(mainNote(null), "");
});

test("the search table: found / the rows / the main table, a whole percent; nothing without a search and anchors", () => {
    assert.equal(searchNote({ ...counts, shown: 2500 }), "300 / 2 500, 12%");
    assert.equal(searchNote(counts), "300 / 100 000, < 1%");
    assert.equal(searchNote({ ...counts, found: 100000 }), "100 000 / 100 000, 100%");
    assert.equal(searchNote({ ...counts, found: 0 }), "0 / 100 000, 0%");
    assert.equal(searchNote({ ...counts, shown: 0, found: 0 }), "0 / 0");
    assert.equal(searchNote({ ...counts, searched: false, found: 0 }), "");
    // the anchored messages are listed without a search too
    assert.equal(searchNote({ ...counts, searched: false, found: 3, shown: 100 }), "3 / 100, 3%");
    assert.equal(searchNote(null), "");
});
