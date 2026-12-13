// What the MCP Server page shows, see resources/mcp-page-model.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { summaryOf, sessionTitle, sessionStatus, selectedAfter, pageKind, findingReason, recordLinks, recordsLeft, callText, journalGroups,
    findingJumpStep, jumpNotice, focusSelector, PageRenders, HiddenUpdates, scrollAnchor, anchoredTop, codeToColor } from "../../resources/mcp-page-model.js";

const settings = { agentThreads: "half", agentPriority: "low", agentFullSpeed: true, port: 47231 };

test("the summary: the server running and the agent pool (no port: clients find it themselves); off; not running and why", () => {
    assert.deepEqual(summaryOf({ enabled: true, running: true, port: 47231 }, settings),
        { failed: false, text: "Server running · threads: half of the cores · priority: low" });
    assert.equal(summaryOf({ enabled: true, running: true, port: 1 }, { ...settings, agentThreads: 3, agentPriority: "normal" }).text,
        "Server running · threads: 3 · priority: normal");
    assert.equal(summaryOf({ enabled: true, running: true, port: 1 }, { ...settings, agentThreads: "max" }).text,
        "Server running · threads: all cores · priority: low");
    assert.deepEqual(summaryOf({ enabled: false, running: false }, settings),
        { failed: false, text: "Server off: AI clients can't connect" });
    assert.deepEqual(summaryOf({ enabled: true, running: false, error: "Port 47231 is busy" }, settings),
        { failed: true, text: "Server not running: Port 47231 is busy" });
    assert.equal(summaryOf(null, null).text, "Server off: AI clients can't connect", "no server");
    assert.equal(summaryOf({ enabled: true, running: true, port: 1, sharing: true }, settings).text,
        "Server running · threads: half of the cores · priority: low",
        "sharing isn't in the summary: its switch is right under it");
});

test("what the page shows: the summary alone while off or failed, a calm empty view without sessions, else the sessions", () => {
    assert.equal(pageKind({ enabled: false }, []), "summary");
    assert.equal(pageKind({ enabled: true, running: false }, []), "summary");
    assert.equal(pageKind({ enabled: true, running: true }, []), "empty");
    assert.equal(pageKind({ enabled: true, running: true }, [{ number: 1 }]), "sessions");
    assert.equal(pageKind({ enabled: false }, [{ number: 1, end: "server" }]), "sessions", "ended ones stay to be seen");
});

test("a session is named by its client, else by its number", () => {
    assert.equal(sessionTitle({ number: 2, client: "claude-code", clientVersion: "2.1" }), "claude-code 2.1");
    assert.equal(sessionTitle({ number: 2, client: "cursor", clientVersion: "" }), "cursor");
    assert.equal(sessionTitle({ number: 2, client: "" }), "Session 2");
});

test("a session says whether it works, waits, or why it ended", () => {
    assert.deepEqual(sessionStatus({ end: "none", calls: 2 }), { ended: false, text: "2 calls running" });
    assert.deepEqual(sessionStatus({ end: "none", calls: 0 }), { ended: false, text: "Waiting for the client" });
    assert.deepEqual(sessionStatus({ end: "client" }), { ended: true, text: "The client disconnected" });
    assert.equal(sessionStatus({ end: "idle" }).text, "Ended: no requests for an hour");
    assert.equal(sessionStatus({ end: "user" }).text, "Ended by you");
    assert.equal(sessionStatus({ end: "server" }).text, "Ended: the server stopped");
});

test("the session selected: kept while there; when it goes, the next one, or the one before the last; the first at the start", () => {
    const list = numbers => numbers.map(number => ({ number }));
    assert.equal(selectedAfter(list([]), list([1, 2]), null), 1, "the first");
    assert.equal(selectedAfter(list([1, 2]), list([1, 2, 3]), 2), 2, "kept");
    assert.equal(selectedAfter(list([1, 2, 3, 4]), list([1, 3, 4]), 2), 3, "the next, not the last");
    assert.equal(selectedAfter(list([1, 2, 3]), list([1, 2]), 3), 2, "the last went: the one before");
    assert.equal(selectedAfter(list([1]), list([]), 1), null, "none");
});

test("a finding leads to its records, or says why not", () => {
    assert.equal(findingReason("tab"), null);
    assert.equal(findingReason("open"), null);
    assert.equal(findingReason("formatDiffers"), "Its tab reads the file in another format");
    assert.equal(findingReason("fileChanged"), "The log changed since the AI read it");
    assert.equal(findingReason("fileMissing"), "File not found");
    assert.equal(findingReason("streamClosed"), "The stream was closed or reopened");
    assert.equal(findingReason("trimmed"), "Removed with the earlier records");
});

test("the records of a finding: each end a link, the intervals past the most counted", () => {
    assert.deepEqual(recordLinks([[3, 5], [12, 12]]), { parts: [{ first: 3, last: 5 }, { first: 12, last: 12 }], more: 0 });
    const many = Array.from({ length: 11 }, (_, i) => [i * 2, i * 2]);
    const cut = recordLinks(many, 8);
    assert.equal(cut.parts.length, 8);
    assert.equal(cut.more, 3);
    assert.deepEqual(recordLinks([]), { parts: [], more: 0 });
});

test("the records of a finding left of a stream whose head went: from the first one, all of them of a log that has each", () => {
    assert.deepEqual(recordsLeft([[2, 3], [4, 8], [10, 10]], 5), { records: [[5, 8], [10, 10]], count: 5 });
    assert.deepEqual(recordsLeft([[4, 8]], 0), { records: [[4, 8]], count: 5 });
    assert.deepEqual(recordsLeft([[4, 8]], 8), { records: [[8, 8]], count: 1 });
});

test("a call of the journal: when it started, how it ended", () => {
    const started = new Date(2026, 10, 13, 9, 5, 7).getTime();
    assert.deepEqual(callText({ started, took: 12, state: "done" }), { time: "09:05:07", state: "12 ms", failed: false });
    assert.equal(callText({ started, took: 2500, state: "done" }).state, "2.5 s");
    assert.equal(callText({ started, took: 0, state: "running" }).state, "running…");
    assert.equal(callText({ started, took: 3, state: "cancelled" }).state, "cancelled");
    assert.deepEqual(callText({ started, took: 3, state: "failed", error: "no log with id 7" }),
        { time: "09:05:07", state: "no log with id 7", failed: true });
});

test("the journal grouped by investigation: a block where its first call was, calls of no investigation apart, an investigation made again after its close a new block", () => {
    // investigationStep: what the backend says the call did to its investigation ("opens", "closes" once answered
    // without an error)
    const call = (id, investigation = "", investigationStep = "none") => ({ id, tool: "t", investigation, investigationStep, state: "done", arguments: "",
        started: 0, took: 1 });
    const journal = [
        call(1),
        call(2, "boot", "opens"),
        call(3, "boot"),
        call(4, "net", "opens"),
        call(5),
        call(6, "boot"),
        call(7, "net"),
        call(8, "net", "closes"),
        call(9, "net"), // refused (no investigation, or its name still taken): of the investigation closed
        call(10, "net", "opens"),
        call(11, "old"), // made before the first call the journal keeps
    ];
    const groups = journalGroups(journal);
    assert.deepEqual(groups.map(g => g.kind === "call" ? g.call.id : `${g.name}:${g.calls.map(c => c.id).join(",")}:${g.closed}`),
        [1, "boot:2,3,6:false", "net:4,7,8,9:true", 5, "net:10:false", "old:11:false"]);
    assert.deepEqual(journalGroups([]), []);
});

test("the calls of an investigation: its close marked, those after it refused (greyed), a run begun before it not", () => {
    const call = (id, investigationStep = "none") => ({ id, tool: "t", investigation: "boot", investigationStep, state: "done", arguments: "",
        started: 0, took: 1 });
    const [block] = journalGroups([call(1, "opens"), call(2), call(3, "closes"), call(4), call(5, "closes")]);
    assert.deepEqual(block.calls.map(c => c.id), [1, 2, 3, 4, 5]);
    assert.deepEqual(block.marks, ["", "", "closing", "afterClose", "afterClose"], "a second close closed nothing");
    const [open] = journalGroups([call(1, "opens"), call(2)]);
    assert.deepEqual(open.marks, ["", ""], "an open investigation marks nothing");
});

test("a jump to a record: goes to its row, waits for the load and the filter, then tells it hidden or missing", () => {
    const view = (status, more) => ({ status, tableShown: true, exact: null, records: 0, ...more });
    assert.equal(findingJumpStep(view("ready", { exact: 40, records: 100 }), 7), "go");
    assert.equal(findingJumpStep(view("loadingFile", { exact: 7, records: 8 }), 7), "go", "loaded so far");
    assert.equal(findingJumpStep(view("loadingFile", { records: 4 }), 7), "wait", "not loaded yet");
    assert.equal(findingJumpStep(view("filtering", { records: 100 }), 7), "wait", "not filtered yet");
    assert.equal(findingJumpStep(view("ready", { records: 100 }), 7), "hidden");
    assert.equal(findingJumpStep(view("ready", { records: 5 }), 7), "missing");
    assert.equal(findingJumpStep(view("ready", { exact: 1, tableShown: false }), 7), "wait", "its table not shown yet");
    assert.equal(findingJumpStep(view("filtering", { tableShown: false }), 7), "wait");
    for (const status of ["loadFailed", "filterCancelled", "filterFailed", "sourceLost"])
        assert.equal(findingJumpStep(view(status, { records: 100 }), 7), "drop", status);
});

test("a jump to a record of a stream: the records counted are those left, one removed is told so", () => {
    const stream = { status: "ready", tableShown: true, exact: null, records: 100, firstRecord: 1000 };
    assert.equal(findingJumpStep(stream, 1050), "hidden", "past the count of those left, not past the last one");
    assert.equal(findingJumpStep(stream, 1100), "missing");
    assert.equal(findingJumpStep(stream, 999), "trimmed");
    assert.equal(findingJumpStep({ ...stream, status: "filtering" }, 999), "trimmed", "it won't come");
    assert.equal(findingJumpStep({ ...stream, exact: 0 }, 1000), "go");
});

test("the notice of a jump that didn't land on its record", () => {
    assert.equal(jumpNotice("hidden", 1234), "Record 1234 is hidden by the filters");
    assert.equal(jumpNotice("missing", 1234), "The log has no record 1234");
    assert.equal(jumpNotice("trimmed", 1234), "Record 1234 was removed with the earlier ones");
    assert.equal(jumpNotice("trimmed", null), "Removed with the earlier records", "the whole finding");
    assert.equal(jumpNotice("gone", 1), "The finding is gone");
    assert.equal(jumpNotice("fileMissing", 1), "File not found");
});

test("the focus goes back to what had it: by its class, a finding and a session's × by their number too", () => {
    assert.equal(focusSelector(["mcp-sessions"], {}), ".mcp-sessions");
    assert.equal(focusSelector(["mcp-share-switch"], {}), ".mcp-share-switch");
    assert.equal(focusSelector(["mcp-end"], {}), ".mcp-end");
    assert.equal(focusSelector(["mcp-finding", "unavailable"], { finding: "3" }), '.mcp-finding[finding="3"]');
    assert.equal(focusSelector(["mcp-forget"], { number: "2" }), '.mcp-session-row[number="2"] .mcp-forget');
    assert.equal(focusSelector(["mcp-content"], {}), null, "nothing of the page that is made anew");
});

test("the page is made anew only for other content, and not during a press: once it ends", () => {
    const renders = new PageRenders();
    assert.equal(renders.needed("a"), true, "the first time");
    assert.equal(renders.needed("a"), false, "the same content");
    assert.equal(renders.needed("b"), true);
    renders.press();
    assert.equal(renders.needed("c"), false, "a button made anew under the mouse gets no click");
    assert.equal(renders.release(), true, "put off till now");
    assert.equal(renders.needed("c"), true);
    renders.press();
    assert.equal(renders.release(), false, "nothing came meanwhile");
    renders.press();
    renders.needed("d");
    assert.equal(renders.needed("c"), false, "back to what is shown");
    assert.equal(renders.release(), false);
});

test("the renders: content made stale (another language) is made anew though it is the same", () => {
    const renders = new PageRenders();
    renders.needed("a");
    renders.stale();
    assert.equal(renders.needed("a"), true, "the same content, made anew");
    assert.equal(renders.needed("a"), false, "then not");
});

test("updates of a hidden page: none rendered while hidden, the missed ones once shown, once", () => {
    const updates = new HiddenUpdates();
    assert.equal(updates.changed(true), true, "shown: rendered now");
    assert.equal(updates.shownChanged(true), false, "nothing missed");
    assert.equal(updates.changed(false), false, "hidden: not now");
    assert.equal(updates.changed(false), false);
    assert.equal(updates.shownChanged(false), false, "still hidden");
    assert.equal(updates.shownChanged(true), true, "shown: what was missed, once");
    assert.equal(updates.shownChanged(true), false, "then nothing");
    updates.changed(false);
    assert.equal(updates.changed(true), true, "a change while shown renders the missed ones too");
    assert.equal(updates.shownChanged(true), false);
});

test("the scroll anchor: the first row seen and how far into it; kept by its key, the first row if it went", () => {
    const rows = [{ key: "a", top: 0, bottom: 100 }, { key: "b", top: 100, bottom: 400 }, { key: "c", top: 400, bottom: 420 }];
    assert.deepEqual(scrollAnchor(rows, 150), { key: "b", offset: 50 });
    assert.deepEqual(scrollAnchor(rows, 100), { key: "b", offset: 0 }, "a row ended where the view begins is not seen");
    assert.deepEqual(scrollAnchor(rows, 0), { key: "a", offset: 0 });
    assert.equal(scrollAnchor(rows, 500), null, "past them all");
    assert.equal(scrollAnchor([], 0), null);
    assert.equal(scrollAnchor([{ key: "a", top: 50, bottom: 100 }], 10), null, "the view begins above the rows: none");
    const after = [{ key: "b", top: 20, bottom: 320 }, { key: "c", top: 320, bottom: 340 }]; // "a" went
    assert.equal(anchoredTop({ key: "b", offset: 50 }, after), 70, "the same text at the same place");
    assert.equal(anchoredTop({ key: "a", offset: 30 }, after), 20, "gone: the first row left, from its top");
    assert.equal(anchoredTop({ key: "a", offset: 30 }, []), null, "no rows");
    assert.equal(anchoredTop(null, after), null, "no anchor");
});

test("the code to color: the blocks within a screen above and below the view; none while the view has no size", () => {
    const view = { top: 1000, bottom: 1500, height: 500 };
    const boxes = [{ top: 0, bottom: 400 }, { top: 450, bottom: 600 }, { top: 1200, bottom: 1300 },
        { top: 1900, bottom: 2100 }, { top: 2001, bottom: 2100 }];
    assert.deepEqual(codeToColor(view, boxes), [1, 2, 3]);
    assert.deepEqual(codeToColor({ top: 0, bottom: 0, height: 0 }, boxes), [], "hidden: all would count as seen");
});
