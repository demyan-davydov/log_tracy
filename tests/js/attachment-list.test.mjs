// The list of the files sent in a log, see resources/attachment-list.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { attachmentRow, attachmentRows, copyKind, listWidthToApply, saveName, saveRefusal, saveStatus, savingText, selectionAfter, summary, filesCaption,
    fittedSize, pixelsText, selectionByKey, copyRefusal, noText, textFrameShown, textNote, textPut, textReadEnded, textReadSlow, textReadStarted,
    viewerOf }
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
    assert.equal(attachmentRow({ ...file, packets: 3, received: 5 }).progress, "3 of 3 packets, 100%",
        "a packet that came again past a missing one is counted: never more than there are");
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

test("the selection after a new list: a file kept while it is there, the Summary once it is gone", () => {
    const list = [{ id: 3 }, { id: 5 }];
    assert.equal(selectionAfter(5, list), 5);
    assert.equal(selectionAfter(4, list), summary, "the ring of a stream let it go");
    assert.equal(selectionAfter(summary, list), summary, "the Summary stays");
    assert.equal(selectionAfter(3, []), summary);
    assert.equal(selectionAfter(summary, []), summary, "a log with no files");
});

test("the arrows go through the Summary, then the files; at an end nothing moves", () => {
    const ids = [3, 5, 8];
    assert.equal(selectionByKey(5, ids, "ArrowDown"), 8);
    assert.equal(selectionByKey(5, ids, "ArrowUp"), 3);
    assert.equal(selectionByKey(summary, ids, "ArrowDown"), 3, "the Summary, then the first file");
    assert.equal(selectionByKey(3, ids, "ArrowUp"), summary, "up from the first file: the Summary");
    assert.equal(selectionByKey(8, ids, "ArrowDown"), null, "the last: no move");
    assert.equal(selectionByKey(summary, ids, "ArrowUp"), null, "the Summary is the first: no move");
    assert.equal(selectionByKey(summary, [], "ArrowDown"), null, "no files: the Summary alone");
    assert.equal(selectionByKey(5, ids, "Home"), null, "another key is not the list's");
});

test("the caption of the files: their number, digits grouped; none with no files", () => {
    assert.equal(filesCaption(3), "Files (3)");
    assert.equal(filesCaption(1234), "Files (1\u00a0234)");
    assert.equal(filesCaption(0), null);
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

test("text of a file: a read started waits for its number; the element is cleared for another file", () => {
    const started = textReadStarted(noText, 3, "3:complete", { read: 7 });
    assert.deepEqual(started, { asked: "3:complete", waiting: { read: 7, id: 3 }, shown: null, text: "", status: "reading", error: "",
        slow: false });
    assert.equal(textFrameShown(started), false, "no empty frame while there is no text");
});

test("text of a file: Reading... only while it has no text and its read is slow (textReadDelay)", () => {
    const started = textReadStarted(noText, 3, "3:complete", { read: 7 });
    assert.equal(textNote(started), null, "a quick read says nothing: no flicker");
    const slow = textReadSlow(started, 7);
    assert.deepEqual(textNote(slow), { text: "Reading...", error: false });
    assert.equal(textReadSlow(started, 6), started, "the delay of a read given up changes nothing");
    assert.equal(textNote(textReadEnded(slow, { read: 7, text: "abc" })), null, "its text came: gone");
    const shown = textPut(textReadEnded(slow, { read: 7, text: "abc" }));
    const again = textReadSlow(textReadStarted(shown, 3, "3:sending", { read: 8 }), 8);
    assert.equal(textNote(again), null, "read anew: its text of before is there, nothing to say");
    assert.equal(textFrameShown(again), true);
});

test("text of a file: the end of the read waited for is taken, put once, then dropped by the script", () => {
    const ended = textReadEnded(textReadStarted(noText, 3, "3:complete", { read: 7 }), { read: 7, text: "abc" });
    assert.deepEqual(ended, { asked: "3:complete", waiting: null, shown: 3, text: "abc", status: "text", error: "", slow: false });
    assert.equal(textNote(ended), null);
    assert.deepEqual(textPut(ended), { ...ended, text: null }, "in the element now: no copy of it kept");
});

test("text of a file: the end of a read given up is not taken", () => {
    const waiting = textReadStarted(noText, 3, "3:complete", { read: 8 });
    assert.equal(textReadEnded(waiting, { read: 7, text: "of the file before" }), waiting, "the same state: nothing to render");
    assert.equal(textReadEnded(noText, { read: 7, text: "a" }), noText, "none waited for (the log opened anew)");
});

test("text of a file: read anew (its state changed), its text of before stays till the new one comes", () => {
    const shown = textPut(textReadEnded(textReadStarted(noText, 3, "3:sending", { read: 7 }), { read: 7, text: "ab" }));
    const again = textReadStarted(shown, 3, "3:complete", { read: 8 });
    assert.equal(again.shown, 3);
    assert.equal(again.text, null, "the element keeps it");
    const other = textReadStarted(shown, 5, "5:complete", { read: 9 });
    assert.equal(other.shown, null);
    assert.equal(other.text, "", "never under another's name");
});

test("text of a file: an error, an empty file; the note in the language of the moment", () => {
    const refused = textReadStarted(noText, 3, "3:complete", { error: "no such file in the log" });
    assert.deepEqual(refused, { asked: "3:complete", waiting: null, shown: null, text: "", status: "error", error: "no such file in the log", slow: false });
    assert.deepEqual(textNote(refused), { text: "no such file in the log", error: true });
    const failed = textReadEnded(textReadStarted(noText, 3, "3:complete", { read: 7 }), { read: 7, error: "the log is gone" });
    assert.deepEqual(textNote(failed), { text: "the log is gone", error: true });
    assert.equal(failed.shown, null);
    const empty = textReadEnded(textReadStarted(noText, 3, "3:complete", { read: 7 }), { read: 7, text: "" });
    assert.deepEqual(textNote(empty), { text: "Empty file", error: false });
    assert.equal(empty.shown, 3);
    assert.equal(textFrameShown(empty), false, "the note alone, no empty frame above it");
});

test("copy of a text: only the text the page holds of the file; while it is read, or it couldn't be, the note says why", () => {
    const shown = textReadEnded(textReadStarted(noText, 3, "3:complete", { read: 7 }), { read: 7, text: "abc" });
    assert.equal(copyRefusal(3, shown), null);
    assert.equal(copyRefusal(3, textReadStarted(shown, 3, "3:complete", { read: 8 })), "Reading...",
        "read anew: not the text of before");
    assert.equal(copyRefusal(5, shown), "Reading...", "the text of another file is never copied");
    const refused = textReadStarted(noText, 3, "3:complete", { error: "no such file in the log" });
    assert.equal(copyRefusal(3, refused), "no such file in the log");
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

test("the line of a save tells a file shorter than its size in the log", () => {
    const ended = { running: false, name: "a.bin", path: "/tmp/a.bin", error: "", cancelled: false };
    const { text, error } = saveStatus({ ...ended, missingBytes: 500 });
    assert.ok(text.startsWith("a.bin saved") && text.includes("500 bytes") && text.endsWith(": /tmp/a.bin"), text); // the path last, to be copied
    assert.equal(error, false, "it is saved");
    assert.equal(saveStatus({ ...ended, missingBytes: 0 }).text, saveStatus(ended).text);
    assert.ok(!saveStatus({ ...ended, error: "Can't save the file: x", missingBytes: 500 }).text.includes("500"));
});

test("why Save... can't save a file now: its start is missing, another file is being saved; null if it can", () => {
    const row = attachmentRow(file);
    assert.equal(saveRefusal(row, null), null);
    assert.equal(saveRefusal(attachmentRow({ ...file, inTurn: 0 }), null), "The start of this file is not in the log");
    assert.equal(saveRefusal(row, { running: true }), "Another file is being saved");
    assert.equal(saveRefusal(row, { running: false, error: "" }), null, "one ended: it may save again");
});

test("how much came takes the plural form of the number of the packets, not of those that came", () => {
    setCatalog({ locale: "ru", messages: { "{received} of {packets} packet, {percent}%":
        { one: "one {packets}", few: "few {packets}", many: "many {packets}" } } });
    try {
        const of = packets => attachmentRow({ ...file, packets, received: 1 }).progress;
        assert.equal(of(21), "one 21");
        assert.equal(of(3), "few 3");
        assert.equal(of(5), "many 5");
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

test("fit: a picture larger than the room shrinks by its proportions to the side that limits it", () => {
    assert.deepEqual(fittedSize(800, 1200, 900, 300), { width: 200, height: 300 }, "the height limits it");
    assert.deepEqual(fittedSize(1200, 300, 600, 400), { width: 600, height: 150 }, "the width limits it");
    assert.deepEqual(fittedSize(1000, 1000, 333, 500), { width: 333, height: 333 });
    assert.deepEqual(fittedSize(1000, 3000, 500, 1000), { width: 333, height: 1000 }, "rounded down: never wider than the room");
});

test("fit: a picture smaller than the room keeps its own size", () => {
    assert.deepEqual(fittedSize(320, 240, 900, 600), { width: 320, height: 240 });
});

test("fit: nothing while a size is not known", () => {
    assert.equal(fittedSize(0, 0, 900, 600), null, "the picture not read yet");
    assert.equal(fittedSize(320, 240, 0, 600), null, "the room not laid out");
    assert.equal(fittedSize(NaN, 240, 900, 600), null);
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
