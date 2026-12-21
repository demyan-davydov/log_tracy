// The engine (engine/source) imports nothing of the program (source/), and its utilities
// (utils/source) nothing of either: what reads logs builds without the window. The program's
// build compiles them all with every import path, so only the engine's own runner of tests
// would see such an import; this test sees it at once.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { withoutComments } from "../../scripts/utils/i18n-extract.mjs";

const root = fileURLToPath(new URL("../..", import.meta.url));

function dFiles(dir) {
    return readdirSync(dir, { recursive: true, withFileTypes: true })
        .filter((entry) => entry.isFile() && entry.name.endsWith(".d"))
        .map((entry) => join(entry.parentPath ?? entry.path, entry.name));
}

// The names of the modules of a folder of sources: utils/fsm.d → utils.fsm, a/package.d → a
function modulesOf(sourceRoot) {
    const dir = join(root, sourceRoot);
    return new Set(dFiles(dir).map((file) => relative(dir, file).slice(0, -".d".length).split(sep).join(".")
        .replace(/\.package$/, "")));
}

// The modules a D file imports: `import a.b, c.d : x;`, `static import`, `import x = a.b;`
export function importsOf(text) {
    return [...withoutComments(text, "d").matchAll(/\bimport\s+([\w.\s,=:]+?);/g)]
        .flatMap((match) => match[1].split(":")[0].split(","))
        .map((part) => part.trim().replace(/^\w+\s*=\s*/, ""))
        .filter((name) => /^[\w.]+$/.test(name));
}

// "file: module" for each import of a file of `from` naming a module of the folders `forbidden`
function offenders(from, forbidden) {
    const modules = new Set(forbidden.flatMap((folder) => [...modulesOf(folder)]));
    return dFiles(join(root, from)).flatMap((file) => importsOf(readFileSync(file, "utf8"))
        .filter((name) => modules.has(name))
        .map((name) => `${relative(root, file).split(sep).join("/")}: ${name}`));
}

test("the imports of a D file: lists, static and renamed imports, names taken after a colon left out", () => {
    const text = `import a.b, c.d : x, y;\nstatic import e;\nimport f = g.h;\n// import i.j;\nimport k.l : m = n;`;
    assert.deepEqual(importsOf(text), ["a.b", "c.d", "e", "g.h", "k.l"]);
});

test("the engine imports nothing of the program", () => {
    assert.deepEqual(offenders("engine/source", ["source"]), []);
});

test("the utilities of the engine import nothing of the engine nor of the program", () => {
    assert.deepEqual(offenders("utils/source", ["engine/source", "source"]), []);
});
