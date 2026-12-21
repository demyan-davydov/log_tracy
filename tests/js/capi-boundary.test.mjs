import test from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { withoutComments } from "../../scripts/utils/i18n-extract.mjs";
import { dSourceRoots } from "../../scripts/utils/source-roots.mjs";

// The C API of Sciter (the subpackage sciter-capi) is imported by the wrapper (source/sciter) only:
// the rest of the program takes its types from sciter.types and its calls from the wrapper.
const root = fileURLToPath(new URL("../..", import.meta.url));
const wrapper = join(root, "source", "sciter");

function dFiles(dir) {
    return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
        const path = join(dir, entry.name);
        if (entry.isDirectory()) return path === wrapper || entry.name === "build" ? [] : dFiles(path);
        return entry.name.endsWith(".d") ? [path] : [];
    });
}

test("nothing outside source/sciter imports sciter.capi", () => {
    // an import of any form: `import a.b, sciter.capi.x;`, `static import`, `import sciter.capi.x : y;`
    const imports = /\bimport\b[^;{}]*\bsciter\.capi\b/;
    const offenders = [...dSourceRoots().filter((root) => root !== "sciter-capi/source"), "tests", "scripts"]
        .flatMap((dir) => dFiles(join(root, dir)))
        .filter((file) => imports.test(withoutComments(readFileSync(file, "utf8"), "d")));
    assert.deepEqual(offenders, []);
});
