// The calls of the backend, see resources/backend.js: each one is the xcall of
// its name with its arguments, and JSON results come parsed, with the value of
// "nothing" when the backend gives none.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";

const calls = [];
let answer = undefined;
globalThis.Window = { this: { xcall: (...args) => { calls.push(args); return answer; } } };
const backend = await import("../../resources/backend.js");

function callOf(run, result) {
    calls.length = 0;
    answer = result;
    const value = run();
    assert.equal(calls.length, 1, "one xcall");
    return { call: calls[0], value };
}

test("a call is the xcall of its name, the document first", () => {
    assert.deepEqual(callOf(() => backend.setAnchor(3, 42, true), true),
        { call: ["setAnchor", 3, 42, true], value: true });
    assert.deepEqual(callOf(() => backend.reorderTab(5, 0)).call, ["reorderTab", 5, 0]);
    assert.deepEqual(callOf(() => backend.processDocuments()).call, ["processDocuments"]);
    assert.deepEqual(callOf(() => backend.setDocumentShown(true)).call, ["setDocumentShown", true]);
    assert.deepEqual(callOf(() => backend.settingsChanged()).call, ["settingsChanged"]);
    assert.deepEqual(callOf(() => backend.removeRecentFile("/a.log"), true),
        { call: ["removeRecentFile", "/a.log"], value: true });
    assert.deepEqual(callOf(() => backend.removeRecentFolder("/logs")).call, ["removeRecentFolder", "/logs"]);
    assert.deepEqual(callOf(() => backend.isFolder("/logs"), true), { call: ["isFolder", "/logs"], value: true });
    assert.deepEqual(callOf(() => backend.showInFolder("/a.log"), ""), { call: ["showInFolder", "/a.log"], value: "" });
    assert.deepEqual(callOf(() => backend.isFile("/a.log"), true), { call: ["isFile", "/a.log"], value: true });
    const query = [{ text: "a", kind: "text", matchCase: true }];
    assert.deepEqual(callOf(() => backend.removeSearch(3, query), true),
        { call: ["removeSearch", 3, JSON.stringify(query)], value: true });
    assert.equal(callOf(() => backend.removeSearch(3, query), false).value, false);
    const kept = [{ text: "a", kind: "text", matchCase: true, color: 3 }];
    assert.deepEqual(callOf(() => backend.cancelSearchView(3), JSON.stringify(kept)),
        { call: ["cancelSearchView", 3], value: kept });
    assert.equal(callOf(() => backend.cancelSearchView(3), "").value, null, "nothing dropped");
});

test("the names of the variables of the least widths come parsed, none when the backend gives none", () => {
    assert.deepEqual(callOf(() => backend.logTableMinWidthNames(), `["column-min-width"]`),
        { call: ["logTableMinWidthNames"], value: ["column-min-width"] });
    assert.deepEqual(callOf(() => backend.logTableMinWidthNames()).value, []);
});

test("JSON results come parsed", () => {
    assert.deepEqual(callOf(() => backend.recentFiles(), `[{"path": "/a.log"}]`).value, [{ path: "/a.log" }]);
    assert.deepEqual(callOf(() => backend.recentFolders(), `[{"path": "/logs"}]`),
        { call: ["getRecentFolders"], value: [{ path: "/logs" }] });
    assert.deepEqual(callOf(() => backend.filters(3), `{"sets": []}`).value, { sets: [] });
    assert.deepEqual(callOf(() => backend.likeValues("a 1"), `[{"from":2,"to":3}]`),
        { call: ["getLikeValues", "a 1"], value: [{ from: 2, to: 3 }] });
    assert.deepEqual(callOf(() => backend.likeText(3, 7), "a 1"), { call: ["getLikeText", 3, 7], value: "a 1" });
    const lists = { pinned: [[]], searched: [], canPin: true, pinnedMax: 30 };
    assert.deepEqual(callOf(() => backend.searchHistory(3), JSON.stringify(lists)).value, lists);
    assert.deepEqual(callOf(() => backend.searchHistory(3)).value, { pinned: [], searched: [], canPin: false, pinnedMax: 0 });
    assert.deepEqual(callOf(() => backend.setSearchPinned(3, [{ text: "a" }], true), true),
        { call: ["setSearchPinned", 3, `[{"text":"a"}]`, true], value: true });
    assert.deepEqual(callOf(() => backend.documentInfo(3), `{"records": 5}`),
        { call: ["getDocumentInfo", 3], value: { records: 5 } });
    assert.deepEqual(callOf(() => backend.timeRange(3), `{"ms": 5}`),
        { call: ["getTimeRange", 3], value: { ms: 5 } });
    assert.deepEqual(callOf(() => backend.statistics(3), `{"quick": {}}`),
        { call: ["getStatistics", 3], value: { quick: {} } });
    assert.deepEqual(callOf(() => backend.viewCounts(3), `{"total": 5}`),
        { call: ["getViewCounts", 3], value: { total: 5 } });
    assert.deepEqual(callOf(() => backend.attachments(3), `[{"id": 0}]`),
        { call: ["getAttachments", 3], value: [{ id: 0 }] });
});

test("the read of the text of an attachment starts: its number, or why it can't, comes parsed", () => {
    assert.deepEqual(callOf(() => backend.startAttachmentText(3, 1), `{"read": 2}`),
        { call: ["startAttachmentText", 3, 1], value: { read: 2 } });
    assert.deepEqual(callOf(() => backend.startAttachmentText(3, 1), `{"error": "no such file in the log"}`).value,
        { error: "no such file in the log" });
});

test("an attachment is saved in the background where the script says; why it can't start comes back", () => {
    assert.deepEqual(callOf(() => backend.startSaveAttachment(3, 1, "/tmp/a.bin"), ""),
        { call: ["startSaveAttachment", 3, 1, "/tmp/a.bin"], value: "" });
    assert.equal(callOf(() => backend.startSaveAttachment(3, 1, "/tmp/a.bin"), "a file is being saved already").value,
        "a file is being saved already");
    assert.deepEqual(callOf(() => backend.cancelAttachmentSave(), undefined).call, ["cancelAttachmentSave"]);
});

test("the serial ports of the machine come parsed, none when the backend gives none", () => {
    assert.deepEqual(callOf(() => backend.serialPorts(), `["COM3"]`),
        { call: ["getSerialPorts"], value: ["COM3"] });
    assert.deepEqual(callOf(() => backend.serialPorts(), "").value, []);
});

test("the version of the application comes as it is, an empty one when the backend gives none", () => {
    assert.deepEqual(callOf(() => backend.appVersion(), "1.2.3"), { call: ["getAppVersion"], value: "1.2.3" });
    assert.equal(callOf(() => backend.appVersion(), undefined).value, "");
});

test("the MCP section of Settings: its settings, the commands, a port checked, a new token", () => {
    assert.deepEqual(callOf(() => backend.mcpSettings(), `{"port": 47231}`),
        { call: ["getMcpSettings"], value: { port: 47231 } });
    assert.deepEqual(callOf(() => backend.mcpConnect(47231, "t"), `{"stdio": "s"}`),
        { call: ["getMcpConnect", 47231, "t"], value: { stdio: "s" } });
    assert.deepEqual(callOf(() => backend.checkMcpPort(80), undefined), { call: ["checkMcpPort", 80], value: "" });
    assert.deepEqual(callOf(() => backend.newMcpToken(), "abc"), { call: ["newMcpToken"], value: "abc" });
    assert.equal(callOf(() => backend.mcpSettings(), "").value, null);
});

test("the MCP Server page: its state", () => {
    assert.deepEqual(callOf(() => backend.mcpState(), `{"logs": []}`), { call: ["getMcpState"], value: { logs: [] } });
    assert.equal(callOf(() => backend.mcpState(), "").value, null);
});

test("the findings and the journal of the MCP server; an investigation closed; a jump to a finding", () => {
    assert.deepEqual(callOf(() => backend.mcpFindings(), `[{"id": 1}]`), { call: ["getMcpFindings"], value: [{ id: 1 }] });
    assert.deepEqual(callOf(() => backend.mcpFindings(), "").value, []);
    assert.deepEqual(callOf(() => backend.mcpResults(), `[{"investigation": "boot"}]`),
        { call: ["getMcpResults"], value: [{ investigation: "boot" }] });
    assert.deepEqual(callOf(() => backend.mcpResults(), "").value, []);
    assert.deepEqual(callOf(() => backend.mcpJournal(), `[{"id": 1}]`), { call: ["getMcpJournal"], value: [{ id: 1 }] });
    assert.deepEqual(callOf(() => backend.mcpJournal(), "").value, []);
    assert.deepEqual(callOf(() => backend.closeMcpInvestigation("boot"), true),
        { call: ["closeMcpInvestigation", "boot"], value: true });
    assert.deepEqual(callOf(() => backend.goToMcpFinding(5), `{"docId": 7}`),
        { call: ["goToMcpFinding", 5], value: { docId: 7 } });
    assert.deepEqual(callOf(() => backend.goToMcpFinding(5), "").value, { refused: "gone" });
    assert.deepEqual(callOf(() => backend.setMcpSharing(1), undefined).call, ["setMcpSharing", true]);
});

test("no answer gives the value of nothing", () => {
    assert.deepEqual(callOf(() => backend.recentFiles(), "").value, []);
    assert.deepEqual(callOf(() => backend.columns(3), undefined).value, []);
    assert.equal(callOf(() => backend.filters(3), "").value, null);
    assert.equal(callOf(() => backend.documentInfo(3), "null").value, null);
    assert.equal(callOf(() => backend.timeRange(3), "null").value, null);
    assert.deepEqual(callOf(() => backend.attachments(3), "").value, []);
    assert.equal(callOf(() => backend.settings(), "").value, null);
    assert.equal(callOf(() => backend.workspaceInfo(), undefined).value, null);
});

test("the quick filters go as one; the count for the statistics is asked for", () => {
    assert.deepEqual(callOf(() => backend.setQuickFilters(3, { hiddenLevels: ["info"] }), undefined),
        { call: ["setQuickFilters", 3, `{"hiddenLevels":["info"]}`], value: "" });
    assert.deepEqual(callOf(() => backend.wantStatistics(3, true)).call, ["wantStatistics", 3, true]);
});

test("JSON arguments are sent as text", () => {
    assert.deepEqual(callOf(() => backend.startChipSearch(3, [{ text: "x" }]), "").call,
        ["startChipSearch", 3, `[{"text":"x"}]`]);
    assert.deepEqual(callOf(() => backend.setColumnLayouts({ dlt: [] })).call, ["setColumnLayouts", `{"dlt":[]}`]);
    assert.deepEqual(callOf(() => backend.setMcpSettings({ port: 47231 })).call, ["setMcpSettings", `{"port":47231}`]);
    assert.deepEqual(callOf(() => backend.addFilterRule(3, 1, { name: "r" }), "").call,
        ["addFilterRule", 3, 1, `{"name":"r"}`]);
});

test("a message of the backend is \"\" when there is none", () => {
    assert.equal(callOf(() => backend.newFilterSet(3), undefined).value, "");
    assert.equal(callOf(() => backend.retryDocument(3), "gone").value, "gone");
    assert.deepEqual(callOf(() => backend.renameFilterSet(3, 1, "Errors"), undefined),
        { call: ["renameFilterSet", 3, 1, "Errors"], value: "" });
});

test("reopenAs and openFile with a format: the format is sent, the failure names the one picked", () => {
    assert.deepEqual(callOf(() => backend.reopenAs(3, "dlt"), 3).call, ["reopenAs", 3, "dlt"]);
    assert.deepEqual(callOf(() => backend.reopenAs(3, "dlt"), 3).value, { docId: 3 }, "the same document");
    assert.deepEqual(callOf(() => backend.reopenAs(3, "dlt"), 8).value, { docId: 8 }, "another one: the panel moves to it");
    assert.deepEqual(callOf(() => backend.reopenAs(3, ""), "gone").value, { error: "gone" }, "why it can't be");
    assert.deepEqual(callOf(() => backend.openFileAs("/a.log", "dlt"), 4).call, ["openFileAs", "/a.log", "dlt"]);
    assert.deepEqual(callOf(() => backend.openFileAs("/a.log", ""), 4).call, ["openFileAs", "/a.log", ""],
        "detected again is its own call, not 'as it was last time'");
    assert.deepEqual(callOf(() => backend.openFile("/a.log"), 4).call, ["openFile", "/a.log"]);
    assert.deepEqual(callOf(() => backend.formats(), `[{"id": "dlt", "name": "DLT", "shortName": "DLT"}]`).value,
        [{ id: "dlt", name: "DLT", shortName: "DLT" }]);
});

test("openFile: the id of the document, or why the file can't be opened", () => {
    assert.deepEqual(callOf(() => backend.openFile("/a.log"), 4).value, { docId: 4 });
    assert.deepEqual(callOf(() => backend.openFile("/b.log"), `{"path": "/b.log", "error": "gone"}`).value,
        { failure: { path: "/b.log", error: "gone" } });
    assert.deepEqual(callOf(() => backend.openFile("/c.log"), "not json").value,
        { failure: { path: "/c.log", error: "not json" } }, "a plain message is the error");
});

test("an archive opened is listed: how far it got is asked, its listing can be stopped", () => {
    assert.deepEqual(callOf(() => backend.openFile("file:///a.zip"), `{"listing":true,"archive":"/a.zip"}`).value,
        { listing: true, archive: "/a.zip" }, "by the path the backend lists it by");
    assert.deepEqual(callOf(() => backend.openFileAs("/a.zip", "dlt"), `{"listing":true}`).value,
        { listing: true, archive: "/a.zip" }, "none told: the path given");
    assert.deepEqual(callOf(() => backend.archiveListing("/a.zip"), `{"done":0.5}`),
        { call: ["archiveListing", "/a.zip"], value: { done: 0.5 } });
    assert.deepEqual(callOf(() => backend.archiveListing("/a.zip")).value, { ended: true },
        "no answer: ended, the window of progress closes");
    assert.deepEqual(callOf(() => backend.cancelArchive("/a.zip")).call, ["cancelArchive", "/a.zip"]);
});

test("results that are no JSON objects keep their shape", () => {
    assert.equal(callOf(() => backend.filterRule(3, 0, 1), "null").value, null, "no such rule");
    assert.equal(callOf(() => backend.checkFilterRuleJson(3, { name: "r" }), `{"error": ""}`).value,
        `{"error": ""}`, "as text: the rule editor window parses it");
});

test("the menu of the window: whether it is drawn, by which platform, its menus", () => {
    const menu = { drawn: true, platform: "windows",
        menus: [{ label: "File", items: [{ command: "file.open", label: "Open File..." }] }] };
    assert.deepEqual(callOf(() => backend.menu(), JSON.stringify(menu)), { call: ["getMenu"], value: menu });
    assert.deepEqual(callOf(() => backend.menu(), "").value, { drawn: false, platform: "mac", menus: [] });
});

test("the files to open at start", () => {
    assert.deepEqual(callOf(() => backend.startFiles(), `["/logs/a.dlt"]`),
        { call: ["getStartFiles"], value: ["/logs/a.dlt"] });
    assert.deepEqual(callOf(() => backend.startFiles(), undefined).value, []);
});

test("the languages of the translations and the catalog a language takes", () => {
    assert.deepEqual(callOf(() => backend.languages(), `[{"locale": "ru", "name": "Русский"}]`),
        { call: ["getLanguages"], value: [{ locale: "ru", name: "Русский" }] });
    assert.deepEqual(callOf(() => backend.languages(), undefined).value, []);
    assert.deepEqual(callOf(() => backend.useLanguage("ru-RU"), `{"locale": "ru", "messages": {}}`),
        { call: ["useLanguage", "ru-RU"], value: { locale: "ru", messages: {} } });
    assert.equal(callOf(() => backend.useLanguage("de"), undefined).value, null, "none: the english source");
});

test("a FIBEX is loaded and unloaded, the error for the user comes back", () => {
    assert.deepEqual(callOf(() => backend.loadDescriptions(3, "/fibex/ecu.xml"), ""),
        { call: ["loadDescriptions", 3, "/fibex/ecu.xml"], value: "" });
    assert.equal(callOf(() => backend.loadDescriptions(3, "/fibex"), "not open").value, "not open");
    assert.deepEqual(callOf(() => backend.unloadDescriptions(3), ""),
        { call: ["unloadDescriptions", 3], value: "" });
});

test("the order of a document: asked by its id, its state parsed, null for none open", () => {
    assert.deepEqual(callOf(() => backend.startTimeSort(3)).call, ["startTimeSort", 3]);
    assert.deepEqual(callOf(() => backend.showFileOrder(3)).call, ["showFileOrder", 3]);
    assert.deepEqual(callOf(() => backend.cancelOrderChange(3)).call, ["cancelOrderChange", 3]);
    assert.deepEqual(callOf(() => backend.orderState(3), `{"phase": "runs", "done": 0.5}`),
        { call: ["getOrderState", 3], value: { phase: "runs", done: 0.5 } });
    assert.equal(callOf(() => backend.orderState(3), "null").value, null);
});
