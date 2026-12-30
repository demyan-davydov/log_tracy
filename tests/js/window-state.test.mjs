// The state of the window, see resources/window-state.js: the open documents
// as the backend reports them, the New Tab, the file that failed to open, and
// what is on screen.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import {
    initialWindow, workspaceChanged, newTabRequested, newTabPressed, newTabClosed, documentPressed,
    documentOpened, openFailed, documentClosed, recentFileRemoved, recentFoldersChanged, shown, activeDocId,
    startViewChosen, mcpFollowed
} from "../../resources/window-state.js";

const docs = (active, ...ids) => ids.map(id => ({ id, name: `${id}.log`, active: id === active }));

test("without documents the start screen is shown", () => {
    assert.deepEqual(shown(initialWindow), { placeholder: "start" });
    assert.equal(activeDocId(initialWindow), null);
});

test("the active document of the backend is shown", () => {
    const state = workspaceChanged(initialWindow, docs(2, 1, 2));
    assert.deepEqual(shown(state), { docId: 2 });
    assert.equal(activeDocId(state), 2);
});

test("the New Tab is shown over the documents and gives way to a file opened from it", () => {
    let state = newTabRequested(workspaceChanged(initialWindow, docs(1, 1)));
    assert.deepEqual(shown(state), { placeholder: "newTab" });
    state = documentPressed(state);
    assert.deepEqual(shown(state), { docId: 1 }, "a document tab pressed: the New Tab stays, hidden");
    assert.equal(state.newTab.open, true);
    state = newTabPressed(state);
    assert.deepEqual(shown(state), { placeholder: "newTab" });
    state = documentOpened(state);
    assert.equal(state.newTab.open, false, "the file takes the place of the New Tab");
});

test("closing the New Tab shows the active document again", () => {
    const state = newTabClosed(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))));
    assert.deepEqual(shown(state), { docId: 1 });
});

test("the New Tab goes with the last document", () => {
    const state = workspaceChanged(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), []);
    assert.equal(state.newTab.open, false);
    assert.deepEqual(shown(state), { placeholder: "start" });
});

test("a file that failed to open is shown in the placeholder, brought up if needed", () => {
    const failure = { path: "/gone.log", error: "no such file" };
    let state = openFailed(workspaceChanged(initialWindow, docs(1, 1)), failure);
    assert.deepEqual(shown(state), { placeholder: "newTab" });
    assert.deepEqual(state.failure, failure);
    state = documentOpened(state);
    assert.equal(state.failure, null, "a file opened clears it");
    state = openFailed(state, failure);
    assert.equal(newTabRequested(state).failure, null, "a fresh New Tab clears it too");
});

test("a fresh New Tab shows the recent files from the first one, the rest keeps their place", () => {
    const state = newTabRequested(initialWindow);
    assert.ok(state.recentsRewinds > initialWindow.recentsRewinds);
    for (const kept of [recentFileRemoved(state, "/a"), documentClosed(state), openFailed(state, { path: "/a", error: "e" })])
        assert.equal(kept.recentsRewinds, state.recentsRewinds);
});

test("the placeholder is rendered again when what it shows changes", () => {
    const start = initialWindow.placeholderVersion;
    assert.ok(newTabRequested(initialWindow).placeholderVersion > start, "a fresh New Tab");
    assert.ok(openFailed(initialWindow, { path: "/a", error: "e" }).placeholderVersion > start, "a failure");
    assert.ok(documentClosed(initialWindow).placeholderVersion > start, "a closed file is used now");
    const failed = openFailed(initialWindow, { path: "/a", error: "e" });
    assert.ok(documentOpened(failed).placeholderVersion > failed.placeholderVersion,
        "a file opened clears the failure: the note under it goes");
    assert.equal(documentOpened(initialWindow).placeholderVersion, start, "nothing to clear");
    assert.equal(workspaceChanged(initialWindow, docs(1, 1)).placeholderVersion, start,
        "not on every change of the documents: it would rebuild the list under the mouse");
});

test("the recent folders changed are rendered anew, the failure of a file stays", () => {
    const failed = openFailed(initialWindow, { path: "/a", error: "e" });
    const removed = recentFoldersChanged(failed);
    assert.ok(removed.placeholderVersion > failed.placeholderVersion);
    assert.equal(removed.recentsRewinds, failed.recentsRewinds, "the rest keeps its place");
    assert.deepEqual(removed.failure, failed.failure);
});

test("a file removed from the recent files is rendered away, its failure with it", () => {
    const failed = openFailed(initialWindow, { path: "/a", error: "e" });
    const removed = recentFileRemoved(failed, "/a");
    assert.ok(removed.placeholderVersion > failed.placeholderVersion);
    assert.equal(removed.failure, null, "the failure of the file removed");
    assert.deepEqual(recentFileRemoved(failed, "/b").failure, failed.failure, "the failure of another file stays");
});

test("the start screen begins on the files, and so does every New Tab asked by +", () => {
    assert.equal(initialWindow.startView, "files");
    const onMcp = startViewChosen(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), "mcp");
    assert.equal(onMcp.startView, "mcp");
    assert.equal(newTabRequested(onMcp).startView, "files", "+ again on the New Tab shown");
});

test("the New Tab keeps its view while a document is looked at, which is shown as it was left", () => {
    let state = startViewChosen(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), "mcp");
    state = documentPressed(state);
    assert.equal(state.mcpFollows, false, "the panel of the document stays on its page");
    assert.equal(newTabPressed(state).startView, "mcp");
    assert.equal(newTabClosed(state).mcpFollows, false);
});

test("a file opened over the MCP Server view takes the page below it, once", () => {
    const start = startViewChosen(initialWindow, "mcp");
    const newTab = startViewChosen(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), "mcp");
    // The backend may tell of the document before or after the documents are asked
    const opened = {
        "the start screen, told first": workspaceChanged(documentOpened(start), docs(1, 1)),
        "the start screen, asked first": documentOpened(workspaceChanged(start, docs(1, 1))),
        "the New Tab, told first": workspaceChanged(documentOpened(newTab), docs(2, 1, 2)),
        "the New Tab, asked first": documentOpened(workspaceChanged(newTab, docs(2, 1, 2))),
    };
    for (const [from, state] of Object.entries(opened)) {
        assert.notEqual(shown(state).docId, undefined, from);
        assert.equal(state.mcpFollows, true, from);
        const followed = mcpFollowed(state);
        assert.equal(followed.mcpFollows, false, from);
        assert.equal(documentOpened(workspaceChanged(followed, docs(3, 1, 2, 3))).mcpFollows, false, `${from}: the next file`);
    }
});

test("a file opened from the files, or over a document, leaves the bottom panel alone", () => {
    assert.equal(documentOpened(workspaceChanged(initialWindow, docs(1, 1))).mcpFollows, false);
    // The New Tab left on the MCP Server view, hidden
    const hidden = documentPressed(startViewChosen(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), "mcp"));
    assert.equal(documentOpened(workspaceChanged(hidden, docs(2, 1, 2))).mcpFollows, false);
});

test("the last document closed: the MCP Server page shown below it goes on, else the files", () => {
    const one = workspaceChanged(initialWindow, docs(1, 1));
    const closed = (state, mcpBelow) => workspaceChanged(documentClosed(state, mcpBelow), []);
    assert.equal(closed(one, true).startView, "mcp");
    assert.equal(closed(one, false).startView, "files");
    const hidden = documentPressed(startViewChosen(newTabRequested(one), "mcp"));
    assert.equal(closed(hidden, false).startView, "files", "not the view of the hidden New Tab");
    const newTab = startViewChosen(newTabRequested(one), "mcp");
    assert.equal(closed(newTab, false).startView, "mcp", "closed under the New Tab shown: what is on screen stays");
    const left = workspaceChanged(documentClosed(workspaceChanged(initialWindow, docs(1, 1, 2)), true), docs(2, 2));
    assert.equal(left.mcpFollows, false, "a document is left: its panel takes the page over by itself");
});

test("a file that failed to open is told on the files", () => {
    const failed = openFailed(startViewChosen(initialWindow, "mcp"), { path: "/a", error: "e" });
    assert.equal(failed.startView, "files");
});

test("the states are not changed in place", () => {
    const before = workspaceChanged(initialWindow, docs(1, 1));
    const frozen = JSON.stringify(before);
    newTabRequested(before);
    documentPressed(before);
    openFailed(before, { path: "/a", error: "e" });
    assert.equal(JSON.stringify(before), frozen);
});

test("a file opened after another failed over the MCP Server view takes the page below it all the same", () => {
    const start = startViewChosen(initialWindow, "mcp");
    const newTab = startViewChosen(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), "mcp");
    const failure = { path: "/b", error: "e" };
    // Several files of an archive opened at once: a failure is known at once, the backend tells of an opened one later
    const opened = {
        "the start screen, told first": workspaceChanged(documentOpened(openFailed(start, failure)), docs(1, 1)),
        "the start screen, asked first": documentOpened(workspaceChanged(openFailed(start, failure), docs(1, 1))),
        "two failed": documentOpened(workspaceChanged(openFailed(openFailed(start, failure), failure), docs(1, 1))),
        "the New Tab": documentOpened(workspaceChanged(openFailed(newTab, failure), docs(2, 1, 2))),
    };
    for (const [from, state] of Object.entries(opened)) {
        assert.notEqual(shown(state).docId, undefined, from);
        assert.equal(state.mcpFollows, true, from);
        const next = newTabRequested(mcpFollowed(state));
        assert.equal(documentOpened(next).mcpFollows, false, `${from}: once`);
    }
});

test("a file that failed over the MCP Server view: the files chosen by the user since leave the page behind", () => {
    const failed = openFailed(startViewChosen(initialWindow, "mcp"), { path: "/b", error: "e" });
    const open = state => documentOpened(workspaceChanged(state, docs(1, 1)));
    assert.equal(open(startViewChosen(startViewChosen(failed, "mcp"), "files")).mcpFollows, false);
    assert.equal(open(startViewChosen(failed, "files")).mcpFollows, false, "the files, shown already, chosen");
    const newTab = openFailed(startViewChosen(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), "mcp"), { path: "/b", error: "e" });
    assert.equal(documentOpened(newTabRequested(newTab)).mcpFollows, false, "+");
    // The New Tab left on the MCP Server view, hidden: the page was not on screen when the file failed
    const hidden = documentPressed(startViewChosen(newTabRequested(workspaceChanged(initialWindow, docs(1, 1))), "mcp"));
    assert.equal(documentOpened(openFailed(hidden, { path: "/b", error: "e" })).mcpFollows, false, "failed over a document");
    // Every document closed since: another start screen
    const closed = workspaceChanged(documentClosed(workspaceChanged(documentPressed(newTab), docs(1, 1)), false), []);
    assert.equal(open(closed).mcpFollows, false, "the documents closed since");
});
