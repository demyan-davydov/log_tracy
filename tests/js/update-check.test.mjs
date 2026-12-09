import test from "node:test";
import assert from "node:assert/strict";
import { compareVersions, parseVersion, updateOfRelease } from "../../resources/update-check.js";

test("a version: its numbers, with or without the v of a tag", () => {
    assert.deepEqual(parseVersion("0.9.4"), [0, 9, 4]);
    assert.deepEqual(parseVersion("v1.10.0"), [1, 10, 0]);
    assert.deepEqual(parseVersion(" v2.0 "), [2, 0]);
});

test("not a version: null", () => {
    for (const text of [undefined, null, 1, "", "v", "1..2", "1.2.x", "1.2.3-rc1", "latest", ".1"])
        assert.equal(parseVersion(text), null, String(text));
});

test("versions compare by their numbers, a missing one as 0", () => {
    assert.ok(compareVersions([0, 9, 5], [0, 9, 4]) > 0);
    assert.ok(compareVersions([0, 9, 4], [0, 10, 0]) < 0, "by numbers, not by text");
    assert.ok(compareVersions([1, 0], [0, 99, 99]) > 0);
    assert.equal(compareVersions([1, 0], [1, 0, 0]), 0);
});

test("a newer release: its version and the page of its tag", () => {
    assert.deepEqual(updateOfRelease("0.9.4", { tag_name: "v0.9.5", html_url: "https://example.com/elsewhere" }), {
        state: "available",
        version: "0.9.5",
        url: "https://github.com/demyan-davydov/log_tracy/releases/tag/v0.9.5",
    });
});

test("the same or an older release: the latest version is installed", () => {
    assert.deepEqual(updateOfRelease("0.9.4", { tag_name: "v0.9.4" }), { state: "latest" });
    assert.deepEqual(updateOfRelease("0.9.4", { tag_name: "v0.9.3" }), { state: "latest" });
});

test("an answer without a release version, or a version of the program not told: failed", () => {
    for (const release of [undefined, null, "v0.9.5", {}, { tag_name: "nightly" }, { tag_name: 5 }])
        assert.deepEqual(updateOfRelease("0.9.4", release), { state: "failed" }, JSON.stringify(release));
    assert.deepEqual(updateOfRelease("", { tag_name: "v0.9.5" }), { state: "failed" });
});

test("a version of the program with a suffix: compared by its numbers, before the release of them", () => {
    assert.deepEqual(updateOfRelease("0.9.4-dev", { tag_name: "v0.9.4" }).state, "available", "0.9.4-dev comes before 0.9.4");
    assert.deepEqual(updateOfRelease("0.9.5-dev", { tag_name: "v0.9.4" }), { state: "latest" });
    assert.equal(updateOfRelease("0.9.4+local", { tag_name: "v0.9.5" }).state, "available");
    assert.deepEqual(updateOfRelease("dev", { tag_name: "v0.9.5" }), { state: "failed" }, "no numbers at all");
});
