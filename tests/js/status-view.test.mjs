// The texts of the status views, see resources/status-view.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { lostTitle, mainViewStatus, searchViewStatus } from "../../resources/status-view.js";

test("status views of a stream have titles of their own, not those of a file", () => {
    const { loadFailed } = mainViewStatus.covers;
    assert.notEqual(loadFailed.title({ stream: true }), loadFailed.title({ stream: false }));
    assert.notEqual(lostTitle(true), lostTitle(false));
    for (const stream of [false, true])
        assert.equal(searchViewStatus.covers.sourceLost.title({ stream }), lostTitle(stream));
});

test("a stream that can't be kept, with no record, has a title and a hint of its own: what happened and what to do", () => {
    const { streamUnkept, ...others } = mainViewStatus.covers;
    for (const byPort of [false, true]) {
        const vm = { stream: true, byPort };
        const title = streamUnkept.title(vm), hint = streamUnkept.detail(vm);
        assert.ok(title && hint);
        assert.notEqual(hint, title);
        for (const [status, cover] of Object.entries(others)) {
            assert.notEqual(cover.title(vm), title, status);
            assert.notEqual(cover.detail?.(vm), hint, status);
        }
    }
});
