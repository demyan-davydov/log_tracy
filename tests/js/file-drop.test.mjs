// The files dragged over the window, see resources/file-drop.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { FileDrop } from "../../resources/file-drop.js";

const folders = ["/logs"];

function dropOf({ blocked = false } = {}) {
    const asked = [];
    const drop = new FileDrop({
        isFile: path => { asked.push(path); return !folders.includes(path); },
        blocked: () => blocked
    });
    return { drop, asked };
}

test("one file comes as its path, several as a list: they are taken in the order given", () => {
    const { drop } = dropOf();
    assert.equal(drop.accepts({ dataType: "file", data: "/a.dlt" }), true);
    assert.deepEqual(drop.take(), ["/a.dlt"]);
    assert.equal(drop.accepts({ dataType: "file", data: ["/b.log", "/a.dlt"] }), true);
    assert.deepEqual(drop.take(), ["/b.log", "/a.dlt"]);
});

test("a folder is not accepted, among files it is left out", () => {
    const { drop } = dropOf();
    assert.equal(drop.accepts({ dataType: "file", data: "/logs" }), false);
    assert.deepEqual(drop.take(), []);
    assert.equal(drop.accepts({ dataType: "file", data: ["/logs", "/a.dlt"] }), true);
    assert.deepEqual(drop.take(), ["/a.dlt"]);
});

test("a text, a page or nothing at all is not accepted", () => {
    const { drop } = dropOf();
    for (const detail of [{ dataType: "text", data: "/a.dlt" }, { dataType: "html", data: "<b>a</b>" },
        { dataType: "file" }, { dataType: "file", data: [] }, null, undefined])
        assert.equal(drop.accepts(detail), false);
    assert.deepEqual(drop.take(), []);
});

test("nothing is accepted under a dialog", () => {
    const { drop } = dropOf({ blocked: true });
    assert.equal(drop.accepts({ dataType: "file", data: "/a.dlt" }), false);
    assert.deepEqual(drop.take(), []);
});

test("the files taken are not given again, nor those of a drag that left", () => {
    const { drop } = dropOf();
    drop.accepts({ dataType: "file", data: "/a.dlt" });
    drop.take();
    assert.deepEqual(drop.take(), []);
    drop.accepts({ dataType: "file", data: "/a.dlt" });
    drop.accepts({ dataType: "text", data: "a" });
    assert.deepEqual(drop.take(), []);
});

test("the disk is asked once while the same files are dragged", () => {
    const { drop, asked } = dropOf();
    for (let i = 0; i < 3; i++) drop.accepts({ dataType: "file", data: ["/a.dlt", "/logs"] });
    assert.deepEqual(asked, ["/a.dlt", "/logs"]);
});
