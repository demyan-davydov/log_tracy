//! Small pure geometry for the scripts: tests/js/geometry.test.mjs.

// Whether the point (x, y) is in `rect` = [x, y, w, h] (the edges that are right and below are outside)
export function pointInRect(x, y, [left, top, width, height]) {
    return x >= left && y >= top && x < left + width && y < top + height;
}

// Whether a step of the wheel (deltaY > 0 down) goes past the limit of a list scrolled to `top` of 0..`maxTop`:
// Sciter starts its scroll animation on every step even then, and takes :hover off the row under the mouse
// for its run (.ai/knowledge/sciter.md, the wheel and the trackpad): the row blinks while the wheel turns
export function wheelAtLimit(top, maxTop, deltaY) {
    return (deltaY > 0 && top >= maxTop) || (deltaY < 0 && top <= 0);
}
