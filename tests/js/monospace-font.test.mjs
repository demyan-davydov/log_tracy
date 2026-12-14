// One monospace font (rule 69 of .ai/rules/ux.md): every list of fonts of resources/ that begins with the font of the
// log tables is the list D gives the tables (monospaceFamily of ui/log_table/log_look.d). The copies stay apart (the
// documents of the dialogs have styles of their own); this keeps them the same
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
const resources = join(root, "resources");

// The fonts of a list, as written: the spaces around the commas don't count
const fontsOf = list => list.split(",").map(font => font.trim());

test("every monospace list of resources/ is monospaceFamily of log_look.d", () => {
    const look = readFileSync(join(root, "source/ui/log_table/log_look.d"), "utf8");
    const family = look.match(/monospaceFamily = "([^"]+)"w/)?.[1];
    assert.ok(family, "log_look.d names monospaceFamily");
    let copies = 0;
    for (const name of readdirSync(resources).filter(n => n.endsWith(".css") || n.endsWith(".htm"))) {
        const text = readFileSync(join(resources, name), "utf8");
        // A list, not the one name of an @font-face
        for (const [, list] of text.matchAll(/font-family:\s*('LogTracy Mono',[^;]*);/g)) {
            assert.deepEqual(fontsOf(list), fontsOf(family), `${name}: ${list}`);
            copies++;
        }
    }
    assert.ok(copies > 0, "the lists are found");
});
