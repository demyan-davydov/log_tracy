// The folders of the D sources of Log Tracy, each the root of the names of its modules: source/
// of the program and source/ of each of its subpackages (the subPackage lines of dub.sdl), read
// from dub.sdl so that a new subpackage needs no change of the scripts that walk the sources.
// Tests: tests/js/source-roots.test.mjs.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

/// The roots `dubSdl` (the text of dub.sdl) names, relative to its folder: the program's first.
export function dSourceRootsOf(dubSdl) {
    const subpackages = [...dubSdl.matchAll(/^\s*subPackage\s+"\.\/([^"]+)"/gm)].map((match) => `${match[1]}/source`);
    return ["source", ...subpackages];
}

const projectRoot = fileURLToPath(new URL("../..", import.meta.url));

/// The roots of this project, relative to its folder.
export function dSourceRoots() {
    return dSourceRootsOf(readFileSync(join(projectRoot, "dub.sdl"), "utf8"));
}

/// The path of a file (relative to the project's folder, with "/") inside the root it is in,
/// as a module's name is made of it: "utils/source/utils/fsm.d" → "utils/fsm.d"; null outside
/// every one of `roots`.
export function modulePathOf(path, roots) {
    const root = roots.find((candidate) => path.startsWith(`${candidate}/`));
    return root === undefined ? null : path.slice(root.length + 1);
}
