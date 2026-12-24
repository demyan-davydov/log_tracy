// What the MCP Server page shows, see resources/mcp-page-model.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { setCatalog } from "../../resources/i18n/i18n.js";
import { summaryOf, pageKind, listItems, listAreas, closedOrConcludedAt, itemGoal, itemState, resultView, itemLine, waitingTasks, canClose, canDismiss, itemTitle, callKey, selectedAfter, clientsLine, clockText, callsOf,
    findingsOf, logsOf, investigationLine, investigationCost, tokensText, charactersPerToken, findingOwner, findingReason, recordLinks, recordsLeft, callText, journalGroups,
    findingJumpStep, jumpNotice, focusSelector, linkClicked, PageRenders, HiddenUpdates, scrollAnchor, anchoredTop, codeToColor, errorPlaceText, errorPlace, errorSpans } from "../../resources/mcp-page-model.js";

const settings = { agentThreads: "half", agentPriority: "low", agentFullSpeed: true, port: 47231 };

test("the summary: failed only when the server is on and not running, then why; running, the agent pool and no port; sharing changes nothing", () => {
    const running = { enabled: true, running: true, port: 47231 };
    const text = more => summaryOf(running, { ...settings, ...more }).text;
    assert.equal(summaryOf(running, settings).failed, false);
    const off = summaryOf({ enabled: false, running: false }, settings);
    assert.equal(off.failed, false);
    assert.notEqual(off.text, text({}));
    assert.equal(summaryOf(null, null).text, off.text, "no server");
    const failed = summaryOf({ enabled: true, running: false, error: "Port 47231 is busy" }, settings);
    assert.equal(failed.failed, true);
    assert.ok(failed.text.includes("Port 47231 is busy"), failed.text);
    const threads = ["half", "max", 1, 3].map(agentThreads => text({ agentThreads }));
    assert.equal(new Set(threads).size, threads.length, "each choice of the threads reads apart");
    assert.ok(threads[3].includes("3"), threads[3]);
    assert.notEqual(text({ agentPriority: "normal" }), text({ agentPriority: "low" }));
    assert.ok(!text({}).includes("47231"), "no port: clients find it themselves");
    assert.equal(summaryOf({ ...running, sharing: true }, settings).text, text({}), "sharing is always on");
});

// Times of a test day, in ms since 1970, local
const at = (hours, minutes) => new Date(2026, 11, 13, hours, minutes).getTime();

const boot = { name: "boot", goal: "why the ECU restarts", created: at(10, 2), lastCallBy: "claude-code 2.1",
    lastCallAt: at(10, 41), running: 0, closing: false };
const net = { ...boot, name: "net", goal: "what drops the link", created: at(9, 50), lastCallBy: "codex 0.9", lastCallAt: at(9, 58) };
const can = { name: "can", goal: "the timeouts", by: "idle", when: at(9, 30), lastCallBy: "codex 0.9", lastCallAt: at(9, 28) };
const call = (id, investigation = "", more = {}) => ({ id, tool: "run_script", client: "codex 0.9", investigation,
    investigationStep: "none", arguments: "", code: "", started: at(10, id), took: 5, state: "done", error: "", task: "none",
    ...more });

test("what the page shows: what the server is for while off with nothing kept, the summary alone while it failed to run, a calm empty view while it runs with no work, else the work", () => {
    const none = { investigations: [], closed: [], findings: [], results: [], journal: [] };
    assert.equal(pageKind(null, none), "summary", "not known yet");
    assert.equal(pageKind({ enabled: false }, none), "off");
    assert.equal(pageKind({ enabled: true, running: false }, none), "summary");
    assert.equal(pageKind({ enabled: true, running: true }, none), "empty");
    assert.equal(pageKind({ enabled: true, running: true }, { ...none, investigations: [boot] }), "work");
    assert.equal(pageKind({ enabled: true, running: true }, { ...none, closed: [can] }), "work");
    assert.equal(pageKind({ enabled: true, running: true }, { ...none, journal: [call(1)] }), "work");
    assert.equal(pageKind({ enabled: false }, { ...none, findings: [{ id: 1 }] }), "work", "the findings outlive the server");
    assert.equal(pageKind({ enabled: false }, { ...none, results: [bootResult] }), "work", "so do the results");
});

test("the list: the findings, the investigations open and closing as created, the closed ones latest first, the calls outside if any", () => {
    const closing = { ...boot, name: "disk", created: at(10, 30), running: 1, closing: true };
    const items = listItems({ investigations: [boot, net, closing], closed: [can, { ...can, name: "disk", by: "user", when: at(10, 50) },
        { ...can, name: "old", by: "model", when: at(9, 40) }], results: [] }, [call(1), call(2, "boot")], new Map());
    assert.deepEqual(items.map(i => i.key), ["findings", "inv:net", "inv:boot", "inv:disk", "inv:old", "inv:can", "outside"]);
    assert.equal(items[3].info.closing, true);
    assert.equal(items[3].closed.by, "user", "closing: open still, closed already");
    assert.equal(items[4].info, null);
    assert.deepEqual(listItems({ investigations: [], closed: [], results: [] }, [call(1, "boot")], new Map()).map(i => i.key), ["findings"],
        "no calls outside: no item");
    const dismissed = new Map([[can.name, closedOrConcludedAt({ closed: can })]]);
    assert.deepEqual(listItems({ investigations: [], closed: [can], results: [] }, [], dismissed).map(i => i.key), ["findings"],
        "a closed one removed from the page");
    assert.deepEqual(listItems({ investigations: [], closed: [{ ...can, when: at(11, 0) }], results: [] }, [], dismissed).map(i => i.key),
        ["findings", "inv:can"], "closed again later: shown again");
});

test("the areas of the list: the findings pinned at the top, the calls outside at the bottom, the investigations between, whatever the order given", () => {
    const item = (key, kind) => ({ key, kind });
    const areas = listAreas([item("outside", "outside"), item("inv:a", "investigation"), item("findings", "findings"),
        item("inv:b", "investigation")]);
    assert.deepEqual(areas.top.map(i => i.key), ["findings"]);
    assert.deepEqual(areas.scrolled.map(i => i.key), ["inv:a", "inv:b"]);
    assert.deepEqual(areas.bottom.map(i => i.key), ["outside"]);
    assert.deepEqual(areas.order.map(i => i.key), ["findings", "inv:a", "inv:b", "outside"], "the arrows go as the screen shows");
    const none = listAreas([item("findings", "findings")]);
    assert.deepEqual([none.scrolled.length, none.bottom.length, none.order.length], [0, 0, 1]);
});

test("the line under an investigation: its program, a result waiting till when, else who called last and when; why it was closed", () => {
    const item = info => ({ key: "inv:" + info.name, kind: "investigation", name: info.name, info, closed: null });
    const now = at(10, 45);
    const none = new Map();
    assert.equal(itemLine(item(boot), none, now), "claude-code 2.1 · 10:41");
    assert.equal(itemLine(item({ ...boot, lastCallBy: "" }), none, now), "unnamed client · 10:41");
    assert.equal(itemLine(item({ ...boot, running: 1 }), none, now), "a program runs");
    const waiting = waitingTasks([call(44, "boot", { task: "waiting", keptUntil: at(10, 54) })]);
    assert.equal(itemLine(item(boot), waiting, now), "an answer waits till 10:54");
    assert.equal(itemLine(item(boot), waiting, at(10, 55)), "claude-code 2.1 · 10:41", "expired: none waits");
    assert.equal(itemLine({ ...item(boot), info: { ...boot, closing: true, running: 1 }, closed: { ...can, by: "user" } }, none, now),
        "closing: a program runs");
    const closed = by => itemLine({ key: "inv:can", kind: "investigation", name: "can", info: null, closed: { ...can, by } }, none, now);
    assert.equal(closed("model"), "closed by the model");
    assert.equal(closed("idle"), "closed: no calls for long");
    assert.equal(closed("sessionEnded"), "closed: its session ended");
    assert.equal(closed("user"), "closed by you");
    assert.equal(closed("later"), "closed", "a reason not known: not the user's");
    assert.equal(itemLine({ key: "findings", kind: "findings" }, none, now), "");
});

test("the results waiting for the client, by investigation, in one pass of the journal: the latest time each waits till", () => {
    const waiting = waitingTasks([call(1, "boot", { task: "waiting", keptUntil: at(10, 54) }), call(2, "net", { task: "fetched" }),
        call(3, "boot", { task: "waiting", keptUntil: at(10, 58) }), call(4, "", { task: "waiting", keptUntil: at(11, 0) })]);
    assert.deepEqual([...waiting], [["boot", at(10, 58)]], "of no investigation: none");
});

test("an investigation is closed by the user while open, not while closing nor once closed", () => {
    const item = (info, closed = null) => ({ key: "inv:boot", kind: "investigation", name: "boot", info, closed });
    assert.equal(canClose(item(boot)), true);
    assert.equal(canClose(item({ ...boot, closing: true }, can)), false);
    assert.equal(canClose(item(null, can)), false);
    assert.equal(canClose({ key: "findings", kind: "findings" }), false);
});

test("an investigation is removed from the page once closed or forgotten, not while open or closing", () => {
    const item = (info, closed, result = null) => ({ key: "inv:boot", kind: "investigation", name: "boot", info, closed, result });
    assert.equal(canDismiss(item(boot, null)), false);
    assert.equal(canDismiss(item({ ...boot, closing: true }, can)), false);
    assert.equal(canDismiss(item(null, can)), true);
    assert.equal(canDismiss(item(null, null, { outcome: "found" })), true, "forgotten, its result left");
    assert.equal(canDismiss({ key: "findings", kind: "findings" }), false);
});

test("the names of the items; the key of a call: its id with its start (the ids begin anew with the server)", () => {
    assert.equal(itemTitle({ key: "findings", kind: "findings" }), "Findings");
    assert.equal(itemTitle({ key: "outside", kind: "outside" }), "Outside investigations");
    assert.equal(itemTitle({ key: "inv:boot", kind: "investigation", name: "boot" }), "boot");
    assert.equal(callKey({ id: 3, started: 1000 }), "3 1000");
});

test("the item selected: kept while there, by its key (an investigation closed stays selected); when it goes, the next; at the start the first open investigation, else the findings", () => {
    const items = keys => keys.map(key => ({ key, kind: key.startsWith("inv:") ? "investigation" : key,
        info: key.startsWith("inv:") && key !== "inv:can" ? {} : null }));
    assert.equal(selectedAfter([], items(["findings", "inv:can", "inv:boot"]), null), "inv:boot", "the first open one");
    assert.equal(selectedAfter([], items(["findings", "inv:can"]), null), "findings", "none open: the findings");
    assert.equal(selectedAfter(items(["findings", "inv:boot"]), items(["findings", "inv:boot", "inv:net"]), "inv:boot"), "inv:boot");
    assert.equal(selectedAfter(items(["findings", "inv:a", "inv:b", "outside"]), items(["findings", "inv:b", "outside"]), "inv:a"),
        "inv:b", "the next");
    assert.equal(selectedAfter(items(["findings", "inv:a"]), items(["findings"]), "inv:a"), "findings", "the last went: the one before");
});

test("the clients: each with the time of its last call, the latest first; none, no line", () => {
    assert.equal(clientsLine([{ client: "claude-code 2.1", lastCall: at(10, 41) }, { client: "", lastCall: at(9, 58) }]),
        "Clients: claude-code 2.1 (10:41) · unnamed client (09:58)");
    assert.equal(clientsLine([]), "");
    assert.equal(clockText(at(9, 5)), "09:05");
});

test("what an item shows: the calls, findings and logs of its investigation; all the findings; the calls outside", () => {
    const journal = [call(1), call(2, "boot"), call(3, "net"), call(4, "boot")];
    const item = { key: "inv:boot", kind: "investigation", name: "boot", info: boot, closed: null };
    assert.deepEqual(callsOf(journal, item).map(c => c.id), [2, 4]);
    assert.deepEqual(callsOf(journal, { key: "outside", kind: "outside" }).map(c => c.id), [1]);
    assert.deepEqual(callsOf(journal, { key: "findings", kind: "findings" }), []);
    const findings = [{ id: 1, investigation: "boot" }, { id: 2, investigation: "" }];
    assert.deepEqual(findingsOf(findings, item).map(f => f.id), [1]);
    assert.deepEqual(findingsOf(findings, { key: "findings", kind: "findings" }).map(f => f.id), [1, 2]);
    const logs = [{ id: 1, path: "/a", investigations: ["boot", "net"] }, { id: 2, path: "/b", investigations: ["net"] }];
    assert.deepEqual(logsOf(logs, item).map(l => l.id), [1]);
});

test("whose a finding is, among all of them: its investigation, the client that added it, when", () => {
    assert.equal(findingOwner({ investigation: "boot", addedBy: "codex 0.9", added: at(10, 41) }), "boot · codex 0.9 · 10:41");
    assert.equal(findingOwner({ investigation: "", addedBy: "", added: at(9, 5) }), "no investigation · unnamed client · 09:05");
});

test("the line of an investigation selected: when made and the last call; of one closed, when, then why", () => {
    assert.equal(investigationLine({ info: boot, closed: null }), "Created 10:02, last call by claude-code 2.1 at 10:41");
    assert.equal(investigationLine({ info: null, closed: { ...can, by: "user" } }), "Last call by codex 0.9 at 09:28, closed by you at 09:30");
    assert.equal(investigationLine({ info: null, closed: { ...can, by: "model" } }), "Last call by codex 0.9 at 09:28, closed by the model at 09:30");
    assert.equal(investigationLine({ info: null, closed: can }), "Last call by codex 0.9 at 09:28, closed at 09:30: no calls for long");
    assert.equal(investigationLine({ info: null, closed: { ...can, by: "sessionEnded" } }), "Last call by codex 0.9 at 09:28, closed at 09:30: its session ended");
    assert.equal(investigationLine({ info: null, closed: { ...can, by: "later" } }), "Last call by codex 0.9 at 09:28, closed at 09:30");
    assert.equal(investigationLine({ info: { ...boot, closing: true }, closed: { ...can, by: "user" } }),
        "Created 10:02, last call by claude-code 2.1 at 10:41, closed by you at 09:30");
});

test("what the calls of an investigation came to: the time, that of the server, an estimate of tokens that grows with the characters, its hint", () => {
    const totals = { spent: 17 * 60_000 + 3000, busy: 100_000, characters: 147_000 };
    const cost = (more = {}) => investigationCost({ info: { ...boot, totals: { ...totals, ...more } }, closed: null });
    const { text, title } = cost();
    assert.ok(text.includes("17min") && text.includes("1min"), text);
    assert.notEqual(cost({ busy: 200_000 }).text, text, "the time of the server is told");
    assert.ok(title);
    assert.equal(investigationCost({ info: null, closed: { ...can, totals } }).text, text, "of a closed one too");
    const short = cost({ spent: 400, busy: 300 }).text;
    assert.equal(short.split("under 1s").length - 1, 2, `both the time and that of the server: ${short}`);
    const tokens = characters => {
        const [, number, unit] = cost({ characters }).text.match(/≈\u00a0([\d.]+)([KM]?)/);
        return Number(number) * ({ K: 1e3, M: 1e6 }[unit] ?? 1);
    };
    assert.ok(tokens(70) > 0 && tokens(70) < 70, "fewer tokens than characters");
    assert.ok(tokens(70) < tokens(14_700) && tokens(14_700) < tokens(147_000));
    assert.equal(investigationCost({ info: boot, closed: null }), null, "no call of it ended");
});

test("what the calls came to takes the plural form of the number of tokens shown: of a thousand and more, that of the thousands", () => {
    setCatalog({ locale: "ru", messages: { "≈\u00a0{tokens} token (estimate)":
        { one: "one {tokens}", few: "few {tokens}", many: "many {tokens}" } } });
    try {
        const of = tokens => investigationCost({ info: { ...boot,
            totals: { spent: 63_000, busy: 1000, characters: Math.round(tokens * charactersPerToken) } }, closed: null }).text;
        const ends = (tokens, end) => assert.ok(of(tokens).endsWith(end), of(tokens));
        ends(21, "one 21");
        ends(2, "few 2");
        ends(5, "many 5");
        ends(1001, `many ${tokensText(1001)}`); // shown 1K: not the form of 1001
        ends(4202, `many ${tokensText(4202)}`);
    } finally {
        setCatalog(null);
    }
});

test("tokensText: the number up to a thousand, K with a tenth below ten thousands, then K, M from a million", () => {
    assert.equal(tokensText(999), "999");
    assert.equal(tokensText(1000), "1K");
    assert.equal(tokensText(4249), "4.2K");
    assert.equal(tokensText(9960), "10K");
    assert.equal(tokensText(42_400), "42K");
    assert.equal(tokensText(999_600), "1M");
    assert.equal(tokensText(1_250_000), "1.3M");
});

test("a finding leads to its records, or says why not: each state with a reason of its own", () => {
    assert.equal(findingReason("tab"), null);
    assert.equal(findingReason("open"), null);
    const reasons = ["formatDiffers", "fileChanged", "fileMissing", "streamClosed", "trimmed"].map(findingReason);
    assert.ok(reasons.every(reason => reason));
    assert.equal(new Set(reasons).size, reasons.length, reasons.join("; "));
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
    assert.deepEqual(callText({ started, took: 12, state: "done" }), { time: "09:05:07", took: "12 ms", error: "", task: "", stateMark: "done" });
    assert.equal(callText({ started, took: 2500, state: "done" }).took, "2.5 s");
    assert.equal(callText({ started, took: 0, state: "running" }).took, "");
    assert.equal(callText({ started, took: 3, state: "cancelled" }).took, "");
    assert.deepEqual(callText({ started, took: 3, state: "failed", error: "no log with id 7" }),
        { time: "09:05:07", took: "", error: "no log with id 7", task: "", stateMark: "failed" });
});

test("the mark of a call after its tool: running, done, failed or cancelled", () => {
    const started = new Date(2026, 10, 13, 9, 5, 7).getTime();
    assert.equal(callText({ started, took: 0, state: "running" }).stateMark, "running");
    assert.equal(callText({ started, took: 12, state: "done" }).stateMark, "done");
    assert.equal(callText({ started, took: 3, state: "failed", error: "e" }).stateMark, "failed");
    assert.equal(callText({ started, took: 3, state: "cancelled" }).stateMark, "cancelled");
});

test("a call that became a task of MCP: running as one, its result waiting for the client till a time, fetched, or let go unfetched", () => {
    const started = at(10, 41), now = at(10, 45);
    assert.equal(callText({ started, took: 0, state: "running", task: "running" }, now).task, "task");
    const waiting = { started, took: 2500, state: "done", task: "waiting", keptUntil: at(10, 54) };
    assert.equal(callText(waiting, now).task, "waits for the client till 10:54");
    assert.equal(callText(waiting, at(10, 54)).task, "not fetched, deleted");
    assert.equal(callText({ ...waiting, task: "dropped" }, at(10, 45)).task, "not fetched, deleted", "let go before its time");
    assert.equal(callText({ ...waiting, task: "fetched" }, now).task, "fetched");
    assert.equal(callText({ ...waiting, task: "none" }, now).task, "");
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
    const [told] = journalGroups([call(1, "opens"), call(2, "closes"), call(3, "concludes"), call(4)]);
    assert.deepEqual(told.marks, ["", "closing", "", "afterClose"], "a result set after the close was taken");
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
    assert.equal(findingJumpStep(view("ready", { records: 100, unshown: 93 }), 7), "wait",
        "a sorted log that grows: loaded, its rows come with the next batch");
    assert.equal(findingJumpStep(view("ready", { records: 100, unshown: 92 }), 7), "hidden", "in the order: the filters hide it");
    assert.equal(findingJumpStep(view("ready", { records: 100, unshown: 100 }), 100), "missing");
    assert.equal(findingJumpStep(view("ready", { exact: 1, tableShown: false }), 7), "wait", "its table not shown yet");
    assert.equal(findingJumpStep(view("filtering", { tableShown: false }), 7), "wait");
    for (const status of ["loadFailed", "filterCancelled", "filterFailed", "sourceLost"])
        assert.equal(findingJumpStep(view(status, { records: 100 }), 7), "drop", status);
});

test("a jump to a range: goes once its last record has a row too, or once the view is ready (the last one hidden)", () => {
    const view = (status, more) => ({ status, tableShown: true, exact: 7, exactLast: null, records: 8, ...more });
    assert.equal(findingJumpStep(view("loadingFile"), 7, 500), "wait", "the end not loaded yet: the range would be cut");
    assert.equal(findingJumpStep(view("filtering"), 7, 500), "wait", "the end not filtered yet");
    assert.equal(findingJumpStep(view("loadingFile", { exactLast: 300 }), 7, 500), "go", "its end is there");
    assert.equal(findingJumpStep(view("ready", { records: 1000 }), 7, 500), "go", "ready: its end is hidden");
    assert.equal(findingJumpStep(view("ready", { records: 100, unshown: 10 }), 85, 95), "wait",
        "a sorted log that grows: the end of the range comes with the next batch");
    assert.equal(findingJumpStep(view("ready", { records: 100, unshown: 10 }), 85, 89), "go", "its end is in the order: hidden");
    assert.equal(findingJumpStep(view("ready", { records: 100, unshown: 10 }), 85, 500), "wait", "past the log: up to its last record");
    assert.equal(findingJumpStep(view("ready", { records: 100, firstRecord: 1000, unshown: 10 }), 1085, 1095), "wait");
    assert.equal(findingJumpStep(view("loadingFile"), 7, 7), "go", "one record: as before");
    assert.equal(findingJumpStep(view("loadingFile"), 7), "go", "no end: one record");
});

test("a jump to a record of a stream: the records counted are those left, one removed is told so", () => {
    const stream = { status: "ready", tableShown: true, exact: null, records: 100, firstRecord: 1000 };
    assert.equal(findingJumpStep(stream, 1050), "hidden", "past the count of those left, not past the last one");
    assert.equal(findingJumpStep(stream, 1100), "missing");
    assert.equal(findingJumpStep(stream, 999), "trimmed");
    assert.equal(findingJumpStep({ ...stream, status: "filtering" }, 999), "trimmed", "it won't come");
    assert.equal(findingJumpStep({ ...stream, exact: 0 }, 1000), "go");
});

test("the notice of a jump that didn't land on its record: one of its own for each failure, those about the record name it", () => {
    const ofRecord = ["hidden", "missing", "trimmed"].map(step => jumpNotice(step, 1234));
    assert.ok(ofRecord.every(notice => notice.includes("1234")), ofRecord.join("; "));
    const notices = [...ofRecord, jumpNotice("gone", 1), jumpNotice("fileMissing", 1)];
    assert.ok(notices.every(notice => notice));
    assert.equal(new Set(notices).size, notices.length, notices.join("; "));
    assert.equal(jumpNotice("fileMissing", 1), findingReason("fileMissing"), "else: why the finding leads nowhere");
});

test("the focus goes back to what had it: by its class, the × and the stop of an item by its key", () => {
    assert.equal(focusSelector(["mcp-items"], {}), ".mcp-items");
    assert.equal(focusSelector(["mcp-configure"], {}), ".mcp-configure");
    assert.equal(focusSelector(["mcp-close-investigation"], { item: "inv:can" }), '.mcp-item[item="inv:can"] .mcp-close-investigation');
    assert.equal(focusSelector(["mcp-dismiss"], { item: "inv:can" }), '.mcp-item[item="inv:can"] .mcp-dismiss');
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

test("the page's content lost (made anew): rendered once shown, though nothing of the server changed", () => {
    const updates = new HiddenUpdates();
    updates.lost();
    assert.equal(updates.shownChanged(false), false, "still hidden");
    assert.equal(updates.shownChanged(true), true, "shown: rendered, once");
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

test("the code to color: the blocks in the view and near it, not those far from it; none while the view has no size", () => {
    const view = { top: 1000, bottom: 1500, height: 500 };
    const block = top => ({ top, bottom: top + 5 });
    const boxes = [block(-50_000), block(view.top - 20), block(view.top + 100), block(view.bottom + 10), block(50_000)];
    assert.deepEqual(codeToColor(view, boxes), [1, 2, 3]);
    assert.deepEqual(codeToColor({ top: 0, bottom: 0, height: 0 }, [block(0)]), [], "hidden: all would count as seen");
});

test("a press on a link and its release: a click on the same link moved no farther than the slop, else a drag", () => {
    const link = {}, other = {};
    const press = { link, x: 10, y: 20 };
    const slop = 10;
    const moved = (dx, dy, to = link) => ({ link: to, x: press.x + dx, y: press.y + dy });
    const clicked = release => linkClicked(press, release, slop);
    assert.equal(clicked(moved(0, 0)), true);
    assert.equal(clicked(moved(0.6 * slop, 0.8 * slop)), true, "as far as the slop");
    assert.equal(clicked(moved(0.8 * slop, 0.8 * slop)), false, "farther, though on neither axis: text selected");
    assert.equal(clicked(moved(0, 0, other)), false, "released on another link");
    assert.equal(clicked(moved(0, 0, null)), false, "released off the link");
    assert.equal(linkClicked(null, moved(0, 0)), false, "pressed off any link");
    assert.equal(linkClicked(press, moved(1, 0)), true, "by default too a hand may shake");
    assert.equal(linkClicked(press, moved(200, 0)), false, "by default too a far move is a drag");
});

test("errorPlaceText and errorPlace: the place the engine tells for a failed call, as the text the code block carries; none otherwise", () => {
    assert.equal(errorPlaceText({ state: "failed", errorLine: 2, errorColumn: 18 }), "2:18");
    assert.equal(errorPlaceText({ state: "failed", errorLine: 7, errorColumn: 0 }), "7:0");
    assert.equal(errorPlaceText({ state: "failed", errorLine: 0, errorColumn: 0 }), "", "a timeout has none");
    assert.equal(errorPlaceText({ state: "failed" }), "", "a journal of an older shape");
    assert.equal(errorPlaceText({ state: "done", errorLine: 2, errorColumn: 3 }), "");
    assert.deepEqual(errorPlace("2:18"), { line: 2, column: 18 });
    assert.deepEqual(errorPlace("7:0"), { line: 7, column: 0 });
    assert.equal(errorPlace(""), null);
    assert.equal(errorPlace("0:3"), null);
    assert.equal(errorPlace("x"), null);
    assert.equal(errorPlace(undefined), null);
});

test("errorSpans: the line of the error and its character as offsets in the code; null where the place is not in it", () => {
    const code = "const a = 1;\nreturn a.where(1);\n";
    // line 2 starts at 13, column 10 is the `w` of `where`
    assert.deepEqual(errorSpans(code, { line: 2, column: 10 }), { line: [13, 31], char: [22, 23] });
    // no column: the line only
    assert.deepEqual(errorSpans(code, { line: 1, column: 0 }), { line: [0, 12], char: null });
    // a column past the end of its line (the end of the line itself is a place of an error): the line only
    assert.deepEqual(errorSpans(code, { line: 1, column: 13 }), { line: [0, 12], char: null });
    assert.equal(errorSpans(code, { line: 9, column: 1 }), null);
    assert.equal(errorSpans("", { line: 1, column: 1 }), null);
    assert.equal(errorSpans(code, null), null);
});

test("errorSpans: \\r\\n ends a line, \\v and \\f don't; the column counts characters, the offsets are UTF-16 units", () => {
    assert.deepEqual(errorSpans("a\r\nbc", { line: 2, column: 2 }), { line: [3, 5], char: [4, 5] });
    assert.deepEqual(errorSpans("a\v\fb\nc", { line: 1, column: 4 }), { line: [0, 4], char: [3, 4] });
    // "😀" is one character and two units: the column 3 is `x`, the offset 3
    assert.deepEqual(errorSpans("😀;x", { line: 1, column: 3 }), { line: [0, 4], char: [3, 4] });
    assert.deepEqual(errorSpans("😀;x", { line: 1, column: 1 }), { line: [0, 4], char: [0, 2] });
});

// A result of the investigation boot, as backend.mcpResults() gives it
const bootResult = { investigation: "boot", goal: "why it restarts", question: "why it restarts", outcome: "found",
    answer: "The watchdog", conclusions: [], hypotheses: [], checked: ["the starts"], unchecked: [],
    client: "claude-code 2.1", when: at(10, 40), wentOn: false };

test("listItems: a result goes with its investigation, open or closed; of one the server knows no more it is an item of its own", () => {
    const closedCan = { ...bootResult, investigation: "can", when: at(9, 0) };
    const old = { ...bootResult, investigation: "old", goal: "an old goal", when: at(9, 45) };
    const items = listItems({ investigations: [boot], closed: [can], results: [closedCan, old, bootResult] }, [], new Map());
    assert.deepEqual(items.map(i => i.key), ["findings", "inv:boot", "inv:old", "inv:can"], "the closed and the known no more, the latest first");
    assert.equal(items[1].result, bootResult);
    assert.equal(items[3].result, closedCan);
    const left = items[2];
    assert.ok(!left.info && !left.closed && left.result === old);
    assert.deepEqual(items.map(itemState), ["", "open", "forgotten", "closed"]);
    assert.equal(itemState({ kind: "investigation", info: { ...boot, closing: true }, closed: can }), "closing");
    assert.equal(itemGoal(left), "an old goal");
    assert.equal(itemGoal(items[1]), boot.goal);
    assert.equal(itemGoal(items[3]), can.goal);
    assert.equal(investigationLine(left), "Result set by claude-code 2.1 at " + clockText(old.when), "nothing else is known of it");
    assert.equal(investigationCost(left), null);
    assert.equal(canClose(left), false);
    assert.equal(listItems({ investigations: [boot], closed: [], results: [] }, [], new Map())[1].result, null);
});

test("listItems: an investigation removed from the list stays away with its result, till it is closed or gets a result later", () => {
    const result = { ...bootResult, investigation: "can", when: can.when + 1000 };
    const [, item] = listItems({ investigations: [], closed: [can], results: [result] }, [], new Map());
    const dismissed = new Map([["can", closedOrConcludedAt(item)]]);
    const keys = (closed, results) => listItems({ investigations: [], closed, results }, [], dismissed).map(i => i.key);
    assert.deepEqual(keys([can], [result]), ["findings"]);
    assert.deepEqual(keys([], [result]), ["findings"], "the server started again: its result alone doesn't bring it back");
    assert.deepEqual(keys([], [{ ...result, when: result.when + 1 }]), ["findings", "inv:can"], "a new result");
    assert.deepEqual(keys([{ ...can, when: result.when + 1 }], [result]), ["findings", "inv:can"], "closed again");
});

test("itemLine: the outcome of the result, open or closed; what goes on now first; none of a result maybe of the past", () => {
    const none = new Map(), now = at(10, 50);
    const line = (more, result = bootResult, waiting = none) => itemLine({ key: "inv:boot", kind: "investigation", name: "boot",
        info: null, closed: null, ...more, result }, waiting, now);
    assert.equal(line({ info: boot }), "answer found · 10:40");
    assert.equal(line({ closed: can }), "answer found · 10:40");
    assert.equal(line({}), "answer found · 10:40", "known no more");
    assert.equal(line({ info: boot }, { ...bootResult, outcome: "suspected" }), "suspicions · 10:40");
    assert.equal(line({ info: boot }, { ...bootResult, outcome: "nothing_found" }), "nothing found · 10:40");
    assert.equal(line({ info: boot }, { ...bootResult, outcome: "not_enough_data" }), "not enough data · 10:40");
    assert.equal(line({ info: { ...boot, running: 1 } }), "a program runs");
    assert.equal(line({ info: boot }, bootResult, new Map([["boot", at(10, 54)]])), "an answer waits till 10:54");
    const past = { ...bootResult, wentOn: true };
    assert.equal(line({ info: boot }, past), "claude-code 2.1 · 10:41");
    assert.equal(line({ closed: { ...can, by: "model" } }, past), "closed by the model");
    assert.equal(line({}, past), "its result may be out of date", "known no more: nobody closed it");
});

test("resultView: its outcome and when, the question if it is not the goal shown, how sure each conclusion is and its findings", () => {
    const findings = [{ id: 1, jump: "open", investigation: "boot" }, { id: 2, jump: "fileMissing", investigation: "other" }];
    const result = { ...bootResult, conclusions: [
        { statement: "It bit", confidence: "proven", findings: [1, 2], against: [7], doubts: "no kick seen" },
        { statement: "A bad config", confidence: "guess", findings: [], against: [1], doubts: "" }],
        hypotheses: [{ statement: "the power", status: "rejected", why: "it is steady" }, { statement: "heat", status: "undecided", why: "" }],
        unchecked: ["the kernel"] };
    const item = { kind: "investigation", name: "boot", info: { ...boot, goal: result.goal }, closed: null, result };
    const view = resultView(item, findings);
    assert.deepEqual([view.time, view.outcome], ["10:40", "answer found"]);
    assert.equal(view.past, "");
    assert.equal(view.question, "", "the goal is in the head of the item");
    assert.equal(view.answer, "The watchdog");
    const [one, two] = findings;
    assert.deepEqual(view.conclusions, [
        { statement: "It bit", confidence: "proven", doubts: "no kick seen", findings: [
            { id: 1, place: "0", against: false, finding: one, reason: null },
            { id: 2, place: "1", against: false, finding: two, reason: findingReason("fileMissing") },
            { id: 7, place: "2", against: true, finding: null, reason: "This finding was removed" }] },
        { statement: "A bad config", confidence: "a guess", doubts: "", findings: [
            { id: 1, place: "3", against: true, finding: one, reason: null }] }], "each has a place of its own, of the same finding too");
    assert.deepEqual(view.lists, [{ title: "Hypotheses rejected", items: [{ text: "the power", note: "it is steady" }] },
        { title: "Hypotheses undecided", items: [{ text: "heat", note: "" }] }, { title: "Checked", items: [{ text: "the starts", note: "" }] },
        { title: "Not checked", items: [{ text: "the kernel", note: "" }] }]);

    const again = resultView({ ...item, info: { ...boot, goal: "another goal" }, result: { ...result, wentOn: true } }, findings);
    assert.equal(again.question, "why it restarts", "made again under the name: the result answers the goal before");
    assert.equal(again.past, "The investigation went on since: the result may be out of date");
    assert.equal(resultView({ ...item, result: null }, findings), null);
    assert.equal(resultView({ kind: "findings", key: "findings" }, findings), null);
});
