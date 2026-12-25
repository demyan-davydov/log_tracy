// Which D unittests a change needs (`node scripts/test.mjs --changed`): those of the packages it touches and of the
// packages that depend on them, as the dependency lines of the dub.sdl files say. A change of source/ alone needs the
// program's tests only: nothing imports the program.
// Tests: tests/js/changed-roots.test.mjs.
import { ownTests } from "./all-tests-main.mjs";

// What is built into the program besides its sources (dub.sdl: stringImportPaths, extraDependencyFiles, copyFiles)
const programInputs = ["source/", "resources/", "libs/", "VERSION"];
// What the common runner itself is made of: a change of it needs every test
const runnerInputs = ["dub.sdl", "dub.selections.json", `${ownTests}/`, "scripts/utils/all-tests-main.mjs"];

/// The packages whose sources are in `roots` (source-roots): `{ root, inputs, name, dependencies }`, `inputs` the
/// files and folders ("name/") a build of it reads, `dependencies` names of other packages of the project.
/// `dubSdlOf(folder)` gives the text of its dub.sdl, "." the program's.
export function packagesOf(roots, dubSdlOf) {
    return roots.map((root) => {
        const folder = root === "source" ? "." : root.slice(0, -"/source".length);
        const dubSdl = dubSdlOf(folder);
        return {
            root,
            inputs: folder === "." ? programInputs : [`${folder}/`],
            name: /^\s*name\s+"([^"]+)"/m.exec(dubSdl)[1],
            dependencies: [...dubSdl.matchAll(/^\s*dependency\s+"log_tracy:([^"]+)"/gm)].map((match) => match[1]),
        };
    });
}

/// The roots of `packages` whose tests a change of `files` (relative to the project, with "/") needs, in the order of
/// `packages`. None for a change no build reads: documents, scripts, the JS tests.
export function affectedRoots(files, packages) {
    const reads = (inputs, file) => inputs.some((input) => input.endsWith("/") ? file.startsWith(input) : file === input);
    if (files.some((file) => reads(runnerInputs, file))) return packages.map(({ root }) => root);
    const affected = new Set(packages.filter(({ inputs }) => files.some((file) => reads(inputs, file))).map(({ name }) => name));
    for (let before = -1; before !== affected.size;) {
        before = affected.size;
        for (const { name, dependencies } of packages)
            if (dependencies.some((dependency) => affected.has(dependency))) affected.add(name);
    }
    return packages.filter(({ name }) => affected.has(name)).map(({ root }) => root);
}
