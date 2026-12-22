// The package of the log table (source/ptable) imports only itself and the standard library: it can
// move to a repository of its own as it is (docs/stories/painted-table.md).
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { relative } from "node:path";
import { fileURLToPath } from "node:url";
import { withoutComments } from "../../scripts/utils/i18n-extract.mjs";
import { dFiles, importsOf } from "./d-imports.mjs";

const folderOf = name => fileURLToPath(new URL(`../../source/${name}/`, import.meta.url));
const dir = folderOf("ptable");
const importsIn = folder => dFiles(folder).map(file => [relative(folder, file), importsOf(readFileSync(file, "utf8"))]);
const codeOf = file => withoutComments(readFileSync(file, "utf8"), "d");

test("the table's package imports only itself, std and core", () => {
    const files = importsIn(dir);
    assert.ok(files.length >= 4, "the modules are found");
    for (const [file, imports] of files)
        assert.deepEqual(imports.filter(name => !/^(ptable|std|core)(\.|$)/.test(name)), [],
            `${file} imports what the package must not know`);
});

// ptable is the table without any knowledge of what a cell holds: the text (its style, its wrap, its words, its measuring) is
// the package ptable_text, which imports ptable and never the other way round. The names of the text must not occur in ptable's code.
const textDir = folderOf("ptable_text");
const textNames = ["LineSpan", "wrapLines", "firstLineWidth", "glyphWidth", "maxMeasuredChars", "TextMeasurer",
    "FontMetrics", "ColumnStyle", "CellStyle", "Halign", "Valign", "alignedX", "alignOffset", "wordAt", "charAt",
    "caretAt", "wholeText", "TextSpot", "caretInText", "rectsInText", "unitInText"];
const textName = new RegExp(`\\b(${textNames.join("|")})\\b`, "g");

test("the names of the text looked for are those of ptable_text: a renamed one is not looked for in vain", () => {
    const code = dFiles(textDir).map(codeOf).join("\n");
    assert.deepEqual(textNames.filter(name => !new RegExp(`\\b${name}\\b`).test(code)), []);
});

test("ptable's code names nothing of the text", () => {
    for (const file of dFiles(dir)) {
        const found = codeOf(file).match(textName) ?? [];
        assert.deepEqual([...new Set(found)], [], `${relative(dir, file)} names the text: it belongs to ptable_text`);
    }
});

test("ptable_text imports only ptable, itself, std and core", () => {
    assert.ok(existsSync(textDir), "the package exists");
    const files = importsIn(textDir);
    assert.ok(files.length >= 3, "the modules are found");
    for (const [file, imports] of files)
        assert.deepEqual(imports.filter(name => !/^(ptable|ptable_text|std|core)(\.|$)/.test(name)), [],
            `${file} imports what the package must not know`);
});

// The layers of the host of the table: the Sciter layer and the log layer do not know each other (the glue,
// ui/log_table_behavior and the session, joins them); both know ptable and ui/look; the log layer is free of Sciter.
test("the Sciter layer of the table imports only std, core, sciter, ptable, ptable_text, ui.look and itself", () => {
    const files = importsIn(folderOf("ui/sciter_table"));
    assert.ok(files.length >= 1, "the modules are found");
    // what it may know, so that no module of the program or of the log gets in under a name not thought of here
    const known = /^(std|core|sciter|ptable|ptable_text|ui\.look|ui\.sciter_table)(\.|$)/;
    for (const [file, imports] of files)
        assert.deepEqual(imports.filter(n => !known.test(n)), [], `${file} imports what the Sciter layer may not know`);
});

test("the log layer of the table does not import Sciter", () => {
    const files = importsIn(folderOf("ui/log_table"));
    assert.ok(files.length >= 4, "the modules are found");
    for (const [file, imports] of files)
        assert.deepEqual(imports.filter(n => /^(sciter|ui\.sciter_table|ui\.log_table_behavior)(\.|$)/.test(n)), [],
            `${file} knows Sciter`);
});
