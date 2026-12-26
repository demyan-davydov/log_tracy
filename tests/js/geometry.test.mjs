import test from "node:test";
import assert from "node:assert/strict";
import { pointInRect, scrollToShow, topUnscrolled, wheelAtLimit } from "../../resources/geometry.js";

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

test("a strip scrolled sideways: the item is brought in by its nearest edge, one in view moves nothing", () => {
    const strip = { shown: 400, content: 1000 };
    assert.equal(scrollToShow({ ...strip, scroll: 100, start: 200, end: 260 }), 100, "in view");
    assert.equal(scrollToShow({ ...strip, scroll: 100, start: 40, end: 102 }), 40, "to the left of the view");
    assert.equal(scrollToShow({ ...strip, scroll: 100, start: 480, end: 542 }), 142, "to the right of it");
    assert.equal(scrollToShow({ ...strip, scroll: 0, start: 50, end: 700 }), 50, "wider than the view: its start");
});

test("a strip scrolled sideways: no scroll past its content, none at all if it all fits", () => {
    assert.equal(scrollToShow({ scroll: 600, shown: 400, content: 700, start: 640, end: 700 }), 300, "tabs were closed");
    assert.equal(scrollToShow({ scroll: 600, shown: 400, content: 380, start: 0, end: 60 }), 0, "it all fits");
});

test("what stays put by a thing that scrolls stands by its place unscrolled, whole in a low view", () => {
    const at = (top, scrolled, shown = 300) => topUnscrolled({ top, scrolled, shown, height: 50, gap: 8 });
    assert.equal(at(80, 0), 80);
    assert.equal(at(-20, 100), 80, "scrolled: the same place");
    assert.equal(at(80, 0, 100), 42, "raised to be seen whole");
    assert.equal(at(80, 0, 30), 0, "never above the view");
});
