// The shapes of a chart: the slices of a pie, the bars, the segments of one bar; see resources/chart-shapes.js.
// Run: node --test tests/js
import test from "node:test";
import assert from "node:assert/strict";
import { barSegments, barShapes, pieSlices } from "../../resources/chart-shapes.js";

const turn = 2 * Math.PI;
const near = (a, b) => Math.abs(a - b) < 1e-9;
const sizes = slices => slices.map(s => (s.end - s.start) / turn);

test("the slices go clockwise from the top, each as large as its part of the sum", () => {
    const slices = pieSlices([1, 1, 2]);
    assert.deepEqual(slices.map(s => s.index), [0, 1, 2]);
    assert.ok(near(slices[0].start, -turn / 4), "the top: angles grow clockwise from the right");
    assert.ok(near(slices[1].start, slices[0].end) && near(slices[2].end, slices[0].start + turn));
    assert.ok(sizes(slices).every((size, i) => near(size, [0.25, 0.25, 0.5][i])));
});

test("a value of zero has no slice, the others keep their numbers; nothing at all has none", () => {
    assert.deepEqual(pieSlices([0, 5, 0, 5]).map(s => s.index), [1, 3]);
    assert.deepEqual(pieSlices([0, 0]), []);
    assert.deepEqual(pieSlices([]), []);
});

test("the only value is the whole pie", () => {
    const [whole] = pieSlices([0, 7]);
    assert.ok(near(whole.end - whole.start, turn));
});

test("a part too small to be seen is a slice that is, taken from the others by their size", () => {
    const values = [3, 1_000_000, 2_000_000];
    const [few, one, two] = sizes(pieSlices(values));
    assert.ok(few > 3 / 3_000_003, "more than its true share");
    assert.ok(few < one && one < two, "still the smallest");
    assert.ok(one < 1_000_000 / 3_000_003 && two < 2_000_000 / 3_000_003, "each of the others gave some");
    assert.ok(near(few + one + two, 1));
});

test("the bars stand side by side at even steps, a gap between them, the first and the last at the ends", () => {
    const bars = barShapes([1, 2, 4]);
    assert.deepEqual(bars.map(b => b.index), [0, 1, 2]);
    assert.ok(near(bars[0].left, 0) && near(bars[2].right, 1));
    assert.ok(bars[0].right < bars[1].left && near(bars[1].left - bars[0].left, bars[2].left - bars[1].left));
    assert.ok(bars.every(b => near(b.right - b.left, bars[0].right - bars[0].left)), "of one width");
});

test("a bar is as high as its value of the largest one", () => {
    assert.deepEqual(barShapes([1, 2, 4]).map(b => b.height), [0.25, 0.5, 1]);
});

test("a value of zero has no bar, its place stays empty; nothing at all has none", () => {
    const all = barShapes([4, 2, 4]), some = barShapes([4, 0, 4]);
    assert.deepEqual(some.map(b => b.index), [0, 2]);
    assert.ok(near(some[1].left, all[2].left));
    assert.deepEqual(barShapes([0, 0]), []);
    assert.deepEqual(barShapes([]), []);
});

test("a bar too low to be seen is one that is, the others keep their height", () => {
    const [few, half, largest] = barShapes([3, 1_000_000, 2_000_000]);
    assert.ok(few.height > 3 / 2_000_000 && few.height < half.height);
    assert.deepEqual([half.height, largest.height], [0.5, 1]);
});

test("the segments of one bar go from its left end to the right one, each as long as its part of the sum", () => {
    assert.deepEqual(barSegments([1, 1, 2]), [
        { index: 0, start: 0, end: 0.25 }, { index: 1, start: 0.25, end: 0.5 }, { index: 2, start: 0.5, end: 1 },
    ]);
    assert.deepEqual(barSegments([0, 5]), [{ index: 1, start: 0, end: 1 }], "none for zero");
    assert.deepEqual(barSegments([0, 0]), []);
});

test("a segment too short to be seen is one that is, and the bar isn't longer for it", () => {
    const segments = barSegments([3, 1_000_000, 1_000_000]);
    const [few, one, other] = segments.map(s => s.end - s.start);
    assert.ok(few > 0.005 && near(one, other));
    assert.ok(near(segments.at(-1).end, 1));
});
