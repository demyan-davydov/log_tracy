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

// Where a strip scrolled sideways to `scroll` is to be scrolled for its item [start, end), counted from the start of
// the content, to be seen: by the nearest edge of the item, not at all if it is in view; one wider than the view is
// shown from its start. The content is `content` wide, `shown` of it is seen
export function scrollToShow({ scroll, shown, content, start, end }) {
    const wanted = start < scroll || end - start > shown ? start : Math.max(scroll, end - shown);
    return scrollWithin(wanted, shown, content);
}

// `scroll` kept within the content, `content` wide, of which `shown` is seen
export function scrollWithin(scroll, shown, content) {
    return Math.max(0, Math.min(scroll, content - shown));
}

// Where to put a thing that stays in place beside a target, while the target scrolls in a view: its top from the top of the view.
// It is where the target is with nothing scrolled, or higher if the view is too low to show the thing whole there.
// `top` - of the target from the top of the view, as scrolled now; `scrolled` - how far the view is; `shown` - the height of the
// view; `height` - of the thing; `gap` - left under it at least
export function topUnscrolled({ top, scrolled, shown, height, gap }) {
    return Math.max(0, Math.min(top + scrolled, shown - height - gap));
}
