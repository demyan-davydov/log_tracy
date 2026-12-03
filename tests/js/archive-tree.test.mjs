// The tree of the files of an archive to choose from, see resources/archive-tree.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { archiveRows, chosenFiles } from "../../resources/archive-tree.js";

const archive = "/logs/bundle.zip";
const at = inner => archive + "/" + inner;

test("the rows: on each level its files, then its folders with what is in them, by name", () => {
    const rows = archiveRows(archive, [at("b/x.log"), at("z.log"), at("a/c/y.dlt"), at("a.log"), at("a/w.log")]);
    assert.deepEqual(rows.map(r => `${"  ".repeat(r.depth)}${r.kind === "folder" ? r.name + "/" : r.name}`), [
        "a.log",
        "z.log",
        "a/",
        "  w.log",
        "  c/",
        "    y.dlt",
        "b/",
        "  x.log",
    ]);
    assert.equal(rows.find(r => r.name === "y.dlt").path, at("a/c/y.dlt"), "a file keeps its path to open");
});

test("the rows: numbers in names in their order; backslashes of Windows separate too", () => {
    const rows = archiveRows("C:\\logs\\b.zip", ["C:\\logs\\b.zip\\log10.txt", "C:\\logs\\b.zip\\log9.txt", "C:\\logs\\b.zip\\d\\e.log"]);
    assert.deepEqual(rows.map(r => r.name), ["log9.txt", "log10.txt", "d", "e.log"]);
});

test("the files chosen: those checked, in the order of the rows, folders never", () => {
    const rows = archiveRows(archive, [at("b/x.log"), at("a.log"), at("z.log")]);
    assert.deepEqual(chosenFiles(rows, new Set([at("b/x.log"), at("a.log")])), [at("a.log"), at("b/x.log")]);
    assert.deepEqual(chosenFiles(rows, new Set()), []);
});
