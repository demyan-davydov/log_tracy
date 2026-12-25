// Which D unittests a change needs (scripts/utils/changed-roots.mjs).
// Run: node --test "tests/js/*.test.mjs"
import { test } from "node:test";
import assert from "node:assert/strict";
import { affectedRoots, packagesOf } from "../../scripts/utils/changed-roots.mjs";

const dubSdl = {
    ".": `name "log_tracy"\nsubPackage "./sciter-capi"\ndependency "log_tracy:sciter-capi" version="*"\nsubPackage "./utils"\n`
        + `subPackage "./core"\ndependency "log_tracy:utils" version="*"\ndependency "log_tracy:engine" version="*"\n`,
    "sciter-capi": `name "sciter-capi"\n`,
    utils: `name "utils"\ndependency "pcre2" version="~>0.3.0"\n`,
    core: `name "engine"\n// dependency "log_tracy:none"\ndependency "log_tracy:utils" path=".."\n`,
};
const roots = ["source", "sciter-capi/source", "utils/source", "core/source"];
const affected = (...files) => affectedRoots(files, packagesOf(roots, (folder) => dubSdl[folder]));

test("the program alone: nothing imports it", () => {
    assert.deepEqual(affected("source/ui/app_session.d"), ["source"]);
    assert.deepEqual(affected("resources/ui.js", "VERSION"), ["source"], "built into the program");
});

test("a package with those that depend on it, however far", () => {
    assert.deepEqual(affected("core/source/domain/a.d"), ["source", "core/source"]);
    assert.deepEqual(affected("utils/source/utils/fsm.d"), ["source", "utils/source", "core/source"]);
    assert.deepEqual(affected("utils/dub.sdl"), ["source", "utils/source", "core/source"]);
    assert.deepEqual(affected("sciter-capi/source/sciter/capi/a.d"), ["source", "sciter-capi/source"]);
});

test("what builds the tests: all of them; what isn't in a build: none", () => {
    for (const file of ["dub.sdl", "dub.selections.json", "tests/d/test_parts.d", "scripts/utils/all-tests-main.mjs"])
        assert.deepEqual(affected(file), roots, file);
    assert.deepEqual(affected("docs/building.md", "tests/js/a.test.mjs", "scripts/build.mjs", ".ai/INDEX.md", "enginesource.d"), []);
    assert.deepEqual(affected(), []);
});
