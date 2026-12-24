//! The shapes a chart (resources/chart.js) draws its values as: the slices of a pie, the bars, the segments
// of one bar. In any of them a value of zero has none, and any other is seen however small it is. Without Sciter: tests/js/chart-shapes.test.mjs.

const turn = 2 * Math.PI;
const smallest = 0.008; // a segment, of the bar; a slice, of the pie
const lowest = 0.03; // a bar, of the height of the chart
const barWidth = 0.7; // of the step from a bar to the next, the rest is the gap

// The segments of one bar for `values`, [{ index, start, end }]: `index` that of the value, the ends in parts of the bar, 0..1.
// They go one after another, each as long as its value of the sum; one too small to be seen is made larger, at the cost of
// the others. A value of zero has none
export function barSegments(values) {
    const sum = values.reduce((all, value) => all + value, 0);
    if (!(sum > 0)) return [];
    const parts = values.map(value => value > 0 ? Math.max(value / sum, smallest) : 0);
    // What the small ones got over their size comes from those that have more than the least
    const spare = parts.reduce((all, part) => all + Math.max(0, part - smallest), 0);
    const over = parts.reduce((all, part) => all + part, 0) - 1;
    const shrink = spare > 0 ? 1 - over / spare : 1;
    const segments = [];
    let start = 0;
    parts.forEach((part, index) => {
        if (!part) return;
        const end = start + smallest + (part - smallest) * shrink;
        segments.push({ index, start, end });
        start = end;
    });
    return segments;
}

// The slices of a pie for `values`: the segments of a bar rolled up, [{ index, start, end }] with the angles in radians as a
// path of Sciter takes them (from the right, clockwise). They go on from the top
export function pieSlices(values) {
    const angle = part => (part - 1 / 4) * turn;
    return barSegments(values).map(({ index, start, end }) => ({ index, start: angle(start), end: angle(end) }));
}

// The bars for `values`, [{ index, left, right, height }]: `index` that of the value, the rest in parts of the chart, 0..1,
// `height` from its bottom. Each value has its place, empty for zero; the largest is as high as the chart, the others by it.
// One too low to be seen is made higher, the others stay as they are
export function barShapes(values) {
    const largest = values.reduce((most, value) => Math.max(most, value), 0);
    const step = 1 / (values.length - 1 + barWidth); // no gap after the last one
    return values.flatMap((value, index) => value > 0 ? [{
        index, left: index * step, right: (index + barWidth) * step, height: Math.max(value / largest, lowest),
    }] : []);
}
