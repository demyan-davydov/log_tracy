// Which key a press is, see resources/pressed-key.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { pressedKey } from "../../resources/pressed-key.js";

test("pressedKey: the Enter of the numeric keypad is Enter", () => {
    assert.equal(pressedKey({ code: "NumpadEnter" }), "Enter");
});

test("pressedKey: any other key is its code, a digit of the keypad too", () => {
    for (const code of ["Enter", "Escape", "Space", "ArrowDown", "Numpad1"])
        assert.equal(pressedKey({ code }), code);
});
