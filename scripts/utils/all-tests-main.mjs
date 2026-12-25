// Writes the main of the common runner of the D unittests, build/unittest/all/ut.d: the names of the modules of every
// folder of D sources, for unit-threaded to reflect on (it has to know them at compile time), given to runPart
// (tests/d/test_parts.d). dub runs this before each build of the configuration all-tests (dub.sdl), in the project's
// folder. unit-threaded's own generator, gen_ut_main, writes a main that runs all it lists in one process.
// Tests: tests/js/all-tests-main.test.mjs.
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { dirname, join, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { dSourceRoots } from "./source-roots.mjs";

/// The folder of the tests of the runner itself, besides those of the sources.
export const ownTests = "tests/d";

/// The names of the modules of `files`, paths relative to their root with "/": utils/fsm.d → utils.fsm,
/// ptable/package.d → ptable. Without the program's main, app.d, which the runner is built without.
export function moduleNames(files) {
    return files.filter((file) => file.endsWith(".d") && file !== "app.d")
        .map((file) => file.slice(0, -".d".length).replace(/\/package$/, "").replaceAll("/", "."))
        .sort();
}

/// The text of the main for `roots`: `{ root, modules }` each.
export function mainText(roots) {
    const parts = roots.filter(({ modules }) => modules.length > 0).map(({ root, modules }) =>
        `        TestRoot("${root}", allTestData!(${modules.map((name) => `"${name}"`).join(", ")})),\n`);
    return `// Written by scripts/utils/all-tests-main.mjs before the build, do not edit.
module ut;

import test_parts : runPart, TestRoot;
import unit_threaded.runner.reflection : allTestData;
import unit_threaded.runner.runner : disableDefaultRunner;

mixin disableDefaultRunner;

int main(string[] args)
{
    return runPart(args, [
${parts.join("")}    ]);
}
`;
}

/// Writes the main of the project at `project` into its `file`, only when it changed: dub builds
/// anew what is newer than the program.
export function writeMain(project, file, roots = [...dSourceRoots(), ownTests]) {
    const text = mainText(roots.map((root) => ({
        root,
        modules: moduleNames(readdirSync(join(project, root), { recursive: true }).map((path) => path.split(sep).join("/"))),
    })));
    const path = join(project, file);
    if (existsSync(path) && readFileSync(path, "utf8") === text) return;
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, text);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1]))
    writeMain(fileURLToPath(new URL("../..", import.meta.url)), "build/unittest/all/ut.d");
