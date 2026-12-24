// The chip search editor: a query of chips on a Sciter element, joined by OR, or
// by AND where an "&" stands between them. Every chip is its own single-line edit
// (behavior: edit), so the caret, the selection and the word moves inside a chip
// are the text field's own; the caret between chips is drawn here. What the keys
// do is decided by the pure functions of search-editing.js, this module only
// binds them to the DOM. It shows the search history too, the list under the
// field to take a query from.
// Story: docs/stories/advanced-search.md.

import * as platform from "platform.js";
import { tr } from "i18n/i18n.js";
import { menuOpensByMouse } from "menu-gate.js";
import { pressedKey } from "pressed-key.js";
import { primaryShortcutText } from "menu-shortcuts.js";
import { translateTree } from "i18n/dom.js";
import {
    moveCaret, moveTo, typeInGap, deleteInGap, searchChips,
    sameQuery, assignColors, historyIndex, historyStart, selection, extendCaret, selectChipsFrom, selectTo, selectAll, selectedChips, deleteSelection, insertChips,
    functionTyped, takeFunction, contextMenuItems, replaceInChip, selectChip, selectChipLeftOf, takeApart, closeEmpty, toggleChip,
    backspaceInChip, edgeSpaces,
} from "search-editing.js";
import { formatQuery, parseQuery, makeChip, pastedText } from "search-query.js";
import { EditHistory, typingIn } from "edit-history.js";
import { matchColorCount, matchColorClass } from "match-colors.js";

const isMac = platform.isMac;

// How long a query removed from the history takes to fold up (its transition in search-editor.css)
const historyFoldMs = 200;
// How long the history takes no click after its queries moved under the pointer (one pinned or removed): the second
// press of a double click. Not shorter than historyFoldMs, so the list isn't drawn again while a query folds
const secondPressMs = 300;
// How long the caret in a gap is shown, then hidden (about as a text field's caret blinks)
const caretBlinkMs = 500;
let editorCount = 0; // gives each editor its id: its context menu carries it

export class SearchEditor {
    // @param root - the editor element (focusable: tabindex="0")
    // @param checkRegex(pattern, matchCase) -> error message, "" for a valid regex
    // @param likeValues(text) -> [{from, to}] of the values in the text of a like chip (they may be others in a message found)
    // @param onEdited() - the chips changed
    // @param onCommit() - Enter: run the search
    // @param history() -> {pinned, searched, canPin}: the queries pinned for the logs of the kind of the document, the
    //   others searched in it, the latest first, and whether a query can be pinned and unpinned
    // @param setQueryPinned(query, pinned) -> what history() gives once the query is pinned or unpinned
    // @param historyButton - the button that shows them; it owns the history popup
    // @param removeHistory(query) -> whether one of the queries searched, not a pinned one, was removed
    // @param frame - the element drawn as the field around the editor, the editor itself by default: it
    //   gets .focused with the editor (Sciter restyles no :has() or :focus-within on a change inside)
    constructor(root, { checkRegex, likeValues, onEdited, onCommit, history, historyButton, setQueryPinned, removeHistory, frame }) {
        this.root = root;
        this.checkRegexBy = checkRegex;
        this.likeValuesBy = likeValues;
        this.onEdited = onEdited;
        this.onCommit = onCommit;
        this.historyOf = history;
        this.historyButton = historyButton ?? null;
        this.setQueryPinned = setQueryPinned;
        this.removeFromHistory = removeHistory ?? (() => false);
        this.frame = frame ?? root;
        // {element, queries, pinnedCount, current, busyUntil} while the history is shown: the whole list,
        // the first pinnedCount queries the pinned ones, the others those searched in the document (as in the names
        // of the methods); it takes no click till busyUntil
        this.historyPopup = null;
        this.caretBlink = null; // {gap, hidden} of the caret blinking (blinkCaret)
        this.state = { chips: [], pos: { gap: 0 } };
        this.history = new EditHistory(); // the undo steps of the chips shown
        this.regexErrors = new Map(); // "matchCase\0pattern" -> error
        this.entryText = null; // the text of the chip edited, as it was when the caret came in (Esc)
        this.textAnchor = null; // where a Shift selection inside the edited chip started
        this.contextPressed = false; // the last press or key was a context click (followFocus)
        // a press: {anchor} selects from a gap, {chip, left} from inside a chip, {toggle} is on a switch of a chip
        this.drag = null;
        this.bind();
        this.bindHistoryButton();
        this.render();
    }

    // The chips as edited, empty ones included
    get chips() { return this.state.chips; }

    // Shows other chips (another document), the caret after the last one
    // @param history - the undo steps of those chips (EditHistory), a new one if not given
    setChips(chips, history = null) {
        this.closeHistory({ refocus: false }); // it holds the queries of the document shown before
        this.history = history ?? new EditHistory();
        this.state = { chips: assignColors(chips.map(c => ({ ...c })), matchColorCount), pos: { gap: chips.length } };
        this.entryText = null;
        this.render();
    }

    // Shows another query, asked for elsewhere (the menu of a row), in place of the one edited: an undo step.
    // The focus stays where it is
    replaceQuery(chips) {
        this.closeHistory({ refocus: false });
        const state = this.syncedState();
        if (!sameQuery(state.chips, chips)) this.history.record(closeEmpty(state));
        this.history.breakMerge();
        this.state = { chips: assignColors(chips, matchColorCount), pos: { gap: chips.length } };
        this.entryText = null;
        this.textAnchor = null;
        this.render();
        this.onEdited?.();
    }

    // The chips the search runs with (their colors are no part of the query)
    searchChips() {
        return searchChips(this.state.chips).map(chip => makeChip(chip.text, chip));
    }

    // The match colors of the chips the search runs with, in the same order
    searchChipColors() {
        return searchChips(this.state.chips).map(chip => chip.color);
    }

    // @returns the error of the first invalid regex chip, "" if there is none
    firstError() {
        for (const chip of searchChips(this.state.chips)) {
            const error = this.regexError(chip);
            if (error) return error;
        }
        return "";
    }

    // Closes the chip the caret is in, as Enter does before a search
    closeChip() {
        const pos = this.state.pos;
        if (pos.gap === undefined) this.go(moveTo(this.syncedState(), { gap: pos.chip + 1 }));
    }

    focus() { this.placeFocus(); }

    // Takes the focus with the caret after the last chip (Find, Cmd+F / Ctrl+F)
    focusAtEnd() {
        const state = this.syncedState();
        this.go(moveTo(state, { gap: state.chips.length })); // go() places the focus
    }

    // The editor is removed with its document: stops its timer and its
    // handlers of the document
    destroy() {
        this.destroyed = true; // what is still posted (focusout, chip sync) does nothing
        this.caretBlink = null; // its step stops
        this.closeHistory({ refocus: false });
        this.endDrag();
        for (const handler of Object.values(this.documentHandlers)) document.off(handler);
        document.off(this.contextMenuClick);
    }

    // ---- state and rendering ----

    regexError(chip) {
        if (chip.kind !== "regex" || chip.text === "") return "";
        const key = `${chip.matchCase ? 1 : 0}\0${chip.text}`;
        if (!this.regexErrors.has(key)) this.regexErrors.set(key, this.checkRegexBy(chip.text, chip.matchCase));
        return this.regexErrors.get(key);
    }

    // The state with the caret offset of the chip edit as it is now
    syncedState() {
        const pos = this.state.pos;
        if (pos.gap !== undefined) return this.state;
        const edit = this.chipEdit(pos.chip);
        return edit ? { ...this.state, pos: { chip: pos.chip, offset: edit.edit.selectionStart } } : this.state;
    }

    chipEdit(i) { return this.root.$(`.chip[data-chip="${i}"] > .chip-text`); }

    // The caret goes to another place, its chips and focus seen to by the caller: what is typed there is
    // an undo step of its own
    placeCaret(next) {
        this.history.breakMerge();
        this.state = next;
    }

    // Goes to a new state: renders it if the chips changed, moves the focus.
    // A change of the query is an undo step; changes of the same `kind` in a row
    // (typing in one chip) are one step.
    go(next, kind = null) {
        if (!next) return;
        const colored = assignColors(next.chips, matchColorCount); // a new chip gets its color
        if (colored !== next.chips) next = { ...next, chips: colored };
        if (!sameQuery(this.state.chips, next.chips)) this.history.record(closeEmpty(this.state), kind);
        else this.history.breakMerge();
        const enteredChip = next.pos.gap === undefined
            && (this.state.pos.gap !== undefined || this.state.pos.chip !== next.pos.chip);
        const chipsChanged = next.chips !== this.state.chips;
        if (enteredChip) this.entryText = next.chips[next.pos.chip].text;
        if (next.pos.gap !== undefined) this.entryText = null;
        this.state = next;
        if (chipsChanged) {
            this.render();
            this.onEdited?.();
        } else {
            this.markState();
        }
        this.placeFocus();
    }

    render() {
        const root = this.root;
        root.innerHTML = "";
        const { chips } = this.state;
        for (let i = 0; i <= chips.length; i++) {
            // the gap inside a group shows its "&"
            if (chips[i]?.withPrevious) root.append(<span class="gap joined" data-gap={i}>{"&"}</span>);
            else root.append(<span class="gap" data-gap={i}></span>);
            if (i === chips.length) break;
            const chip = chips[i];
            // a chip of a function has its word in the place of the switches: neither means anything for it
            root.append(<span class={`chip ${matchColorClass(chip.color ?? i)}`} data-chip={i}>
                {chip.kind === "like" ? <span class="chip-function flag-mark" data-tr-title="Messages like this one, whatever the numbers">like</span> : [
                    <span class="chip-toggle flag-mark chip-regex" data-tr-title="Regular expression">.*</span>,
                    <span class="chip-toggle flag-mark chip-case" data-tr-title="Match case">Aa</span>,
                ]}
                <span class="chip-text"></span>
            </span>);
            root.lastElementChild.$(".chip-text").value = chip.text;
        }
        if (chips.length === 0)
            root.append(<span class="placeholder" data-tr="Search in payload" />);
        else
            root.append(<span class="chips-hint">
                <span class="hint-text join-hint" data-tr="& — and" />
                <span class="hint-text function-hint" data-function="like" data-tr="Tab — find similar" />
            </span>);
        translateTree(root); // marked: a language change translates them in place, the editor kept
        this.markState();
    }

    // The classes that follow the state: chip properties, errors, the caret
    markState() {
        const { chips, pos } = this.state;
        const focused = this.root.state.focus || this.root.$(":focus") !== null;
        this.root.$$(".chip").forEach((el, i) => {
            const chip = chips[i];
            const edited = pos.gap === undefined && pos.chip === i;
            el.classList.toggle("regex", chip.kind === "regex");
            el.classList.toggle("like", chip.kind === "like");
            el.classList.toggle("matchcase", chip.matchCase);
            el.classList.toggle("active", edited);
            const error = edited ? "" : this.regexError(chip);
            el.classList.toggle("invalid", !!error);
            // the error of a regex, no tooltip otherwise (null would read "null")
            if (error) el.setAttribute("title", error);
            else el.removeAttribute("title");
            this.markText(el.$(".chip-text"), chip);
        });
        const range = selection(this.state);
        // text stays selected only in the chip edited: leaving it (for a gap, another
        // chip, out of the editor) or selecting whole chips lets it go
        this.root.$$(".chip-text").forEach((edit, i) => {
            if (pos.gap === undefined && pos.chip === i) return;
            if (edit.edit.selectionStart !== edit.edit.selectionEnd) edit.edit.selectRange();
            if (edit.scrollLeft) edit.scrollLeft = 0; // the start of a text cut (a like chip) is what tells it
        });
        this.root.$$(".chip").forEach((el, i) =>
            el.classList.toggle("selected", !!range && i >= range.from && i < range.to));
        const caretShown = focused && !range && pos.gap !== undefined;
        const gaps = this.root.$$(".gap");
        gaps.forEach((el, g) => el.classList.toggle("caret", caretShown && pos.gap === g));
        // on an "&" the sign itself is lit: a blink would hide it
        const blinking = caretShown && !chips[pos.gap]?.withPrevious;
        this.blinkCaret(blinking ? gaps[pos.gap] : null);
        this.markHint(focused, caretShown);
        this.root.classList.toggle("focused", focused);
        this.frame.classList.toggle("focused", focused);
    }

    // The hint after the last chip: of the function whose word is typed in a chip (Tab takes it; the word is bold),
    // wherever that chip is, or of "&" while the caret is after the last chip
    // @param focused - the keys are the editor's: without them Tab takes nothing
    // @param caretShown - the caret is in a gap
    markHint(focused, caretShown) {
        const { chips, pos } = this.state;
        const word = focused ? functionTyped(this.state) : null;
        this.root.$$(".chip").forEach((el, i) => el.classList.toggle("function-word", word !== null && i === pos.chip));
        for (const hint of this.root.$$(".function-hint"))
            hint.classList.toggle("shown", hint.getAttribute("data-function") === word);
        this.root.$(".join-hint")?.classList.toggle("shown", caretShown && pos.gap === chips.length);
    }

    // Marks what in the text of a chip is not plain text: the spaces at its edges, which count, or, of a like chip (whose
    // spaces don't), the values that may be others in a message found
    markText(edit, chip) {
        const isLike = chip.kind === "like";
        platform.clearMark(edit, "edge-space");
        platform.clearMark(edit, "value");
        const ranges = isLike ? this.likeValuesBy(chip.text) : edgeSpaces(chip.text);
        platform.markRanges(edit, ranges.map(range => ({ mark: isLike ? "value" : "edge-space", ...range })));
    }

    // The caret in a gap blinks by a timer of the element (Element.timer), which shows
    // or hides it every caretBlinkMs. Not by a CSS animation nor Element.animate: while
    // either runs, Sciter redraws the whole window every frame, the log tables with it,
    // even when nothing changes (~60 frames a second, ~30% of a core; a timer: 4 frames
    // a second, its ticks 500 ± 8 ms apart). Each call starts the blink anew: the caret
    // is shown at once after a move or a key.
    blinkCaret(gap) {
        const old = this.caretBlink;
        if (old) old.gap.style.visibility = ""; // a caret elsewhere, or none, is never left hidden
        this.caretBlink = gap ? { gap, hidden: false } : null;
        const blink = this.caretBlink;
        if (!blink) return;
        gap.timer(caretBlinkMs, () => {
            if (this.caretBlink !== blink) return false; // another blink took over, or none
            blink.hidden = !blink.hidden;
            gap.style.visibility = blink.hidden ? "hidden" : "";
            return true; // ticks on
        });
    }

    placeFocus() {
        const pos = this.state.pos;
        if (pos.gap !== undefined) {
            this.root.state.focus = true;
        } else {
            const edit = this.chipEdit(pos.chip);
            if (!edit) return;
            edit.state.focus = true;
            edit.edit.selectRange(pos.offset, pos.offset);
        }
        this.markState();
    }

    // ---- events ----

    bind() {
        const root = this.root;
        // In the sinking phase: the edit of a chip consumes the arrows itself,
        // even at its edges, so the editor has to see them first
        const sinking = (name, handler) => root.addEventListener(name, evt => {
            if (!handler(evt)) return;
            evt.preventDefault();
            evt.stopPropagation();
        }, { capture: true });
        sinking("keydown", evt => this.onKeyDown(evt));
        sinking("keypress", evt => this.onKeyChar(evt));
        root.on("input", ".chip-text", (evt, edit) => this.onInput(edit));
        // The mouse too: a chip edit would start selecting its text under a drag
        // begun outside it, and would take Shift+click for its own
        sinking("mousedown", evt => this.onMouseDown(evt));
        sinking("dblclick", evt => this.onDoubleClick(evt));
        sinking("tripleclick", evt => this.onTripleClick(evt));
        sinking("mousemove", evt => {
            if (!this.drag) return false;
            this.onMouseMove(evt);
            return this.drag !== null && (this.drag.anchor !== undefined || this.drag.left);
        });
        // outside the editor: the drag goes on there (removed by destroy())
        this.documentHandlers = {
            mousemove: evt => {
                if (this.drag && !this.isInside(evt.target)) this.onMouseMove(evt);
            },
            mouseup: evt => this.onMouseUp(evt),
        };
        for (const [name, handler] of Object.entries(this.documentHandlers)) document.on(name, handler);
        this.bindContextMenu();
        root.on("focusin", () => this.markState());
        // A Tab sends "focus" and "blur", not "focusin" nor "focusout". Posted: the focus
        // may be moving to another chip of this editor, a press or a key places the caret
        // itself first. Not marked at once: that would drop what Tab selected in the chip
        // come into, as the caret is not there yet
        for (const name of ["focus", "blur", "focusout"]) root.on(name, () => {
            setTimeout(() => {
                if (this.destroyed) return;
                this.followFocus();
                this.onFocusLeft();
                this.markState();
            }, 0);
        });
    }

    // The editor captures the mouse while chips are selected by a drag, as the
    // log tables do: the moves and the release come to it even outside the
    // window. The root element is never recreated, so it is safe to capture.
    captureDrag() {
        if (this.drag && !this.drag.captured) {
            this.drag.captured = true;
            this.root.state.capture(true);
        }
    }

    endDrag() {
        if (this.drag?.captured) this.root.state.capture(false);
        this.drag = null;
    }

    isInside(el) {
        for (; el; el = el.parentElement) if (el === this.root) return true;
        return false;
    }

    // False while the editor or an ancestor is hidden by its display (the
    // panel of a tab not shown)
    displayed() {
        for (let el = this.root; el; el = el.parentElement) if (el.style.display === "none") return false;
        return true;
    }

    chipIndexOf(el) {
        const chip = el?.closest?.(".chip");
        return chip ? parseInt(chip.getAttribute("data-chip")) : -1;
    }

    onInput(edit) {
        const i = this.chipIndexOf(edit);
        if (i < 0) return;
        const chips = [...this.state.chips];
        const was = chips[i].text;
        chips[i] = { ...chips[i], text: edit.value };
        if (!sameQuery(this.state.chips, chips)) this.history.recordText(closeEmpty(this.state), i, was, edit.value);
        this.state = { chips, pos: { chip: i, offset: edit.edit.selectionStart } };
        this.markText(edit, chips[i]);
        this.markHint(true, false); // the caret is in the chip
        this.onEdited?.();
    }

    onKeyDown(evt) {
        this.contextPressed = false;
        if (this.historyPopup) {
            const handled = this.onHistoryKey(evt);
            if (handled !== null) return handled;
        }
        const inGap = this.state.pos.gap !== undefined;
        const mod = isMac() ? evt.altKey : evt.ctrlKey;
        const line = isMac() && evt.metaKey;
        const command = isMac() ? evt.metaKey : evt.ctrlKey;
        if (command && !evt.altKey) {
            switch (evt.code) {
                case "KeyZ": return evt.shiftKey ? this.redo() : this.undo();
                case "KeyY": if (!isMac()) return this.redo(); break;
                case "KeyA": return this.selectAllKey();
                case "KeyC": return this.copy(false);
                case "KeyX": return this.copy(true);
                case "KeyV": return this.paste();
            }
        }
        let key = null;
        switch (pressedKey(evt)) {
            case "ArrowLeft": key = line ? (inGap ? "home" : "wordLeft") : mod ? "wordLeft" : "left"; break;
            case "ArrowRight": key = line ? (inGap ? "end" : "wordRight") : mod ? "wordRight" : "right"; break;
            case "ArrowDown":
                if (evt.shiftKey || evt.altKey || evt.ctrlKey || evt.metaKey) return false;
                this.openHistory();
                return true;
            case "Home": key = "home"; break;
            case "End": key = "end"; break;
            case "Tab":
                // the word of a function typed: Tab takes it as one, else it moves the focus as anywhere
                if (evt.shiftKey || evt.altKey || evt.ctrlKey || evt.metaKey || !functionTyped(this.state)) return false;
                this.go(takeFunction(this.state));
                this.entryText = ""; // what Esc brings back: the chip is a new one
                return true;
            case "Enter":
                this.closeChip();
                this.onCommit?.();
                return true;
            case "Escape":
                if (inGap) {
                    if (!selection(this.state)) return false;
                    this.go(moveTo(this.state, this.state.pos)); // drops the selection
                    return true;
                }
                if (this.entryText === null) return false;
                return this.cancelChip();
            case "Backspace":
            case "Delete": {
                if (inGap) {
                    this.go(deleteInGap(this.state, evt.code === "Backspace" ? "backspace" : "delete"));
                    return true;
                }
                const next = evt.code === "Backspace" ? backspaceInChip(this.state) : null;
                if (!next) return false; // the edit's own key
                this.go(next);
                return true;
            }
        }
        if (!key) return false;
        if (evt.shiftKey) return this.extendKey(key, line);
        this.textAnchor = null;
        const synced = this.syncedState();
        let selectionEmpty = true;
        if (!inGap) {
            const edit = this.chipEdit(synced.pos.chip);
            selectionEmpty = edit.edit.selectionStart === edit.edit.selectionEnd;
            // Cmd+arrow inside a chip goes to its edge first, then out of it;
            // the edit itself doesn't know Cmd+Right
            if (line) {
                const len = synced.chips[synced.pos.chip].text.length;
                const edge = key === "wordLeft" ? 0 : len;
                if (synced.pos.offset !== edge || !selectionEmpty) {
                    edit.edit.selectRange(edge, edge);
                    this.state = { ...synced, pos: { chip: synced.pos.chip, offset: edge } };
                    return true;
                }
            }
        }
        const next = moveCaret(synced, key, selectionEmpty);
        if (!next) return false; // the edit's own key
        this.go(next);
        return true;
    }

    // A caret key with Shift. In a gap the selection goes by whole chips; inside a
    // chip it is the edit's own until it reaches the edge of the chip, then it takes
    // the whole chip and goes on by chips.
    extendKey(key, line) {
        if (this.state.pos.gap !== undefined) {
            this.go(extendCaret(this.state, key));
            return true;
        }
        if (key === "home" || key === "end") return false;
        const synced = this.syncedState();
        const i = synced.pos.chip;
        const edit = this.chipEdit(i).edit;
        const len = synced.chips[i].text.length;
        const start = edit.selectionStart, end = edit.selectionEnd;
        if (start === end || this.textAnchor === null) this.textAnchor = start;
        const anchor = this.textAnchor;
        const focus = start === anchor ? end : start; // the moving end of the selection
        const back = key === "left" || key === "wordLeft";
        if (back ? focus > 0 : focus < len) {
            if (!line) return false; // the edit's own
            // Cmd+Shift+arrow: to the edge of the chip (the edit doesn't know Cmd+Shift+Right)
            if (back) edit.selectRange(0, anchor); else edit.selectRange(anchor, len);
            return true;
        }
        this.textAnchor = null;
        this.go(selectChipsFrom(synced, i, back ? i : i + 1));
        return true;
    }

    // Cmd/Ctrl+Z: every change of the query, the typing in a chip included; the
    // edits' own undo is never used, so there is one history
    undo() {
        const back = this.history.undo(this.syncedState());
        if (back) this.restore(back);
        return true;
    }

    // Cmd/Ctrl+Shift+Z, Ctrl+Y
    redo() {
        const forth = this.history.redo(this.syncedState());
        if (forth) this.restore(forth);
        return true;
    }

    restore(state) {
        this.state = state;
        this.textAnchor = null;
        this.entryText = state.pos.gap === undefined ? state.chips[state.pos.chip].text : null;
        this.render();
        this.onEdited?.();
        this.placeFocus();
    }

    // ---- the search history: the whole list, the queries pinned and those searched in the file. The history of
    // the document, or of the file, is the second part only ----

    // The history popup is owned by its button, as Sciter's own samples do it:
    // the button knows whether its popup is shown (state.ownspopup), the events
    // of the popup (clicks on its items, its dismissal) come up to the button.
    bindHistoryButton() {
        const button = this.historyButton;
        if (!button) return;
        // the popup is a child of its owner, as in the samples; filled on each show
        button.append(<popup class="search-history"></popup>);
        this.historyElement = button.lastElementChild;
        // a press on the list stops at the list: the button below sees only
        // presses on itself (the click on an item still comes and takes it)
        this.historyElement.on("mousedown", () => true);
        // a press on the button shows the list, or hides it
        button.on("mousedown", () => {
            if (button.state.ownspopup) this.closeHistory();
            else this.openHistory();
            return true; // the focus stays in the editor
        });
        // the "×" of an item removes its query, the pin pins or unpins it, a click elsewhere on it takes it;
        // a click without a target (Sciter, see recent-file-menu.js) does nothing
        button.on("click", ".history-item", (evt, item) => {
            const i = parseInt(item.getAttribute("data-query"));
            if (!evt.target || Date.now() < (this.historyPopup?.busyUntil ?? 0)) return true;
            if (evt.target.closest(".history-remove")) this.removeHistory(i);
            else if (evt.target.closest(".history-pin")) this.pinHistory(i);
            else this.takeHistory(i);
            return true;
        });
        // a move comes many times a second: only one onto another item marks it, and
        // without scrolling (the item under the mouse is in view)
        button.on("mousemove", ".history-item", (evt, item) => {
            const i = parseInt(item.getAttribute("data-query"));
            if (i !== this.historyPopup?.current) this.markHistory(i, { scroll: false });
        });
        // Sciter hides the popup by itself on a press outside it or when the
        // application loses the focus (a tooltip of the button comes here too:
        // the history is gone only if the button owns no popup any more)
        button.on("popupdismissed", () => {
            if (!button.state.ownspopup) this.historyPopup = null;
        });
    }

    // Shows under the editor the queries pinned for the logs of the kind and, below them, those searched in the
    // document: the arrows go through them all, Enter or a click takes one, Esc closes the list
    openHistory() {
        const button = this.historyButton;
        if (!button) return true;
        if (this.historyPopup || button.state.ownspopup) return this.closeHistory();
        this.placeFocus();
        // under the field, as wide as it
        const [x, y, width, height] = this.frame.state.box("xywh", "border", "window");
        const element = this.historyElement;
        const shown = this.fillHistory(element, this.historyOf());
        element.style.width = `${width}px`;
        button.popup(element, { popupAt: 7, x, y: y + height }); // returns a PopupWindow, not the element
        // after popup(): a tooltip of the button dismissed by it lets go of the list told before (popupdismissed)
        this.historyPopup = shown;
        this.fitHistory(element);
        // no scroll: the pinned ones and the latest query are at the top of their parts
        this.markHistory(historyStart(shown.pinnedCount, shown.queries.length), { scroll: false });
        return true;
    }

    // Puts the queries into the list, in place of those it has. Each part scrolls by itself: the pinned ones stay in
    // view over a long history. fitHistory is the caller's, once the list is shown
    // @returns what historyPopup is to be, no query marked
    fillHistory(element, { pinned, searched, canPin }) {
        const queries = [...pinned, ...searched];
        const items = queries.map((query, i) => this.historyItem(query, i, { pinned: i < pinned.length, canPin }));
        element.innerHTML = "";
        element.append(<div class="history-part history-pinned"></div>);
        element.append(<div class="history-part history-searched"></div>);
        const [top, bottom] = element.children;
        items.forEach((item, i) => (i < pinned.length ? top : bottom).append(item));
        this.showHistoryParts(element);
        return { element, queries, pinnedCount: pinned.length, current: -1, busyUntil: 0 };
    }

    // The i-th item of the list. A pinned query has its pin only: unpinned it is in the history, where it has a "×".
    // No pin where it would do nothing (canPin)
    historyItem(query, i, { pinned, canPin }) {
        const pin = pinned
            ? <span class="history-act history-pin pinned icon-pin" title={tr("Unpin")}></span>
            : <span class="history-act history-pin icon-pin" title={tr("Pin for the logs of this kind")}></span>;
        return <div class="history-item" data-query={i}>
            <div class="history-chips">
                {assignColors(query, matchColorCount).flatMap(chip => {
                    const shown = <span class={`history-chip ${chip.kind} ${matchColorClass(chip.color)}`}>
                        {chip.kind === "like" ? <span class="history-flag flag-mark">like</span> : ""}
                        {chip.kind === "regex" ? <span class="history-flag flag-mark">.*</span> : ""}
                        {chip.matchCase ? <span class="history-flag flag-mark">Aa</span> : ""}
                        <span class={`history-text ${chip.kind}`}>{chip.text}</span>
                    </span>;
                    return chip.withPrevious ? [<span class="history-and">{"&"}</span>, shown] : [shown];
                })}
            </div>
            {pinned ? "" : <span class="history-act history-remove icon-close"></span>}
            {canPin ? pin : ""}
        </div>;
    }

    // Shows the parts of the list that have items, a line between the two, or that there are none
    showHistoryParts(element) {
        const [top, bottom] = element.children;
        const pinned = !!top.$(".history-item");
        const searched = !!bottom.$(".history-item, .history-gone");
        element.classList.toggle("parted", pinned && searched);
        if (!pinned && !searched) bottom.append(<div class="history-empty">{tr("No searches in this file yet")}</div>);
    }

    // Tells the styles what only measuring the list tells: whether a part of it scrolls (its scrollbar takes room
    // beside the buttons), and which like chips have less room than their cap. Called once the list is shown, and
    // after each change of its items
    fitHistory(element) {
        element.classList.remove("scrolled"); // measured without that room
        element.classList.toggle("scrolled", [...element.children].some(part => part.scrollHeight > part.clientHeight));
        const widthOf = el => el.getBoundingClientRect().width;
        for (const chip of element.$$(".history-chip.like")) {
            chip.classList.remove("narrow");
            chip.classList.toggle("narrow", widthOf(chip) > widthOf(chip.parentElement));
        }
    }

    // @param refocus - give the focus back to the editor (not when it went elsewhere)
    closeHistory({ refocus = true } = {}) {
        const popup = this.historyPopup;
        this.historyPopup = null;
        if (!popup) return true;
        popup.element.state.popup = false;
        if (refocus) this.placeFocus();
        return true;
    }

    // Marks the i-th item: only the item marked before and this one change
    // @param scroll - bring it into view (the arrows; not the mouse, which is over it)
    markHistory(i, { scroll = true } = {}) {
        const popup = this.historyPopup;
        if (!popup || i < 0) return;
        popup.current = i;
        popup.element.$(".history-item.current")?.classList.remove("current");
        const item = popup.element.$(`.history-item[data-query="${i}"]`);
        if (!item) return;
        item.classList.add("current");
        if (scroll) item.scrollIntoView();
    }

    // Pins the i-th query for the logs of the kind, or unpins it: it moves to the other part, the list stays open and
    // the mark goes with it. The backend tells the lists after it. They are drawn once the click is over (a list
    // drawn again inside its own click is suspected of losing the next ones, .ai/knowledge/sciter.md), each part
    // scrolled as it was.
    pinHistory(i) {
        const popup = this.historyPopup;
        const query = popup?.queries[i];
        if (!query) return;
        const isPinned = i < popup.pinnedCount;
        const lists = this.setQueryPinned(query, !isPinned);
        popup.busyUntil = Date.now() + secondPressMs;
        setTimeout(() => {
            if (this.historyPopup !== popup) return; // closed meanwhile
            const scrolled = [...popup.element.children].map(part => part.scrollTop);
            this.historyPopup = this.fillHistory(popup.element, lists);
            this.historyPopup.busyUntil = popup.busyUntil;
            this.fitHistory(popup.element);
            [...popup.element.children].forEach((part, k) => part.scrollTo(0, scrolled[k]));
            this.markHistory(this.historyPopup.queries.findIndex(q => sameQuery(q, query)));
        }, 0);
    }

    // Removes the i-th query of the list shown, one of those searched (a pinned one is only unpinned), from the history
    // of the document, no confirmation: its item folds up and goes, the mark stays at its place.
    // Nothing changes if the backend kept the query.
    removeHistory(i) {
        const popup = this.historyPopup;
        const query = popup?.queries[i];
        if (!query || i < popup.pinnedCount || !this.removeFromHistory(query)) return;
        popup.busyUntil = Date.now() + secondPressMs;
        popup.queries.splice(i, 1);
        const items = popup.element.$$(".history-item");
        const gone = items[i];
        // out of the items at once: the others are numbered again, the arrows skip it
        gone.classList.remove("history-item", "current");
        gone.classList.add("history-gone");
        items.splice(i, 1);
        items.forEach((item, k) => item.setAttribute("data-query", k));
        // from its own height to none (a transition needs a height to start from)
        gone.style.height = `${gone.state.box("height", "inner")}px`;
        requestAnimationFrame(() => {
            gone.style.height = "0px";
            gone.classList.add("folded");
        });
        setTimeout(() => {
            if (this.historyPopup !== popup) return; // closed meanwhile, its items go as it is filled again
            gone.remove();
            this.showHistoryParts(popup.element);
            this.fitHistory(popup.element);
        }, historyFoldMs);
        popup.current = -1;
        this.markHistory(Math.min(i, popup.queries.length - 1));
    }

    // The query taken from the history replaces the whole query: an undo step;
    // it isn't searched until Enter
    takeHistory(i) {
        const query = this.historyPopup?.queries[i];
        // the query first: closing the list comes from an event of the list itself
        if (query) this.go({ chips: query.map(chip => makeChip(chip.text, chip)), pos: { gap: query.length } });
        this.closeHistory();
    }

    // A key while the history is shown.
    // @returns true if handled, null for a key the editor handles as usual
    onHistoryKey(evt) {
        const popup = this.historyPopup;
        switch (pressedKey(evt)) {
            case "ArrowDown":
            case "ArrowUp":
                this.markHistory(historyIndex(popup.current, popup.queries.length,
                    evt.code === "ArrowDown" ? "down" : "up"));
                return true;
            case "Enter":
                if (popup.current >= 0) this.takeHistory(popup.current);
                else this.closeHistory();
                return true;
            case "Escape":
                return this.closeHistory();
        }
        this.closeHistory(); // any other key closes the list and edits the query as usual
        return null;
    }

    // Cmd/Ctrl+A: inside a chip its text first, then every chip
    selectAllKey() {
        const synced = this.syncedState();
        if (synced.pos.gap === undefined) {
            const i = synced.pos.chip;
            const edit = this.chipEdit(i).edit;
            const len = synced.chips[i].text.length;
            if (len > 0 && (edit.selectionStart !== 0 || edit.selectionEnd !== len)) {
                edit.selectAll();
                return true;
            }
        }
        const left = moveTo(synced, { gap: synced.pos.gap ?? synced.pos.chip + 1 });
        this.go(selectAll(left));
        return true;
    }

    // The context menu of the editor (a chip's edit has none of its own): Cut, Copy,
    // Paste and Select All, as their keys do. A right click moves neither the caret
    // nor the selection. Its items are heard on the document, where the clicks of a
    // menu come; each editor takes only the items of the menu with its id.
    bindContextMenu() {
        this.id = String(++editorCount);
        this.pressSelection = null; // the text selected in the chip when the press of a context click came
        this.root.on("contextmenu", evt => {
            const press = this.pressSelection;
            this.pressSelection = null;
            if (!menuOpensByMouse()) return true; // the Menu key, Shift+F10: no menu (menu-gate.js)
            this.closeHistory({ refocus: false });
            // the chip's edit may have moved its caret on the press: its selection comes back
            if (press && this.state.pos.chip === press.chip) {
                const edit = this.chipEdit(press.chip);
                if (edit) {
                    edit.state.focus = true;
                    edit.edit.selectRange(press.from, press.to);
                }
            }
            const synced = this.syncedState();
            const items = contextMenuItems(synced, this.chipTextSelection(synced) !== null, platform.clipboardHasText());
            // each item shows its key, as the items of the window's menu do
            const item = (command, label, key) => {
                const content = [label, <span class="accesskey">{primaryShortcutText(key, isMac())}</span>];
                return items[command]
                    ? <li command={command}>{content}</li>
                    : <li command={command} disabled>{content}</li>;
            };
            evt.source = Element.create(<menu class="context search-context" editor={this.id}>
                {item("cut", tr("Cut"), "X")}
                {item("copy", tr("Copy"), "C")}
                {item("paste", tr("Paste"), "V")}
                <hr />
                {item("selectAll", tr("Select All"), "A")}
            </menu>);
            return true;
        });
        this.contextMenuClick = (evt, li) => {
            if (this.destroyed || li.parentElement?.getAttribute("editor") !== this.id || li.hasAttribute("disabled")) return;
            switch (li.getAttribute("command")) {
                case "cut": this.menuCopy(true); break;
                case "copy": this.menuCopy(false); break;
                case "paste": this.paste(); break;
                case "selectAll": this.selectAllKey(); break;
            }
        };
        document.on("click", "menu.search-context > li[command]", this.contextMenuClick);
    }

    // {chip, from, to} of the text selected in the chip the caret is in, null if none
    chipTextSelection(synced) {
        if (synced.pos.gap !== undefined) return null;
        const edit = this.chipEdit(synced.pos.chip)?.edit;
        if (!edit || edit.selectionStart === edit.selectionEnd) return null;
        return { chip: synced.pos.chip, from: Math.min(edit.selectionStart, edit.selectionEnd), to: Math.max(edit.selectionStart, edit.selectionEnd) };
    }

    // Cut and Copy of the menu: the selected chips as the keys copy them, or the
    // text selected in the chip (the keys leave that to the edit)
    menuCopy(cut) {
        const synced = this.syncedState();
        const range = this.chipTextSelection(synced);
        if (!range) return this.copy(cut);
        const i = synced.pos.chip;
        platform.copyText(synced.chips[i].text.slice(range.from, range.to));
        if (cut) this.go(replaceInChip(synced, i, range.from, range.to, ""));
        return true;
    }

    // Cmd/Ctrl+C, Cmd/Ctrl+X of the selected chips, in the text form of a query.
    // Inside a chip the edit copies its own text.
    copy(cut) {
        const chips = selectedChips(this.state);
        if (this.state.pos.gap === undefined || chips.length === 0) return this.state.pos.gap !== undefined;
        platform.copyText(formatQuery(chips));
        if (cut) this.go(deleteSelection(this.state));
        return true;
    }

    // Cmd/Ctrl+V: a query (with its prefix) is pasted as chips; any other text
    // as one line of at most pasteLimit characters (pastedText), into the chip the
    // caret is in or as a new chip in a gap
    paste() {
        const raw = platform.clipboardText();
        if (raw === "") return true;
        const synced = this.syncedState();
        const chips = parseQuery(raw);
        if (chips) {
            this.go(insertChips(synced, chips));
            return true;
        }
        if (synced.pos.gap === undefined) {
            // in the chip, instead of its selected text: not the edit's own paste,
            // which would keep the line breaks and the whole text
            const i = synced.pos.chip;
            const text = pastedText(raw, synced.chips[i]); // a regex chip isn't cut
            const edit = this.chipEdit(i).edit;
            const from = Math.min(edit.selectionStart, edit.selectionEnd), to = Math.max(edit.selectionStart, edit.selectionEnd);
            this.go(replaceInChip(synced, i, from, to, text));
            return true;
        }
        const text = pastedText(raw); // a new chip is a text one
        const inserted = insertChips(synced, [makeChip(text)]);
        const i = inserted.pos.gap - 1;
        this.go({ chips: inserted.chips, pos: { chip: i, offset: text.length } });
        return true;
    }

    onKeyChar(evt) {
        const char = evt.char ?? (evt.keyCode ? String.fromCharCode(evt.keyCode) : "");
        if (!char || char < " ") return false;
        if (evt.ctrlKey || evt.metaKey) return false;
        if (this.state.pos.gap === undefined) return false; // typed into the chip by its edit
        const next = typeInGap(this.state, char);
        // the typing goes on in the new chip; an "&" between chips is a step of its own
        this.go(next, next.pos.chip === undefined ? null : typingIn(next.pos.chip));
        return true;
    }

    cancelChip() {
        const synced = this.syncedState();
        const i = synced.pos.chip;
        const chips = [...synced.chips];
        chips[i] = { ...chips[i], text: this.entryText };
        this.go(moveTo({ chips, pos: synced.pos }, { gap: i + 1 }));
        return true;
    }

    // Whether a mouse event is of the editor's own content: a press on an item of a
    // menu (the context menu, owned by an element inside the editor) comes through
    // the editor too, and is the menu's
    ownMouseEvent(evt) {
        const target = evt.target;
        return this.isInside(target) && !target.closest?.("menu");
    }

    onMouseDown(evt) {
        if (!this.ownMouseEvent(evt)) return false;
        // A context click (another button, Control+click on macOS) moves neither the
        // caret nor the chips selected: the menu acts on the selection as it is. The
        // press is not consumed (the menu comes of it), so the chip's edit may move its
        // caret: the text selected in it is kept for the menu to bring back.
        const contextPress = (evt.button !== 0 && evt.button !== undefined) || (isMac() && evt.ctrlKey);
        this.contextPressed = contextPress;
        if (contextPress) {
            this.pressSelection = this.chipTextSelection(this.syncedState());
            return false;
        }
        if (this.pressToggle(evt)) return true;
        const target = evt.target;
        const synced = this.syncedState();
        // a press on an "&" is in its gap, up to its very edges
        const sign = target.closest?.(".gap.joined");
        const g = sign ? parseInt(sign.getAttribute("data-gap")) : this.gapAt(evt.clientX, evt.clientY);
        if (evt.shiftKey) {
            // Shift+click selects whole chips up to the pointer
            this.go(synced.pos.gap === undefined
                ? selectChipsFrom(synced, synced.pos.chip, g)
                : selectTo(synced, synced.anchor ?? synced.pos.gap, g));
            return true;
        }
        const chipEl = target.closest?.(".chip");
        if (chipEl) {
            // the edit places the caret itself; the state follows it
            const i = this.chipIndexOf(chipEl);
            const next = moveTo(synced, { chip: i, offset: 0 });
            if (next.chips !== synced.chips) {
                // an empty chip before it was removed: the elements are rebuilt
                this.go(next);
                return true;
            }
            if (synced.pos.gap !== undefined || synced.pos.chip !== i) this.entryText = synced.chips[i].text;
            this.placeCaret(next);
            this.textAnchor = null;
            this.endDrag();
            this.drag = { chip: i, left: false };
            this.markState();
            setTimeout(() => {
                const edit = this.chipEdit(i);
                if (edit && this.state.pos.chip === i) {
                    this.state = { ...this.state, pos: { chip: i, offset: edit.edit.selectionStart } };
                    this.markState();
                }
            }, 0);
            return false;
        }
        // a gap, an "&" or the background: the caret goes to the gap nearest to the
        // pointer, a drag from there selects whole chips
        const signBox = sign?.getBoundingClientRect(); // before the chips may be rendered again
        const next = moveTo(synced, { gap: g });
        this.endDrag();
        this.drag = { anchor: next.pos.gap, signBox };
        this.go(next);
        this.captureDrag();
        return true;
    }

    // A double click (Sciter sends it instead of the second press): in a gap it
    // selects the chip left of it whole; in a chip the edit selects a word itself.
    // With Shift it is a second Shift+click, which extends the selection as it is.
    onDoubleClick(evt) {
        if (!this.ownMouseEvent(evt)) return false;
        if (evt.button !== 0 && evt.button !== undefined) return false;
        if (this.pressToggle(evt)) return true;
        if (evt.shiftKey) return this.onMouseDown(evt);
        if (evt.target.closest?.(".chip")) return false;
        this.endDrag();
        this.textAnchor = null;
        const synced = this.syncedState();
        if (synced.pos.gap === undefined) return false; // the first press put the caret in the gap
        this.go(selectChipLeftOf(synced, synced.pos.gap));
        return true;
    }

    // A press on a switch of a chip (Regex, Case), the second and third of a quick
    // series too: it switches on the release (onMouseUp). The press is the
    // editor's alone: neither the caret nor the selection moves.
    pressToggle(evt) {
        const toggle = evt.target.closest?.(".chip-toggle");
        if (!toggle) return false;
        const name = toggle.classList.contains("chip-regex") ? "regex" : "matchCase";
        this.state = this.syncedState(); // the caret of the chip edited, should the focus leave its edit
        this.endDrag();
        this.drag = { toggle: { chip: this.chipIndexOf(toggle), name, box: toggle.getBoundingClientRect() } };
        this.captureDrag();
        return true;
    }

    // A triple click (Sciter sends it instead of the third press): on a chip it
    // selects the chip whole, as chips are selected, and lets go of its text; in a
    // gap it selects every chip
    onTripleClick(evt) {
        if (!this.ownMouseEvent(evt)) return false;
        if (evt.button !== 0 && evt.button !== undefined) return false;
        if (this.pressToggle(evt)) return true;
        this.endDrag();
        this.textAnchor = null;
        this.entryText = null;
        const synced = this.syncedState();
        const chipEl = evt.target.closest?.(".chip");
        if (chipEl) {
            this.go(selectChip(synced, this.chipIndexOf(chipEl)));
            return true;
        }
        this.go(selectAll(moveTo(synced, { gap: synced.pos.gap ?? synced.pos.chip + 1 })));
        return true;
    }

    // The end of a press made in this editor. Pressed and released on a switch of a
    // chip or on an "&", it is a click on it, wherever the pointer went between: the
    // switch is toggled, the chips of the "&" are taken apart
    onMouseUp(evt) {
        const drag = this.drag;
        this.endDrag();
        if (drag?.toggle) {
            const { chip, name, box } = drag.toggle;
            if (isOver(box, evt)) this.toggle(chip, name);
            // no click: back to the chip edited if the press took the focus from its edit
            else if (this.root.state.focus && this.state.pos.gap === undefined) this.placeFocus();
            return;
        }
        if (drag?.signBox && isOver(drag.signBox, evt))
            this.go(takeApart(moveTo(this.syncedState(), { gap: drag.anchor })));
    }

    // A drag with the left button pressed down in this editor
    onMouseMove(evt) {
        const drag = this.drag;
        if (!drag) return;
        // A move without the button inside the window: the release was missed.
        // Outside the window the moves of the captured mouse may come without
        // the button state, so only mouseup ends the drag there.
        if (evt.buttons !== undefined && !(evt.buttons & 1) && insideWindow(evt)) return this.endDrag();
        if (drag.toggle) return; // a press on a switch selects nothing
        const g = this.gapAt(evt.clientX, evt.clientY);
        if (drag.anchor !== undefined) {
            if (this.state.pos.gap === g && this.state.anchor === drag.anchor) return;
            this.go(selectTo(this.state, drag.anchor, g));
            return;
        }
        // from inside a chip: the edit selects its text until the pointer leaves the chip
        const chipEl = this.root.$(`.chip[data-chip="${drag.chip}"]`);
        if (!chipEl) { this.endDrag(); return; }
        if (!drag.left) {
            if (isOver(chipEl.getBoundingClientRect(), evt)) return;
            drag.left = true;
            this.captureDrag();
        }
        const chips = this.state.chips;
        const next = selectChipsFrom({ chips, pos: { chip: drag.chip, offset: 0 } }, drag.chip, g);
        if (next.chips !== chips) { this.endDrag(); this.go(next); return; } // it was empty
        if (this.state.pos.gap === next.pos.gap && this.state.anchor === next.anchor) return;
        this.entryText = null;
        this.go(next);
    }

    // The gap nearest to a point: before the first chip of the pointer's row
    // whose middle is right of it
    gapAt(x, y) {
        const chips = this.root.$$(".chip");
        for (let i = 0; i < chips.length; i++) {
            const box = chips[i].getBoundingClientRect();
            if (y !== undefined && y < box.top) return i;
            if ((y === undefined || y <= box.bottom) && x < box.left + box.width / 2) return i;
        }
        return chips.length;
    }

    toggle(i, name) {
        if (i >= 0) this.go(toggleChip(this.syncedState(), i, name));
    }

    // Tab moves the focus by itself: the caret of the editor goes after it, into a
    // chip or out of one, and with it goes the text selected in the chip left; the
    // chip come into keeps what Tab selected in it. A press of the mouse places the
    // caret itself, a context click moves none.
    followFocus() {
        if (this.drag || this.contextPressed) return;
        const pos = this.state.pos;
        const edit = this.root.$(".chip-text:focus");
        if (edit) {
            const chip = this.chipIndexOf(edit);
            if (pos.chip === chip) return;
            this.textAnchor = null;
            const from = edit.edit.selectionStart, to = edit.edit.selectionEnd;
            this.go(moveTo(this.syncedState(), { chip, offset: from }));
            this.chipEdit(this.state.pos.chip)?.edit.selectRange(from, to);
        } else if (this.root.state.focus && pos.gap === undefined) {
            this.textAnchor = null;
            this.go(moveTo(this.syncedState(), { gap: pos.chip }));
        }
    }

    onFocusLeft() {
        if (this.destroyed) return;
        if (this.root.state.focus || this.root.$(":focus")) return;
        this.contextPressed = false;
        // the list itself may have the focus (a click on it)
        if (this.historyPopup) this.closeHistory({ refocus: false }); // the focus stays where it went
        // Its panel was hidden (another tab shown): the user hasn't left the
        // chip, it goes on being edited when the panel is shown again
        if (!this.displayed()) {
            this.markState();
            return;
        }
        const pos = this.state.pos;
        if (pos.gap === undefined) {
            const next = moveTo(this.syncedState(), { gap: pos.chip + 1 });
            this.entryText = null;
            if (next.chips !== this.state.chips) {
                this.placeCaret(next);
                this.render();
                this.onEdited?.();
                return;
            }
            this.placeCaret(next);
        }
        this.markState();
    }
}

// True if the mouse event is over the box (of getBoundingClientRect)
function isOver(box, evt) {
    return evt.clientX >= box.left && evt.clientX <= box.right
        && evt.clientY >= box.top && evt.clientY <= box.bottom;
}

// True if the mouse event is over the window's client area
function insideWindow(evt) {
    const box = document.documentElement.getBoundingClientRect();
    return evt.clientX >= box.left && evt.clientX < box.right
        && evt.clientY >= box.top && evt.clientY < box.bottom;
}
