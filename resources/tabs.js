// The tab strip of the window: a tab per open document in the order of the
// workspace, then the New Tab while it is open, and the + button. A tab is
// activated on mousedown (as in browsers) and can then be dragged to another
// place, Chrome-like (drag-strip.js); the close button closes it. Tabs that
// have no room even as stubs scroll sideways in their box (#tabs-container; the
// + button beside it stays): by the wheel, and to the active tab. What
// activating, closing and moving a tab mean is up to the host (script.js).
import { $, $$ } from "@sciter";
import { setShift, pressItem, dragTo, drop, showDropMarker } from "drag-strip.js";
import { scrollToShow, scrollWithin } from "geometry.js";
import { translateTree } from "i18n/dom.js";
import { streamTitle } from "stream-status.js";

export const NEW_TAB_ID = "new-tab";

// The tabs of the documents, without the New Tab
const DOC_TABS = `#tabs-container > .tab:not(#${NEW_TAB_ID})`;

// The strip a tab tooltip belongs to (there is one strip)
let strip = null;

// Tooltip of the tab strip: the full name Sciter shows by itself for a name
// cut by text-overflow, and the title of the mark of a stream's tab (a tab has
// no title of its own). style.css gives it this
// prototype: one that is about to appear while a tab is held is closed at
// once, the shown ones are tracked to close them when a tab is pressed (they
// can't be found with a selector).
const shownTabTooltips = new Set();

globalThis.TabTooltip = class extends Element {
    componentDidMount() {
        if (strip?.drag) this.state.popup = false;
        else shownTabTooltips.add(this);
    }
    componentWillUnmount() {
        shownTabTooltips.delete(this);
    }
};

function closeTabTooltips() {
    for (const popup of [...shownTabTooltips]) {
        shownTabTooltips.delete(popup);
        try { popup.state.popup = false; } catch (e) { }
    }
}

// Rectangle of a separator relative to the left edge of its tab
function measureTabSeparator(tab, tabRect) {
    const r = tab.$(".tab-sep").getBoundingClientRect();
    return { offset: r.left - tabRect.left, top: r.top, width: r.right - r.left, height: r.bottom - r.top };
}

export class TabStrip {
    // host: {
    //   pressTab(docId) - a document tab was pressed (it is dragged from there)
    //   pressNewTab(), closeNewTab(), closeTab(docId), addTab() (the + button)
    //   moveTab(docId, index) - a tab was dropped at another place
    //   refresh() - render the tabs again (see holdWhileDragging)
    //   released() - the press on a tab ended: dropped or released where it
    //     was (one lost outside the window is dropped by the next press,
    //     without released())
    // }
    constructor(host) {
        this.host = host;
        // The drag of drag-strip.js with { tab, sep, scroll (of the box of the tabs) }, null when no tab is held
        this.drag = null;
        // A press on a tab (the New Tab too, which isn't dragged) goes on: from its mousedown to pressEnded()
        this.pressing = false;
        this.refreshPending = false; // a refresh came while a tab was held
        this.broughtIn = null; // tabsKey() of the tabs scrolled to the active one last (bringActiveIn)
        strip = this;
        this.bind();
    }

    bind() {
        document.on("click", "#btn-add-tab", () => { this.host.addTab(); });

        // Click only handles the close button: a tab is activated on mousedown
        document.on("click", ".tab .tab-close", (evt, close) => {
            const tab = close.parentElement;
            if (tab.id === NEW_TAB_ID) this.host.closeNewTab();
            else this.host.closeTab(parseInt(tab.id));
            return true;
        });

        document.on("mousedown", ".tab", (evt, tab) => {
            // Only the left button activates and drags: the right (2) and middle
            // (4) bits are the same in DOM and in Sciter (PROP_/MIDDLE_MOUSE_BUTTON)
            if (evt.buttons & 6) return;
            if (evt.target.classList.contains("tab-close")) return;
            if (this.drag?.settling) return; // the previous drop is still settling
            // released outside the window: the press is dropped, its focus too (PressFocus.press)
            if (this.drag) this.finishDrag(false, false);
            this.pressing = true; // before the host is told: it renders the tabs
            if (tab.id === NEW_TAB_ID) { // stays the last one: not dragged
                this.host.pressNewTab();
                return true;
            }
            this.host.pressTab(parseInt(tab.id)); // keeps the tab elements
            this.beginDrag(tab, evt.clientX);
            if (!this.drag) this.pressEnded(); // no press to end: the focus is given now
            return true; // no text selection
        });

        // A mouse with one wheel scrolls the tabs by it (sideways Sciter scrolls them itself). Not under a held tab,
        // whose drag has measured the places: the wheel is eaten, a scroll by a trackpad (no wheel comes) taken back
        const container = $("#tabs-container");
        container.on("wheel", evt => {
            if (!this.drag) {
                if (evt.deltaX || container.scrollWidth <= container.clientWidth) return false;
                container.scrollTo(scrollWithin(container.scrollLeft + evt.deltaY, container.clientWidth,
                    container.scrollWidth), 0);
            }
            evt.preventDefault();
            return true;
        });
        container.on("scroll", () => {
            if (this.drag && container.scrollLeft !== this.drag.scroll) container.scrollTo(this.drag.scroll, 0);
        });
        container.on("sizechange", () => this.bringActiveIn());

        document.on("mousemove", evt => { if (this.drag) this.moveDrag(evt.clientX); });
        document.on("mouseup", () => {
            if (this.drag) this.endDrag();
            else if (this.pressing) this.pressEnded();
        });
    }

    // While a tab is held the tabs are not rendered again (it would take the
    // tab from under the mouse): the refresh is done after the drop.
    // @returns true if the caller is to wait for it
    holdWhileDragging() {
        if (!this.drag) return false;
        this.refreshPending = true;
        return true;
    }

    // Renders the tabs. Same documents in the same order (e.g. another tab
    // was activated): the elements are kept, so a tab being pressed or dragged
    // stays in the DOM.
    // @param docs - [{ id, name, active }] in the order of the workspace
    // @param newTab - { open, active } (new-tab.js)
    // @param plusShown - whether the + button is shown
    render(docs, newTab, plusShown) {
        const container = $("#tabs-container");
        let tabs = [...$$(DOC_TABS)];
        const sameTabs = tabs.length === docs.length
            && tabs.every((tab, i) => parseInt(tab.id) === docs[i].id);
        if (!sameTabs) {
            for (const tab of tabs) tab.remove();
            const newTabElement = $(`#${NEW_TAB_ID}`); // kept, after the documents
            for (const doc of docs) {
                container.append(<div class="tab" id={doc.id}>
                    <span class="tab-sep"></span>
                    <span class="tab-seam"></span>
                    <span class="tab-stream"></span>
                    <span class="tab-name"></span>
                    <span class="tab-close icon-close"></span>
                    <span class="tab-progress"><span class="tab-progress-done"></span></span>
                </div>);
                if (newTabElement) container.insertBefore(container.lastElementChild, newTabElement);
            }
            tabs = [...$$(DOC_TABS)];
        }
        $("#btn-add-tab").style.display = plusShown ? "" : "none";
        docs.forEach((doc, i) => {
            const tab = tabs[i];
            if (doc.active && !newTab.active) tab.classList.add("active");
            else tab.classList.remove("active");
            tab.$(".tab-name").textContent = doc.name;
        });
        this.renderNewTab(newTab);
        // The same tabs rendered again leave the scroll of the user where it is
        if (this.tabsKey() !== this.broughtIn) this.bringActiveIn();
    }

    // The tabs in their order and the active one, as a string to compare
    tabsKey() {
        const tabs = [...$$("#tabs-container > .tab")];
        return `${tabs.map(tab => tab.id).join()}|${tabs.find(tab => tab.classList.contains("active"))?.id ?? ""}`;
    }

    // Scrolls the tabs to the active one if it isn't in view: when it changed (render), and for the host when it was
    // chosen again. Nothing while a tab is pressed or held, it would go from under the mouse: the end of the
    // press does it (pressEnded)
    bringActiveIn() {
        if (this.pressing) return;
        const container = $("#tabs-container");
        const tab = container.$(".tab.active");
        if (!tab) return;
        this.broughtIn = this.tabsKey();
        const place = tab.getBoundingClientRect();
        const start = place.left - container.getBoundingClientRect().left + container.scrollLeft;
        const scroll = scrollToShow({ scroll: container.scrollLeft, shown: container.clientWidth,
            content: container.scrollWidth, start, end: start + place.right - place.left });
        if (scroll !== container.scrollLeft) container.scrollTo(scroll, 0);
    }

    // The element of the tab of the document `docId`, null if it has none
    tabOf(docId) {
        return $(`#tabs-container > .tab[id="${docId}"]`);
    }

    // Exposes the status of a document on its tab for CSS: main-status,
    // search-status; progress (0..1, null: none) is the bar at its bottom; stream
    // ({ indicator, byPort }, null for a file) is the mark before its name, its title the state
    setStatus(docId, mainStatus, searchStatus, progress, stream) {
        const tab = this.tabOf(docId);
        if (!tab) return;
        tab.setAttribute("main-status", mainStatus || "");
        tab.setAttribute("search-status", searchStatus || "");
        // Written only when it changed: this runs at every change of the views of the document
        const mark = tab.$(".tab-stream");
        const display = stream ? "block" : "none";
        if (mark.style.display !== display) mark.style.display = display;
        if (stream) {
            const title = streamTitle(stream);
            if (mark.getAttribute("indicator") !== stream.indicator) mark.setAttribute("indicator", stream.indicator);
            if (mark.getAttribute("title") !== title) mark.setAttribute("title", title);
        }
        const bar = tab.$(".tab-progress");
        bar.style.display = progress === null ? "none" : "block";
        if (progress !== null) bar.$(".tab-progress-done").style.width = `${progress * 100}%`;
    }

    // The New Tab element: after all the document tabs while open
    renderNewTab(newTab) {
        const container = $("#tabs-container");
        let tab = $(`#${NEW_TAB_ID}`);
        if (!newTab.open) {
            if (tab) tab.remove();
            return;
        }
        if (!tab) {
            container.append(<div class="tab" id={NEW_TAB_ID}>
                <span class="tab-sep"></span>
                <span class="tab-name" data-tr="New Tab"></span>
                <span class="tab-close icon-close"></span>
            </div>);
            tab = container.lastElementChild;
            translateTree(tab);
        }
        if (newTab.active) tab.classList.add("active");
        else tab.classList.remove("active");
    }

    // The press on a tab ended: the active one comes into view, the host is told
    pressEnded() {
        this.pressing = false;
        this.bringActiveIn();
        this.host.released();
    }

    // The release of the press was lost outside the window (a key came first): the press ends. A tab held is let go
    // by the next press instead (mousedown)
    pressLost() {
        if (this.pressing && !this.drag) this.pressEnded();
    }

    // ---- dragging: no tooltips while a tab is held, they would cover the strip ----

    beginDrag(tab, clientX) {
        const tabs = [...$$(DOC_TABS)];
        const from = tabs.indexOf(tab);
        if (from < 0) return;
        const container = $("#tabs-container");
        const box = container.getBoundingClientRect();
        this.drag = pressItem(tabs, from, clientX, { start: box.left, end: box.right });
        this.drag.tab = tab;
        this.drag.scroll = container.scrollLeft;
        this.drag.sep = measureTabSeparator(tabs[0], this.drag.rects[0]);
        this.refreshPending = false;
        closeTabTooltips();
    }

    moveDrag(clientX) {
        const landed = dragTo(this.drag, clientX, () => {
            closeTabTooltips();
            $("#tabs-container").append(<div id="tab-drop-marker"></div>);
        });
        if (landed) this.showDropMarker(this.drag);
    }

    endDrag() {
        const d = this.drag;
        if (d.settling) return;
        // Slide into the free place, then commit the new order
        if (!drop(d, () => this.finishDrag(d.to !== d.from)))
            this.finishDrag(false); // a plain click
    }

    // released: false for a press lost outside the window, dropped by a new one
    finishDrag(moved, released = true) {
        const d = this.drag;
        this.drag = null;
        const marker = $("#tab-drop-marker");
        if (marker) marker.remove();
        if (moved) {
            this.host.moveTab(parseInt(d.tab.id), d.to); // renders the tabs in the new order
            if (released) this.pressEnded();
            return;
        }
        for (const t of d.items) {
            for (const cls of ["dragging", "shifting", "settling"]) t.classList.remove(cls);
            setShift(t, 0);
        }
        if (this.refreshPending) this.host.refresh();
        if (released) this.pressEnded();
    }

    // The marker is on the edge of the place the tab will land on, between it
    // and the tab it was moved past. It takes exactly the rectangle of a
    // separator on that edge (d.sep), so it covers the separator there; within
    // what is seen of the tabs: past the last one it would be cut.
    showDropMarker(d) {
        const marker = $("#tab-drop-marker");
        showDropMarker(marker, d, origin => {
            const edge = d.to > d.from ? d.rects[d.to].right : d.rects[d.to].left;
            const left = Math.max(d.view.start, Math.min(edge + d.sep.offset, d.view.end - d.sep.width));
            marker.style.left = `${left - origin.left}px`;
            marker.style.top = `${d.sep.top - origin.top}px`;
            marker.style.width = `${d.sep.width}px`;
            marker.style.height = `${d.sep.height}px`;
        });
    }
}
