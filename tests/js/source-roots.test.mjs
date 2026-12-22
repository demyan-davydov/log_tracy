// The roots of the D sources (scripts/utils/source-roots.mjs).
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { dSourceRoots, dSourceRootsOf, modulePathOf } from "../../scripts/utils/source-roots.mjs";

test("the program's source/ first, then the source/ of every subpackage of dub.sdl", () => {
    const dubSdl = `name "log_tracy"\n// subPackage "./old" in a comment is not one\nsubPackage "./utils"\nsubPackage "./engine"\n`;
    assert.deepEqual(dSourceRootsOf(dubSdl), ["source", "utils/source", "engine/source"]);
});

test("the roots of this project: source/ first, the engine, its utilities and the C API of Sciter among them", () => {
    const roots = dSourceRoots();
    assert.equal(roots[0], "source");
    for (const sub of ["engine/source", "utils/source", "sciter-capi/source"])
        assert.ok(roots.includes(sub), sub);
});

test("a file's path inside its root, as its module is named; null outside every root", () => {
    const roots = ["source", "utils/source"];
    assert.equal(modulePathOf("utils/source/utils/fsm.d", roots), "utils/fsm.d");
    assert.equal(modulePathOf("source/ui/app_session.d", roots), "ui/app_session.d");
    assert.equal(modulePathOf("scripts/build.mjs", roots), null);
    assert.equal(modulePathOf("sourcery/a.d", roots), null, "the whole folder, not the start of a name");
});
