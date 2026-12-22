// The D files of a folder and the imports of one, for the tests of the boundaries between the packages
// (*-boundary.test.mjs).
import { readdirSync } from "node:fs";
import { join } from "node:path";
import { withoutComments } from "../../scripts/utils/i18n-extract.mjs";

// The paths of the D files of a folder and of its subfolders, but those `skip` names (path, name)
export function dFiles(dir, skip = () => false) {
    return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
        const path = join(dir, entry.name);
        if (entry.isDirectory()) return skip(path, entry.name) ? [] : dFiles(path, skip);
        return entry.name.endsWith(".d") ? [path] : [];
    });
}

// The modules a D file imports, wherever the import stands: `import a.b, c.d : x;`, `static import`,
// `import x = a.b;`, `private import`, `version (unittest) import`, then those of `imported!"a.b"`
export function importsOf(text) {
    const code = withoutComments(text, "d");
    const declared = [...code.matchAll(/\bimport\s+([\w.\s,=:]+?);/g)]
        .flatMap((match) => match[1].split(":")[0].split(","))
        .map((part) => part.trim().replace(/^\w+\s*=\s*/, ""))
        .filter((name) => /^[\w.]+$/.test(name));
    const inline = [...code.matchAll(/\bimported!\s*\(?\s*"([\w.]+)"/g)].map((match) => match[1]);
    return [...declared, ...inline];
}
