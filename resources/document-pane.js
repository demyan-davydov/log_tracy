// The panel of one open document: everything shown while its tab is active,
// the main view and the pages of the bottom panel: the search bar
// (search-bar.js) with the search results, the filters (filter-panel.js), the
// file info. Each document has its own panel, kept while the document is open
// and only hidden while another tab is shown
// (display: none keeps the rows, the scroll, the selection and the editor as
// they are). A hidden panel touches none of its elements but the marks of its
// tabs and remembers what changed: show() brings it up to date. This module puts the parts together
// and keeps what the two tables (view-table.js, the log table of D) share:
// their anchors, and how each follows the other.

import * as backend from "backend.js";
import * as platform from "platform.js";
import { allFiles, fileFilter } from "file-types.js";
import { anchorRefusalText } from "pane-commands.js";
import { SelectionFollower } from "row-selection.js";
import { tr } from "i18n/i18n.js";
import { translateTree } from "i18n/dom.js";
import { damageText, fileSummary, timeRangeText } from "file-info.js";
import { mainNote, searchNote } from "view-counts.js";
import { menuButtonText, openAsListItems } from "open-as-menu.js";
import { jumpRemembered, rememberJump } from "go-to-message.js";
import { showNotice } from "notice.js";
import { FilterPanel } from "filter-panel.js";
import { AttachmentPanel } from "attachment-panel.js";
import { StatisticsPanel } from "statistics-panel.js";
import { SearchBar } from "search-bar.js";
import { MainViewTable, SearchViewTable } from "view-table.js";
import { stackStrip } from "status-view.js";
import { activeTabOf, collapseStep, tabClickCollapses } from "panel-sizes.js";

// True if `element` is `root` or inside it (and still in the document)
function isInside(element, root) {
    for (let el = element; el; el = el.parentElement) if (el === root) return true;
    return false;
}

// The elements of a panel; the size of its splitter is that of the panel
// shown last (see DocumentPane.show)
function renderPane(splitters) {
    return <frameset class="document-pane" rows={splitters.rows}>
        <section class="main-content">
            <div class="tab-content">
                {/* Status views over the table, see .status-view.overlay in
                    tab-content.css. The table fills its slot: the log table of
                    D is put in it when the panel is made (view-table.js). */}
                <div class="status-view overlay main-status" tabindex="0" style="display:none;">
                    <div class="status-body">
                        <div class="status-title"></div>
                        <div class="status-detail"></div>
                    </div>
                </div>
                <div class="status-view overlay source-lost" tabindex="0" style="display:none;">
                    <div class="status-body">
                        <div class="status-title" /> {/* view-table.js: a file or a stream */}
                        <div class="status-detail status-path source-lost-path"></div>
                        <div class="status-detail status-error source-lost-error"></div>
                        <div class="status-actions">
                            <button class="btn-lost-retry" data-tr="Retry" />
                            <button class="btn-lost-close" data-tr="Close" />
                        </div>
                    </div>
                </div>
                <div class="log-table-slot main-view" />
                {/* What is wrong with a log read whole (file-info.js damageText), till closed (showDamage): the first
                    of the strips, no progress */}
                <div class="view-progress damage-strip" nobar="" style="display:none;">
                    <span class="view-progress-text"></span>
                    <button class="btn-close-damage" data-tr="Close" />
                </div>
                {/* The progress of what fills the table while it shows rows
                    (status-view.js showProgress), under it: no row is covered */}
                <div class="view-progress main-progress" style="display:none;">
                    <span class="view-progress-text"></span>
                    <progress value="0" max="100"></progress>
                    <button class="btn-cancel" data-tr="Cancel" />
                </div>
                {/* A change of the order of the records under way (showOrderChange); the strips in the order
                    they began (status-view.js stackStrip) */}
                <div class="view-progress order-progress" style="display:none;">
                    <span class="view-progress-text"></span>
                    <progress value="0" max="100"></progress>
                    <button class="btn-cancel" data-tr="Cancel" />
                </div>
            </div>
        </section>

        {/* An explicit splitter: Sciter styles it (style.css), the default one is a hairline */}
        <splitter />

        {/* The bottom panel: pages over a strip of their tabs, below them.
            One page is shown, the one of the active tab (data-page); the
            container of the pages is hidden while the panel is collapsed */}
        <section class="bottom-panel">
            <div class="bottom-pages">
            <div class="bottom-page search-page" data-page="search">
                {/* The search bar: search-bar.js */}
                <div class="search-bar">
                    <div class="toolbar search-toolbar chip-search-toolbar">
                        {/* the field and the button of its history: one control, as a drop-down list */}
                        <div class="search-field">
                            <div class="chip-search chip-editor" tabindex="0"></div>
                            <button class="btn-chip-history icon-chevron-down" data-tr-title="Search history (↓)"></button>
                        </div>
                        <button class="btn-chip-search" data-tr="Search" />
                    </div>
                    <div class="chip-search-message" style="display:none;"></div>
                </div>

                <div class="search-body">
                    <div class="status-view overlay compact search-status" tabindex="0" style="display:none;">
                        <div class="status-body">
                            <div class="status-title"></div>
                            <div class="status-detail"></div>
                        </div>
                    </div>
                    <div class="log-table-slot search-view" />
                    {/* The progress of what fills the table while it shows rows
                        (status-view.js showProgress), under it: no row is covered */}
                    <div class="view-progress search-progress" style="display:none;">
                        <span class="view-progress-text"></span>
                        <progress value="0" max="100"></progress>
                        <button class="btn-cancel" data-tr="Cancel" />
                    </div>
                </div>
            </div>
            {/* The filters in columns, the commands on the left: filter-panel.js */}
            <div class="bottom-page filter-page" data-page="filters" style="display:none;">
                <div class="filter-board">
                    <div class="filter-commands">
                        <button class="btn-new-dlf" data-tr="New Filter..." />
                        <button class="btn-dlf" data-tr="Load Filter..." />
                        {/* The levels and the values hidden, filters of their own next to the sets (chosen on the File Info page) */}
                        <div class="quick-filters" />
                    </div>
                    <div class="filter-sets"></div>
                </div>
                <div class="filter-message" style="display:none;"></div>
            </div>
            <div class="bottom-page file-info-page" data-page="file-info" style="display:none;">
                {/* The list on the left (attachment-panel.js): the Summary pinned at its top, then the caption of the
                    files sent in the log (none while there are none) and the files, which alone scroll; on the right
                    what is selected: the Summary or a file */}
                <frameset class="attachments" cols="200dip,*">
                    <div class="attachment-list" tabindex="0">
                        <div class="attachment-summary" data-tr="Summary" />
                        <div class="attachment-caption" />
                        <ul class="attachment-files" />
                    </div>
                    <splitter />
                    <div class="attachment-side">
                    {/* Of the statistics of the records (statistics-panel.js), out of what scrolls and over it: always seen. Before it, not
                        after: they are placed from the top of the page (style.css) */}
                    <div class="statistics-buttons" />
                    <div class="attachment-view">
                        {/* The Summary (file-info.js fileSummary), shown while it is selected in the list, three lines
                            with no labels: the path (cut in its middle, whole in the tooltip); the size, the format (a button
                            with the list of the formats) and the FIBEX (a button with its list, then what decodes the log), the
                            pieces wrapped whole on a narrow page, a note of the FIBEX under them; last the time range of the log
                            (timeRangeText, no line while it isn't known). The pieces are separated by commas: each
                            ends with its own, so none starts a wrapped line, and a space of text after it, which a copy
                            keeps. They stand on one line of the markup: a line break between inline elements is one
                            more space on the line of facts */}
                        <div class="file-summary">
                        <div class="file-info">
                            <div class="file-path" />
                            <div class="file-facts details"><span class="size-part"><span class="size-value" /><span class="dropped-part">{" "}<span class="dropped" /></span></span>{" "}<span class="format-part"><span class="format-cell" /><span class="format-comma">,</span></span>{" "}<span class="fibex-part"><span class="fibex-cell" /></span></div>
                            <div class="fibex-note" />
                            <div class="file-damage empty" />
                            <div class="file-range details empty" />
                        </div>
                        {/* The records summed up and the filter by them (statistics-panel.js): out of the selectable text */}
                        <div class="log-statistics" style="display:none;" />
                        </div>
                        <div class="attachment-head">
                            {/* One line, its pieces wrapped whole on a narrow page: what the file is and its
                                date, where its messages are (Save... is in its row of the list); the rest of the
                                height for what it holds */}
                            <div class="attachment-line details">
                                <span class="attachment-facts"><span class="attachment-pixels empty" /><span class="attachment-more" /></span>
                                <span class="attachment-links">
                                    <span class="text-link btn-first-message" data-tr="Go to first message" />{", "}
                                    <span class="text-link btn-last-message" data-tr="Go to last message" />
                                </span>
                            </div>
                            {/* What it is (attachment-list.js viewerOf): its picture, its text, or a note; the class is its kind */}
                            <div class="attachment-preview">
                                <div class="preview-frame"><img class="preview-image" /></div>
                                <pre class="preview-text" />
                                <div class="preview-note" />
                            </div>
                        </div>
                    </div>
                    </div>
                </frameset>
                {/* The save of the application (one at a time), on the page of every document: how far it got and
                    Cancel while it runs (class running), then where it went or why it failed (class error) */}
                <div class="save-status none">
                    <span class="save-status-text" />
                    <button class="btn-cancel-save" data-tr="Cancel" />
                </div>
            </div>
            {/* Of the whole application, not of the document: empty for now */}
            <div class="bottom-page mcp-page" data-page="mcp" style="display:none;"></div>
            </div>
            <div class="bottom-tabs">
                {/* Collapses the panel to this strip, expands it again: its icon and title by renderCollapsed */}
                <div class="btn-bottom-panel" />
                {/* Marked while a query is run (markTab) */}
                <div class="bottom-tab active" data-page="search">
                    <span class="bottom-tab-name" data-tr="Search" data-tr-context="noun" />
                </div>
                {/* Marked while some rule works on the log (markTab) */}
                <div class="bottom-tab" data-page="filters">
                    <span class="tab-sep" />
                    <span class="bottom-tab-name" data-tr="Filters" />
                </div>
                {/* Marked while files are sent in the log (markTab) */}
                <div class="bottom-tab" data-page="file-info">
                    <span class="tab-sep" />
                    <span class="bottom-tab-name" data-tr="File Info" />
                </div>
                {/* The tabs of the document on the left, those of the application on the right */}
                <div class="bottom-tabs-gap" />
                {/* Marked while the MCP server runs (markMcpTab) */}
                <div class="bottom-tab" data-page="mcp">
                    <span class="bottom-tab-name" data-tr="MCP Server" />
                </div>
            </div>
        </section>
    </frameset>;
}

// Lays `element`, an inline-block and the last child of its parent, out for its content changed: Sciter keeps the size of
// the old one, and what comes after it stays where it was. Taken out and put back: hidden and shown it keeps its
// old height while its width is the same, that of two long paths (.ai/knowledge/sciter.md)
function layOutAgain(element) {
    const parent = element.parentElement;
    element.remove();
    parent.state.box("height"); // laid out without it
    parent.append(element);
}

export class DocumentPane {
    // @param docId - the id of the document in the backend
    // @param container - the element the panel is appended to
    // @param splitters - { rows } the splitter starts with; collapsed: the bottom
    //   panel starts collapsed, expanding to searchPanelHeight (panel-sizes.js)
    // @param host - what the panel asks of the window:
    //   closeTab(docId), refreshTabs(), moved(from, to): the panel shows the document `to` now
    //   (retarget), theme() -> "light" | "dark",
    //   tableFontSize() -> % of the normal font of the tables,
    //   shortcutText(command) -> the text of the shortcut of a menu command ("⌘J"),
    //   bottomPanelChanged(shown) - the bottom panel was collapsed or expanded,
    //   bottomPageChanged() - another page of the bottom panel was selected,
    //   focus(take) - take() gives the keys to the panel: now, or when the
    //     press on a tab that shows it ends (press-focus.js)
    constructor(docId, container, splitters, host) {
        this.docId = docId;
        this.host = host;
        this.visible = false;
        this.jumps = []; // the history of Go to Message, the newest first: kept till the log is opened anew
        this.lastFocus = null; // focused in the panel last (focusin): it gets the keys again when shown
        this.textsStale = false; // the language changed while hidden: rendered again on show
        this.damageClosed = false; // the strip of a damaged log was closed (showDamage)
        this.bottomPage = "search"; // the page of the bottom panel shown (data-page)
        this.collapsed = splitters.collapsed === true; // the bottom panel shows only its tabs
        this.expandedHeight = splitters.searchPanelHeight ?? null; // what it expands to; null: as it was made
        this.destroyed = false;

        container.append(renderPane(splitters));
        this.root = container.lastElementChild;
        this.root.style.display = "none";
        translateTree(this.root); // the skeleton in the language now
        this.renderCollapsed();
        this.stream = null; // the mark of its tab (onStreamStatusChanged), null for a file
        // The views shown by the machines of the document (onMainViewChanged,
        // onSearchViewChanged) are theirs, see view-table.js
        const $ = selector => this.root.$(selector);
        this.main = new MainViewTable(docId, { table: $(".log-table-slot.main-view"), status: $(".main-status"),
            progress: $(".main-progress"), lost: $(".source-lost"), isStream: () => this.stream !== null });
        this.search = new SearchViewTable(docId, { table: $(".log-table-slot.search-view"), status: $(".search-status"),
            progress: $(".search-progress"), isStream: () => this.stream !== null,
            dropped: kept => this.searchBar.restoreKept(kept) });
        this.follower = new SelectionFollower(table => this.followSelection(table));
        this.hearTables();

        this.filterPanel = new FilterPanel(this.root.$(".filter-page"), docId, {
            theme: () => host.theme(),
            setActive: active => this.markTab("filters", active),
        });
        this.searchBar = new SearchBar(this.root.$(".search-bar"), docId, active => this.markTab("search", active),
            $(".main-content > .tab-content"));
        this.statistics = new StatisticsPanel(this.root.$(".log-statistics"), this.root.$(".statistics-buttons"), this.root.$(".attachment-view"), docId,
            () => { this.defaultFocus().state.focus = true; });
        this.root.$(".file-info").on("sizechange", () => this.statistics.placeButtons()); // its lines are above the bars
        this.attachments = new AttachmentPanel(this.root.$(".file-info-page"), docId, {
            shown: () => this.showsFileInfo(),
            goToMessage: index => this.goToMessage(index),
            keysBack: () => { this.defaultFocus().state.focus = true; },
            setHasFiles: has => this.markTab("file-info", has),
            // What changed while a file was shown instead of it, when it isn't laid out: its FIBEX, its lines; its buttons are
            // out of the part that shows it or the file
            summarySelected: selected => {
                if (selected) this.layOutDescriptions();
                this.statistics.summarySelected(selected);
            },
        });
        this.statisticsWanted = false; // as the backend was told last (wantStatistics)
        this.bind();
    }

    // The strip of the change of the order under way (time-sort.js orderStrip: its text, its share, no bar without one;
    // whether it waits),
    // hidden for null: the focus its Cancel took goes to the panel then, not left on a hidden button
    showOrderChange(strip) {
        const element = this.root.$(".order-progress");
        const focused = !strip && isInside(document.$(":focus"), element);
        if (strip) {
            element.$(".view-progress-text").innerText = strip.text;
            if (strip.share !== null) element.$("progress").value = Math.round(strip.share * 100);
        }
        stackStrip(element, strip !== null, strip ? { waiting: strip.waiting, bar: strip.share !== null } : undefined);
        if (focused) this.defaultFocus().state.focus = true;
    }

    // The strip that the log is damaged, though all its records are shown (damageText): till the user closes it, then
    // the File Info page alone tells it. Not while the log loads: it is known at the end of the load
    showDamage() {
        const text = this.damageClosed ? null : damageText(backend.documentInfo(this.docId));
        const strip = this.root.$(".damage-strip");
        if (text) strip.$(".view-progress-text").innerText = text;
        strip.style.display = text ? "" : "none";
    }

    get tables() {
        return [this.main, this.search];
    }

    // What a table asks of the panel. A row the user selects in one table is shown in the other (followSelection): D tells the
    // row chosen (`logTableRowChosen`). Find Similar of its menu searches for the messages like one, by the text of it
    hearTables() {
        for (const { logTable } of this.tables) logTable.findLike = text => this.findLike(text);
        for (const table of this.tables) table.logTable.rowChosen = (id, delayed) => this.rowChosen(table, delayed);
    }

    // The keys stay with the table the menu was of
    findLike(text) {
        this.showBottomPage("search");
        this.searchBar.findLike(text);
    }

    // The tab shows another document, `docId` (its format changed to one of other records,
    // backend.reopenAs): the panel stays, with its page and its layout, and works with that one from
    // now on; the window moves it to the id in its panels (host.moved). Its log tables are made
    // anew: D binds each by its element to its document; the one that had the keys gives them to its
    // new table. reopened() follows
    retarget(docId) {
        const from = this.docId;
        this.docId = docId;
        this.follower.cancel();
        this.showOrderChange(null); // a change of the order of before is over with its document
        const focused = document.$(":focus");
        const keys = this.tables.find(table => isInside(focused, table.logTable.element)) ?? null;
        for (const table of this.tables) table.retarget(docId);
        if (keys) keys.logTable.element.state.focus = true; // a status view over it takes them on its update
        this.hearTables();
        this.hostSearchTable(); // a new table attaches as its page is shown or not
        this.filterPanel.docId = docId;
        this.searchBar.docId = docId;
        this.attachments.docId = docId;
        this.statistics.docId = docId;
        this.host.moved(from, docId);
    }

    // The machines of the document show other views (a snapshot of the
    // workspace, or an event of a view); rendered now if the panel is shown,
    // unless `render` is false (the caller refreshes the panel itself)
    setViews({ mainView, searchView, path, stream }, render = true) {
        if (stream !== undefined) this.stream = stream; // the mark of its tab: { indicator, byPort }, null for a file
        if (mainView !== undefined) this.main.view = mainView;
        if (searchView !== undefined) this.search.view = searchView;
        if (path !== undefined) this.main.path = path;
        if (!this.visible || !render) return;
        if (mainView !== undefined) {
            this.updateMainView();
            this.updateFileInfo(); // the records found so far, while the file loads
        }
        if (searchView !== undefined) this.updateSearchView();
        this.updateCounts();
    }

    // The language of the interface changed: the filters and the status shown
    // are rendered anew in it, now if the panel is shown, when it is shown
    // otherwise. Its skeleton is translated by translateTree of the document;
    // the tables show data; a message of the backend (an error) stays in the
    // language it came in, until the next one
    languageChanged() {
        if (!this.visible) {
            this.textsStale = true;
            return;
        }
        this.filterPanel.languageChanged();
        this.renderCollapsed(); // the title of its button
        for (const table of this.tables) table.renderTexts();
        this.showDamage();
        this.shownDescriptions = null; // its buttons in the new language too
        this.statistics.languageChanged();
        this.updateFileInfo();
        this.updateCounts();
        this.attachments.languageChanged();
    }

    // Shows the panel, up to date. `splitters` is the splitter of the panel
    // shown before (rowsState: its frameset state, see hide()), whether its
    // bottom panel is collapsed and to what height it expands (collapsed,
    // searchPanelHeight) and the page of its bottom panel (bottomPage), null to keep its own.
    show(splitters) {
        this.root.style.display = "";
        this.visible = true;
        if (splitters) {
            this.root.frameset.state = splitters.rowsState;
            this.collapsed = splitters.collapsed === true;
            this.expandedHeight = splitters.searchPanelHeight ?? this.expandedHeight;
            if (splitters.bottomPage) this.selectBottomPage(splitters.bottomPage); // refresh() fills it
        }
        if (this.textsStale) { // the language changed while hidden: refresh() renders it all
            this.textsStale = false;
            this.filterPanel.invalidate();
            this.statistics.languageChanged();
        }
        this.renderCollapsed();
        this.hostSearchTable();
        this.refresh();
        this.takeKeys();
    }

    // Gives the keys to this panel, through the host: now, or when the press
    // on a tab that asked ends. To what had them in it last (lastFocus), unless
    // it is hidden since (a page of the bottom panel, a status view gone),
    // else to defaultFocus()
    takeKeys() {
        const focus = isInside(this.lastFocus, this.root) && this.isDisplayed(this.lastFocus)
            ? this.lastFocus : this.defaultFocus();
        // Still shown and inside when given: the press may end on another tab
        this.host.focus(() => {
            if (this.visible && !this.destroyed && isInside(focus, this.root)) focus.state.focus = true;
        });
    }

    // True if no element from `element` up to the panel is hidden by its own
    // display (pages of the bottom panel, their container while the panel is
    // collapsed, status views)
    isDisplayed(element) {
        for (let el = element; el && el !== this.root; el = el.parentElement)
            if (el.style.display === "none") return false;
        return true;
    }

    // True if the page `page` of the bottom panel isn't shown: not selected, or the panel collapsed
    pageHidden(page) {
        return !this.isDisplayed(page);
    }

    // What takes the keys when nothing in the panel has them: the main table
    // if it shows its rows, otherwise the search editor if its page is shown,
    // otherwise the status view covering the main table
    defaultFocus() {
        if (this.shows(this.main)) return this.main.logTable.element;
        if (!this.pageHidden(this.bottomPageElement("search"))) return this.root.$(".chip-search");
        return this.main.shownCover() ?? this.main.logTable.element;
    }

    // True if `element` is on a page of the bottom panel that isn't shown (all
    // of them while the panel is collapsed)
    inHiddenPage(element) {
        return this.root.$$(".bottom-page").some(page => this.pageHidden(page) && isInside(element, page));
    }

    // Its splitter now: { rows } (a string, for a new panel) and its frameset
    // state { rowsState }
    splitterSizes() {
        return {
            rowsState: this.root.frameset?.state,
            rows: this.root.frameset?.state?.join(",") ?? this.root.getAttribute("rows"),
        };
    }

    // Its splitter now (splitterSizes()), whether its bottom panel is collapsed and
    // its height: as measured, or, collapsed, the one it expands to (none known:
    // panelSizesOf gives the default). Only while the panel is shown: a hidden one has no size
    sizesNow() {
        const height = this.collapsed ? this.expandedHeight ?? undefined : this.measuredHeight();
        return { ...this.splitterSizes(), collapsed: this.collapsed, searchPanelHeight: height };
    }

    // The height of the bottom panel as it is shown ("230dip"): its content box,
    // as a frameset sizes it, without the padding and the borders
    measuredHeight() {
        return `${Math.round(this.root.$(".bottom-panel").state.box("height", "inner"))}dip`;
    }

    // Hides the panel. @returns the size of its splitter for the next panel
    // shown (sizesNow()) and the page of the bottom panel
    hide() {
        // A press on a tab has moved the focus to the strip already: lastFocus
        // keeps what focusin saw then
        const focused = document.$(":focus");
        if (isInside(focused, this.root)) this.lastFocus = focused;
        const splitters = { ...this.sizesNow(), bottomPage: this.bottomPage };
        this.visible = false;
        this.tellStatisticsWanted();
        this.follower.cancel(); // not into a hidden panel
        this.root.style.display = "none";
        return splitters;
    }

    // The document is closed
    destroy() {
        this.destroyed = true;
        this.follower.cancel();
        this.attachments.destroy();
        for (const table of this.tables) table.logTable.destroy();
        this.searchBar.destroy();
        this.root.remove();
    }

    // Brings what is shown up to date with the document
    refresh() {
        this.filterPanel.ensureRendered();
        this.updateMainView();
        this.updateSearchView();
        this.updateCounts();
        this.updateFileInfo();
        this.attachments.update();
    }

    // ---- the bottom panel ----

    // The page `name` of the bottom panel (its data-page), null if none
    bottomPageElement(name) {
        return this.root.$$(".bottom-page").find(page => page.getAttribute("data-page") === name) ?? null;
    }

    // Shows the page `name` of the bottom panel, up to date, and marks its tab;
    // a collapsed panel is expanded
    showBottomPage(name) {
        if (!this.bottomPageElement(name)) return;
        this.setBottomPanelCollapsed(false);
        this.selectBottomPage(name);
        this.updateFileInfo();
        this.attachments.update();
    }

    // A click on the tab of the page `name`: the active one collapses the panel, as its button does
    clickBottomTab(name) {
        if (tabClickCollapses(this, name)) this.setBottomPanelCollapsed(true);
        else this.showBottomPage(name);
    }

    // Collapses the bottom panel to the strip of its tabs (true) or expands it
    // to the height it had (false). The focus leaves the pages it hides
    setBottomPanelCollapsed(collapsed) {
        if (!this.visible || this.destroyed) return;
        const step = collapseStep(this, collapsed, collapsed ? this.measuredHeight() : null);
        if (!step) return;
        this.collapsed = step.collapsed;
        this.expandedHeight = step.expandedHeight;
        // The pages are shown before the panel gets its height back and hidden after it lost it (rowsFirst): a
        // tall panel without its pages puts the strip of the tabs at its top
        if (step.rowsFirst) this.setRows(step.rows);
        this.renderCollapsed();
        if (!step.rowsFirst) this.setRows(step.rows);
        this.hostSearchTable();
        this.tellStatisticsWanted();
        if (!collapsed) { // not rendered while their page was hidden
            this.updateFileInfo();
            this.attachments.update();
        }
        if (collapsed && this.inHiddenPage(document.$(":focus"))) this.defaultFocus().state.focus = true;
        this.host.bottomPanelChanged(!collapsed);
    }

    // Gives the frameset its rows. The attribute too: a frameset made just now takes them from it once laid out, over
    // the state set before that (a pane made collapsed, its panel expanded at once for the MCP Server page)
    setRows(rows) {
        this.root.setAttribute("rows", rows.join(","));
        this.root.frameset.state = rows;
    }

    // The search table out of the column host while its page isn't shown (another page selected, the panel
    // collapsed), back when it is: not seen, it would narrow the columns of the main table (a pane opened on
    // the Filters page, or collapsed, showed its main table empty, its rows blown up)
    hostSearchTable() {
        if (this.pageHidden(this.bottomPageElement("search"))) this.search.logTable.detach();
        else this.search.logTable.attach();
    }

    // The button and the menu command (View, Cmd+J / Ctrl+J)
    toggleBottomPanel() {
        this.setBottomPanelCollapsed(!this.collapsed);
    }

    // Shows whether the bottom panel is collapsed: the container of its pages
    // hidden, the class of the panel (the CSS keeps the height of the strip and
    // hides the splitter), no tab active while collapsed, the icon and the title
    // of its button
    renderCollapsed() {
        this.root.classList.toggle("collapsed", this.collapsed); // the CSS: the height of the strip, the splitter
        // The pages by the display of their container, as a page is hidden by its own (selectBottomPage): a class
        // on the pane that hid them by the CSS left the panel laid out without them now and then once expanded
        this.root.$(".bottom-pages").style.display = this.collapsed ? "none" : "";
        const active = activeTabOf(this);
        for (const tab of this.root.$$(".bottom-tab"))
            tab.classList.toggle("active", tab.getAttribute("data-page") === active);
        const button = this.root.$(".btn-bottom-panel");
        button.classList.toggle("icon-bottom-panel-shown", !this.collapsed);
        button.classList.toggle("icon-bottom-panel-hidden", this.collapsed);
        const shortcut = this.host.shortcutText("view.bottomPanel"); // null: the menu didn't come
        let title;
        if (shortcut) title = this.collapsed ? tr("Show Bottom Panel ({shortcut})", { shortcut })
            : tr("Hide Bottom Panel ({shortcut})", { shortcut });
        else title = this.collapsed ? tr("Show Bottom Panel") : tr("Hide Bottom Panel");
        button.setAttribute("title", title);
    }

    // Find (Cmd+F / Ctrl+F): the search page is shown, the caret at the end of the query.
    // Nothing if the focus is in the query already: the caret stays where it is
    focusSearch() {
        if (!this.visible || this.destroyed) return;
        // A collapsed panel is expanded whatever has the keys
        if (!this.collapsed && isInside(document.$(":focus"), this.root.$(".chip-search"))) return;
        this.showBottomPage("search");
        this.searchBar.editor.focusAtEnd();
    }

    // Lights the mark of the tab of the page `page`: a query is run (Search),
    // some rule works on the log (Filters), files are sent in it (File Info)
    markTab(page, active) {
        this.root.$(`.bottom-tab[data-page=${page}]`).classList.toggle("marked", active);
    }

    // Lights the mark of the tab of the MCP Server page while the server runs
    markMcpTab(running) {
        this.root.$(".bottom-tab[data-page=mcp]").classList.toggle("marked", running);
    }

    // True while the MCP Server page is the one open in the bottom panel, by the state of the panel. Not
    // McpPage.shown(), which asks whether the element of the page is laid out now, on the start screen too
    showsMcp() {
        return this.visible && !this.collapsed && this.bottomPage === "mcp";
    }

    // The place of the MCP Server page: its content is the window's (mcp-page.js),
    // put here while this panel is shown
    mcpSlot() {
        return this.root.$(".mcp-page");
    }

    // Shows the page `name` of the bottom panel as it is and marks its tab.
    // The focus leaves a page hidden. @returns false if there is no such page
    selectBottomPage(name) {
        const page = this.bottomPageElement(name);
        if (!page) return false;
        for (const element of this.root.$$(".bottom-page, .bottom-tab")) {
            const shown = element.getAttribute("data-page") === name;
            if (!element.classList.contains("bottom-tab")) element.style.display = shown ? "" : "none";
        }
        this.bottomPage = name;
        const active = activeTabOf(this);
        for (const tab of this.root.$$(".bottom-tab")) tab.classList.toggle("active", tab.getAttribute("data-page") === active);
        this.hostSearchTable();
        this.tellStatisticsWanted();
        if (this.visible && this.inHiddenPage(document.$(":focus"))) this.defaultFocus().state.focus = true;
        this.host.bottomPageChanged();
        return true;
    }

    // Fills the Summary of the File Info page with what the backend knows of the document now,
    // if the page is shown (not on a collapsed panel: nothing is laid out there): also while a file is
    // selected in its list and hides the Summary, so it is up to date when selected again
    // (AttachmentPanel shows it). Only the texts that changed are set:
    // nothing is rebuilt by the progress of a load, a value being selected stays selected.
    updateFileInfo() {
        this.tellStatisticsWanted();
        if (!this.showsFileInfo()) return;
        const facts = fileSummary(backend.documentInfo(this.docId), this.main.view?.status);
        const box = this.root.$(".file-info");
        const path = box.$(".file-path");
        if (path.innerText !== (facts?.path ?? "")) path.innerText = facts?.path ?? "";
        // Of the time summary the load builds: onFileInfoChanged tells it grew
        const range = timeRangeText(backend.timeRange(this.docId)) ?? "";
        const rangeLine = box.$(".file-range");
        if (rangeLine.innerText !== range) rangeLine.innerText = range;
        toggleEmpty(rangeLine, !range);
        const damage = box.$(".file-damage");
        if (damage.innerText !== (facts?.damage ?? "")) damage.innerText = facts?.damage ?? "";
        toggleEmpty(damage, !facts?.damage);
        this.renderSize(box.$(".size-part"), facts);
        toggleEmpty(box.$(".format-part"), !facts?.format);
        toggleEmpty(box.$(".format-comma"), !facts?.fibex);
        if (facts?.format) this.renderFormat(box.$(".format-cell"), facts.format);
        toggleEmpty(box.$(".fibex-part"), !facts?.fibex);
        if (facts?.fibex) this.renderDescriptions(box.$(".fibex-cell"), box.$(".fibex-note"), facts.fibex);
        else this.renderDescriptions(null, box.$(".fibex-note"), null);
        this.statistics.update();
    }

    // The File Info page is seen now
    showsFileInfo() {
        return this.visible && !this.destroyed && !this.pageHidden(this.bottomPageElement("file-info"));
    }

    // Tells the backend whether the records are to be counted for the statistics: while the File Info page is shown only, as
    // the count reads the whole log. Whatever shows or hides that page calls it, before the page is filled (StatisticsPanel.update)
    tellStatisticsWanted() {
        const wanted = this.showsFileInfo();
        if (wanted === this.statisticsWanted) return;
        this.statisticsWanted = wanted;
        backend.wantStatistics(this.docId, wanted);
    }

    // The filters of the document changed, on the Filters page, by the statistics of File Info or by a cancel: each
    // place that shows them reads them again
    filtersChanged() {
        if (!this.visible) return this.filterPanel.invalidate(); // read when shown (refresh)
        this.filterPanel.refresh();
        this.updateFileInfo();
    }

    // The size and the records kept (fileSummary), then what the ring of a stream let go,
    // an element of its own (hidden while nothing went, with the space before it). Each set only when it
    // changed: the text of the whole part would wipe the other and the selection at every round of a stream.
    // The space is text, not a margin: a copy keeps it, and a part with nothing gone copies none
    renderSize(part, facts) {
        const value = part.$(".size-value"), droppedPart = part.$(".dropped-part"), dropped = part.$(".dropped");
        if (value.innerText !== (facts?.size ?? "")) value.innerText = facts?.size ?? "";
        if (dropped.innerText !== (facts?.dropped ?? "")) dropped.innerText = facts?.dropped ?? "";
        toggleEmpty(droppedPart, !facts?.dropped);
    }

    // The format the log is open in (fileSummary `format`) as a button with the list of the formats to
    // open it anew in (the one it is open in current); what a pick does ("Reopen as") is the tooltip of
    // the button. A `<button type="menu">` (`popup-menu`), as the "⋮" of a recent file: Sciter opens its list on
    // a press and shuts it on the next one. Changed only when it changed, and in place: the button that
    // owns the list stays (a list open under it is shut first), as an owner taken away under its open
    // list leaves the popup and the next click is lost
    renderFormat(cell, format) {
        const key = JSON.stringify([format, tr("Reopen as")]);
        if (this.shownFormat === key) return;
        this.shownFormat = key;
        let list = cell.$(".btn-open-as menu");
        if (!list) {
            cell.innerHTML = "";
            cell.append(<button type="menu" class="btn-open-as info-menu-button"><span class="open-as-label"></span><menu class="popup"></menu></button>);
            list = cell.$(".btn-open-as menu");
        }
        const button = cell.$(".btn-open-as");
        button.attributes["title"] = tr("Reopen as");
        cell.$(".open-as-label").innerText = menuButtonText(format.name);
        if (list.state.popup) list.state.popup = false;
        list.innerHTML = "";
        for (const item of openAsListItems(backend.formats(), format.current, format.detected, format.unfit)) list.append(item);
    }

    // Opens the file of the log anew in this tab in the format `formatId` ("": detected again);
    // refused: why, next to `near`
    reopenAs(formatId, near = this.root) {
        const result = backend.reopenAs(this.docId, formatId);
        if (result.error) return showNotice(near, result.error);
        if (result.docId !== this.docId) this.retarget(result.docId);
        this.reopened();
    }

    // The FIBEX of the Summary (fileSummary `fibex`, null for a log that takes none) in `cell`, on the line
    // of the size: the button "FIBEX" with its list (Load file..., Load folder..., Unload), then what
    // decodes the log (or "None", in italics) and whether it is a file or a folder; a note (a read going
    // on, why one failed) in `noteBox`, under that line. Rendered anew only when it changed: not by the
    // progress of a load, a path being selected stays selected. The button stays in place, as that of the
    // format (renderFormat): only its list is made anew, and only when Unload turns on or off
    renderDescriptions(cell, noteBox, row) {
        const key = JSON.stringify(row);
        if (this.shownDescriptions === key) return;
        this.shownDescriptions = key;
        noteBox.innerHTML = "";
        if (!row) return;
        const d = row.descriptions;
        let list = cell.$(".btn-fibex menu");
        if (!list) {
            cell.innerHTML = "";
            // The button and the text on one line of the markup: a line break between them is a space
            cell.append(<span class="descriptions-line"><button type="menu" class="btn-fibex info-menu-button"><span class="fibex-button-label"></span><menu class="popup"></menu></button><span class="descriptions-value"></span></span>);
            list = cell.$(".btn-fibex menu");
            cell.$(".fibex-button-label").innerText = menuButtonText("FIBEX");
        }
        // What decodes the log: the FIBEX (or "None") and its kind
        const value = cell.$(".descriptions-value");
        value.innerHTML = "";
        value.append(<span class={(d.muted ? "descriptions-path muted" : "descriptions-path") + (d.none ? " none" : "")}>{row.value}</span>);
        if (d.kind) value.append(<span class="descriptions-kind">{d.kind}</span>);
        this.layOutDescriptions();
        // The list, made anew when Unload turns on or off or the language changes (the texts are in the
        // key): the one open is shut first
        const listKey = JSON.stringify([d.canUnload, tr("Load file..."), tr("Load folder..."), tr("Unload")]);
        if (list.getAttribute("keys") !== listKey) {
            list.attributes["keys"] = listKey;
            if (list.state.popup) list.state.popup = false;
            list.innerHTML = "";
            list.append(<li command="fibex-load-file">{tr("Load file...")}</li>);
            list.append(<li command="fibex-load-folder">{tr("Load folder...")}</li>);
            list.append(<hr />);
            list.append(d.canUnload ? <li command="fibex-unload">{tr("Unload")}</li>
                : <li command="fibex-unload" disabled>{tr("Unload")}</li>);
        }
        for (const note of d.notes)
            noteBox.append(<div class={"descriptions-note " + note.look}><span>{note.text}</span></div>);
    }

    // Lays the line of the FIBEX out for the text it has now; nothing before it is rendered
    layOutDescriptions() {
        const line = this.root.$(".file-info .descriptions-line");
        if (line) layOutAgain(line);
    }

    // Asks the backend to read the FIBEX at `path` for the log: onFileInfoChanged
    // tells how the read goes. Refused (a log that takes none): a notice by `button`
    loadDescriptions(button, path) {
        const error = backend.loadDescriptions(this.docId, path);
        if (error) showNotice(button, error);
    }

    // True if the rows of `table` (a ViewTable) are on screen: the panel is
    // shown and no status view covers it
    shows(table) {
        return this.visible && table.shown.dataVersion !== null;
    }

    // ---- the tables ----

    // Shows the main view as its machine shows it, see ViewTable.update()
    updateMainView() {
        this.main.update();
        this.showDamage();
    }

    // Shows the search view likewise. The rows of the main view show what the search found: D draws them again when the search view
    // is shown anew (ui/log_table/document_model.d, DocumentRows), the script tells it nothing
    updateSearchView() {
        this.search.update();
    }

    // The numbers of the records at the right of the headers of the tables. Both: the rows of the main table are what the search's
    // found are counted of
    updateCounts() {
        const counts = backend.viewCounts(this.docId);
        this.main.logTable.setHeaderNote(mainNote(counts));
        this.search.logTable.setHeaderNote(searchNote(counts));
    }

    // The message index of the current row of the main table, null if none:
    // where Go to Message starts
    currentMessageIndex() {
        return this.main.followedMessage();
    }

    // Go to Message, see MainViewTable.goToMessage(); `last`: the rows of the messages up to it selected too (a range of a finding),
    // the jump remembered by its first. A message that went with the head of a stream's log while its window was open is
    // gone to as the first one left, and remembered so
    goToMessage(index, last = index) {
        if (!this.main.goToMessage(index, last)) return;
        const first = backend.documentInfo(this.docId)?.firstRecord ?? 0;
        this.jumps = rememberJump(this.jumps, jumpRemembered(index, this.main.followedMessage(), first));
        this.follower.changed(this.main, false); // the search table follows it as a click
    }

    // A row the user selected in `table` (a ViewTable): the other table follows it at once (a click) or when it rests (a drag, the keys).
    // Posted by D: it may come after hide() cancelled the follower, not into a hidden panel
    rowChosen(table, delayed) {
        if (this.visible && !this.destroyed) this.follower.changed(table, delayed);
    }

    // Shows the row selected in `from` in the other table, if that one has its message, also while a load, a filter or a search fills either
    // of them. The keyboard stays in `from`.
    followSelection(from) {
        const to = from === this.main ? this.search : this.main;
        // its rows are being replaced; a load, a filter or a search filling them is followed
        if (!from.showsRowsOfView()) return;
        const index = from.followedMessage();
        if (index !== null) to.showMessage(index);
    }

    // ---- events of the elements of the panel ----

    bind() {
        const root = this.root;
        const on = (event, selector, handler) => root.on(event, selector, handler);

        on("click", ".order-progress > .btn-cancel", () => backend.cancelOrderChange(this.docId));

        on("click", ".btn-close-damage", () => {
            this.damageClosed = true;
            this.showDamage();
            this.defaultFocus().state.focus = true; // not left on a hidden button
        });

        on("click", ".bottom-tab", (evt, tab) => this.clickBottomTab(tab.getAttribute("data-page")));
        on("click", ".btn-bottom-panel", () => this.toggleBottomPanel());

        // What has the keys in the panel, read when they come: by the time
        // hide() runs a press on a tab has moved them to the strip. A focus set
        // by the script bubbles here as "focus", not "focusin" (Sciter)
        const keysCame = evt => { if (isInside(evt.target, root)) this.lastFocus = evt.target; };
        root.on("focus", keysCame);
        root.on("focusin", keysCame);

        on("click", ".btn-lost-close", () => this.host.closeTab(this.docId));

        // The pick: the list is shut first and the log opened anew on the next turn, not under the
        // click that is still being handled inside the list
        on("click", ".file-info li[command=open-as-format]", (evt, item) => {
            if (item.hasAttribute("disabled")) return;
            const format = item.getAttribute("format") ?? "";
            const list = item.closest("menu");
            if (list?.state.popup) list.state.popup = false;
            setTimeout(() => this.reopenAs(format, this.root.$(".btn-open-as")), 0);
        });

        // The FIBEX of the log (File Info): a file, or a folder of them, or none. The system dialogs choose
        // either files or folders, not both: an item each. As a pick of the format, the list is shut first
        // and the dialog opens on the next turn, not under the click still handled inside the list
        const fibexItem = run => (evt, item) => {
            if (item.hasAttribute("disabled")) return;
            const list = item.closest("menu");
            if (list?.state.popup) list.state.popup = false;
            setTimeout(() => run(this.root.$(".btn-fibex")), 0);
        };
        on("click", ".file-info li[command=fibex-load-file]", fibexItem(button => {
            const path = platform.chooseFileToOpen(fileFilter([[tr("FIBEX Files"), "*.xml"], allFiles()]));
            if (path) this.loadDescriptions(button, path);
        }));
        on("click", ".file-info li[command=fibex-load-folder]", fibexItem(button => {
            const path = platform.chooseFolder();
            if (path) this.loadDescriptions(button, path);
        }));
        on("click", ".file-info li[command=fibex-unload]", fibexItem(button => {
            const error = backend.unloadDescriptions(this.docId);
            if (error) showNotice(button, error);
        }));

        on("click", ".btn-lost-retry", () => {
            // Reopens the file in the same tab; fails while the disk is still missing
            const error = backend.retryDocument(this.docId);
            if (error) {
                console.log(`Retry failed: ${error}`);
                this.main.lostError(tr("Still unavailable: {error}", { error }));
                return;
            }
            this.reopened();
        });
    }

    // The file was opened anew in this tab (Retry, a file truncated or written anew, a log of
    // another format told by its first bytes or by more lines, Reopen as): a new document, with the same id or
    // another one the panel moved to (retarget). Its first rows
    // start at the top, its filters are restored (no message of a command before), it has no
    // search yet unless `sameLog` (the same bytes read another way): the query runs again. The history
    // of Go to Message goes: its numbers are of the records before
    reopened(sameLog = false) {
        this.damageClosed = false;
        this.jumps = [];
        this.statisticsWanted = false; // the new document was told nothing
        this.tellStatisticsWanted();
        for (const table of this.tables) table.reset();
        if (sameLog) this.searchBar.rerun();
        else this.searchBar.reset();
        this.filterPanel.reopened();
        this.statistics.reopened();
        this.attachments.reopened();
        this.host.refreshTabs(); // the reopened document starts loading
    }
}

// Hides `element` by the class `empty` (style.css) when `empty`, shows it otherwise; the class is
// set only when it changes: style.display of Sciter may read the computed value, never the one set
function toggleEmpty(element, empty) {
    if (element.classList.contains("empty") !== empty) element.classList.toggle("empty", empty);
}
