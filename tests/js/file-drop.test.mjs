// The files dragged over the window, see resources/file-drop.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { FileDrop, dropOutcome, filesToOpen, maxDropped } from "../../resources/file-drop.js";

const filesOf = data => ({ dataType: "file", data });

// A drag over a window whose folders are `folders`; what the test changes on the way: `blocked`, `time`, `folders`
function dropOf() {
    const world = { blocked: false, time: 0, folders: ["/logs"], asked: [] };
    world.isFile = path => { world.asked.push(path); return !world.folders.includes(path); };
    world.drop = new FileDrop({
        isFile: world.isFile,
        blocked: () => world.blocked,
        now: () => world.time
    });
    return world;
}

test("one file comes as its path, several as a list: they are opened in the order given", () => {
    const { drop } = dropOf();
    assert.equal(drop.accepts(filesOf("/a.dlt")), true);
    assert.deepEqual(drop.dropped(), ["/a.dlt"]);
    assert.equal(drop.accepts(filesOf(["/b.log", "/a.dlt"])), true);
    assert.deepEqual(drop.dropped(), ["/b.log", "/a.dlt"]);
});

test("a folder is not accepted, among files it is left out", () => {
    const { drop, isFile } = dropOf();
    assert.equal(drop.accepts(filesOf("/logs")), false);
    assert.deepEqual(drop.dropped(), []);
    assert.equal(drop.accepts(filesOf(["/logs", "/a.dlt"])), true);
    assert.deepEqual(filesToOpen(drop.dropped(), isFile), { files: ["/a.dlt"], total: 1 });
});

test("a text, a page or nothing at all is not accepted", () => {
    const { drop } = dropOf();
    for (const detail of [{ dataType: "text", data: "/a.dlt" }, { dataType: "html", data: "<b>a</b>" },
        filesOf(undefined), filesOf([]), null, undefined]) {
        assert.equal(drop.accepts(detail), false);
        assert.deepEqual(drop.dropped(detail), []);
    }
});

test("of many files the first ones are opened, all are counted, folders are not", () => {
    const { isFile } = dropOf();
    const many = Array.from({ length: maxDropped + 3 }, (_, i) => `/${i}.log`);
    assert.deepEqual(filesToOpen(["/logs", ...many], isFile), { files: many.slice(0, maxDropped), total: many.length });
    assert.equal(filesToOpen(many.slice(0, maxDropped), isFile).files.length, maxDropped);
    assert.deepEqual(filesToOpen([], isFile), { files: [], total: 0 });
});

test("the drop itself asks the disk nothing more: the drag of the system waits for it", () => {
    const { drop, asked } = dropOf();
    const files = filesOf(["/a.dlt", "/b.dlt", "/c.dlt"]);
    drop.accepts(files);
    const before = asked.length;
    assert.equal(drop.dropped(files).length, 3);
    assert.equal(asked.length, before);
});

test("an event that doesn't say what is dragged is of the drag that goes on", () => {
    const { drop } = dropOf();
    drop.accepts(filesOf("/a.dlt"));
    assert.equal(drop.accepts(undefined), true);
    assert.equal(drop.accepts({}), true);
});

test("a text dragged after files is not taken for them", () => {
    const { drop } = dropOf();
    drop.accepts(filesOf("/a.dlt"));
    assert.equal(drop.accepts({ dataType: "text", data: "a" }), false);
    assert.deepEqual(drop.dropped(), []);
});

test("nothing is accepted under a dialog, nor dropped under one opened on the way", () => {
    const world = dropOf();
    world.blocked = true;
    assert.equal(world.drop.accepts(filesOf("/a.dlt")), false);
    world.blocked = false;
    assert.equal(world.drop.accepts(filesOf("/a.dlt")), true);
    world.blocked = true;
    assert.equal(world.drop.accepts(filesOf("/a.dlt")), false);
    assert.deepEqual(world.drop.dropped(filesOf("/a.dlt")), []);
});

test("the files of a drag that left are forgotten; a drop right after it says them anew", () => {
    const { drop } = dropOf();
    drop.accepts(filesOf("/a.dlt"));
    drop.left();
    assert.deepEqual(drop.dropped(), []);
    drop.accepts(filesOf("/a.dlt"));
    drop.left();
    assert.deepEqual(drop.dropped(filesOf("/a.dlt")), ["/a.dlt"]);
    assert.deepEqual(drop.dropped(), [], "once");
});

test("while files are dragged the disk is asked once, and only till the first file", () => {
    const { drop, asked } = dropOf();
    for (let i = 0; i < 3; i++) drop.accepts(filesOf(["/logs", "/a.dlt", "/b.dlt"]));
    assert.deepEqual(asked, ["/logs", "/a.dlt"]);
});

test("a refusal is not for ever: the disk is asked again after a while", () => {
    const world = dropOf();
    assert.equal(world.drop.accepts(filesOf("/logs")), false);
    assert.equal(world.drop.accepts(filesOf("/logs")), false);
    assert.equal(world.asked.length, 1, "not at each move");
    world.folders = [];
    world.time += 60_000;
    assert.equal(world.drop.accepts(filesOf("/logs")), true);
});

test("an event of files that doesn't name them keeps the ones of the drag", () => {
    const { drop } = dropOf();
    drop.accepts(filesOf("/a.dlt"));
    assert.equal(drop.accepts({ dataType: "file" }), true);
    assert.deepEqual(drop.dropped({ dataType: "file" }), ["/a.dlt"]);
});

test("a slow disk is asked again the less often: it takes a small part of the drag", () => {
    let time = 0, asking = 0;
    const slowMs = 5000;
    const drop = new FileDrop({ isFile: () => { time += slowMs; asking += slowMs; return false; }, blocked: () => false, now: () => time });
    while (time < 1_000_000) {
        drop.accepts(filesOf("/slow"));
        time += 100; // to the next move
    }
    assert.ok(asking > slowMs, "asked again");
    assert.ok(asking < time / 5, `${asking} ms of ${time}`);
});

// The results of backend.openFile
const tab = { docId: 1 };
const archive = { listing: true, archive: "/a.zip" };
const failed = name => ({ failure: { name, kind: "unrecognized", error: "" } });

test("nothing is said when every file was taken and none failed", () => {
    assert.deepEqual(dropOutcome([tab, archive], 2), { text: "", failure: null });
});

test("files left out are told by how many were taken, failed ones and archives being read among them", () => {
    assert.equal(dropOutcome([tab, archive], 37).text, "The first 2 files of 37 were taken");
    assert.equal(dropOutcome([tab, failed("a.bin")], 37).text.split("\n")[0], "The first 2 files of 37 were taken");
});

test("each file that failed is told by its name and the reason", () => {
    assert.deepEqual(dropOutcome([failed("a.bin"), tab, failed("b.bin")], 3).text.split("\n"),
        ["a.bin: Format not recognized", "b.bin: Format not recognized"]);
});

test("of many failures some are named, the rest are counted: none goes unsaid", () => {
    const names = Array.from({ length: maxDropped }, (_, i) => `${i}.bin`);
    const lines = dropOutcome(names.map(failed), maxDropped).text.split("\n");
    const named = lines.length - 1;
    assert.ok(named > 0 && named < maxDropped);
    assert.equal(lines.at(-1), `And ${maxDropped - named} more files failed to open`);
});

test("a long name is cut in the middle, its extension stays", () => {
    const [line] = dropOutcome([failed(`trace_${"x".repeat(300)}_end.bin`)], 1).text.split(": ");
    assert.ok(line.length < 100, line);
    assert.match(line, /^trace_x+…x+_end\.bin$/);
});

test("the start screen says a failure only when no tab was shown", () => {
    assert.equal(dropOutcome([failed("a.bin"), tab], 2).failure, null);
    assert.equal(dropOutcome([failed("a.bin"), failed("b.bin")], 2).failure.name, "b.bin");
    assert.equal(dropOutcome([failed("a.bin"), archive], 2).failure.name, "a.bin", "the archive has no tab yet");
});
