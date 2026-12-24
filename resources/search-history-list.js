// The list of the search history under the search field (search-editor.js): the
// queries pinned for the logs of the kind of the document, then the others
// searched in it, to take one from, pin or remove. Which query a key marks is
// decided by the pure functions of search-editing.js. The focus stays in the
// editor, which gives the list its keys while it is open.
// Stories: docs/stories/advanced-search.md, docs/stories/pinned-searches.md.

import { tr } from "i18n/i18n.js";
import { pressedKey } from "pressed-key.js";
import { sameQuery, assignColors, historyIndex, historyStart } from "search-editing.js";
import { matchColorCount, matchColorClass } from "match-colors.js";

// How long a query removed from the history takes to fold up (its transition in search-editor.css)
const historyFoldMs = 200;
// How long the history takes no click after its queries moved under the pointer (one pinned or removed): the second
// press of a double click. Not shorter than historyFoldMs, so the list isn't drawn again while a query folds
const secondPressMs = 300;

export class SearchHistoryList {
    // @param button - the button that shows the list; it owns the popup of it
    // @param frame - the element the list is shown under, as wide as it
    // @param queries() -> {pinned, searched, canPin}: the queries pinned for the logs of the kind of the document, the
    //   others searched in it, the latest first, and whether a query can be pinned and unpinned
    // @param setPinned(query, pinned) -> what queries() gives once the query is pinned or unpinned
    // @param remove(query) -> whether one of the queries searched, not a pinned one, was removed
    // @param onTake(query) - the user took a query; the list closes after it
    // @param focusEditor() - puts the focus into the editor
    constructor(button, { frame, queries, setPinned, remove, onTake, focusEditor }) {
        this.button = button;
        this.frame = frame;
        this.queries = queries;
        this.setPinned = setPinned;
        this.removeQuery = remove;
        this.onTake = onTake;
        this.focusEditor = focusEditor;
        // {element, queries, pinnedCount, current, busyUntil} while the list is shown, null else: all its queries,
        // the first pinnedCount the pinned ones, the others those searched in the document; it takes no click till
        // busyUntil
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
            if (!evt.target || Date.now() < (this.shown?.busyUntil ?? 0)) return true;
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
    // document: the arrows go through them all, Enter or a click takes one, Esc closes the list
    open() {
        const button = this.button;
        if (this.shown || button.state.ownspopup) return this.close();
        this.focusEditor();
        // under the field, as wide as it
        const [x, y, width, height] = this.frame.state.box("xywh", "border", "window");
        const element = this.element;
        const shown = this.fill(element, this.queries());
        element.style.width = `${width}px`;
        button.popup(element, { popupAt: 7, x, y: y + height }); // returns a PopupWindow, not the element
        // after popup(): a tooltip of the button dismissed by it lets go of the list told before (popupdismissed)
        this.shown = shown;
        this.fit(element);
        // no scroll: the pinned ones and the latest query are at the top of their parts
        this.mark(historyStart(shown.pinnedCount, shown.queries.length), { scroll: false });
        return true;
    }

    // Puts the queries into the list, in place of those it has. Each part scrolls by itself: the pinned ones stay in
    // view over a long history. fit is the caller's, once the list is shown
    // @returns what `shown` is to be, no query marked
    fill(element, { pinned, searched, canPin }) {
        const queries = [...pinned, ...searched];
        const items = queries.map((query, i) => this.itemOf(query, i, { pinned: i < pinned.length, canPin }));
        element.innerHTML = "";
        element.append(<div class="history-part history-pinned"></div>);
        element.append(<div class="history-part history-searched"></div>);
        const [top, bottom] = element.children;
        items.forEach((item, i) => (i < pinned.length ? top : bottom).append(item));
        this.showParts(element);
        return { element, queries, pinnedCount: pinned.length, current: -1, busyUntil: 0 };
    }

    // The i-th item of the list. A pinned query has its pin only: unpinned it is in the history, where it has a "×".
    // No pin where it would do nothing (canPin)
    itemOf(query, i, { pinned, canPin }) {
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
    showParts(element) {
        const [top, bottom] = element.children;
        const pinned = !!top.$(".history-item");
        const searched = !!bottom.$(".history-item, .history-gone");
        element.classList.toggle("parted", pinned && searched);
        if (!pinned && !searched) bottom.append(<div class="history-empty">{tr("No searches in this file yet")}</div>);
    }

    // Tells the styles what only measuring the list tells: whether a part of it scrolls (its scrollbar takes room
    // beside the buttons), and which like chips have less room than their cap. Called once the list is shown, and
    // after each change of its items
    fit(element) {
        element.classList.remove("scrolled"); // measured without that room
        element.classList.toggle("scrolled", [...element.children].some(part => part.scrollHeight > part.clientHeight));
        const widthOf = el => el.getBoundingClientRect().width;
        for (const chip of element.$$(".history-chip.like")) {
            chip.classList.remove("narrow");
            chip.classList.toggle("narrow", widthOf(chip) > widthOf(chip.parentElement));
        }
    }

    // @param refocus - give the focus back to the editor (not when it went elsewhere)
    close({ refocus = true } = {}) {
        const list = this.shown;
        this.shown = null;
        if (!list) return true;
        list.element.state.popup = false;
        if (refocus) this.focusEditor();
        return true;
    }

    // Marks the i-th item: only the item marked before and this one change
    // @param scroll - bring it into view (the arrows; not the mouse, which is over it)
    mark(i, { scroll = true } = {}) {
        const list = this.shown;
        if (!list || i < 0) return;
        list.current = i;
        list.element.$(".history-item.current")?.classList.remove("current");
        const item = list.element.$(`.history-item[data-query="${i}"]`);
        if (!item) return;
        item.classList.add("current");
        if (scroll) item.scrollIntoView();
    }

    // Pins the i-th query for the logs of the kind, or unpins it: it moves to the other part, the list stays open and
    // the mark goes with it. The backend tells the lists after it. They are drawn once the click is over (a list
    // drawn again inside its own click is suspected of losing the next ones, .ai/knowledge/sciter.md), each part
    // scrolled as it was.
    pin(i) {
        const list = this.shown;
        const query = list?.queries[i];
        if (!query) return;
        const isPinned = i < list.pinnedCount;
        const lists = this.setPinned(query, !isPinned);
        list.busyUntil = Date.now() + secondPressMs;
        setTimeout(() => {
            if (this.shown !== list) return; // closed meanwhile
            const scrolled = [...list.element.children].map(part => part.scrollTop);
            this.shown = this.fill(list.element, lists);
            this.shown.busyUntil = list.busyUntil;
            this.fit(list.element);
            [...list.element.children].forEach((part, k) => part.scrollTo(0, scrolled[k]));
            this.mark(this.shown.queries.findIndex(q => sameQuery(q, query)));
        }, 0);
    }

    // Removes the i-th query of the list shown, one of those searched (a pinned one is only unpinned), from the history
    // of the document, no confirmation: its item folds up and goes, the mark stays at its place.
    // Nothing changes if the backend kept the query.
    remove(i) {
        const list = this.shown;
        const query = list?.queries[i];
        if (!query || i < list.pinnedCount || !this.removeQuery(query)) return;
        list.busyUntil = Date.now() + secondPressMs;
        list.queries.splice(i, 1);
        const items = list.element.$$(".history-item");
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
            this.showParts(list.element);
            this.fit(list.element);
        }, historyFoldMs);
        list.current = -1;
        this.mark(Math.min(i, list.queries.length - 1));
    }

    // The i-th query of the list is taken: it replaces that of the editor
    take(i) {
        const query = this.shown?.queries[i];
        // the query first: closing the list comes from an event of the list itself
        if (query) this.onTake(query);
        this.close();
    }

    // A key while the history is shown.
    // @returns true if handled, null for a key the editor handles as usual
    onKey(evt) {
        const list = this.shown;
        switch (pressedKey(evt)) {
            case "ArrowDown":
            case "ArrowUp":
                this.mark(historyIndex(list.current, list.queries.length,
                    evt.code === "ArrowDown" ? "down" : "up"));
                return true;
            case "Enter":
                if (list.current >= 0) this.take(list.current);
                else this.close();
                return true;
            case "Escape":
                return this.close();
        }
        this.close(); // any other key closes the list and edits the query as usual
        return null;
    }
}
