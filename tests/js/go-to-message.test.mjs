// Go to Message: what is typed in its window, see resources/go-to-message.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { jumpRemembered, liveJumps, maxJumps, messageIndexOf, rangeText, rememberJump } from "../../resources/go-to-message.js";
import { groupDigits } from "../../resources/file-info.js";

test("a message index typed: a number of the log's messages", () => {
    assert.deepEqual(messageIndexOf("42", 0, 100), { index: 42, outOfRange: false });
    assert.deepEqual(messageIndexOf(" 0 ", 0, 100), { index: 0, outOfRange: false }, "spaces around");
    assert.deepEqual(messageIndexOf("99", 0, 100), { index: 99, outOfRange: false }, "the last one");
    assert.deepEqual(messageIndexOf(groupDigits(1234), 0, 2000), { index: 1234, outOfRange: false }, "grouped as shown");
    assert.deepEqual(messageIndexOf("1500", 1200, 2000), { index: 1500, outOfRange: false }, "the head of the log went");
});

test("nothing to go to: empty, not a number, past the last message, below the first one", () => {
    assert.deepEqual(messageIndexOf("", 0, 100), { index: null, outOfRange: false }, "empty: no mistake yet");
    assert.deepEqual(messageIndexOf("4x", 0, 100), { index: null, outOfRange: true });
    assert.deepEqual(messageIndexOf("100", 0, 100), { index: null, outOfRange: true });
    assert.deepEqual(messageIndexOf("0", 0, 0), { index: null, outOfRange: true }, "an empty log");
    assert.deepEqual(messageIndexOf("1100", 1200, 2000), { index: null, outOfRange: true }, "gone with the head of the log");
});

test("a number below the first message on its way to the range is no mistake yet: OK waits, the field is not red", () => {
    for (const typed of ["1", "12", "123", "1 2", "0"])
        assert.deepEqual(messageIndexOf(typed, 1234567, 2000000), { index: null, outOfRange: false }, typed);
    assert.deepEqual(messageIndexOf("1234", 1234567, 2000000), { index: null, outOfRange: false }, "three digits more");
    assert.deepEqual(messageIndexOf("3", 1234567, 2000000), { index: null, outOfRange: true }, "3 000 000 is past the end");
    assert.deepEqual(messageIndexOf("19", 1234567, 2000000), { index: null, outOfRange: false }, "1 9xx xxx");
    assert.deepEqual(messageIndexOf("11", 1234567, 1300000), { index: null, outOfRange: true }, "1 1xx xxx is below, 11x xxx xx past");
});

test("the range of the indexes, grouped as the File Info page shows numbers", () => {
    assert.equal(rangeText(0, 1234568), `0 – ${groupDigits(1234567)}`);
    assert.equal(rangeText(0, 1), "0 – 0");
    assert.equal(rangeText(0, 0), "");
    assert.equal(rangeText(1200, 2000), `${groupDigits(1200)} – ${groupDigits(1999)}`, "from the first message left");
});

test("the jumps that can be gone to: none gone with the head of the log, none past its end", () => {
    assert.deepEqual(liveJumps([1500, 10, 1999, 2000], 1200, 2000), [1500, 1999]);
    const history = [1];
    liveJumps(history, 5, 10);
    assert.deepEqual(history, [1], "a new list");
});

test("the history of jumps: the newest first, no repeats, maxJumps at most", () => {
    assert.deepEqual(rememberJump([], 7), [7]);
    assert.deepEqual(rememberJump([7, 3], 12), [12, 7, 3]);
    assert.deepEqual(rememberJump([12, 7, 3], 3), [3, 12, 7], "gone to again: moves to the front");
    const full = Array.from({ length: maxJumps }, (_, i) => i);
    assert.deepEqual(rememberJump(full, maxJumps), [maxJumps, ...full.slice(0, -1)], "the oldest drops out");
    const history = [1];
    rememberJump(history, 2);
    assert.deepEqual(history, [1], "a new list, the old one stays");
});

test("a jump is remembered by the message typed, by the one gone to if that one went meanwhile", () => {
    assert.equal(jumpRemembered(1500, 1500, 1200), 1500);
    assert.equal(jumpRemembered(1500, 1600, 1200), 1500, "hidden by a filter: the one typed, as before");
    assert.equal(jumpRemembered(1100, 1200, 1200), 1200, "gone with the head of the log: the first one left");
    assert.equal(jumpRemembered(1100, null, 1200), 1100, "nowhere gone to: as typed");
});
