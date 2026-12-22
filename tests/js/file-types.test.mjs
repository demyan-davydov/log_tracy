// The filter of a file dialog from the types of files it offers.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { fileFilter, allFiles, logFileFilter } from "../../resources/file-types.js";
import { setCatalog } from "../../resources/i18n/i18n.js";

test("a type is its name with its patterns, then its patterns, as Sciter takes them", () => {
    assert.equal(fileFilter([["XML Files", "*.xml"], ["Logs", "*.dlt;*.log"]]),
        "XML Files (*.xml)|*.xml|Logs (*.dlt;*.log)|*.dlt;*.log");
});

test("all files: the type that ends a filter, named in the language of the interface", () => {
    assert.deepEqual(allFiles(), ["All Files", "*.*"]);
    setCatalog({ locale: "ru", messages: { "All Files": "Все файлы" } });
    try {
        assert.equal(fileFilter([allFiles()]), "Все файлы (*.*)|*.*");
    } finally {
        setCatalog(null);
    }
});

test("a | in a name (a translation) would shift the pairs: it is no |", () => {
    assert.equal(fileFilter([["Logs | traces", "*.log"]]), "Logs / traces (*.log)|*.log");
});

test("the dialog that opens a log: the first type takes all the others offer, All Files is last; no filter on macOS (any file)", () => {
    assert.equal(logFileFilter(true), "", "its panel takes the patterns for the only extensions allowed: no .bin, no .gz");
    const patterns = logFileFilter(false).split("|").filter((_, i) => i % 2 === 1);
    assert.equal(patterns.at(-1), allFiles()[1]);
    const first = patterns[0].split(";");
    const others = patterns.slice(1, -1).flatMap(pattern => pattern.split(";"));
    assert.ok(others.length > 0);
    assert.deepEqual(others.filter(pattern => !first.includes(pattern)), []);
    const kinds = { "a log": "*.dlt", "a capture": "*.pcap", "an archive": "*.zip", "a compressed log": "*.gz",
        "a first volume": "*.001" };
    for (const [kind, pattern] of Object.entries(kinds))
        assert.ok(first.includes(pattern), `${kind}: ${pattern}`);
});
