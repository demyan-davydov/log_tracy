// What the MCP Server page shows, see resources/mcp-page-model.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { summaryOf, sessionTitle, sessionStatus, selectedAfter, pageKind, findingReason, recordLinks, recordsLeft, callText, journalGroups,
    findingJumpStep, jumpNotice, focusSelector, PageRenders } from "../../resources/mcp-page-model.js";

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

test("the journal grouped by task: a block where its first call was, calls of no task apart, a task made again after its close a new block", () => {
    // taskStep: what the backend says the call did to its task ("opens", "closes" once answered without an error)
    const call = (id, task = "", taskStep = "none") => ({ id, tool: "t", task, taskStep, state: "done", arguments: "",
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
        call(9, "net"), // refused (no task, or its name still taken): of the task closed
        call(10, "net", "opens"),
        call(11, "old"), // made before the first call the journal keeps
    ];
    const groups = journalGroups(journal);
    assert.deepEqual(groups.map(g => g.kind === "call" ? g.call.id : `${g.name}:${g.calls.map(c => c.id).join(",")}:${g.closed}`),
        [1, "boot:2,3,6:false", "net:4,7,8,9:true", 5, "net:10:false", "old:11:false"]);
    assert.deepEqual(journalGroups([]), []);
});

test("the calls of a task: its close marked, those after it refused (greyed), a run begun before it not", () => {
    const call = (id, taskStep = "none") => ({ id, tool: "t", task: "boot", taskStep, state: "done", arguments: "",
        started: 0, took: 1 });
    const [block] = journalGroups([call(1, "opens"), call(2), call(3, "closes"), call(4), call(5, "closes")]);
    assert.deepEqual(block.calls.map(c => c.id), [1, 2, 3, 4, 5]);
    assert.deepEqual(block.marks, ["", "", "closing", "afterClose", "afterClose"], "a second close closed nothing");
    const [open] = journalGroups([call(1, "opens"), call(2)]);
    assert.deepEqual(open.marks, ["", ""], "an open task marks nothing");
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
