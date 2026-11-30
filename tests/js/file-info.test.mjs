// What the File Info page of a document shows, see resources/file-info.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { droppedText, fileInfoHeader, groupDigits, sizeText } from "../../resources/file-info.js";
import { setCatalog } from "../../resources/i18n/i18n.js";

const info = { name: "a.dlt", path: "/logs/a.dlt", format: "DLT", formatId: "dlt", detectedId: "text", bytes: 257_215_283, records: 1234567 };

test("the head: the full path, the size with the number of records, the format to open it anew in; no labels", () => {
    assert.deepEqual(fileInfoHeader(info, "ready"), {
        path: "/logs/a.dlt",
        size: "245.3 MB · 1 234 567 records",
        dropped: null,
        format: { name: "DLT", current: "dlt", detected: "text" },
        fibex: null,
    });
});

// The ring of a stream let its head go (documentInfo: firstRecord, the records gone; openedTrimmed,
// a log opened anew over a capture whose head had gone)
const trimmed = { ...info, firstRecord: 5_000_000 };

test("a log whose head is all there tells nothing gone, its size as before", () => {
    assert.equal(droppedText(info), null, "nothing told of it");
    assert.equal(droppedText({ ...info, firstRecord: 0, openedTrimmed: false }), null,
        "bytes of no record may have gone: no records did");
    assert.equal(droppedText(null), null, "a document that isn't open");
});

test("a stream whose head went tells how many earlier records went, after the size it keeps", () => {
    const head = fileInfoHeader(trimmed, "ready");
    assert.equal(head.size, "245.3 MB · 1 234 567 records");
    assert.equal(head.dropped, "· 5 000 000 earlier records removed");
    assert.equal(droppedText(trimmed), "5 000 000 earlier records removed", "the text alone, for any place");
});

test("one earlier record gone is a record", () => {
    assert.equal(droppedText({ ...trimmed, firstRecord: 1 }), "1 earlier record removed");
});

test("a log opened anew over a capture whose head went tells it went, not how much: its records count from 0", () => {
    assert.equal(droppedText({ ...info, firstRecord: 0, openedTrimmed: true }), "earlier records removed");
    assert.equal(droppedText({ ...trimmed, openedTrimmed: true }), "earlier records removed",
        "trimmed again since: the count would be of its own records only");
});

test("what went stays apart from the count while it loads or after a failed load", () => {
    const loading = fileInfoHeader(trimmed, "loadingFile");
    assert.equal(loading.size, "245.3 MB · 1 234 567 records, loading...");
    assert.equal(loading.dropped, "· 5 000 000 earlier records removed");
    const failed = fileInfoHeader(trimmed, "loadFailed");
    assert.equal(failed.size, "245.3 MB · 1 234 567 records, not loaded completely");
    assert.equal(failed.dropped, "· 5 000 000 earlier records removed");
});

test("in russian: what went agrees with its count by the catalog", () => {
    setCatalog(JSON.parse(readFileSync(new URL("../../resources/i18n/translations/ru.json", import.meta.url), "utf8")));
    try {
        assert.equal(droppedText({ ...trimmed, firstRecord: 1 }), "1 ранняя запись удалена");
        assert.equal(droppedText({ ...trimmed, firstRecord: 3 }), "3 ранние записи удалены");
        assert.equal(droppedText({ ...trimmed, firstRecord: 21 }), "21 ранняя запись удалена");
        assert.equal(droppedText(trimmed), "5 000 000 ранних записей удалено");
        assert.equal(droppedText({ ...trimmed, openedTrimmed: true }), "ранние записи удалены");
    } finally {
        setCatalog(null);
    }
});

test("a stream shows its address where a file shows its path", () => {
    assert.equal(fileInfoHeader({ ...info, path: "tcp://127.0.0.1:3490", stream: true }, "ready").path, "tcp://127.0.0.1:3490");
});

test("a log with no format (its file lost) offers no Open as", () => {
    assert.equal(fileInfoHeader({ ...info, format: "", formatId: "" }, "ready").format, null);
});

test("one record is a record", () => {
    assert.equal(fileInfoHeader({ ...info, records: 1 }, "ready").size, "245.3 MB · 1 record");
});

test("while the file loads the number of records is the count so far", () => {
    assert.equal(fileInfoHeader(info, "loadingFile").size, "245.3 MB · 1 234 567 records, loading...");
});

test("after a failed load the number of records is only of the part loaded", () => {
    assert.equal(fileInfoHeader(info, "loadFailed").size,
        "245.3 MB · 1\u00a0234\u00a0567 records, not loaded completely");
});

test("a document that isn't open has no head", () => {
    assert.equal(fileInfoHeader(null, "ready"), null);
});

test("digits are grouped by three with a no-break space", () => {
    assert.equal(groupDigits(0), "0");
    assert.equal(groupDigits(999), "999");
    assert.equal(groupDigits(1000), "1 000");
    assert.equal(groupDigits(4294967296), "4 294 967 296");
});

test("a size is in bytes below a kilobyte, then in the largest unit of 1024 with a decimal", () => {
    assert.equal(sizeText(0), "0 bytes");
    assert.equal(sizeText(1), "1 byte");
    assert.equal(sizeText(1023), "1 023 bytes");
    assert.equal(sizeText(1024), "1.0 KB");
    assert.equal(sizeText(1536), "1.5 KB");
    assert.equal(sizeText(5 * 1024 * 1024), "5.0 MB");
    assert.equal(sizeText(1.25 * 1024 ** 3), "1.3 GB");
    assert.equal(sizeText(2 * 1024 ** 4), "2.0 TB");
});

test("a size that rounds up to 1024 of a unit is shown in the next one", () => {
    assert.equal(sizeText(1024 * 1024 - 1), "1.0 MB");
    assert.equal(sizeText(1024 ** 3 - 1), "1.0 GB");
});

// The FIBEX part: descriptions of documentInfo (source/ui/app_session.d, documentInfoJson)
const none = { taken: "", folder: false, choice: "", read: "", reading: false, problem: "" };
const fibexRow = (descriptions) => fileInfoHeader({ ...info, descriptions }, "ready").fibex;

test("a log that takes no FIBEX has no FIBEX part", () => {
    assert.equal(fileInfoHeader({ ...info, descriptions: null }, "ready").fibex, null);
    assert.equal(fileInfoHeader(info, "ready").fibex, null);
});

test("the FIBEX part: none, nothing to unload", () => {
    assert.deepEqual(fibexRow(none), {
        value: "None", descriptions: { kind: "", muted: true, none: true, note: "", error: false, hasPath: false, canUnload: false },
    });
});

test("a FIBEX taken: its path and whether it is a file or a folder", () => {
    const file = fibexRow({ ...none, taken: "/fibex/ecu.xml", choice: "/fibex/ecu.xml" });
    assert.equal(file.value, "/fibex/ecu.xml");
    assert.deepEqual(file.descriptions, { kind: "file", muted: false, none: false, note: "", error: false, hasPath: true, canUnload: true });
    const folder = fibexRow({ ...none, taken: "/fibex", folder: true, choice: "/fibex" });
    assert.equal(folder.descriptions.kind, "folder");
});

test("a remembered FIBEX being read at the open: its path muted, reading", () => {
    const row = fibexRow({ ...none, choice: "/fibex/ecu.xml", read: "/fibex/ecu.xml", reading: true });
    assert.equal(row.value, "/fibex/ecu.xml");
    assert.deepEqual(row.descriptions, { kind: "", muted: true, none: false, note: "Reading...", error: false, hasPath: true, canUnload: true });
});

test("another FIBEX being read: the one taken shown, the one read named", () => {
    const row = fibexRow({ ...none, taken: "/fibex/a.xml", choice: "/fibex/a.xml", read: "/fibex/b.xml", reading: true });
    assert.equal(row.value, "/fibex/a.xml");
    assert.equal(row.descriptions.note, "Reading /fibex/b.xml...");
    assert.equal(row.descriptions.kind, "file");
});

test("a remembered FIBEX that can't be read: its path muted, why in the error color", () => {
    const row = fibexRow({ ...none, choice: "/fibex/ecu.xml", read: "/fibex/ecu.xml", problem: "can't read it" });
    assert.equal(row.value, "/fibex/ecu.xml");
    assert.deepEqual(row.descriptions, { kind: "", muted: true, none: false, note: "can't read it", error: true, hasPath: true, canUnload: true });
});

test("a FIBEX loaded that can't be read: the one before stays, why under it", () => {
    const taken = fibexRow({ ...none, taken: "/fibex/a.xml", choice: "/fibex/a.xml", read: "/fibex/b.xml", problem: "not FIBEX" });
    assert.equal(taken.value, "/fibex/a.xml");
    assert.deepEqual(taken.descriptions, { kind: "file", muted: false, none: false, note: "not FIBEX", error: true, hasPath: true, canUnload: true });
    const without = fibexRow({ ...none, read: "/fibex/b.xml", problem: "not FIBEX" });
    assert.equal(without.value, "None");
    assert.equal(without.descriptions.canUnload, true, "Unload drops the note too");
});
