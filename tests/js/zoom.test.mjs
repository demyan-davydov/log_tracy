// The zoom of the log tables, see resources/zoom.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { fontSizeRange, zoomedSize, zoomOfKey, wheelZooms, deferredZoomSave, zoomTurns } from "../../resources/zoom.js";

const { min, max, step } = fontSizeRange;

test("a step goes in or out, in the range and on the steps of the slider of Settings", () => {
    assert.ok(zoomedSize(100, "in") > 100);
    assert.ok(zoomedSize(100, "out") < 100);
    assert.equal(zoomedSize(max, "in"), max);
    assert.equal(zoomedSize(min, "out"), min);
    for (let size = min; size <= max; size += step) {
        for (const direction of ["in", "out"])
            assert.equal((zoomedSize(size, direction) - min) % step, 0, `${size} ${direction}`);
    }
});

test("a size out of the range or off the steps (edited settings) comes back into both", () => {
    for (const size of [1, 137, 900]) {
        for (const direction of ["in", "out"]) {
            const next = zoomedSize(size, direction);
            assert.ok(next >= min && next <= max && (next - min) % step === 0, `${size} ${direction}: ${next}`);
        }
    }
});

test("one step of the zoom is one step of the slider of Settings", () => {
    assert.equal(zoomedSize(100, "in"), 100 + step);
    assert.equal(zoomedSize(100, "out"), 100 - step);
});

test("reset is the normal size", () => {
    assert.equal(zoomedSize(160, "reset"), 100);
    assert.equal(zoomedSize(min, "reset"), 100);
});

const press = (code, modifiers = {}) => ({ code, metaKey: false, ctrlKey: false, altKey: false, shiftKey: false, ...modifiers });

test("Cmd on macOS, Ctrl elsewhere, with plus, minus or zero of either block", () => {
    for (const mac of [true, false]) {
        const primary = mac ? { metaKey: true } : { ctrlKey: true };
        for (const code of ["Equal", "NumpadAdd"])
            assert.equal(zoomOfKey(press(code, primary), mac), "in", code);
        assert.equal(zoomOfKey(press("Equal", { ...primary, shiftKey: true }), mac), "in", "the plus itself");
        for (const code of ["Minus", "NumpadSubtract"])
            assert.equal(zoomOfKey(press(code, primary), mac), "out", code);
        for (const code of ["Digit0", "Numpad0"])
            assert.equal(zoomOfKey(press(code, primary), mac), "reset", code);
    }
});

test("no zoom without the primary modifier, with another one, or of another key", () => {
    assert.equal(zoomOfKey(press("Equal"), true), null);
    assert.equal(zoomOfKey(press("Equal", { ctrlKey: true }), true), null, "Ctrl is not the key of macOS");
    assert.equal(zoomOfKey(press("Equal", { metaKey: true }), false), null);
    assert.equal(zoomOfKey(press("Equal", { metaKey: true, altKey: true }), true), null);
    assert.equal(zoomOfKey(press("KeyJ", { metaKey: true }), true), null);
});

test("turns add up to a step, one at most for an event, and a turn back starts anew", () => {
    const turns = zoomTurns(10);
    assert.equal(turns.add(6), null);
    assert.equal(turns.add(6), "in");
    assert.equal(turns.add(6), null, "what led to a step is used up");
    assert.equal(turns.add(-6), null, "the way in is not paid back first");
    assert.equal(turns.add(-6), "out");
    assert.equal(turns.add(1000), "in", "one step, however far");
    assert.equal(turns.add(6), null);
});

test("the wheel with the modifier zooms only over a table", () => {
    const over = name => ({ ctrlKey: true, target: { closest: selector => selector === `.${name}` ? {} : null } });
    assert.equal(wheelZooms(over("log-table-view"), false), true);
    assert.equal(wheelZooms(over("tab"), false), false);
    assert.equal(wheelZooms({ ...over("log-table-view"), ctrlKey: false }, false), false);
});

test("what the zoom changed is written once its steps are over, nothing when the size stayed", () => {
    let writes = 0;
    const zoomSave = deferredZoomSave(() => writes++);
    zoomSave.note(100, 100);
    zoomSave.saveIfChanged();
    assert.equal(writes, 0, "reset at the normal size, a step at the end of the range");
    zoomSave.note(100, 105);
    zoomSave.note(200, 200);
    zoomSave.saveIfChanged();
    assert.equal(writes, 1, "one for all the steps");
    zoomSave.saveIfChanged();
    assert.equal(writes, 1, "written already");
});
