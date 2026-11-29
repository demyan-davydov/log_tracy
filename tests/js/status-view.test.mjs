// The texts of the status views, see resources/status-view.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { lostTitle, mainViewStatus, searchViewStatus } from "../../resources/status-view.js";

test("status views of a stream say the stream, not the file", () => {
    const { loadFailed } = mainViewStatus.covers;
    assert.equal(loadFailed.title({ stream: false }), "Failed to load the file");
    assert.equal(loadFailed.title({ stream: true }), "Failed to read the stream");
    assert.equal(lostTitle(false), "The file is no longer available");
    assert.equal(lostTitle(true), "The stream is no longer available");
    assert.equal(searchViewStatus.covers.sourceLost.title({ stream: true }), "The stream is no longer available");
});

test("a stream that can't be kept, with no record, says what to do", () => {
    const { streamUnkept } = mainViewStatus.covers;
    assert.equal(streamUnkept.title({}), "The stream can't be kept");
    assert.equal(streamUnkept.detail({}), "Close the tab and open the stream again");
});
