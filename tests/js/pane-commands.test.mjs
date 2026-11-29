// The flows of the commands of a panel, see resources/pane-commands.js: the
// search committed by Enter or the Search button, and the editor of a rule
// opened again while the backend refuses the rule.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { noSearch, runSearch, rerunSearch, searchPending, searchActive, editRule, anchorRefusalText, filterFilesToLoad, filterExportDialog }
    from "../../resources/pane-commands.js";
import { setCatalog } from "../../resources/i18n/i18n.js";

const chips = [{ text: "error", isRegex: false, matchCase: false }];

test("a search the backend starts gets each chip with its match color", () => {
    const two = [{ text: "a", isRegex: false, matchCase: false }, { text: "b", isRegex: true, matchCase: true }];
    let query = null;
    const run = runSearch(noSearch, two, () => [5, 2], () => "", q => { query = q; return ""; });
    assert.equal(run.message, "");
    assert.equal(run.started, true);
    assert.deepEqual(query, [{ ...two[0], color: 5 }, { ...two[1], color: 2 }], "colors not equal to the places of the chips");
    assert.equal(searchPending(run.search, two), false, "the results are those of the query: its colors are no part of it");
    assert.equal(searchPending(run.search, []), true, "an edited query is pending");
});

test("an invalid regex is refused before the backend is asked", () => {
    let asked = false;
    let colored = false;
    const run = runSearch(noSearch, chips, () => { colored = true; return ["c0"]; }, () => "bad regex",
        () => { asked = true; return ""; });
    assert.equal(colored, false, "the colors are not worked out for a refused search");
    assert.equal(asked, false);
    assert.equal(run.message, "Search error: bad regex");
    assert.equal(run.started, false);
    assert.equal(run.search, noSearch, "the committed search stays");
});

test("an error of the backend keeps the search committed before", () => {
    const before = runSearch(noSearch, chips, () => ["c0"], () => "", () => "").search;
    const run = runSearch(before, [], () => [], () => "", () => "the document is not open");
    assert.equal(run.message, "Search error: the document is not open");
    assert.equal(run.search, before);
});

test("no chips clear the search: nothing is pending then", () => {
    assert.equal(searchPending(noSearch, []), false);
});

test("a search is active from a query run until an empty one, whatever it finds", () => {
    assert.equal(searchActive(noSearch), false, "no search yet");
    const run = runSearch(noSearch, chips, () => ["c0"], () => "", () => "");
    assert.equal(searchActive(run.search), true, "a query run is active, found rows or not");
    const failed = runSearch(run.search, [], () => [], () => "", () => "the document is not open");
    assert.equal(searchActive(failed.search), true, "a refused query keeps the search before");
    const cleared = runSearch(run.search, [], () => [], () => "", () => "");
    assert.equal(searchActive(cleared.search), false, "an empty query clears it");
});

test("a rule the backend takes is applied once", () => {
    const opened = [];
    const applied = editRule({ name: "r" }, (values, error) => { opened.push([values, error]); return { name: "x" }; },
        result => { assert.deepEqual(result, { name: "x" }); return ""; });
    assert.equal(applied, true);
    assert.deepEqual(opened, [[{ name: "r" }, ""]]);
});

test("a refused rule opens the editor again with what was typed and the error", () => {
    const opened = [];
    const answers = ["invalid regex", ""];
    const applied = editRule({ name: "r" }, (values, error) => { opened.push([values, error]); return { name: `try${opened.length}` }; },
        () => answers.shift());
    assert.equal(applied, true);
    assert.deepEqual(opened, [[{ name: "r" }, ""], [{ name: "try1" }, "invalid regex"]]);
});

test("a cancelled editor applies nothing", () => {
    let applied = false;
    assert.equal(editRule({ name: "r" }, () => null, () => { applied = true; return ""; }), false);
    assert.equal(applied, false);
});

test("an anchor refused at the limit says the limit, in the plural form of its number", () => {
    assert.equal(anchorRefusalText({ refused: null, max: 16 }), "", "not refused");
    assert.equal(anchorRefusalText({ refused: "limit", max: 16 }), "16 anchors at most");
    assert.equal(anchorRefusalText({ refused: "limit", max: 1 }), "1 anchor at most");
    setCatalog({ locale: "ru", messages: { "{n} anchor at most": { one: "Максимум {n} якорь", few: "Максимум {n} якоря", many: "Максимум {n} якорей" } } });
    try {
        assert.equal(anchorRefusalText({ refused: "limit", max: 16 }), "Максимум 16 якорей");
        assert.equal(anchorRefusalText({ refused: "limit", max: 21 }), "Максимум 21 якорь");
        assert.equal(anchorRefusalText({ refused: "limit", max: 3 }), "Максимум 3 якоря");
    } finally {
        setCatalog(null);
    }
});

test("an anchor refused by a document that can't change says why", () => {
    assert.equal(anchorRefusalText({ refused: "unavailable", max: 16 }), "The file is no longer available");
});

const native = ["Log Tracy Filters", "*.logfilter"];
const dlt = ["dlt-viewer Filters", "*.dlf"];
const any = ["All Files", "*.*"];

test("a filter is loaded from a file of Log Tracy, or from a .dlf where the log takes one", () => {
    assert.deepEqual(filterFilesToLoad(false), [native, any]);
    assert.deepEqual(filterFilesToLoad(true), [["Filter Files", "*.logfilter;*.dlf"], native, dlt, any]);
});

test("a set is exported to a file of Log Tracy, named after its last file without its extension", () => {
    assert.deepEqual(filterExportDialog(false, ""),
        { caption: "Export Filter", extension: "logfilter", types: [native, any] });
    assert.deepEqual(filterExportDialog(false, "Errors.dlt.logfilter"),
        { caption: "Export Filter", extension: "logfilter", types: [native, any], path: "Errors.dlt" });
});

test("a set from a .dlf is offered as a .dlf first, where the log takes one", () => {
    assert.deepEqual(filterExportDialog(true, "errors.DLF"),
        { caption: "Export Filter", extension: "dlf", types: [dlt, native, any], path: "errors" },
        "the dialog adds the extension itself: errors.dlf.dlf otherwise");
    assert.deepEqual(filterExportDialog(true, "errors.logfilter").types, [native, dlt, any]);
    assert.deepEqual(filterExportDialog(false, "errors.dlf"),
        { caption: "Export Filter", extension: "logfilter", types: [native, any], path: "errors" },
        "a log that can't take a .dlf exports to a file of Log Tracy");
});

test("a document opened anew runs the query it had again, by its own chips and colors", () => {
    const chips = [{ text: "a" }, { text: "b" }];
    const ran = runSearch(noSearch, chips, () => [3, 5], () => "", () => "");
    const started = [];
    const again = rerunSearch(ran.search, c => { started.push(c); return ""; });
    assert.deepEqual(started, [[{ text: "a", color: 3 }, { text: "b", color: 5 }]]);
    assert.deepEqual(again.search, ran.search);
    assert.equal(again.message, "");

    // Again: still in the colors it ran with, whatever is in the editor meanwhile
    rerunSearch(again.search, c => { started.push(c); return ""; });
    assert.deepEqual(started[1], started[0]);
});

test("no query was run: nothing starts again; one that doesn't start any more says why", () => {
    let starts = 0;
    assert.deepEqual(rerunSearch(noSearch, () => { ++starts; return ""; }), { search: noSearch, message: "" });
    assert.equal(starts, 0);
    const ran = runSearch(noSearch, [{ text: "a" }], () => [], () => "", () => "");
    const refused = rerunSearch(ran.search, () => "no such column");
    assert.deepEqual(refused.search, noSearch);
    assert.ok(refused.message.includes("no such column"));
});

test("a refused anchor of a stream, or of a message gone with the earlier records, says so", () => {
    assert.equal(anchorRefusalText({ refused: "unavailable", max: 16, stream: true }), "The stream is no longer available");
    assert.equal(anchorRefusalText({ refused: "gone", max: 16, stream: true }),
        "The message was removed with the earlier records");
});
