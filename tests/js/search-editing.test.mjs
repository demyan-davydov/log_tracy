// The caret and the edits of the chip search editor, see resources/search-editing.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { makeChip } from "../../resources/search-query.js";
import {
    moveCaret, moveTo, typeInGap, deleteInGap, searchChips,
    sameQuery, assignColors, historyIndex, historyStart, selection, extendCaret, selectChipsFrom, selectTo, selectAll, selectedChips, insertChips,
    contextMenuItems, replaceInChip, selectChip, selectChipLeftOf, takeApart, closeEmpty, toggleChip,
    backspaceInChip, edgeSpaces, functionTyped, takeFunction,
} from "../../resources/search-editing.js";

const text = (t, matchCase = false) => makeChip(t, { matchCase });
const regex = (t) => makeChip(t, { kind: "regex" });
const gap = (g) => ({ gap: g });
const at = (chip, offset) => ({ chip, offset });

const ab = [text("ab"), text("cd")];

test("moveCaret: an arrow from a gap goes into the next chip, at its near edge", () => {
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(1) }, "left"), { chips: ab, pos: at(0, 2) });
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(1) }, "right"), { chips: ab, pos: at(1, 0) });
});

test("moveCaret: an arrow stays at the ends of the query", () => {
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(0) }, "left"), { chips: ab, pos: gap(0) });
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(2) }, "right"), { chips: ab, pos: gap(2) });
    assert.deepEqual(moveCaret({ chips: [], pos: gap(0) }, "right"), { chips: [], pos: gap(0) });
});

test("moveCaret: a word arrow in a gap jumps over a whole chip", () => {
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(2) }, "wordLeft"), { chips: ab, pos: gap(1) });
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(0) }, "wordRight"), { chips: ab, pos: gap(1) });
});

test("moveCaret: Home and End in a gap go to the ends of the query", () => {
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(1) }, "home"), { chips: ab, pos: gap(0) });
    assert.deepEqual(moveCaret({ chips: ab, pos: gap(1) }, "end"), { chips: ab, pos: gap(2) });
});

test("moveCaret: an arrow at the edge of a chip leaves it for the gap next to it", () => {
    assert.deepEqual(moveCaret({ chips: ab, pos: at(1, 0) }, "left"), { chips: ab, pos: gap(1) });
    assert.deepEqual(moveCaret({ chips: ab, pos: at(0, 2) }, "right"), { chips: ab, pos: gap(1) });
    assert.deepEqual(moveCaret({ chips: ab, pos: at(1, 0) }, "wordLeft"), { chips: ab, pos: gap(1) },
        "a word arrow that reached the edge leaves too");
    assert.deepEqual(moveCaret({ chips: ab, pos: at(1, 2) }, "wordRight"), { chips: ab, pos: gap(2) });
});

test("moveCaret: inside a chip the keys are the text field's own", () => {
    assert.equal(moveCaret({ chips: ab, pos: at(0, 1) }, "left"), null);
    assert.equal(moveCaret({ chips: ab, pos: at(0, 1) }, "right"), null);
    assert.equal(moveCaret({ chips: ab, pos: at(0, 2) }, "left"), null);
    assert.equal(moveCaret({ chips: ab, pos: at(0, 0) }, "home"), null);
    assert.equal(moveCaret({ chips: ab, pos: at(0, 2) }, "end"), null);
    assert.equal(moveCaret({ chips: ab, pos: at(0, 0) }, "left", false), null,
        "with a selection the arrow only collapses it");
});

test("moveTo: leaving an empty chip removes it", () => {
    const chips = [text("ab"), text(""), text("cd")];
    assert.deepEqual(moveTo({ chips, pos: at(1, 0) }, gap(2)), { chips: ab, pos: gap(1) });
    assert.deepEqual(moveTo({ chips, pos: at(1, 0) }, gap(1)), { chips: ab, pos: gap(1) });
    assert.deepEqual(moveTo({ chips, pos: at(1, 0) }, at(2, 1)), { chips: ab, pos: at(1, 1) });
    assert.deepEqual(moveTo({ chips, pos: at(1, 0) }, at(0, 1)), { chips: ab, pos: at(0, 1) });
    assert.deepEqual(moveTo({ chips, pos: at(1, 0) }, gap(3)), { chips: ab, pos: gap(2) });
});

test("moveTo: a chip of spaces is kept, and so is the empty chip the caret stays in", () => {
    const spaced = [text(" ")];
    assert.deepEqual(moveTo({ chips: spaced, pos: at(0, 1) }, gap(1)), { chips: spaced, pos: gap(1) });
    const empty = [text("")];
    assert.deepEqual(moveTo({ chips: empty, pos: at(0, 0) }, at(0, 0)), { chips: empty, pos: at(0, 0) });
});

test("moveCaret: leaving an empty chip by an arrow removes it", () => {
    const chips = [text("ab"), text(""), text("cd")];
    assert.deepEqual(moveCaret({ chips, pos: at(1, 0) }, "right"), { chips: ab, pos: gap(1) });
    assert.deepEqual(moveCaret({ chips, pos: at(1, 0) }, "left"), { chips: ab, pos: gap(1) });
});

test("typeInGap: a character typed in a gap starts a new chip there", () => {
    assert.deepEqual(typeInGap({ chips: ab, pos: gap(1) }, "x"),
        { chips: [text("ab"), text("x"), text("cd")], pos: at(1, 1) });
});

test("typeInGap: a space in a gap starts an empty chip, the space isn't put in it", () => {
    assert.deepEqual(typeInGap({ chips: [], pos: gap(0) }, " "), { chips: [text("")], pos: at(0, 0) });
    assert.deepEqual(typeInGap({ chips: ab, pos: gap(2) }, " "),
        { chips: [text("ab"), text("cd"), text("")], pos: at(2, 0) });
});

test("typeInGap: '|' is a character like any other", () => {
    assert.deepEqual(typeInGap({ chips: ab, pos: gap(1) }, "|"),
        { chips: [text("ab"), text("|"), text("cd")], pos: at(1, 1) });
});
test("deleteInGap: Backspace removes the chip before the caret, Delete the one after it", () => {
    assert.deepEqual(deleteInGap({ chips: ab, pos: gap(1) }, "backspace"), { chips: [text("cd")], pos: gap(0) });
    assert.deepEqual(deleteInGap({ chips: ab, pos: gap(1) }, "delete"), { chips: [text("ab")], pos: gap(1) });
    assert.deepEqual(deleteInGap({ chips: ab, pos: gap(0) }, "backspace"), { chips: ab, pos: gap(0) });
    assert.deepEqual(deleteInGap({ chips: ab, pos: gap(2) }, "delete"), { chips: ab, pos: gap(2) });
});

test("searchChips: the chips a search is run with, without the empty ones", () => {
    assert.deepEqual(searchChips([text(""), text("a"), text(" "), regex("")]), [text("a"), text(" ")]);
});

// ---- selection of whole chips ----

const abc = [text("a"), text("b"), text("c")];
const sel = (anchor, g) => ({ chips: abc, pos: gap(g), anchor });

test("selection: the chips between the anchor and the caret, in either direction", () => {
    assert.deepEqual(selection(sel(1, 3)), { from: 1, to: 3 });
    assert.deepEqual(selection(sel(3, 1)), { from: 1, to: 3 });
    assert.equal(selection(sel(2, 2)), null, "an empty one is none");
    assert.equal(selection({ chips: abc, pos: gap(1) }), null);
    assert.deepEqual(selectedChips(sel(3, 1)), [text("b"), text("c")]);
});

test("extendCaret: Shift+arrows in a gap select chip by chip from where they started", () => {
    assert.deepEqual(extendCaret({ chips: abc, pos: gap(1) }, "right"), sel(1, 2));
    assert.deepEqual(extendCaret(sel(1, 2), "right"), sel(1, 3));
    assert.deepEqual(extendCaret(sel(1, 3), "right"), sel(1, 3), "stays at the end");
    assert.deepEqual(extendCaret(sel(1, 2), "left"), sel(1, 1), "back to nothing selected");
    assert.deepEqual(extendCaret(sel(1, 1), "wordLeft"), sel(1, 0), "a word is a chip here");
    assert.deepEqual(extendCaret(sel(2, 2), "home"), sel(2, 0));
    assert.deepEqual(extendCaret(sel(0, 1), "end"), sel(0, 3));
});

test("selectChipsFrom: a selection leaving a chip takes the whole chip", () => {
    const inB = { chips: abc, pos: at(1, 0) };
    assert.deepEqual(selectChipsFrom(inB, 1, 1), sel(2, 1), "to the left: from after the chip");
    assert.deepEqual(selectChipsFrom(inB, 1, 2), sel(1, 2), "to the right: from before it");
    assert.deepEqual(selectChipsFrom(inB, 1, 0), sel(2, 0), "on to the chips under the mouse");
    assert.deepEqual(selectChipsFrom(inB, 1, 3), sel(1, 3));
});

test("selectChipsFrom: leaving an empty chip only removes it", () => {
    const chips = [text("a"), text(""), text("c")];
    assert.deepEqual(selectChipsFrom({ chips, pos: at(1, 0) }, 1, 2), { chips: [text("a"), text("c")], pos: gap(1) });
});

test("selectTo: a drag or Shift+click from an anchor gap", () => {
    assert.deepEqual(selectTo({ chips: abc, pos: gap(0) }, 0, 2), sel(0, 2));
    assert.deepEqual(selectTo(sel(0, 2), 0, 1), sel(0, 1));
});

test("selectAll: every chip", () => {
    assert.deepEqual(selectAll({ chips: abc, pos: gap(1) }), sel(0, 3));
});

test("moveCaret: an arrow without Shift drops the selection at its side", () => {
    assert.deepEqual(moveCaret(sel(1, 3), "left"), { chips: abc, pos: gap(1) });
    assert.deepEqual(moveCaret(sel(3, 1), "right"), { chips: abc, pos: gap(3) });
    assert.deepEqual(moveCaret(sel(1, 3), "home"), { chips: abc, pos: gap(0) });
});

test("deleteInGap: Backspace and Delete remove the selected chips", () => {
    assert.deepEqual(deleteInGap(sel(3, 1), "backspace"), { chips: [text("a")], pos: gap(1) });
    assert.deepEqual(deleteInGap(sel(0, 2), "delete"), { chips: [text("c")], pos: gap(0) });
});

test("typeInGap: a character replaces the selected chips", () => {
    assert.deepEqual(typeInGap(sel(1, 3), "x"), { chips: [text("a"), text("x")], pos: at(1, 1) });
    assert.deepEqual(typeInGap(sel(1, 3), "|"), { chips: [text("a"), text("|")], pos: at(1, 1) });
});

test("insertChips: pasted chips go to the caret, after them the caret", () => {
    const pasted = [regex("x"), text("y")];
    assert.deepEqual(insertChips({ chips: abc, pos: gap(1) }, pasted),
        { chips: [text("a"), regex("x"), text("y"), text("b"), text("c")], pos: gap(3) });
    assert.deepEqual(insertChips(sel(1, 3), pasted),
        { chips: [text("a"), regex("x"), text("y")], pos: gap(3) }, "instead of the selection");
});

test("insertChips: in a chip they go after it, an empty chip they replace", () => {
    const pasted = [regex("x")];
    assert.deepEqual(insertChips({ chips: abc, pos: at(0, 1) }, pasted),
        { chips: [text("a"), regex("x"), text("b"), text("c")], pos: gap(2) });
    assert.deepEqual(insertChips({ chips: [text("a"), text("")], pos: at(1, 0) }, pasted),
        { chips: [text("a"), regex("x")], pos: gap(2) });
});

test("sameQuery: queries differ by their chips, not by the empty ones being edited", () => {
    assert.equal(sameQuery([text("a"), text("")], [text("a")]), true);
    assert.equal(sameQuery([text("a"), text("b")], [text("b"), text("a")]), false, "the order matters");
    assert.equal(sameQuery([text("a")], [text("a", true)]), false, "the case matters");
    assert.equal(sameQuery([text("a")], [regex("a")]), false, "the type matters");
});

// ---- colors ----

const colored = (t, color) => ({ ...makeChip(t), color });

test("assignColors: a chip without a color takes the first one no other chip has", () => {
    assert.deepEqual(assignColors([colored("a", 0), text("b"), colored("c", 1)], 16),
        [colored("a", 0), colored("b", 2), colored("c", 1)]);
    assert.deepEqual(assignColors([text("a"), text("b")], 16), [colored("a", 0), colored("b", 1)]);
});

test("assignColors: the chips keep their colors, the array too if nothing changes", () => {
    const chips = [colored("a", 5), colored("b", 3)];
    assert.equal(assignColors(chips, 16), chips);
});

test("assignColors: with every color taken, the one used least, the first of them", () => {
    const chips = [colored("a", 0), colored("b", 1), colored("c", 0), text("d")];
    assert.deepEqual(assignColors(chips, 2)[3], colored("d", 1));
    assert.deepEqual(assignColors([colored("a", 0), colored("b", 1), text("c")], 2)[2], colored("c", 0));
});

test("sameQuery: the colors are no part of the query", () => {
    assert.equal(sameQuery([colored("a", 1)], [colored("a", 2)]), true);
});

// ---- the search history ----

test("historyIndex: the arrows go through the queries and stop at the ends", () => {
    assert.equal(historyIndex(-1, 3, "down"), 0, "with none marked the first one");
    assert.equal(historyIndex(0, 3, "down"), 1);
    assert.equal(historyIndex(2, 3, "down"), 2);
    assert.equal(historyIndex(2, 3, "up"), 1);
    assert.equal(historyIndex(0, 3, "up"), 0);
    assert.equal(historyIndex(-1, 0, "down"), -1, "an empty history");
});

test("historyStart: the latest query searched in the file, the first pinned one where nothing was searched", () => {
    assert.equal(historyStart(2, 5), 2, "after the pinned ones");
    assert.equal(historyStart(0, 5), 0);
    assert.equal(historyStart(2, 2), 0);
    assert.equal(historyStart(0, 0), -1, "an empty list");
    assert.equal(historyIndex(historyStart(2, 5), 5, "up"), 1, "the arrow up goes to the pinned ones");
});

// ---- the context menu ----

test("contextMenuItems: Cut and Copy need selected chips or text selected in the chip", () => {
    const none = { cut: false, copy: false, paste: true, selectAll: true };
    const some = { cut: true, copy: true, paste: true, selectAll: true };
    assert.deepEqual(contextMenuItems({ chips: ab, pos: gap(1) }, false, true), none);
    assert.deepEqual(contextMenuItems({ chips: ab, pos: gap(2), anchor: 0 }, false, true), some);
    assert.deepEqual(contextMenuItems({ chips: ab, pos: at(0, 1) }, false, true), none);
    assert.deepEqual(contextMenuItems({ chips: ab, pos: at(0, 1) }, true, true), some);
    assert.deepEqual(contextMenuItems({ chips: ab, pos: gap(1) }, true, true), none, "text selected in no chip counts for nothing");
});

test("contextMenuItems: Paste needs text on the clipboard, Select All a chip", () => {
    assert.deepEqual(contextMenuItems({ chips: [], pos: gap(0) }, false, false),
        { cut: false, copy: false, paste: false, selectAll: false });
    assert.equal(contextMenuItems({ chips: [text("")], pos: at(0, 0) }, false, true).selectAll, true);
});

test("replaceInChip: the range of the chip's text replaced, the caret after the new text", () => {
    const state = { chips: ab, pos: at(1, 1) };
    assert.deepEqual(replaceInChip(state, 1, 0, 1, "xy"), { chips: [text("ab"), text("xyd")], pos: at(1, 2) });
    assert.deepEqual(replaceInChip(state, 0, 1, 2, ""), { chips: [text("a"), text("cd")], pos: at(0, 1) });
    assert.deepEqual(replaceInChip({ chips: [regex("a+")], pos: at(0, 2) }, 0, 2, 2, "b").chips, [regex("a+b")], "the kind of the chip stays");
});

// ---- the triple click ----

test("selectChip: the chip is selected whole, as chips are, the caret after it", () => {
    assert.deepEqual(selectChip({ chips: ab, pos: at(0, 1) }, 0), { chips: ab, pos: gap(1), anchor: 0 });
    assert.deepEqual(selectChip({ chips: ab, pos: gap(0) }, 1), { chips: ab, pos: gap(2), anchor: 1 });
});

test("selectChip: an empty chip the caret leaves is removed, the indices follow", () => {
    const withEmpty = [text(""), text("ab"), text("cd")];
    assert.deepEqual(selectChip({ chips: withEmpty, pos: at(0, 0) }, 2), { chips: ab, pos: gap(2), anchor: 1 });
    assert.deepEqual(selectChip({ chips: withEmpty, pos: at(0, 0) }, 0), { chips: ab, pos: gap(0) }, "the empty chip itself: only left");
});

// ---- the double click ----

test("selectChipLeftOf: a double click in a gap selects the chip left of it", () => {
    assert.deepEqual(selectChipLeftOf({ chips: ab, pos: gap(2) }, 2), { chips: ab, pos: gap(2), anchor: 1 });
    assert.deepEqual(selectChipLeftOf({ chips: ab, pos: gap(1) }, 1), { chips: ab, pos: gap(1), anchor: 0 });
});

test("selectChipLeftOf: no chip left of the first gap, the state stays", () => {
    const state = { chips: ab, pos: gap(0) };
    assert.equal(selectChipLeftOf(state, 0), state);
});

// ---- chips joined with the previous one (AND) ----

const and = (t) => makeChip(t, { withPrevious: true });
const [a, b, c, d] = ["a", "b", "c", "d"].map(t => text(t));
const state = (chips, g) => ({ chips, pos: gap(g) });

test("typeInGap: '&' after the last chip starts a chip joined with it, the caret inside", () => {
    assert.deepEqual(typeInGap(state([a], 1), "&"), { chips: [a, and("")], pos: at(1, 0) });
});

test("typeInGap: '&' before the first chip starts a chip the first one is joined with", () => {
    assert.deepEqual(typeInGap(state([a], 0), "&"), { chips: [text(""), and("a")], pos: at(0, 0) });
});

test("typeInGap: '&' between two chips joins them, again takes them apart; the caret stays", () => {
    const joined = typeInGap(state([a, b], 1), "&");
    assert.deepEqual(joined, state([a, and("b")], 1));
    assert.deepEqual(typeInGap(joined, "&"), state([a, b], 1));
});

test("typeInGap: '&' with no chips is a character, with chips selected it does nothing", () => {
    assert.deepEqual(typeInGap(state([], 0), "&"), { chips: [text("&")], pos: at(0, 1) });
    const selected = { chips: [a, b], pos: gap(2), anchor: 0 };
    assert.equal(typeInGap(selected, "&"), selected);
});

test("typeInGap: a chip started between joined chips is joined with both", () => {
    assert.deepEqual(typeInGap(state([a, and("b")], 1), "x"), { chips: [a, and("x"), and("b")], pos: at(1, 1) });
});

test("typeInGap: a character instead of selected chips of a group stays in the group", () => {
    const selected = { chips: [a, and("b"), and("c")], pos: gap(2), anchor: 1 };
    assert.deepEqual(typeInGap(selected, "x"), { chips: [a, and("x"), and("c")], pos: at(1, 1) });
});

test("deleteInGap: Backspace and Delete between joined chips only take them apart", () => {
    for (const key of ["backspace", "delete"])
        assert.deepEqual(deleteInGap(state([a, and("b")], 1), key), state([a, b], 1), key);
});

test("removing chips joins no chips that were not in one group", () => {
    // the first of a group goes: the rest of it doesn't join what is before
    assert.deepEqual(deleteInGap({ chips: [a, b, and("c")], pos: gap(2), anchor: 1 }, "delete").chips, [a, c]);
    // the middle of a group goes: the group stays
    assert.deepEqual(deleteInGap({ chips: [a, and("b"), and("c")], pos: gap(2), anchor: 1 }, "delete").chips,
        [a, and("c")]);
    // chips of two groups go: what is left of them stays apart
    assert.deepEqual(deleteInGap({ chips: [a, and("b"), c, and("d")], pos: gap(3), anchor: 1 }, "delete").chips,
        [a, d]);
    // the first chip goes: the next one is joined with nothing
    assert.deepEqual(deleteInGap({ chips: [a, and("b")], pos: gap(1), anchor: 0 }, "delete").chips, [b]);
});

test("moveTo: an empty chip left takes its '&' with it", () => {
    assert.deepEqual(moveTo({ chips: [a, and("")], pos: at(1, 0) }, gap(2)), state([a], 1));
    assert.deepEqual(moveTo({ chips: [text(""), and("a")], pos: at(0, 0) }, gap(0)), state([a], 0));
    assert.deepEqual(moveTo({ chips: [a, text(""), and("b")], pos: at(1, 0) }, gap(1)), state([a, b], 1));
    assert.deepEqual(moveTo({ chips: [a, and(""), and("b")], pos: at(1, 0) }, gap(1)), state([a, and("b")], 1));
});

test("searchChips: an empty chip dropped joins no chips apart", () => {
    assert.deepEqual(searchChips([a, text(""), and("b")]), [a, b]);
    assert.deepEqual(searchChips([a, and(""), and("b")]), [a, and("b")]);
});

test("sameQuery: joined and apart are different queries", () => {
    assert.equal(sameQuery([a, b], [a, and("b")]), false);
});

test("selectedChips: the first chip copied is joined with none", () => {
    assert.deepEqual(selectedChips({ chips: [a, and("b"), and("c")], pos: gap(3), anchor: 1 }), [b, and("c")]);
});

test("insertChips: pasted between joined chips they join the group, elsewhere they don't", () => {
    assert.deepEqual(insertChips(state([a, and("b")], 1), [c]).chips, [a, and("c"), and("b")]);
    assert.deepEqual(insertChips(state([a, b], 1), [c, and("d")]).chips, [a, c, and("d"), b]);
});

test("insertChips: instead of an empty chip they take its join", () => {
    assert.deepEqual(insertChips({ chips: [a, and("")], pos: at(1, 0) }, [c]).chips, [a, and("c")]);
    assert.deepEqual(insertChips({ chips: [text(""), and("b")], pos: at(0, 0) }, [c]).chips, [c, and("b")]);
});

// ---- the colors of joined chips ----

const hue = (chip, color) => ({ ...chip, color });

test("assignColors: the chips of a group have one color, the first one the group has", () => {
    assert.deepEqual(assignColors([hue(a, 3), hue(and("b"), 5), and("c")], 16),
        [hue(a, 3), hue(and("b"), 3), hue(and("c"), 3)]);
    assert.deepEqual(assignColors([text("x"), hue(and("b"), 5)], 16), [hue(text("x"), 5), hue(and("b"), 5)]);
    assert.deepEqual(assignColors([a, and("b"), c], 16), [hue(a, 0), hue(and("b"), 0), hue(c, 1)],
        "a group takes one color of the palette");
});

test("chips taken apart: the left ones keep the color, the right ones get another", () => {
    const joined = assignColors([a, and("b"), and("c")], 16);
    const apart = typeInGap(state(joined, 1), "&");
    assert.deepEqual(assignColors(apart.chips, 16), [hue(a, 0), hue(b, 1), hue(and("c"), 1)]);
});

test("takeApart: nothing to part at a gap that is not inside a group", () => {
    const apart = state([a, b], 1);
    assert.equal(takeApart(apart), apart);
});

test("closeEmpty: the state without the empty chip the caret is in, for an undo step", () => {
    assert.deepEqual(closeEmpty({ chips: [a, and("")], pos: at(1, 0) }), state([a], 1));
    const typed = { chips: [a, b], pos: at(1, 1) };
    assert.equal(closeEmpty(typed), typed);
});

test("toggleChip: the chip edited is left, so its regex is checked at once", () => {
    assert.deepEqual(toggleChip({ chips: [a, b], pos: at(0, 1) }, 0, "regex"),
        state([{ ...a, kind: "regex" }, b], 1));
});

test("toggleChip: an empty chip edited stays, with its \"&\", to be typed in", () => {
    assert.deepEqual(toggleChip({ chips: [a, and("")], pos: at(1, 0) }, 1, "regex"),
        { chips: [a, { ...and(""), kind: "regex" }], pos: at(1, 0) });
});

test("toggleChip: of a chip the caret is not in, the caret stays where it is", () => {
    assert.deepEqual(toggleChip({ chips: [a, and("")], pos: at(1, 0) }, 0, "matchCase"),
        { chips: [{ ...a, matchCase: true }, and("")], pos: at(1, 0) });
    assert.deepEqual(toggleChip(state([a, b], 2), 0, "matchCase"), state([{ ...a, matchCase: true }, b], 2));
});

// chips [from, to) selected
const selected = (chips, from, to) => ({ chips, pos: gap(to), anchor: from });
const x = text("X");

test("a chip typed or pasted instead of an end of a group takes its place in it", () => {
    for (const put of [s => typeInGap(s, "X"), s => insertChips(s, [x])]) {
        assert.deepEqual(put(selected([a, and("b")], 1, 2)).chips, [a, and("X")], "instead of the last");
        assert.deepEqual(put(selected([a, and("b")], 0, 1)).chips, [x, and("b")], "instead of the first");
        assert.deepEqual(put(selected([a, and("b"), c], 1, 2)).chips, [a, and("X"), c], "before an alternative");
        assert.deepEqual(put(selected([a, c, and("b")], 1, 2)).chips, [a, x, and("b")], "after an alternative");
    }
});

test("a chip instead of chips of two groups doesn't join what is left of them", () => {
    const chips = [a, and("b"), c, and("d")];
    for (const put of [s => typeInGap(s, "X"), s => insertChips(s, [x])])
        assert.deepEqual(put(selected(chips, 1, 3)).chips, [a, and("X"), text("d")]);
});

test("backspaceInChip: an empty chip goes with its \"&\"; in a chip with text the key is the field's", () => {
    assert.deepEqual(backspaceInChip({ chips: [a, and("")], pos: at(1, 0) }), state([a], 1));
    assert.equal(backspaceInChip({ chips: [a, and("b")], pos: at(1, 0) }), null);
});

test("edgeSpaces: the spaces before and after the text of a chip, not those inside", () => {
    assert.deepEqual(edgeSpaces("row 1"), []);
    assert.deepEqual(edgeSpaces(""), []);
    assert.deepEqual(edgeSpaces("row "), [{ from: 3, to: 4 }]);
    assert.deepEqual(edgeSpaces("  a b "), [{ from: 0, to: 2 }, { from: 5, to: 6 }]);
    assert.deepEqual(edgeSpaces("   "), [{ from: 0, to: 3 }], "only spaces: one range");
});

const like = (t, more = {}) => makeChip(t, { kind: "like", ...more });

test("functionTyped: the word of a function typed alone in the chip the caret is in", () => {
    assert.equal(functionTyped({ chips: [text("like")], pos: at(0, 4) }), "like");
    assert.equal(functionTyped({ chips: [a, text("like")], pos: at(1, 1) }), "like", "wherever the caret is in it");
    assert.equal(functionTyped({ chips: [text("like")], pos: gap(1) }), null, "the chip left is a text");
    assert.equal(functionTyped({ chips: [text("like"), a], pos: at(1, 0) }), null, "another chip");
    for (const other of [text("lik"), text("like "), text("likes"), text("Like"), text(""), text("constructor"), regex("like"), like("like")])
        assert.equal(functionTyped({ chips: [other], pos: at(0, 0) }), null, JSON.stringify(other));
});

test("takeFunction: the chip becomes an empty one of the function, in its place, its group and its color", () => {
    const chips = [a, { ...text("like"), withPrevious: true, color: 3 }, b];
    const taken = takeFunction({ chips, pos: at(1, 4) });
    assert.deepEqual(taken, { chips: [a, { ...like("", { withPrevious: true }), color: 3 }, b], pos: at(1, 0) });
    assert.equal(takeFunction({ chips: [a], pos: at(0, 1) }), null, "no function typed");
    assert.deepEqual(moveTo(taken, gap(1)).chips, [a, b], "left empty it goes as any chip");
});

test("sameQuery: a like chip is another query than a text one", () => {
    assert.equal(sameQuery([text("a")], [like("a")]), false);
});
