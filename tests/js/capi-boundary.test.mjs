import test from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

// The C API of Sciter (the subpackage sciter-capi) is imported by the wrapper (source/sciter) only:
// the rest of the program takes its types from sciter.events and its calls from the wrapper.
function dFiles(dir) {
    return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
        const path = join(dir, entry.name);
        if (entry.isDirectory()) return path === join("source", "sciter") || entry.name === "build" ? [] : dFiles(path);
        return entry.name.endsWith(".d") ? [path] : [];
    });
}

// `//` and `/* */` comments (not the nested `/+ +/`: the program has none about an import): a word about an import isn't one
function withoutComments(text) {
    return text.replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, "");
}

test("nothing outside source/sciter imports sciter.capi", () => {
    // an import of any form: `import a.b, sciter.capi.x;`, `static import`, `import sciter.capi.x : y;`
    const imports = /\bimport\b[^;{}]*\bsciter\.capi\b/;
    const offenders = ["source", "tests", "scripts"].flatMap(dFiles).filter((file) => imports.test(withoutComments(readFileSync(file, "utf8"))));
    assert.deepEqual(offenders, []);
});
