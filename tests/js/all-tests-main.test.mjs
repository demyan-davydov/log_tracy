// The main of the common runner of the D unittests (scripts/utils/all-tests-main.mjs).
// Run: node --test "tests/js/*.test.mjs"
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { mainText, moduleNames, writeMain } from "../../scripts/utils/all-tests-main.mjs";

test("the modules of a folder by their names, a package by its own, without the program's main", () => {
    assert.deepEqual(moduleNames(["utils/fsm.d", "ptable/package.d", "ptable/table.d", "app.d", "ui/app.d", "mcp/texts/a.md"]),
        ["ptable", "ptable.table", "ui.app", "utils.fsm"]);
});

test("the main gives runPart the tests of every folder that has modules", () => {
    const text = mainText([{ root: "source", modules: ["ui.a", "ui.b"] }, { root: "sciter-capi/source", modules: [] },
        { root: "engine/source", modules: ["domain.a"] }]);
    assert.match(text, /TestRoot\("source", allTestData!\("ui\.a", "ui\.b"\)\)/);
    assert.match(text, /TestRoot\("engine\/source", allTestData!\("domain\.a"\)\)/);
    assert.doesNotMatch(text, /sciter-capi/);
});

test("the main is written only when the modules changed: dub builds nothing anew after it", () => {
    const project = mkdtempSync(join(tmpdir(), "all-tests-main-"));
    try {
        mkdirSync(join(project, "source/ui"), { recursive: true });
        writeFileSync(join(project, "source/ui/a.d"), "");
        const path = join(project, "build/ut.d");
        writeMain(project, "build/ut.d", ["source"]);
        assert.match(readFileSync(path, "utf8"), /"ui\.a"/);
        utimesSync(path, 1000, 1000);
        writeMain(project, "build/ut.d", ["source"]);
        assert.equal(statSync(path).mtimeMs, 1000 * 1000);
        writeFileSync(join(project, "source/ui/b.d"), "");
        writeMain(project, "build/ut.d", ["source"]);
        assert.match(readFileSync(path, "utf8"), /"ui\.a", "ui\.b"/);
    } finally {
        rmSync(project, { recursive: true, force: true });
    }
});
