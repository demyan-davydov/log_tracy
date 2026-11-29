//! Go to Message: what is typed in its window (go-to-message.htm) as the index of a message
//! of the log, the range of the indexes it shows (from the first one left: the head of a
//! stream's log goes) and the history of the jumps under the field. Sciter-free; tests:
//! tests/js/go-to-message.test.mjs.
import { groupDigits } from "./file-info.js";

// The index typed in `text` among the messages from `first` to `end` (not including: those before
// `first` went with the head of a stream's log): { index } of one of them (spaces, as groupDigits puts
// them, are skipped), else index null; outOfRange: what is typed can't be gone to, not even with more
// digits (not a number, past the last message, below the first one with no digits that would bring it
// into the range). Nothing typed, or a number on its way to the range, is no mistake yet
export function messageIndexOf(text, first, end) {
    const digits = String(text).replace(/\s/g, "");
    if (!digits) return { index: null, outOfRange: false };
    const index = /^\d+$/.test(digits) ? Number(digits) : NaN;
    if (index >= first && index < end) return { index, outOfRange: false };
    return { index: null, outOfRange: !(index < first && reachable(index, first, end)) };
}

// Whether digits typed after `n` (below `first`) can make a number of [first, end)
function reachable(n, first, end) {
    if (first >= end) return false;
    if (n === 0) return true; // "0" and then any digits: those digits
    for (let scale = 10; n * scale < end; scale *= 10)
        if ((n + 1) * scale > first) return true; // n*scale .. (n+1)*scale - 1 meets the range
    return false;
}

// "12 – 1 234 567": the indexes of the messages from `first` to `end` (not including), empty if
// there are none
export function rangeText(first, end) {
    return end > first ? `${groupDigits(first)} – ${groupDigits(end - 1)}` : "";
}

// The jumps of `history` that can be gone to: the messages from `first` to `end` (not including). A
// new list
export function liveJumps(history, first, end) {
    return history.filter(index => index >= first && index < end);
}

// The message a jump to `typed` is remembered by: the one typed, unless it went with the head of
// a stream's log meanwhile (it is below `first`, the first message left now): then the one the
// table went to instead (`landed`, null if none), so the history holds no message it can't go to
export function jumpRemembered(typed, landed, first) {
    return typed >= first || landed === null || landed === undefined ? typed : landed;
}

// How many jumps the history keeps
export const maxJumps = 5;

// `history` (message indexes gone to, the newest first) with a jump to `index`:
// at the front, not twice, maxJumps at most. A new list
export function rememberJump(history, index) {
    return [index, ...history.filter(i => i !== index)].slice(0, maxJumps);
}
