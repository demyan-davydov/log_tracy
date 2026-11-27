// The mark of a stream's tab, see resources/stream-status.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { streamTitle } from "../../resources/stream-status.js";

test("streamTitle: the state of each mark, a port for a stream that listens", () => {
    assert.equal(streamTitle({ indicator: "receiving", listens: false }), "Receiving");
    assert.equal(streamTitle({ indicator: "quiet", listens: false }), "Connected, nothing coming");
    assert.equal(streamTitle({ indicator: "quiet", listens: true }), "Port open, nothing coming");
    assert.equal(streamTitle({ indicator: "retrying", listens: false }), "Connecting...");
    assert.equal(streamTitle({ indicator: "retrying", listens: true }), "Opening the port...");
    assert.equal(streamTitle({ indicator: "ended", listens: true }), "The stream has ended, what came is kept");
    assert.equal(streamTitle({ indicator: "failed", listens: false }), "The stream can't be kept");
});

test("streamTitle: a mark it doesn't know has no title", () => {
    assert.equal(streamTitle({ indicator: "other", listens: false }), "");
});
