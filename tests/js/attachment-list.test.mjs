// The list of the files sent in a log, see resources/attachment-list.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { attachmentRow, attachmentRows, copyKind, listWidthToApply, saveName, saveRefusal, saveStatus, savingText, selectionAfter,
    pixelsText, selectionByKey, textNote, viewerOf }
    from "../../resources/attachment-list.js";
import { setCatalog } from "../../resources/i18n/i18n.js";

// As backend.attachments gives one
const file = {
    id: 3, name: "/var/log/trigger.tar.lz4", date: "Mon Nov  3 10:19:51 2025", size: 119_480_325, packets: 116_681,
    received: 32_590, inTurn: 32_590, state: "incomplete", record: 1_840_918, lastRecord: 2_310_004, serial: 7,
    error: 0, osError: 0, type: "tar.lz4", kind: "archive", ext: "tar.lz4", preview: "",
};

test("a row: the name without its folder, the whole path, size, date and where its messages are", () => {
    const row = attachmentRow(file);
    assert.equal(row.id, 3);
    assert.equal(row.name, "trigger.tar.lz4");
    assert.equal(row.path, "/var/log/trigger.tar.lz4");
    assert.equal(row.unnamed, false);
    assert.equal(row.size, "113.9 MB");
    assert.equal(row.date, "Mon Nov  3 10:19:51 2025");
    assert.equal(row.record, 1_840_918);
    assert.equal(row.lastRecord, 2_310_004);
});

test("a row: a name with Windows folders, or none at all", () => {
    assert.equal(attachmentRow({ ...file, name: "C:\\logs\\a.png" }).name, "a.png");
    assert.equal(attachmentRow({ ...file, name: "a.png" }).name, "a.png");
});

test("a row: the state in words", () => {
    assert.equal(attachmentRow({ ...file, state: "sending" }).state, "receiving");
    assert.equal(attachmentRow({ ...file, state: "complete" }).state, "complete");
    assert.equal(attachmentRow({ ...file, state: "incomplete" }).state, "incomplete");
    assert.equal(attachmentRow({ ...file, state: "failed" }).state, "transfer failed");
});

test("a row: its state as the list marks it, an unknown one as incomplete", () => {
    assert.equal(attachmentRow({ ...file, state: "sending" }).mark, "sending");
    assert.equal(attachmentRow({ ...file, state: "complete" }).mark, "complete");
    assert.equal(attachmentRow({ ...file, state: "incomplete" }).mark, "incomplete");
    assert.equal(attachmentRow({ ...file, state: "failed" }).mark, "failed");
    assert.equal(attachmentRow({ ...file, state: "" }).mark, "incomplete");
});

test("a row: the tooltip of its mark, the state and how much came while it comes or is incomplete", () => {
    assert.equal(attachmentRow(file).stateTip, "incomplete · 32\u00a0590 of 116\u00a0681 packets, 27%");
    assert.equal(attachmentRow({ ...file, state: "sending", received: 1 }).stateTip, "receiving · 1 of 116\u00a0681 packets, 0%");
    assert.equal(attachmentRow({ ...file, state: "complete", received: 116_681 }).stateTip, "complete");
    assert.equal(attachmentRow({ ...file, state: "failed" }).stateTip, "transfer failed");
});

test("a row: how much came, while it comes and when it is incomplete; nothing for a whole file", () => {
    assert.equal(attachmentRow(file).progress, "32\u00a0590 of 116\u00a0681 packets, 27%");
    assert.equal(attachmentRow({ ...file, state: "sending", received: 116_680 }).progress,
        "116\u00a0680 of 116\u00a0681 packets, 99%", "not 100% before the last one");
    assert.equal(attachmentRow({ ...file, state: "complete", received: 116_681 }).progress, null);
    assert.equal(attachmentRow({ ...file, state: "failed" }).progress, null);
});

test("a row: a transfer whose start is not in the log has no name, size, or count of its packets", () => {
    const row = attachmentRow({ ...file, name: "", size: 0, packets: 0, received: 12, inTurn: 0, date: "" });
    assert.equal(row.unnamed, true);
    assert.equal(row.name, "No name, its start is not in the log");
    assert.equal(row.path, "");
    assert.equal(row.size, null);
    assert.equal(row.progress, "12 packets");
});

test("a row: an empty file is complete with its size of 0 bytes", () => {
    const row = attachmentRow({ ...file, size: 0, packets: 0, received: 0, inTurn: 0, state: "complete" });
    assert.equal(row.size, "0 bytes");
    assert.equal(row.progress, null);
});

test("the rows of a list, in its order; none for none", () => {
    assert.deepEqual(attachmentRows([file, { ...file, id: 4 }]).map(row => row.id), [3, 4]);
    assert.deepEqual(attachmentRows([]), []);
    assert.deepEqual(attachmentRows(null), []);
});

test("the selection after a new list: kept while its file is there, none once it is gone", () => {
    const list = [{ id: 3 }, { id: 5 }];
    assert.equal(selectionAfter(5, list), 5);
    assert.equal(selectionAfter(4, list), null, "the ring of a stream let it go");
    assert.equal(selectionAfter(null, list), null, "nothing selected stays so");
    assert.equal(selectionAfter(3, []), null);
});

test("the arrows select the next file or the one before; at an end nothing moves", () => {
    const ids = [3, 5, 8];
    assert.equal(selectionByKey(5, ids, "ArrowDown"), 8);
    assert.equal(selectionByKey(5, ids, "ArrowUp"), 3);
    assert.equal(selectionByKey(8, ids, "ArrowDown"), null, "the last: no move");
    assert.equal(selectionByKey(3, ids, "ArrowUp"), null, "the first: no move");
    assert.equal(selectionByKey(null, ids, "ArrowDown"), 3, "none selected: down takes the first");
    assert.equal(selectionByKey(null, ids, "ArrowUp"), 8, "none selected: up takes the last");
    assert.equal(selectionByKey(null, [], "ArrowDown"), null, "no files");
    assert.equal(selectionByKey(5, ids, "Home"), null, "another key is not the list's");
});

test("the name a file is saved by: its own without folders; .incomplete before the extension the backend found", () => {
    const whole = { ...file, state: "complete" };
    assert.equal(saveName(whole), "trigger.tar.lz4");
    assert.equal(saveName(file), "trigger.incomplete.tar.lz4", "a compressed archive keeps its whole extension");
    assert.equal(saveName({ ...file, name: "C:\\logs\\a.PNG", ext: "png", state: "sending" }), "a.incomplete.PNG",
        "its extension as it is written");
    assert.equal(saveName({ ...file, name: "log.txt.gz", ext: "txt.gz" }), "log.incomplete.txt.gz");
    assert.equal(saveName({ ...file, name: "report.v2.pdf", ext: "pdf" }), "report.v2.incomplete.pdf");
    assert.equal(saveName({ ...file, name: "core", ext: "" }), "core.incomplete", "no extension");
    assert.equal(saveName({ ...file, name: ".profile", ext: "" }), ".profile.incomplete", "a name that starts with its dot");
    assert.equal(saveName({ ...file, name: "a.bin", ext: "bin", state: "failed" }), "a.incomplete.bin");
    assert.equal(saveName({ ...file, name: "", ext: "", serial: 4343 }), "file-4343.incomplete", "no name: its serial");
    assert.equal(saveName({ ...file, name: "", ext: "", serial: null, id: 2 }), "file-2.incomplete");
});

test("a row: its type in words, by the id the backend gives", () => {
    assert.equal(attachmentRow(file).type, "TAR.LZ4");
    assert.equal(attachmentRow({ ...file, type: "png", kind: "image" }).type, "PNG");
    assert.equal(attachmentRow({ ...file, type: "text", kind: "text" }).type, "text");
    assert.equal(attachmentRow({ ...file, type: "binary", kind: "binary" }).type, "binary");
});

test("a row: the class of the plate of its type, the id with a dash for a dot; binary for none", () => {
    assert.equal(attachmentRow(file).formatClass, "tar-lz4");
    assert.equal(attachmentRow({ ...file, type: "png" }).formatClass, "png");
    assert.equal(attachmentRow({ ...file, type: "text" }).formatClass, "text");
    assert.equal(attachmentRow({ ...file, type: "binary" }).formatClass, "binary");
    assert.equal(attachmentRow({ ...file, type: "" }).formatClass, "binary");
});

test("what the right part shows of a file: its picture, its text, or a note", () => {
    const picture = { ...file, type: "png", kind: "image", preview: "this://attachment/1/1/3/complete" };
    assert.deepEqual(viewerOf(attachmentRow(picture)), { kind: "image", src: "this://attachment/1/1/3/complete" });
    assert.deepEqual(viewerOf(attachmentRow({ ...file, type: "json", kind: "text" })), { kind: "text" });
    assert.deepEqual(viewerOf(attachmentRow(file)), { kind: "note", text: "Binary file" });
    assert.deepEqual(viewerOf(attachmentRow({ ...file, type: "json", kind: "text", inTurn: 0 })),
        { kind: "note", text: "The start of this file is not in the log" }, "as Save... says why");
    assert.deepEqual(viewerOf(attachmentRow({ ...picture, preview: "", inTurn: 0 })),
        { kind: "note", text: "The start of this file is not in the log" });
});

test("the note under the text of a file: an error, an empty file; none for a text", () => {
    assert.deepEqual(textNote({ error: "Can't read" }), { text: "Can't read", error: true });
    assert.deepEqual(textNote({ text: "" }), { text: "Empty file", error: false });
    assert.equal(textNote({ text: "a" }), null);
});

test("the width of the list a page gives its frameset: the one known, once; none while none is known", () => {
    assert.equal(listWidthToApply(null, null), null, "the width of the markup");
    assert.equal(listWidthToApply("240dip", null), "240dip");
    assert.equal(listWidthToApply("240dip", "240dip"), null, "given already");
    assert.equal(listWidthToApply("260dip", "240dip"), "260dip", "another page moved it");
});

test("a row: whether something of the file can be saved, and its name", () => {
    assert.equal(attachmentRow(file).canSave, true);
    assert.equal(attachmentRow(file).saveName, "trigger.incomplete.tar.lz4");
    assert.equal(attachmentRow({ ...file, inTurn: 0 }).canSave, false, "its first packet is missing");
    assert.equal(attachmentRow({ ...file, size: 0, packets: 0, inTurn: 0, state: "complete" }).canSave, true,
        "an empty file");
});

test("the progress of a save in words, with the name of its file", () => {
    assert.equal(savingText(null, "a.bin"), "Saving a.bin...");
    assert.equal(savingText({ written: 0, packets: 0 }, "a.bin"), "Saving a.bin...");
    assert.equal(savingText({ written: 45, packets: 100 }, "a.bin"), "Saving a.bin... 45%");
    assert.equal(savingText({ written: 100, packets: 100 }, "a.bin"), "Saving a.bin... 100%");
});

test("the line of the save of the application: running, written where, failed; nothing after a cancel or none", () => {
    assert.equal(saveStatus(null), null);
    assert.deepEqual(saveStatus({ running: true, name: "a.bin", progress: { written: 1, packets: 4 } }),
        { text: "Saving a.bin... 25%", running: true, error: false });
    assert.deepEqual(saveStatus({ running: false, name: "a.bin", path: "/tmp/a.bin", error: "", cancelled: false }),
        { text: "a.bin saved: /tmp/a.bin", running: false, error: false });
    assert.deepEqual(saveStatus({ running: false, name: "a.bin", path: "/tmp/a.bin", error: "Can't save the file: x", cancelled: false }),
        { text: "Can't save the file: x", running: false, error: true });
    assert.equal(saveStatus({ running: false, name: "a.bin", path: "/tmp/a.bin", error: "", cancelled: true }), null,
        "the user cancelled it: nothing to tell");
});

test("why Save... can't save a file now: its start is missing, another file is being saved; null if it can", () => {
    const row = attachmentRow(file);
    assert.equal(saveRefusal(row, null), null);
    assert.equal(saveRefusal(attachmentRow({ ...file, inTurn: 0 }), null), "The start of this file is not in the log");
    assert.equal(saveRefusal(row, { running: true }), "Another file is being saved");
    assert.equal(saveRefusal(row, { running: false, error: "" }), null, "one ended: it may save again");
});

test("in russian: how much came agrees with the number of packets", () => {
    setCatalog(JSON.parse(readFileSync(new URL("../../resources/i18n/translations/ru.json", import.meta.url), "utf8")));
    try {
        const of = packets => attachmentRow({ ...file, packets, received: 1 }).progress;
        assert.equal(of(21), "1 из 21 пакета, 4%");
        assert.equal(of(3), "1 из 3 пакетов, 33%");
        assert.equal(of(5), "1 из 5 пакетов, 20%");
    } finally {
        setCatalog(null);
    }
});

test("pixels: the size of a picture as width x height, nothing for a size that is none", () => {
    assert.equal(pixelsText(320, 240), "320\u00d7240");
    assert.equal(pixelsText(1920, 1080.4), "1920\u00d71080");
    assert.equal(pixelsText(0, 0), "");
    assert.equal(pixelsText(NaN, 10), "");
    assert.equal(pixelsText(undefined, undefined), "");
});

test("copy: a text is copied as text, a picture as a picture, nothing else", () => {
    const row = extra => attachmentRow({ ...file, ...extra });
    assert.equal(copyKind(row({ kind: "text" }), null), "text");
    assert.equal(copyKind(row({ kind: "image", preview: "this://attachment/1/1/3/complete" }), null), "image");
    assert.equal(copyKind(row({ kind: "archive" }), null), null, "a binary file");
    assert.equal(copyKind(row({ kind: "text", inTurn: 0 }), null), null, "its start is not in the log");
    assert.equal(copyKind(row({ kind: "image", preview: "" }), null), null, "no picture came yet");
});

test("copy: a picture Sciter couldn't show is not copied", () => {
    const row = attachmentRow({ ...file, kind: "image", preview: "this://attachment/1/1/3/complete" });
    assert.equal(copyKind(row, "this://attachment/1/1/3/complete"), null);
    assert.equal(copyKind(row, "this://attachment/1/1/9/complete"), "image");
});
