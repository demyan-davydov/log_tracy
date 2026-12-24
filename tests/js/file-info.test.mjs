// What the File Info page of a document shows, see resources/file-info.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { damageText, droppedText, durationText, fileSummary, groupDigits, sizeText, timeRangeText } from "../../resources/file-info.js";
import { setCatalog } from "../../resources/i18n/i18n.js";

const info = { name: "a.dlt", path: "/logs/a.dlt", format: "DLT", formatId: "dlt", detectedId: "text", bytes: 257_215_283, records: 1234567 };

test("the Summary: the full path, the size with the number of records, the format to open it anew in; no labels", () => {
    assert.deepEqual(fileSummary(info, "ready"), {
        path: "/logs/a.dlt",
        size: "245.3 MB, 1 234 567 records,",
        dropped: null,
        format: { name: "DLT", current: "dlt", detected: "text", unfit: [] },
        fibex: null,
        damage: null,
    });
});

test("a log of a damaged archive read whole says its records may be wrong; a sound one nothing", () => {
    assert.equal(damageText({ ...info, damaged: true }), "The archive is damaged: some records may be wrong");
    assert.equal(fileSummary({ ...info, damaged: true }, "ready").damage, damageText({ ...info, damaged: true }));
    assert.equal(damageText(info), null);
    assert.equal(damageText(null), null, "a document that isn't open");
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
    const summary = fileSummary(trimmed, "ready");
    assert.equal(summary.size, "245.3 MB, 1 234 567 records,");
    assert.equal(summary.dropped, "5 000 000 earlier records removed,");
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
    const loading = fileSummary(trimmed, "loadingFile");
    assert.equal(loading.size, "245.3 MB, 1 234 567 records, loading...,");
    assert.equal(loading.dropped, "5 000 000 earlier records removed,");
    const failed = fileSummary(trimmed, "loadFailed");
    assert.equal(failed.size, "245.3 MB, 1 234 567 records, not loaded completely,");
    assert.equal(failed.dropped, "5 000 000 earlier records removed,");
});

test("in another language what went takes the plural form of its count, digits grouped", () => {
    setCatalog({ locale: "ru", messages: {
        "{count} earlier record removed": { one: "one {count}", few: "few {count}", many: "many {count}" },
        "earlier records removed": "some",
    } });
    try {
        assert.equal(droppedText({ ...trimmed, firstRecord: 21 }), "one 21");
        assert.equal(droppedText({ ...trimmed, firstRecord: 3 }), "few 3");
        assert.equal(droppedText(trimmed), `many ${groupDigits(trimmed.firstRecord)}`);
        assert.equal(droppedText({ ...trimmed, openedTrimmed: true }), "some");
    } finally {
        setCatalog(null);
    }
});

test("a stream shows its address where a file shows its path", () => {
    assert.equal(fileSummary({ ...info, path: "tcp://127.0.0.1:3490", stream: true }, "ready").path, "tcp://127.0.0.1:3490");
});

test("a log with no format (its file lost) offers no Open as", () => {
    assert.equal(fileSummary({ ...info, format: "", formatId: "" }, "ready").format, null);
});

test("a comma ends the size only when a piece follows it on the line: the format or the FIBEX", () => {
    const bare = { ...info, format: "", formatId: "" };
    assert.equal(fileSummary(bare, "ready").size, "245.3 MB, 1\u00a0234\u00a0567 records");
    const gone = fileSummary({ ...bare, firstRecord: 2 }, "ready");
    assert.equal(gone.size, "245.3 MB, 1\u00a0234\u00a0567 records,", "what is gone follows");
    assert.equal(gone.dropped, "2 earlier records removed");
});

test("one record is a record", () => {
    assert.equal(fileSummary({ ...info, records: 1 }, "ready").size, "245.3 MB, 1 record,");
});

test("while the file loads the number of records is the count so far", () => {
    assert.equal(fileSummary(info, "loadingFile").size, "245.3 MB, 1 234 567 records, loading...,");
});

test("after a failed load the number of records is only of the part loaded", () => {
    assert.equal(fileSummary(info, "loadFailed").size,
        "245.3 MB, 1\u00a0234\u00a0567 records, not loaded completely,");
});

test("a document that isn't open has no Summary", () => {
    assert.equal(fileSummary(null, "ready"), null);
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
const none = { taken: "", folder: false, choice: "", leftOut: "", read: "", reading: false, problem: "" };
const fibexRow = (descriptions) => fileSummary({ ...info, descriptions }, "ready").fibex;

test("a log that takes no FIBEX has no FIBEX part", () => {
    assert.equal(fileSummary({ ...info, descriptions: null }, "ready").fibex, null);
    assert.equal(fileSummary(info, "ready").fibex, null);
});

test("the FIBEX part: none, nothing to unload", () => {
    assert.deepEqual(fibexRow(none), {
        value: "None", descriptions: { kind: "", muted: true, none: true, notes: [], hasPath: false, canUnload: false },
    });
});

test("a FIBEX taken: its path and whether it is a file or a folder", () => {
    const file = fibexRow({ ...none, taken: "/fibex/ecu.xml", choice: "/fibex/ecu.xml" });
    assert.equal(file.value, "/fibex/ecu.xml");
    assert.deepEqual(file.descriptions, { kind: "file", muted: false, none: false, notes: [], hasPath: true, canUnload: true });
    const folder = fibexRow({ ...none, taken: "/fibex", folder: true, choice: "/fibex" });
    assert.equal(folder.descriptions.kind, "folder");
});

test("a remembered FIBEX being read at the open: its path muted, reading", () => {
    const row = fibexRow({ ...none, choice: "/fibex/ecu.xml", read: "/fibex/ecu.xml", reading: true });
    assert.equal(row.value, "/fibex/ecu.xml");
    assert.deepEqual(row.descriptions, { kind: "", muted: true, none: false, notes: [{ text: "Reading...", look: "" }], hasPath: true, canUnload: true });
});

test("another FIBEX being read: the one taken shown, the one read named", () => {
    const row = fibexRow({ ...none, taken: "/fibex/a.xml", choice: "/fibex/a.xml", read: "/fibex/b.xml", reading: true });
    assert.equal(row.value, "/fibex/a.xml");
    assert.deepEqual(row.descriptions.notes, [{ text: "Reading /fibex/b.xml...", look: "" }]);
    assert.equal(row.descriptions.kind, "file");
});

test("a remembered FIBEX that can't be read: its path muted, why in the error color", () => {
    const row = fibexRow({ ...none, choice: "/fibex/ecu.xml", read: "/fibex/ecu.xml", problem: "can't read it" });
    assert.equal(row.value, "/fibex/ecu.xml");
    assert.deepEqual(row.descriptions, { kind: "", muted: true, none: false, notes: [{ text: "can't read it", look: "error" }], hasPath: true, canUnload: true });
});

test("a FIBEX loaded that can't be read: the one before stays, why under it", () => {
    const taken = fibexRow({ ...none, taken: "/fibex/a.xml", choice: "/fibex/a.xml", read: "/fibex/b.xml", problem: "not FIBEX" });
    assert.equal(taken.value, "/fibex/a.xml");
    assert.deepEqual(taken.descriptions, { kind: "file", muted: false, none: false, notes: [{ text: "not FIBEX", look: "error" }], hasPath: true, canUnload: true });
    const without = fibexRow({ ...none, read: "/fibex/b.xml", problem: "not FIBEX" });
    assert.equal(without.value, "None");
    assert.equal(without.descriptions.canUnload, true, "Unload drops the note too");
});

test("a FIBEX folder taken without some of its files: which were left out, under it, no failure; still told beside another read", () => {
    const partly = { ...none, taken: "/fibex", folder: true, choice: "/fibex", leftOut: "1 of 3 files left out" };
    const left = { text: "1 of 3 files left out", look: "incomplete" };
    const row = fibexRow(partly);
    assert.equal(row.value, "/fibex");
    assert.deepEqual(row.descriptions, { kind: "folder", muted: false, none: false, notes: [left], hasPath: true, canUnload: true });
    assert.deepEqual(fibexRow({ ...partly, read: "/b.xml", reading: true }).descriptions.notes, [left, { text: "Reading /b.xml...", look: "" }]);
    assert.deepEqual(fibexRow({ ...partly, read: "/b.xml", problem: "not FIBEX" }).descriptions.notes, [left, { text: "not FIBEX", look: "error" }]);
});

test("a duration: its largest unit and at most the two after it, a unit of zero left out", () => {
    const s = 1000, min = 60 * s, h = 60 * min, d = 24 * h;
    assert.equal(durationText(d + 15 * h + 35 * min + 12 * s), "1 d 15 h 35 min", "the seconds of days left out");
    assert.equal(durationText(2 * h + 5 * s), "2 h 5 s", "no minutes");
    assert.equal(durationText(3 * h), "3 h");
    assert.equal(durationText(45 * s + 999), "45 s", "the fraction cut");
    assert.equal(durationText(400 * d), "400 d");
    assert.equal(durationText(999), "less than a second");
});

test("the time range of the log: from, to and the duration between them; one time alone when they are one", () => {
    assert.equal(timeRangeText({ from: "2026/03/12 14:05:11", to: "2026/03/14 05:41:02", ms: 142_551_000 }),
        "2026/03/12\u00a014:05:11 — 2026/03/14\u00a005:41:02 · 1 d 15 h 35 min", "a time is never cut at its space");
    assert.equal(timeRangeText({ from: "2026/03/12 14:05:11", to: "2026/03/12 14:05:11", ms: 0 }), "2026/03/12\u00a014:05:11");
    assert.equal(timeRangeText({ from: "10:00:00", to: "10:00:00", ms: 86_400_000 }), "10:00:00 — 10:00:00 · 1 d", "a day later, no dates");
    assert.equal(timeRangeText(null), null, "not known");
});

test("the time range of the log: the order of its times, a last piece that never breaks, none while it isn't told", () => {
    const range = { from: "2026/03/12 14:05:11", to: "2026/03/14 05:41:02", ms: 142_551_000 };
    const line = "2026/03/12\u00a014:05:11 — 2026/03/14\u00a005:41:02 · 1 d 15 h 35 min";
    assert.equal(timeRangeText({ ...range, inOrder: true }), `${line} · times\u00a0in\u00a0order`);
    assert.equal(timeRangeText({ ...range, inOrder: false }), `${line} · times\u00a0out\u00a0of\u00a0order`);
    assert.equal(timeRangeText(range), line, "the summary doesn't tell it yet");
    assert.equal(timeRangeText({ from: "a b", to: "a b", ms: 0, inOrder: false }), "a\u00a0b · times\u00a0out\u00a0of\u00a0order",
        "one time to the second: the milliseconds may still go back");
    assert.equal(timeRangeText({ from: "a b", to: "a b", ms: 0 }), "a\u00a0b");
});
