// The list of the files sent in a log, see resources/attachment-list.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { attachmentRow, attachmentRows, selectionAfter } from "../../resources/attachment-list.js";

// As backend.attachments gives one
const file = {
    id: 3, name: "/var/log/trigger.tar.lz4", date: "Mon Nov  3 10:19:51 2025", size: 119_480_325, packets: 116_681,
    received: 32_590, inTurn: 32_590, state: "incomplete", record: 1_840_918, lastRecord: 2_310_004, serial: 7,
    error: 0, osError: 0,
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
