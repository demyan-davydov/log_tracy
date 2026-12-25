//! A chart of a few values, each of its own color, in one of three kinds: a pie, whose slices are the parts of the sum; one
// stacked bar, whose segments are (as the space of a disk is shown); or bars side by side, to compare the values. It
// knows nothing of what it shows and has no text: the owner puts a legend beside it. The geometry is chart-shapes.js; this is the DOM side, painted into the element, which has a size of its own in the CSS and no
// background, border or padding.
//
// const chart = new Chart(element, { kind: "pie" }); // or "stacked", "bars"
// chart.parts = [{ value, color }];
// Every color is the name of a variable of the theme without its `--`, read when it is painted, so a change of the theme
// needs no call. No values: a circle or a bar of one color; bars side by side stand on a line, which is there without them too.
import { barSegments, barShapes, pieSlices } from "chart-shapes.js";

const turn = 2 * Math.PI;
const gapColor = "bg-main"; // of the lines between the slices: that of the ground
const emptyColor = "border-color"; // of the circle or the bar of no values, of the line under the bars

// What draws each kind: (gfx, [width, height] of the element, parts, color), `color` gives the color by the name of its variable
const painters = { pie: paintPie, stacked: paintStacked, bars: paintBars };

export class Chart {
    // @param element - painted over whole
    // @param kind - "pie", "stacked" or "bars", for good
    constructor(element, { kind }) {
        const painter = painters[kind];
        if (!painter) throw new Error(`No such kind of a chart: ${kind}`);
        this.element = element;
        this.shown = [];
        element.paintBackground = gfx => painter(gfx, element.state.box("dimension"), this.shown,
            name => element.style.variable(name));
    }

    // What it shows, painted again only if it changed
    set parts(parts) {
        if (JSON.stringify(parts) === JSON.stringify(this.shown)) return;
        this.shown = parts;
        this.element.requestPaint();
    }
}

function fillPath(gfx, path, color) {
    gfx.fillStyle = color;
    gfx.draw(path, { x: 0, y: 0, fill: "nonzero" });
}

function paintPie(gfx, [width, height], parts, color) {
    const x = width / 2, y = height / 2;
    const radius = Math.min(x, y);
    const sector = (start, end, fill) => {
        const path = new Graphics.Path();
        path.moveTo(x, y);
        // By halves: an arc of a whole turn ends where it starts, and may be drawn as none
        path.arc(x, y, radius, start, (start + end) / 2);
        path.arc(x, y, radius, (start + end) / 2, end);
        path.close();
        fillPath(gfx, path, fill);
    };
    const slices = pieSlices(parts.map(part => part.value));
    if (!slices.length) sector(0, turn, color(emptyColor));
    for (const { index, start, end } of slices) sector(start, end, color(parts[index].color));
    if (slices.length < 2) return; // nothing to part
    gfx.strokeStyle = color(gapColor);
    gfx.strokeWidth = radius / 40; // follows the size of the pie
    for (const { start } of slices) {
        const line = new Graphics.Path();
        line.moveTo(x, y);
        line.lineTo(x + radius * Math.cos(start), y + radius * Math.sin(start));
        gfx.draw(line, { x: 0, y: 0, stroke: true });
    }
}

// The bar fills the element, its ends are rounded, the ground is seen between the segments. The segments are rectangles
// clipped by the shape of the whole bar, so an end is as round however narrow the segments at it are
function paintStacked(gfx, [width, height], parts, color) {
    const gap = height / 10; // both follow the height of the bar
    const rounding = Math.min(height / 3, width / 2);
    const bar = new Graphics.Path();
    bar.moveTo(rounding, 0);
    bar.lineTo(width - rounding, 0);
    bar.arc(width - rounding, rounding, rounding, -turn / 4, 0);
    bar.lineTo(width, height - rounding);
    bar.arc(width - rounding, height - rounding, rounding, 0, turn / 4);
    bar.lineTo(rounding, height);
    bar.arc(rounding, height - rounding, rounding, turn / 4, turn / 2);
    bar.lineTo(0, rounding);
    bar.arc(rounding, rounding, rounding, turn / 2, turn * 3 / 4);
    bar.close();
    const segment = (left, right, fill) => {
        gfx.fillStyle = fill;
        gfx.fillRect(left, 0, right - left, height);
    };
    gfx.pushLayer(bar);
    const segments = barSegments(parts.map(part => part.value));
    if (!segments.length) segment(0, width, color(emptyColor));
    segments.forEach(({ index, start, end }, i) => {
        const left = start * width, right = end * width - (i === segments.length - 1 ? 0 : gap);
        // In a narrow window the smallest one is narrower than the gap: a hair of it stays
        segment(left, Math.max(right, left + gap / 2), color(parts[index].color));
    });
    gfx.popLayer();
}

function paintBars(gfx, [width, height], parts, color) {
    const rectangle = (left, top, right, bottom, fill) => {
        const path = new Graphics.Path();
        path.moveTo(left, top);
        path.lineTo(right, top);
        path.lineTo(right, bottom);
        path.lineTo(left, bottom);
        path.close();
        fillPath(gfx, path, fill);
    };
    const ground = height - height / 72; // the top of the line they stand on, which follows the size of the chart
    rectangle(0, ground, width, height, color(emptyColor));
    for (const bar of barShapes(parts.map(part => part.value)))
        rectangle(bar.left * width, ground - bar.height * ground, bar.right * width, ground, color(parts[bar.index].color));
}
