// The list of the search history under the search field (search-editor.js): the
// queries pinned for the logs of the kind of the document, then the others
// searched in it, to take one from, pin or remove. Which query a key marks is
// decided by the pure functions of search-editing.js. The focus stays in the
// editor, which gives the list its keys while it is open.
// Stories: docs/stories/advanced-search.md, docs/stories/pinned-searches.md.

import { tr } from "i18n/i18n.js";
import { pressedKey } from "pressed-key.js";
import { assignColors, historyIndex, historyStart } from "search-editing.js";
import { matchColorCount, matchColorClass } from "match-colors.js";
import { markChipWidth } from "chip-width.js";

// How long a query removed from the history takes to fold up (its transition in search-editor.css)
const historyFoldMs = 200;
// How long a click is the second press of a double click, not one of its own: after a pin on the same query (it would
// undo the pin), after a query removed on any (another one moved under the pointer)
const secondPressMs = 300;

export class SearchHistoryList {
    // @param button - the button that shows the list; it owns the popup of it
    // @param frame - the element the list is shown under, as wide as it
    // @param queries() -> {pinned, searched, canPin, pinnedMax}: the queries pinned for the logs of the kind of the document, the
    //   others searched in it, the latest first, whether a query can be pinned and unpinned, and how many can be pinned
    // @param setPinned(query, pinned) -> whether the query is pinned, or unpinned, as asked
    // @param remove(query) -> whether one of the queries searched, not a pinned one, is gone from them
    // @param onTake(query) - the user took a query; the list closes after it
    // @param focusEditor() - puts the focus into the editor
    constructor({ button, frame, queries, setPinned, remove, onTake, focusEditor }) {
        this.button = button;
        this.frame = frame;
        this.queries = queries;
        this.setPinned = setPinned;
        this.removeQuery = remove;
        this.onTake = onTake;
        this.focusEditor = focusEditor;
        // While the list is shown, null else: {entries, current, pinnedMax, deaf}. entries: its queries from the top,
        // [{query, pinned}], pinned as it is now (the part it is shown in is of the moment the list was opened);
        // current: the one marked; deaf: {until, item} the clicks not taken (secondPressMs), on any item if it is null
        this.shown = null;
        this.bind();
    }

    get isOpen() { return this.shown !== null; }

    // The history popup is owned by its button, as Sciter's own samples do it:
    // the button knows whether its popup is shown (state.ownspopup), the events
    // of the popup (clicks on its items, its dismissal) come up to the button.
    bind() {
        const button = this.button;
        // the popup is a child of its owner, as in the samples; filled on each show
        button.append(<popup class="search-history"></popup>);
        this.element = button.lastElementChild;
        // a press on the list stops at the list: the button below sees only
        // presses on itself (the click on an item still comes and takes it)
        this.element.on("mousedown", () => true);
        // a press on the button shows the list, or hides it
        button.on("mousedown", () => {
            if (button.state.ownspopup) this.close();
            else this.open();
            return true; // the focus stays in the editor
        });
        // the "×" of an item removes its query, the pin pins or unpins it, a click elsewhere on it takes it;
        // a click without a target (Sciter, see recent-file-menu.js) does nothing
        button.on("click", ".history-item", (evt, item) => {
            const i = parseInt(item.getAttribute("data-query"));
            if (!evt.target || this.isSecondPress(item)) return true;
            if (evt.target.closest(".history-remove")) this.remove(i);
            else if (evt.target.closest(".history-pin")) this.pin(i);
            else this.take(i);
            return true;
        });
        // a move comes many times a second: only one onto another item marks it, and
        // without scrolling (the item under the mouse is in view)
        button.on("mousemove", ".history-item", (evt, item) => {
            const i = parseInt(item.getAttribute("data-query"));
            if (i !== this.shown?.current) this.mark(i, { scroll: false });
        });
        // Sciter hides the popup by itself on a press outside it or when the
        // application loses the focus (a tooltip of the button comes here too:
        // the history is gone only if the button owns no popup any more)
        button.on("popupdismissed", () => {
            if (!button.state.ownspopup) this.shown = null;
        });
    }

    // Shows under the editor the queries pinned for the logs of the kind and, below them, those searched in the
    // document: the arrows go through them all, Enter or a click takes one, Esc closes the list.
    // Nothing if it is shown already
    open() {
        const button = this.button;
        if (this.shown || button.state.ownspopup) return;
        this.focusEditor();
        // under the field, as wide as it
        const [x, y, width, height] = this.frame.state.box("xywh", "border", "window");
        const element = this.element;
        const lists = this.queries();
        const entries = this.fill(lists);
        element.style.width = `${width}px`;
        button.popup(element, { popupAt: 7, x, y: y + height }); // returns a PopupWindow, not the element
        // after popup(): a tooltip of the button dismissed by it lets go of the list told before (popupdismissed)
        this.shown = { entries, current: -1, pinnedMax: lists.pinnedMax, deaf: null };
        this.markPins();
        for (const chip of element.$$(".history-chip")) markChipWidth(chip);
        this.markScrolled();
        // no scroll: the pinned ones and the latest query are at the top of their parts
        this.mark(historyStart(lists.pinned.length, entries.length), { scroll: false });
    }

    // Puts the queries into the list, in place of those it has. Each part scrolls by itself: the pinned ones stay in
    // view over a long history. What only the list shown tells (its pins, what is measured) is the caller's
    // @returns the entries of the list
    fill({ pinned, searched, canPin }) {
        const element = this.element;
        const entries = [...pinned.map(query => ({ query, pinned: true })), ...searched.map(query => ({ query, pinned: false }))];
        element.innerHTML = "";
        element.append(<div class="history-part history-pinned"></div>);
        element.append(<div class="history-part history-searched"></div>);
        const [top, bottom] = element.children;
        entries.forEach((entry, i) => (entry.pinned ? top : bottom).append(this.itemOf(entry.query, i, canPin)));
        this.showParts();
        return entries;
    }

    // The i-th item of the list, with a "×" and a pin; the styles show them, no "×" on a pinned one (.pinned). No pin
    // where it would do nothing (canPin)
    itemOf(query, i, canPin) {
        return <div class="history-item" data-query={i}>
            <div class="history-chips">
                {assignColors(query, matchColorCount).flatMap(chip => {
                    const shown = <span class={`history-chip ${matchColorClass(chip.color)}`}>
                        {chip.kind === "like" ? <span class="history-flag flag-mark">like</span> : ""}
                        {chip.kind === "regex" ? <span class="history-flag flag-mark">.*</span> : ""}
                        {chip.matchCase ? <span class="history-flag flag-mark">Aa</span> : ""}
                        <span class={`history-text ${chip.kind}`}>{chip.text}</span>
                    </span>;
                    return chip.withPrevious ? [<span class="history-and">{"&"}</span>, shown] : [shown];
                })}
            </div>
            <span class="history-act history-remove icon-close"></span>
            {canPin ? <span class="history-act history-pin icon-pin"></span> : ""}
        </div>;
    }

    // Shows the parts of the list that have items, a line between the two, or that there are none
    showParts() {
        const [top, bottom] = this.element.children;
        const hasTop = !!top.$(".history-item, .history-gone");
        const hasBottom = !!bottom.$(".history-item, .history-gone");
        this.element.classList.toggle("parted", hasTop && hasBottom);
        if (!hasTop && !hasBottom) bottom.append(<div class="history-empty">{tr("No searches in this file yet")}</div>);
    }

    // Tells the styles whether a part of the list shown scrolls: its scrollbar takes room beside the buttons.
    // It is measured: called once the list is shown, and after each change of its items
    markScrolled() {
        const element = this.element;
        element.classList.remove("scrolled"); // measured without that room
        element.classList.toggle("scrolled", [...element.children].some(part => part.scrollHeight > part.clientHeight));
    }

    // @param refocus - give the focus back to the editor (not when it went elsewhere)
    close({ refocus = true } = {}) {
        if (!this.shown) return;
        this.shown = null;
        this.element.state.popup = false;
        if (refocus) this.focusEditor();
    }

    isSecondPress(item) {
        const deaf = this.shown?.deaf;
        return !!deaf && Date.now() < deaf.until && (deaf.item === null || deaf.item === item);
    }

    // Marks the i-th item: only the item marked before and this one change
    // @param scroll - bring it into view (the arrows; not the mouse, which is over it)
    mark(i, { scroll = true } = {}) {
        const list = this.shown;
        if (!list || i < 0) return;
        list.current = i;
        this.element.$(".history-item.current")?.classList.remove("current");
        const item = this.element.$(`.history-item[data-query="${i}"]`);
        if (!item) return;
        item.classList.add("current");
        if (scroll) item.scrollIntoView();
    }

    // Pins the i-th query for the logs of the kind, or unpins it. It stays where it is while the list is open, the
    // mouse over it, and is in its part when the list is opened next. Nothing if no more can be pinned (markPins)
    pin(i) {
        const list = this.shown;
        const entry = list?.entries[i];
        if (!entry || !this.setPinned(entry.query, !entry.pinned)) return;
        entry.pinned = !entry.pinned;
        list.deaf = { until: Date.now() + secondPressMs, item: this.element.$(`.history-item[data-query="${i}"]`) };
        this.markPins();
    }

    // Shows on every item whether its query is pinned, and on the others that none can be while there are pinnedMax
    markPins() {
        const { entries, pinnedMax } = this.shown;
        const isFull = entries.filter(entry => entry.pinned).length >= pinnedMax;
        this.element.classList.toggle("pins-full", isFull);
        const other = isFull ? tr("No more than {count} can be pinned: unpin one first", { count: pinnedMax })
            : tr("Pin for the logs of this kind");
        this.element.$$(".history-item").forEach((item, i) => {
            item.classList.toggle("pinned", entries[i].pinned);
            item.$(".history-pin")?.setAttribute("title", entries[i].pinned ? tr("Unpin") : other);
        });
    }

    // Removes the i-th query of the list shown, one of those searched (a pinned one is only unpinned), from the history
    // of the document, no confirmation: its item folds up and goes, the mark stays at its place.
    // Nothing changes if the backend kept the query.
    remove(i) {
        const list = this.shown;
        const entry = list?.entries[i];
        if (!entry || entry.pinned || !this.removeQuery(entry.query)) return;
        list.deaf = { until: Date.now() + secondPressMs, item: null };
        list.entries.splice(i, 1);
        const items = this.element.$$(".history-item");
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
            if (this.shown !== list) return; // closed meanwhile, its items go as it is filled again
            gone.remove();
            this.showParts();
            this.markScrolled();
        }, historyFoldMs);
        list.current = -1;
        this.mark(Math.min(i, list.entries.length - 1));
    }

    // The i-th query of the list is taken: it replaces that of the editor
    take(i) {
        const entry = this.shown?.entries[i];
        // the query first: closing the list comes from an event of the list itself
        if (entry) this.onTake(entry.query);
        this.close();
    }

    // A key while the history is shown.
    // @returns true if handled, null for a key the editor handles as usual
    onKey(evt) {
        const list = this.shown;
        switch (pressedKey(evt)) {
            case "ArrowDown":
            case "ArrowUp":
                this.mark(historyIndex(list.current, list.entries.length,
                    evt.code === "ArrowDown" ? "down" : "up"));
                return true;
            case "Enter":
                if (list.current >= 0) this.take(list.current);
                else this.close();
                return true;
            case "Escape":
                this.close();
                return true;
        }
        this.close(); // any other key closes the list and edits the query as usual
        return null;
    }
}
