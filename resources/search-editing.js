// The caret and the edits of the chip search editor, apart from Sciter so they
// can be tested with node. Tests: tests/js/search-editing.test.mjs.
// Story: docs/stories/advanced-search.md.
//
// A state is {chips, pos}; pos is {gap: g} for the caret between chips (gap g is
// before chip g, gap chips.length after the last one) or {chip: i, offset: o}
// for the caret inside chip i. Functions return a new state, the old one stays.
//
// A chip with `withPrevious` is joined with the chip before it (AND), the chips
// so joined are a group; gap g is inside a group when chip g is joined. Removing
// chips never joins chips that were not of one group.

import { makeChip } from "./search-query.js";

const isGap = pos => pos.gap !== undefined;
const isJoined = (chips, i) => !!chips[i]?.withPrevious;

// The chip joined with the one before it or not (the property is there only when true)
function setJoined(chip, joined) {
    const { withPrevious, ...rest } = chip;
    return joined ? { ...rest, withPrevious: true } : rest;
}

// The end of the group that starts at chip `from`
function groupEnd(chips, from) {
    let to = from + 1;
    while (isJoined(chips, to)) to++;
    return to;
}

// The chips without the colors of the group that starts at chip `from`: parted
// from the chips at its left, it gets a color of its own (assignColors)
function uncolored(chips, from) {
    const to = groupEnd(chips, from);
    return chips.map((chip, i) => {
        if (i < from || i >= to) return chip;
        const { color, ...rest } = chip;
        return rest;
    });
}

// The chips without [from, to): the chip after them stays joined only if it and
// every chip removed were joined, that is, they were all inside one group
function removeChips(chips, from, to) {
    const joined = chips.slice(from, to + 1).every(chip => chip.withPrevious);
    const rest = chips.slice(to);
    if (isJoined(rest, 0) && !joined) rest[0] = setJoined(rest[0], false);
    return [...chips.slice(0, from), ...rest];
}

// `added` (not empty) put at gap `at` instead of `removed` chips, joined with the
// chip before them if `joined`; a chip after them joined before stays so
function placed(chips, at, removed, added, joined) {
    let rest = chips.slice(at + removed);
    // several groups put inside a group part it: its right side gets another color
    if (joined && isJoined(rest, 0) && added.slice(1).some(chip => !chip.withPrevious)) rest = uncolored(rest, 0);
    return [...chips.slice(0, at), setJoined(added[0], joined), ...added.slice(1), ...rest];
}

// `added` put at the gap of the caret, or instead of the chips selected, whose
// places in the groups they take. @returns {chips, at}: where they start
function putInGap(state, added) {
    const range = selection(state);
    const from = range ? range.from : state.pos.gap, to = range ? range.to : from;
    let { chips } = state;
    const joined = isJoined(chips, from);
    // the chips replaced held an "or": the new ones must not join what is left of
    // them with what is right
    if (joined && chips.slice(from + 1, to).some(chip => !chip.withPrevious))
        chips = chips.map((chip, i) => i === to ? setJoined(chip, false) : chip);
    return { chips: placed(chips, from, to - from, added, joined), at: from };
}

// Moves the caret to `pos` (given for the chips as they are). The chip the caret
// leaves is removed if it's empty: an empty chip lives only while it's edited.
export function moveTo(state, pos) {
    const from = state.pos;
    const leaving = !isGap(from) && (isGap(pos) || pos.chip !== from.chip);
    if (!leaving || state.chips[from.chip].text !== "")
        return { chips: state.chips, pos };
    const removed = from.chip;
    const chips = removeChips(state.chips, removed, removed + 1);
    if (isGap(pos))
        return { chips, pos: { gap: pos.gap > removed ? pos.gap - 1 : pos.gap } };
    return { chips, pos: { chip: pos.chip > removed ? pos.chip - 1 : pos.chip, offset: pos.offset } };
}

// The state as an undo step keeps it: without the empty chip the caret is in
// (made by a space or "&", not typed in yet), its appearance is no step
export function closeEmpty(state) {
    const pos = state.pos;
    return !isGap(pos) && state.chips[pos.chip].text === "" ? moveTo(state, { gap: pos.chip }) : state;
}

// A switch of chip `i`: "regex" (its kind, a regex or a text) or "matchCase". The chip edited is left,
// so that its regex is checked at once; an empty one has nothing to check and
// stays, else it would be removed.
export function toggleChip(state, i, name) {
    const chips = [...state.chips];
    chips[i] = name === "regex" ? { ...chips[i], kind: chips[i].kind === "regex" ? "text" : "regex" }
        : { ...chips[i], matchCase: !chips[i].matchCase };
    const leaves = !isGap(state.pos) && state.pos.chip === i && chips[i].text !== "";
    return moveTo({ chips, pos: state.pos }, leaves ? { gap: i + 1 } : state.pos);
}

// The words that name a function: a chip of that word alone can be taken as one (Tab), a chip of the kind here
// whose text is what the function is given. The hint of each is in the markup of the editor (search-editor.js).
const functionKinds = new Map([["like", "like"]]);

// @returns the word of a function if it is all the text of the text chip the caret is in, else null
export function functionTyped(state) {
    if (isGap(state.pos)) return null;
    const { kind, text } = state.chips[state.pos.chip];
    return kind === "text" && functionKinds.has(text) ? text : null;
}

// The chip of a function word (functionTyped) made the chip of that function, empty, the caret in it.
// @returns the new state, or null if no function is typed
export function takeFunction(state) {
    const word = functionTyped(state);
    if (word === null) return null;
    const i = state.pos.chip;
    const chips = [...state.chips];
    chips[i] = { ...chips[i], text: "", kind: functionKinds.get(word), matchCase: false };
    return { chips, pos: { chip: i, offset: 0 } };
}

// The caret keys: "left", "right", "wordLeft", "wordRight", "home", "end".
// @param selectionEmpty - no text is selected in the chip the caret is in
// @returns the new state, or null if the key is the text field's own (inside a chip)
export function moveCaret(state, key, selectionEmpty = true) {
    const { chips, pos } = state;
    const back = key === "left" || key === "wordLeft";
    const range = selection(state);
    if (range && key !== "home" && key !== "end")
        return { chips, pos: { gap: back ? range.from : range.to } };
    if (isGap(pos)) {
        const g = pos.gap;
        let target;
        if (key === "home") target = { gap: 0 };
        else if (key === "end") target = { gap: chips.length };
        else if (key === "wordLeft") target = { gap: Math.max(g - 1, 0) };
        else if (key === "wordRight") target = { gap: Math.min(g + 1, chips.length) };
        else if (back) target = g > 0 ? { chip: g - 1, offset: chips[g - 1].text.length } : pos;
        else target = g < chips.length ? { chip: g, offset: 0 } : pos;
        return moveTo(state, target);
    }
    if (!selectionEmpty || key === "home" || key === "end") return null;
    const atStart = pos.offset === 0, atEnd = pos.offset === chips[pos.chip].text.length;
    if (back && atStart) return moveTo(state, { gap: pos.chip });
    if (!back && atEnd) return moveTo(state, { gap: pos.chip + 1 });
    return null;
}

// A character typed with the caret in a gap starts a new chip there, instead of
// the selected chips; inside a group the new chip joins it. A space only starts
// the chip, which stays empty. "&" joins chips instead (typeAmpersand), it is a
// character only while there is no chip to join.
export function typeInGap(state, char) {
    if (char === "&" && state.chips.length > 0) return typeAmpersand(state);
    const text = char === " " ? "" : char;
    const { chips, at } = putInGap(state, [makeChip(text)]);
    return { chips, pos: { chip: at, offset: text.length } };
}

// "&" in a gap: at an end of the query a new empty chip joined with its
// neighbour, between two chips they are joined or taken apart, the caret stays.
// Nothing while chips are selected.
function typeAmpersand(state) {
    if (selection(state)) return state;
    const { chips } = state, g = state.pos.gap;
    if (g === chips.length)
        return { chips: [...chips, makeChip("", { withPrevious: true })], pos: { chip: g, offset: 0 } };
    if (g === 0)
        return { chips: [makeChip(""), setJoined(chips[0], true), ...chips.slice(1)], pos: { chip: 0, offset: 0 } };
    if (isJoined(chips, g)) return takeApart(state);
    return { chips: chips.map((chip, i) => i === g ? setJoined(chip, true) : chip), pos: { gap: g } };
}

// The group parted at the gap of the caret (inside a group), the caret stays
export function takeApart(state) {
    const g = state.pos.gap;
    if (!isJoined(state.chips, g)) return state;
    const chips = state.chips.map((chip, i) => i === g ? setJoined(chip, false) : chip);
    return { chips: uncolored(chips, g), pos: { gap: g } };
}

// Backspace ("backspace") or Delete ("delete") with the caret in a gap removes
// the selected chips, or the chip before or after the caret. Inside a group
// either of them only takes the chips apart.
export function deleteInGap(state, key) {
    if (selection(state)) return deleteSelection(state);
    const g = state.pos.gap;
    if (isJoined(state.chips, g)) return takeApart(state);
    const removed = key === "backspace" ? g - 1 : g;
    if (removed < 0 || removed >= state.chips.length) return state;
    return { chips: removeChips(state.chips, removed, removed + 1), pos: { gap: removed } };
}

// Backspace with the caret in a chip: an empty chip is left, so it goes with its
// "&". @returns the new state, or null if the key is the text field's own
export function backspaceInChip(state) {
    const i = state.pos.chip;
    return state.chips[i].text === "" ? moveTo(state, { gap: i }) : null;
}

// @returns the chips a search is run with: the empty ones are dropped
export function searchChips(chips) {
    for (let i = chips.length - 1; i >= 0; i--)
        if (chips[i].text === "") chips = removeChips(chips, i, i + 1);
    return chips;
}

// @returns true if the chips make the same query: an empty chip, which lives only
// while it is edited, is no change
export function sameQuery(a, b) {
    const key = chips => JSON.stringify(searchChips(chips).map(c => [c.text, c.kind, c.matchCase, !!c.withPrevious]));
    return key(a) === key(b);
}

// Gives a match color to every group (a chip alone is one): the first color its
// chips have, else the first color no other group has, or, with all of them
// taken, the one used least. A chip keeps its color while the query is edited,
// until it is joined with chips at its left or taken apart from them.
// @param size - the number of colors (matchColorCount of match-colors.js)
// @returns the chips, the same array if no color changes
export function assignColors(chips, size) {
    const uses = new Array(size).fill(0);
    const groups = [];
    for (let from = 0, to; from < chips.length; from = to) {
        to = groupEnd(chips, from);
        const color = chips.slice(from, to).find(chip => chip.color !== undefined)?.color;
        if (color !== undefined) uses[color % size]++;
        groups.push({ from, to, color });
    }
    let result = chips;
    for (let { from, to, color } of groups) {
        if (color === undefined) {
            color = uses.indexOf(Math.min(...uses)); // a free one first: 0 uses
            uses[color]++;
        }
        for (let i = from; i < to; i++) {
            if (result[i].color === color) continue;
            if (result === chips) result = [...chips];
            result[i] = { ...result[i], color };
        }
    }
    return result;
}

// ---- selection of whole chips ----
// A state may have an `anchor` gap: with the caret in a gap, the chips between
// the anchor and the caret are selected.

// @returns {from, to} of the selected chips, or null if none is selected
export function selection(state) {
    if (state.anchor === undefined || !isGap(state.pos) || state.anchor === state.pos.gap) return null;
    return { from: Math.min(state.anchor, state.pos.gap), to: Math.max(state.anchor, state.pos.gap) };
}

// @returns the selected chips, in their order, the first of them joined with none
export function selectedChips(state) {
    const range = selection(state);
    if (!range) return [];
    const chips = state.chips.slice(range.from, range.to);
    if (isJoined(chips, 0)) chips[0] = setJoined(chips[0], false);
    return chips;
}

// A caret key with Shift and the caret in a gap: the selection goes chip by chip
// from the gap it started in (a word is a chip here).
export function extendCaret(state, key) {
    const g = state.pos.gap, n = state.chips.length;
    const anchor = state.anchor ?? g;
    let target;
    if (key === "home") target = 0;
    else if (key === "end") target = n;
    else if (key === "left" || key === "wordLeft") target = Math.max(g - 1, 0);
    else target = Math.min(g + 1, n);
    return { chips: state.chips, pos: { gap: target }, anchor };
}

// A selection started in chip `chip` that left it for gap `target`: it takes the
// whole chip and the chips up to the target. An empty chip is only left.
export function selectChipsFrom(state, chip, target) {
    const right = target > chip;
    if (state.chips[chip].text === "")
        return moveTo(state, { gap: right ? chip + 1 : chip });
    return right
        ? { chips: state.chips, pos: { gap: Math.max(target, chip + 1) }, anchor: chip }
        : { chips: state.chips, pos: { gap: Math.min(target, chip) }, anchor: chip + 1 };
}

// The chips from the `anchor` gap to gap `g` selected (a drag, Shift+click);
// the caret must be in a gap already.
export function selectTo(state, anchor, g) {
    return { chips: state.chips, pos: { gap: g }, anchor };
}

// Chip `i` selected whole, as chips are selected (a triple click on it): the
// caret goes to the gap after it. An empty chip the caret leaves is removed;
// the empty chip itself is only left.
export function selectChip(state, i) {
    const moved = moveTo(state, { gap: i + 1 });
    if (moved.chips === state.chips) return { chips: state.chips, pos: { gap: i + 1 }, anchor: i };
    const removed = state.pos.chip;
    if (removed === i) return { chips: moved.chips, pos: { gap: i } };
    const at = removed < i ? i - 1 : i;
    return { chips: moved.chips, pos: { gap: at + 1 }, anchor: at };
}

// A double click in gap `g` (the caret already there): the chip left of it is
// selected whole; left of the first chip there is none, the state stays
export function selectChipLeftOf(state, g) {
    return g > 0 ? selectChip(state, g - 1) : state;
}

export function selectAll(state) {
    return { chips: state.chips, pos: { gap: state.chips.length }, anchor: 0 };
}

// Removes the selected chips; the caret takes their place
export function deleteSelection(state) {
    const range = selection(state);
    if (!range) return state;
    return { chips: removeChips(state.chips, range.from, range.to), pos: { gap: range.from } };
}

// The spaces at the edges of the text of a chip, which are significant, so the editor marks them:
// [{ from, to }], `to` not included; none for a text without them, one range for a text of spaces only
export function edgeSpaces(text) {
    const start = text.length - text.trimStart().length;
    if (start === text.length) return start ? [{ from: 0, to: start }] : [];
    const end = text.trimEnd().length;
    return [{ from: 0, to: start }, { from: end, to: text.length }].filter(({ from, to }) => from < to);
}

// The text of chip `i` from `from` to `to` replaced by `text` (a paste or a cut
// inside the chip); the caret goes after the new text
export function replaceInChip(state, i, from, to, text) {
    const chips = [...state.chips];
    const old = chips[i].text;
    chips[i] = { ...chips[i], text: old.slice(0, from) + text + old.slice(to) };
    return { chips, pos: { chip: i, offset: from + text.length } };
}

// Which items of the editor's context menu are enabled: Cut and Copy with chips
// selected, or text selected in the chip the caret is in (`textSelected`), Paste
// with text on the clipboard, Select All with any chip
export function contextMenuItems(state, textSelected, clipboardHasText) {
    const some = selection(state) !== null || (!isGap(state.pos) && textSelected);
    return { cut: some, copy: some, paste: clipboardHasText, selectAll: state.chips.length > 0 };
}

// Pasted chips: at the caret in a gap (instead of the selection), after the chip
// the caret is in, or instead of it if it's empty. The caret goes after them.
// Pasted inside a group they join it; instead of selected chips or of an empty
// one they are joined as those were.
export function insertChips(state, chips) {
    if (chips.length === 0) return deleteSelection(state);
    if (isGap(state.pos)) {
        const put = putInGap(state, chips);
        return { chips: put.chips, pos: { gap: put.at + chips.length } };
    }
    const replaced = state.chips[state.pos.chip].text === "" ? 1 : 0;
    const at = state.pos.chip + 1 - replaced;
    return {
        chips: placed(state.chips, at, replaced, chips, isJoined(state.chips, at)),
        pos: { gap: at + chips.length },
    };
}

// ---- the list of the search history: the queries pinned, then those searched in the file, the latest first ----

// The query an arrow key ("up", "down") goes to in the history list, through both
// parts of it: with none marked the first one, the arrows stop at the ends.
// @param current - the index of the query marked now, -1 for none
// @returns the index to mark, -1 if the history is empty
export function historyIndex(current, count, key) {
    if (count === 0) return -1;
    return key === "down" ? Math.min(current + 1, count - 1) : Math.max(current - 1, 0);
}

// The query marked as the history opens: the latest one searched in the file, the
// first pinned one if nothing was.
// @param pinnedCount - how many queries of the list, its first ones, are pinned
// @param count - of all of them
// @returns the index to mark, -1 if the list is empty
export function historyStart(pinnedCount, count) {
    if (count === 0) return -1;
    return pinnedCount < count ? pinnedCount : 0;
}
