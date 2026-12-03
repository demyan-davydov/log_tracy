// The archives being opened from the script's side, see resources/archive-open.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { ArchiveOpenings } from "../../resources/archive-open.js";

test("an archive listed twice shows one window of progress", () => {
    const openings = new ArchiveOpenings();
    assert.equal(openings.started("/a.zip", null), true);
    assert.equal(openings.started("/a.zip", null), false, "opened again while it is listed");
    openings.ended({ archive: "/a.zip", cancelled: true });
    assert.equal(openings.started("/a.zip", null), true, "listed anew once it ended");
});

test("one log is opened at once, of more the user chooses, a failure is told, a cancel does nothing", () => {
    const openings = new ArchiveOpenings();
    openings.started("/a.zip", null);
    assert.deepEqual(openings.ended({ archive: "/a.zip", files: ["/a.zip/x.log"] }),
        { kind: "open", files: ["/a.zip/x.log"], formatId: null });
    openings.started("/a.zip", null);
    assert.deepEqual(openings.ended({ archive: "/a.zip", files: ["/a.zip/x.log", "/a.zip/y.log"] }),
        { kind: "choose", files: ["/a.zip/x.log", "/a.zip/y.log"], formatId: null });
    const failure = { path: "/a.zip", error: "the archive is damaged", kind: "system" };
    assert.deepEqual(openings.ended({ archive: "/a.zip", failure }), { kind: "failure", failure });
    assert.deepEqual(openings.ended({ archive: "/a.zip", cancelled: true }), { kind: "none" });
});

test("the files of an archive opened in a format picked are opened in it", () => {
    const openings = new ArchiveOpenings();
    openings.started("/a.zip", "dlt");
    assert.deepEqual(openings.ended({ archive: "/a.zip", files: ["/a.zip/x.log"] }),
        { kind: "open", files: ["/a.zip/x.log"], formatId: "dlt" });
    openings.started("/b.zip", "");
    assert.equal(openings.ended({ archive: "/b.zip", files: ["/b.zip/x", "/b.zip/y"] }).formatId, "", "detected again");
});

test("opened again in another format while it is listed, its files are opened in that one", () => {
    const openings = new ArchiveOpenings();
    assert.equal(openings.started("/a.zip", null), true);
    assert.equal(openings.started("/a.zip", "dlt"), false, "one window of progress");
    assert.equal(openings.ended({ archive: "/a.zip", files: ["/a.zip/x.log"] }).formatId, "dlt");
});
