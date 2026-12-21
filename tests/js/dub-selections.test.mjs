// The versions of the packages the subpackages' own runners of unittests build with
// (<subpackage>/dub.selections.json: dub takes them when it builds a subpackage alone) are the
// program's (dub.selections.json): the engine is tested with what the program is built with.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { dSourceRoots } from "../../scripts/utils/source-roots.mjs";

const root = fileURLToPath(new URL("../..", import.meta.url));
const versionsOf = (file) => JSON.parse(readFileSync(file, "utf8")).versions;

test("every subpackage with its own runner of unittests builds with the program's versions", () => {
    const program = versionsOf(join(root, "dub.selections.json"));
    const tested = dSourceRoots().filter((folder) => folder !== "source").map((folder) => folder.split("/")[0])
        .filter((folder) => /^\s*configuration\s+"unittest"/m.test(readFileSync(join(root, folder, "dub.sdl"), "utf8")));
    assert.ok(tested.length > 0, "the engine and its utilities have runners of their own");
    for (const folder of tested) {
        const file = join(root, folder, "dub.selections.json");
        assert.ok(existsSync(file), `${folder}/dub.selections.json is in the repository`);
        for (const [name, version] of Object.entries(versionsOf(file)))
            assert.equal(version, program[name], `${folder}: ${name} as in dub.selections.json`);
    }
});
