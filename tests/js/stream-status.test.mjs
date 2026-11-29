// The mark of a stream's tab, see resources/stream-status.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { streamTitle } from "../../resources/stream-status.js";

test("streamTitle: the state of each mark, a port for a stream had from a port (udp, serial)", () => {
    assert.equal(streamTitle({ indicator: "receiving", byPort: false }), "Receiving");
    assert.equal(streamTitle({ indicator: "quiet", byPort: false }), "Connected, nothing coming");
    assert.equal(streamTitle({ indicator: "quiet", byPort: true }), "Port open, nothing coming");
    assert.equal(streamTitle({ indicator: "retrying", byPort: false }), "Connecting...");
    assert.equal(streamTitle({ indicator: "retrying", byPort: true }), "Opening the port...");
    assert.equal(streamTitle({ indicator: "ended", byPort: true }), "The stream has ended, what came is kept");
    assert.equal(streamTitle({ indicator: "failed", byPort: false }), "The stream can't be kept");
});

test("streamTitle: a mark it doesn't know has no title", () => {
    assert.equal(streamTitle({ indicator: "other", byPort: false }), "");
});
