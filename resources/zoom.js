//! The zoom of the log tables: the size of their font in % of the normal one, the one setting of Settings, what
//! the keys and the wheel ask of it, and when a changed size is to be saved. Free of Sciter: tests/js.

import { primaryDown } from "./menu-shortcuts.js";

// The sizes there are: the slider of Settings goes over them too
export const fontSizeRange = { min: 80, max: 200, step: 5 };

// The size once `asked` is done with `percent`: a step "in" or "out" of the slider of Settings, held in the range and
// on its steps, or "reset" to the normal size
export function zoomedSize(percent, asked) {
    if (asked === "reset") return 100;
    const { min, max, step } = fontSizeRange;
    const next = percent + (asked === "in" ? step : -step);
    const onStep = min + Math.round((next - min) / step) * step;
    return Math.min(max, Math.max(min, onStep));
}

// The keys of the zoom (KeyboardEvent.code) with the primary modifier: those of the two blocks of keys. Apart from
// the menu (ui/app_menu), which holds one shortcut a command: the zoom takes several. The menu takes its own first
// (Equal, Minus and Digit0, without Shift where the script draws it); the rest come to the script
const zoomKeys = {
    Equal: "in", NumpadAdd: "in",
    Minus: "out", NumpadSubtract: "out",
    Digit0: "reset", Numpad0: "reset",
};

// What the key press `evt` asks of the zoom: "in", "out", "reset", null if nothing. Shift counts for nothing: plus is
// Shift+Equal
export function zoomOfKey(evt, mac) {
    if (!primaryDown(evt, mac) || evt.altKey) return null;
    return zoomKeys[evt.code] ?? null;
}

// Whether the wheel of `evt` asks for the zoom: with the primary modifier, over a log table. The fingers of a trackpad come as gestures, never here
export function wheelZooms(evt, mac) {
    return primaryDown(evt, mac) && !!evt.target?.closest?.(".log-table-view");
}

// How far the wheel goes for a step, in pixels: less than the least notch of a mouse (12 on macOS), so a notch is a
// step
export const wheelZoomWay = 10;

// Puts off saving the size until the steps of the zoom are over: `note(before, after)` of each step, and
// `saveIfChanged()` once they are, which calls `save` if a size changed since the last time. No timer here: the caller
// tells when
export function deferredZoomSave(save) {
    let changed = false;
    return {
        note(before, after) { changed = changed || before !== after; },
        saveIfChanged() {
            if (changed) save();
            changed = false;
        },
    };
}

// The steps the turns of the wheel make: `add(amount)`, positive toward "in", answers
// "in", "out" or null, one step at most for an event; a step takes all the way gone, a turn back starts anew
export function zoomTurns(threshold) {
    let way = 0;
    return {
        add(amount) {
            way = way * amount < 0 ? amount : way + amount;
            if (Math.abs(way) < threshold) return null;
            const direction = way > 0 ? "in" : "out";
            way = 0;
            return direction;
        },
    };
}
