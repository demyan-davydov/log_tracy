// Whether a dialog of the window is open, see resources/open-dialogs.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { dialogOpen, whileDialog } from "../../resources/open-dialogs.js";

test("a dialog is open while its opening goes on, whose result comes back", () => {
    assert.equal(dialogOpen(), false);
    assert.equal(whileDialog(() => { assert.equal(dialogOpen(), true); return "path"; }), "path");
    assert.equal(dialogOpen(), false);
});

test("one closed over another leaves that one open", () => {
    whileDialog(() => {
        whileDialog(() => {});
        assert.equal(dialogOpen(), true);
    });
    assert.equal(dialogOpen(), false);
});

test("a dialog that throws is open no more", () => {
    assert.throws(() => whileDialog(() => { throw new Error("no such page"); }), /no such page/);
    assert.equal(dialogOpen(), false);
});
