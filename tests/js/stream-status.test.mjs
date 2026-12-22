// The mark of a stream's tab, see resources/stream-status.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { streamTitle } from "../../resources/stream-status.js";

test("streamTitle: each mark has a title of its own; quiet and retrying tell a port's stream (udp, serial) apart", () => {
    const marks = ["receiving", "quiet", "retrying", "ended", "failed"];
    const titles = byPort => marks.map(indicator => streamTitle({ indicator, byPort }));
    const connected = titles(false), port = titles(true);
    for (const list of [connected, port]) {
        assert.ok(list.every(title => title !== ""), list.join("; "));
        assert.equal(new Set(list).size, marks.length, list.join("; "));
    }
    assert.deepEqual(marks.filter((_, i) => connected[i] !== port[i]), ["quiet", "retrying"]);
});

test("streamTitle: a mark it doesn't know has no title", () => {
    assert.equal(streamTitle({ indicator: "other", byPort: false }), "");
});
