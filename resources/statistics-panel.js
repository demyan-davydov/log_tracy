//! The records of the log summed up on the File Info page: a block for the levels and one for each column the format has for it (the ECU,
// the app, the type of DLT). A block is a bar of segments and its legend, whose checkboxes choose what the tables show.
// Apply and Cancel are of all the blocks: the log is filtered once. They stay beside the first bar while the page is scrolled.
// While the log is loaded for the first time, an empty bar and a wait stand in place of the blocks.
// This is the DOM side only: the backend counts and filters (backend.statistics, setQuickFilters), log-statistics.js tells what a legend
// shows, legend-choice.js keeps the choice not applied yet.

import * as backend from "backend.js";
import { Chart } from "chart.js";
import "color-checkbox.js";
import { topUnscrolled } from "geometry.js";
import { LegendChoice } from "legend-choice.js";
import { cutName, levelItems, stateText, statisticsView, ValueItems } from "log-statistics.js";
import { showNotice } from "notice.js";
import { pressedKey } from "pressed-key.js";
import { withChosen } from "quick-filters.js";
import { percent } from "status-view.js";
import { tr, trc } from "i18n/i18n.js";

// One bar and its legend. What it shows is given
class StatisticsBlock {
    // @param root - the element of the block, empty
    // @param name - over the bar, as the column of the table has it
    constructor(root, name) {
        this.root = root;
        this.choice = new LegendChoice; // by the keys of its items
        this.items = []; // of the legend
        this.boxes = []; // the checkbox of each of them
        root.append(<div class="statistics-title"><div class="statistics-name">{name}</div></div>);
        root.append(<div class="statistics-figure" />);
        root.append(<div class="statistics-legend" />);
        this.chart = new Chart(root.$(".statistics-figure"), { kind: "stacked" });
    }

    get keys() { return this.items.map(item => item.key); }

    // The items [{ key, name, count, amount, note, color }] (legendItem of log-statistics.js), in the order of the segments:
    // the legend is made anew when there are other ones; else only the texts that changed
    render(items) {
        this.chart.parts = items.map(({ count, color }) => ({ value: count ?? 0, color }));
        const legendOf = list => JSON.stringify(list.map(({ key, name, color }) => [key, name, color]));
        const anew = legendOf(items) !== legendOf(this.items);
        const focused = this.items[this.boxes.findIndex(box => box.state.focus)]?.key;
        this.items = items;
        if (anew) {
            const legend = this.root.$(".statistics-legend");
            legend.innerHTML = "";
            items.forEach(({ name, color }, i) => {
                const shown = cutName(name);
                legend.append(<div class="statistics-item" item={i}>
                    <div class="statistics-item-name"><color-checkbox share={color} /><span class="statistics-item-text">{shown}</span></div>
                    <div class="statistics-amount" />
                </div>);
                if (shown !== name) legend.lastElementChild.$(".statistics-item-text").setAttribute("title", name);
            });
            this.boxes = [...legend.$$("color-checkbox")];
            if (focused !== undefined) (this.boxes[this.keys.indexOf(focused)] ?? this.boxes[0]).state.focus = true;
        }
        this.root.$$(".statistics-item").forEach((element, i) => {
            element.classList.toggle("zero", items[i].count === 0);
            const amount = element.$(".statistics-amount");
            if (amount.innerText !== items[i].amount) amount.innerText = items[i].amount;
            const note = items[i].note ?? "";
            if ((amount.getAttribute("title") ?? "") === note) return; // written only when it changes, as the text: a tooltip open stays
            if (note) amount.setAttribute("title", note);
            else amount.removeAttribute("title");
        });
    }

    // The checkboxes as chosen
    showChoice() {
        this.boxes.forEach((box, i) => {
            const shown = this.choice.shows(this.items[i].key);
            if (!!box.value === shown) return;
            box.value = shown;
            box.requestPaint();
        });
    }

    // The item of the legend at the place `i` is to be shown or hidden
    choose(i, shown) {
        this.changedLast = this.items[i].key;
        this.choice.setShown(this.changedLast, shown, this.keys);
    }

    // The checkbox changed last, the first one if there is none or its item went
    get lastBox() { return this.boxes[this.keys.indexOf(this.changedLast)] ?? this.boxes[0]; }
}

export class StatisticsPanel {
    // @param root - the element of the blocks (.log-statistics), empty; shown and hidden by its own style
    // @param buttons - the element of Apply and Cancel, empty, over `page` and out of it. Shown and hidden here only (showButtons)
    // @param page - the element that scrolls `root` with what is above it
    // @param docId - the id of the document in the backend
    // @param keysBack() - the keys go back to the panel of the document: what had them in the blocks is hidden
    constructor(root, buttons, page, docId, keysBack) {
        this.root = root;
        this.buttons = buttons;
        this.page = page;
        this.counted = false; // the blocks have their numbers: there is something to choose
        this.selected = true; // the page shows the Summary, not a file (summarySelected)
        this.docId = docId;
        this.keysBack = keysBack;
        root.append(<div class="statistics-blocks" />);
        root.append(<div class="statistics-loading"><div class="statistics-wait" /><progress max="100" /></div>);
        // Icons (style.css); a space in them: as high as every button
        buttons.append(<div class="statistics-pair">
            <button class="btn-statistics-apply">{"\u00a0"}</button>
            <button class="btn-statistics-cancel">{"\u00a0"}</button>
        </div>);
        this.makeBlocks([]);
        this.languageChanged();
        this.bind();
    }

    // The block of the levels, then one for each of `columns` of backend.statistics. The line of how much is counted (.statistics-state,
    // empty: renderCounts writes it) is made anew with them, in the first one
    makeBlocks(columns) {
        const parent = this.root.$(".statistics-blocks");
        parent.innerHTML = "";
        const add = name => {
            parent.append(<div class="statistics-block" block={parent.children.length} />);
            return new StatisticsBlock(parent.lastElementChild, name);
        };
        this.columnsMade = JSON.stringify(columns.map(({ id }) => id));
        this.levelBlock = add("Level");
        this.valueBlocks = columns.map(({ id, title }) =>
            ({ id, items: new ValueItems, block: add(title) }));
        this.blocks = [this.levelBlock, ...this.valueBlocks.map(({ block }) => block)];
        // How much is counted: on the line of the first name, seen with nothing scrolled; under the only block, whose name isn't shown
        const levels = this.levelBlock.root;
        (columns.length ? levels.$(".statistics-title") : levels).append(<div class="statistics-state hint" />);
        this.blockChanged = this.levelBlock; // the one with the checkbox changed last
        this.root.classList.toggle("several", columns.length > 0);
    }

    // Shows what the backend knows of the records now (statisticsView); hidden for a log that has no levels. The count is to be wanted before
    // (backend.wantStatistics, DocumentPane.tellStatisticsWanted): the backend tells nothing while it isn't, as of a log without them
    update() {
        const statistics = backend.statistics(this.docId);
        const view = statisticsView(statistics);
        this.page.classList.toggle("summed", view !== "nothing"); // the lines above leave the buttons their room
        switch (view) {
            case "nothing": return this.hide();
            case "loading": return this.showLoading(statistics.loadProgress);
            default: return this.renderCounts(statistics);
        }
    }

    hide() {
        this.hidingKeys(this.root, () => { this.root.style.display = "none"; });
        this.counted = false;
        this.showButtons();
    }

    // One empty bar and the wait for the log to be loaded, `progress` of it 0..1
    showLoading(progress) {
        this.root.style.display = "block";
        this.hidingKeys(this.root.$(".statistics-blocks"), () => this.root.classList.add("loading"));
        this.counted = false;
        this.showButtons();
        this.levelBlock.chart.parts = [];
        this.root.$(".statistics-loading > progress").value = percent(progress);
    }

    // The records of a log loaded, `statistics` of backend.statistics
    renderCounts(statistics) {
        this.root.style.display = "block";
        this.root.classList.remove("loading");
        this.counted = true;
        this.showButtons();
        const { columns, quick } = statistics;
        this.quick = quick;
        if (this.columnsMade !== JSON.stringify(columns.map(({ id }) => id)))
            this.hidingKeys(this.root.$(".statistics-blocks"), () => this.makeBlocks(columns));
        this.keepingScroll(() => { // a legend made anew gives the focus back to its checkbox
            this.levelBlock.choice.take({ hidden: quick.hiddenLevels });
            this.levelBlock.render(levelItems(statistics, this.levelBlock.choice, this.levelBlock.items));
            this.valueBlocks.forEach(({ id, items, block }, i) => {
                block.choice.take(quick.values?.[id] ?? {}); // before the items: they are by the choice
                block.render(items.update(columns[i], statistics.state === "counting", block.choice));
            });
        });
        const state = this.root.$(".statistics-state");
        const text = stateText(statistics);
        if (state.innerText !== text) state.innerText = text;
        this.showChoice();
        this.placeButtons();
    }

    // The page shows the Summary now, or a file in place of it (`selected` false)
    summarySelected(selected) {
        this.selected = selected;
        this.showButtons();
        this.placeButtons(); // nothing was laid out while it was hidden
    }

    // The buttons are seen with the numbers of the Summary
    showButtons() {
        const shown = this.counted && this.selected;
        if (this.buttons.classList.contains("shown") === shown) return; // the keys may be in them
        this.hidingKeys(this.buttons, () => this.buttons.classList.toggle("shown", shown));
    }

    // The buttons stand right of the first bar as the page is with nothing scrolled, and stay there when it is: a checkbox of any
    // bar is seen with them. Across the page the styles place them (.statistics-buttons), so they follow the end of the bar while the
    // window is being resized, when no sizechange comes (Sciter). Called when what is above the bar, or the size of the page, changes
    placeButtons() {
        if (!this.buttons.classList.contains("shown")) return;
        const { top, width, height } = this.page.getBoundingClientRect();
        const bar = this.levelBlock.root.$(".statistics-figure").getBoundingClientRect();
        const pair = this.buttons.$(".statistics-pair");
        const at = topUnscrolled({
            top: bar.top - top, scrolled: this.page.scrollTop, shown: height, height: pair.getBoundingClientRect().height, gap: 8,
        });
        pair.style.top = `${at}px`;
        // The scroll bar of the page, where it takes a room, narrows the bars and not what is over them
        this.buttons.style.borderRightWidth = `${Math.max(0, Math.round(width - this.page.clientWidth))}px`;
    }

    // Changes `part` by `change`, which may hide it or what is in it; the keys don't stay there then: Sciter leaves the focus on an
    // element hidden
    hidingKeys(part, change) {
        const focused = document.$(":focus");
        const hadKeys = focused && part.contains(focused);
        change();
        if (hadKeys) this.keysBack();
    }

    // The page stays where it is scrolled to through `change`, which may give the focus to a checkbox: Sciter scrolls to what gets it
    keepingScroll(change) {
        const scrolled = this.page.scrollTop;
        change();
        if (this.page.scrollTop !== scrolled) this.page.scrollTo(0, scrolled);
    }

    // The language of the interface changed: the names of the buttons, in their tooltips, and the words of the wait; update()
    // renders the rest
    languageChanged() {
        this.root.$(".statistics-wait").innerText = tr("Records by level will appear once the log is loaded");
        this.buttons.$(".btn-statistics-cancel").setAttribute("title", trc("verb", "Cancel"));
        this.buttons.$(".btn-statistics-apply").setAttribute("title", tr("Apply"));
    }

    // A choice of some block waits to be applied
    get changed() { return this.blocks.some(({ choice }) => choice.changed); }

    // The checkboxes as chosen; the buttons work while a choice waits to be applied
    showChoice() {
        for (const block of this.blocks) block.showChoice();
        const changed = this.changed;
        const buttons = this.buttons.$$("button");
        const focused = buttons.some(button => button.state.focus);
        this.buttons.$(".btn-statistics-apply").classList.toggle("primary", changed);
        for (const button of buttons) button.state.disabled = !changed;
        // A disabled button would keep the keys: they go to the checkbox changed last
        if (focused && !changed) this.keepingScroll(() => { this.blockChanged.lastBox.state.focus = true; });
    }

    // The filters of all the blocks at once: the log is filtered one time. Those of no block stay (withChosen)
    apply() {
        if (!this.changed) return;
        const values = Object.fromEntries(this.valueBlocks.map(({ id, block }) => [id, block.choice.filter]));
        const error = backend.setQuickFilters(this.docId, withChosen(this.quick, this.levelBlock.choice.filter, values));
        if (error) showNotice(this.buttons.$(".statistics-pair"), error, { at: "under" });
        this.update(); // what is hidden is that now
    }

    // The log was opened anew in the tab: a choice not applied and the places of the values were of the one before
    reopened() {
        this.dropChoices();
        for (const { items } of this.valueBlocks) items.reset();
    }

    dropChoices() {
        for (const { choice } of this.blocks) choice.drop();
    }

    cancel() {
        this.dropChoices();
        this.update(); // an item kept for the choice may go
    }

    bind() {
        this.buttons.on("click", ".btn-statistics-apply", () => this.apply());
        this.buttons.on("click", ".btn-statistics-cancel", () => this.cancel());
        this.page.on("sizechange", () => this.placeButtons());
        const choose = (box, shown) => {
            const at = (selector, name) => Number(box.closest(selector).getAttribute(name));
            this.blockChanged = this.blocks[at(".statistics-block", "block")];
            this.blockChanged.choose(at(".statistics-item", "item"), shown);
            this.showChoice();
        };
        this.root.on("change", "color-checkbox", (evt, box) => choose(box, !!box.value));
        // A press on the words of an item is one on its checkbox
        this.root.on("click", ".statistics-item", (evt, item) => {
            if (evt.target.closest("color-checkbox")) return;
            const box = item.$("color-checkbox");
            choose(box, !box.value);
            box.state.focus = true;
        });
        const pressed = evt => {
            if (!this.changed) return false;
            const key = pressedKey(evt);
            if (key === "Escape") this.cancel();
            // Enter applies from a checkbox; a button does its own
            else if (key === "Enter" && evt.target.closest("color-checkbox")) this.apply();
            else return false;
            return true;
        };
        this.root.on("keydown", pressed);
        this.buttons.on("keydown", pressed);
    }
}
