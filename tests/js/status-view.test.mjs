// The texts of the status views, see resources/status-view.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { lostTitle, mainViewStatus, searchViewStatus, stackStrip } from "../../resources/status-view.js";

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

test("a filter or a search that waits for the sort says so, its name kept, without a share", () => {
    const filtering = mainViewStatus.progress.filtering;
    const searching = searchViewStatus.progress.searching;
    assert.equal(filtering({ progress: 0.25 }), "Filtering... 25%");
    assert.equal(filtering({ progress: 0, waiting: true }), "Filtering: waiting");
    assert.equal(searching({ progress: 0.5 }), "Searching... 50%");
    assert.equal(searching({ progress: 0, waiting: true }), "Searching: waiting");
});

// A strip of progress as stackStrip sees it: shown or not, waiting or not, in the children of its parent
function stripsIn(...names) {
    const parent = { children: [] };
    parent.insertBefore = (node, before) => {
        parent.children.splice(parent.children.indexOf(node), 1);
        parent.children.splice(before ? parent.children.indexOf(before) : parent.children.length, 0, node);
    };
    parent.append = node => parent.insertBefore(node, null);
    for (const name of names) {
        const strip = { name, parentElement: parent, style: { display: "none" }, attrs: new Set() };
        strip.hasAttribute = a => strip.attrs.has(a);
        strip.setAttribute = a => strip.attrs.add(a);
        strip.removeAttribute = a => strip.attrs.delete(a);
        const bar = { style: { display: "" } };
        strip.$ = selector => selector === "progress" ? bar : null;
        parent.children.push(strip);
    }
    return [parent, ...parent.children];
}

test("a strip shown goes under those shown before it, above one that waits; the running one stays on top", () => {
    const [parent, filter, sort] = stripsIn("filter", "sort");
    stackStrip(sort, true);
    stackStrip(filter, true);
    assert.deepEqual(parent.children.map(s => s.name), ["sort", "filter"], "the filter began later: under");
    stackStrip(sort, false);
    stackStrip(filter, false);
    stackStrip(filter, true, { waiting: true, bar: false }); // asked while the sort runs, shown before the strip of the sort (its delay)
    assert.ok(filter.attrs.has("waiting") && filter.attrs.has("nobar") && filter.$("progress").style.display === "none");
    stackStrip(sort, true);
    assert.deepEqual(parent.children.map(s => s.name), ["sort", "filter"], "the one that runs above the one waiting for it");
    assert.equal(sort.style.display, "");
    stackStrip(sort, false);
    assert.equal(sort.style.display, "none");
});
