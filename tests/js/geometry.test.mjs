import test from "node:test";
import assert from "node:assert/strict";
import { pointInRect, wheelAtLimit } from "../../resources/geometry.js";

test("a point is in a rectangle by its left and top edges, not by the right and the bottom ones", () => {
    const rect = [10, 20, 30, 16];
    assert.equal(pointInRect(10, 20, rect), true);
    assert.equal(pointInRect(39, 35, rect), true);
    assert.equal(pointInRect(40, 30, rect), false);
    assert.equal(pointInRect(20, 36, rect), false);
    assert.equal(pointInRect(9, 30, rect), false);
    assert.equal(pointInRect(20, 19, rect), false);
});

test("wheel: a step past the end of the list is at its limit, one back from it or inside it is not", () => {
    // deltaY > 0 scrolls down; the list scrolls 0..2451
    assert.equal(wheelAtLimit(2451, 2451, 120), true, "down at the bottom");
    assert.equal(wheelAtLimit(0, 2451, -120), true, "up at the top");
    assert.equal(wheelAtLimit(2451, 2451, -120), false, "up from the bottom");
    assert.equal(wheelAtLimit(0, 2451, 120), false, "down from the top");
    assert.equal(wheelAtLimit(1200, 2451, 120), false, "inside");
    assert.equal(wheelAtLimit(1200, 2451, -120), false, "inside");
    assert.equal(wheelAtLimit(0, 0, 0), false, "no step");
});

test("wheel: a list that doesn't scroll is at its limit both ways", () => {
    assert.equal(wheelAtLimit(0, 0, 120), true);
    assert.equal(wheelAtLimit(0, 0, -120), true);
});
