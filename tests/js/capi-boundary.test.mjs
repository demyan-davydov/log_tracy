import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { dSourceRoots } from "../../scripts/utils/source-roots.mjs";
import { dFiles, importsOf } from "./d-imports.mjs";

// The C API of Sciter (the subpackage sciter-capi) is imported by the wrapper (source/sciter) only:
// the rest of the program takes its types from sciter.types and its calls from the wrapper.
const root = fileURLToPath(new URL("../..", import.meta.url));
const wrapper = join(root, "source", "sciter");

const importsCapi = (file) => importsOf(readFileSync(file, "utf8")).some((name) => /^sciter\.capi(\.|$)/.test(name));

test("nothing outside source/sciter imports sciter.capi", () => {
    // the imports there are, in the wrapper, are found
    assert.ok(dFiles(wrapper).some(importsCapi), "no import of sciter.capi found");
    const offenders = [...dSourceRoots().filter((root) => root !== "sciter-capi/source"), "tests", "scripts"]
        .flatMap((dir) => dFiles(join(root, dir), (path, name) => path === wrapper || name === "build"))
        .filter(importsCapi);
    assert.deepEqual(offenders, []);
});
