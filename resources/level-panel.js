//! The block of the levels in the Summary of the File Info page: the records of the log by level (a bar of segments with its
// legend) and the filter by them, the checkboxes of the legend, which take effect by Apply; while the log is being loaded for
// the first time, an empty bar and a wait in their place. The backend counts the records and keeps the levels hidden; what is shown of them is
// level-summary.js, this is the DOM side.

import * as backend from "backend.js";
import { Chart } from "chart.js";
import "color-checkbox.js";
import { blockView, LevelChoice, legendItems, stateText } from "level-summary.js";
import { showNotice } from "notice.js";
import { pressedKey } from "pressed-key.js";
import { percent } from "status-view.js";
import { tr, trc } from "i18n/i18n.js";

export class LevelPanel {
    // @param root - the element of the block (.file-levels), empty; shown and hidden by its own style
    // @param docId - the id of the document in the backend
    // @param keysBack() - the keys go back to the panel of the document: what had them in the block is hidden
    constructor(root, docId, keysBack) {
        this.root = root;
        this.docId = docId;
        this.keysBack = keysBack;
        this.choice = new LevelChoice;
        this.boxes = new Map; // the checkboxes of the legend by level
        root.append(<div class="level-figure" />);
        root.append(<div class="level-loading"><div class="level-wait" /><progress max="100" /></div>);
        // The buttons are icons (style.css); a space in them: as high as every button
        root.append(<div class="level-filter">
            <div class="level-legend" />
            <button class="btn-levels-cancel">{"\u00a0"}</button>
            <button class="btn-levels-apply">{"\u00a0"}</button>
        </div>);
        root.append(<div class="level-state hint" />);
        this.chart = new Chart(root.$(".level-figure"), { kind: "stacked" });
        this.languageChanged();
        this.bind();
    }

    // Shows what the backend knows of the levels now (blockView); hidden for a log that has none. The count is to be wanted before
    // (backend.wantLevels, DocumentPane.tellLevelsWanted): the backend tells no levels while it isn't, as of a log without them
    update() {
        const levels = backend.levels(this.docId);
        switch (blockView(levels)) {
            case "none": return this.hide();
            case "loading": return this.showLoading(levels.loadProgress);
            default: return this.renderCounts(levels);
        }
    }

    hide() {
        this.hidingKeys(this.root, () => this.root.style.display = "none");
    }

    // The empty bar and the wait for the log to be loaded, `progress` of it 0..1
    showLoading(progress) {
        this.root.style.display = "block";
        this.hidingKeys(this.root.$(".level-filter"), () => this.root.classList.add("loading"));
        this.chart.parts = [];
        this.root.$(".level-loading > progress").value = percent(progress);
    }

    // The levels of a log loaded, `levels` of backend.levels
    renderCounts(levels) {
        this.root.style.display = "block";
        this.root.classList.remove("loading");
        const items = legendItems(levels);
        this.chart.parts = items.map(item => ({ value: item.count, color: `level-share-${item.level}` }));
        this.renderLegend(items);
        const state = this.root.$(".level-state");
        const text = stateText(levels);
        if (state.innerText !== text) state.innerText = text;
        this.choice.take(levels.hidden);
        this.showChoice();
    }

    // Hides `part` by `change`; the keys don't stay in it: Sciter leaves the focus on an element hidden
    hidingKeys(part, change) {
        const focused = document.$(":focus");
        const hadKeys = focused && part.contains(focused);
        change();
        if (hadKeys) this.keysBack();
    }

    // The language of the interface changed: the names of the buttons, in their tooltips, and the words of the wait; update()
    // renders the rest
    languageChanged() {
        this.root.$(".level-wait").innerText = tr("Records by level will appear once the log is loaded");
        this.root.$(".btn-levels-cancel").setAttribute("title", trc("verb", "Cancel"));
        this.root.$(".btn-levels-apply").setAttribute("title", tr("Apply"));
    }

    // The items of the legend, in the order of the segments, made anew when there are other ones; else only the texts that changed
    renderLegend(items) {
        const names = JSON.stringify(items.map(item => item.name));
        if (this.legendNames !== names) {
            this.legendNames = names;
            const legend = this.root.$(".level-legend");
            const focused = this.levelOf(document.$(":focus"));
            legend.innerHTML = "";
            this.boxes.clear();
            for (const { level, name } of items) {
                legend.append(<div class="level-item" level={level}>
                    <div class="level-name"><color-checkbox level={level} /><span>{name}</span></div>
                    <div class="level-amount" />
                </div>);
                this.boxes.set(level, legend.lastElementChild.$("color-checkbox"));
            }
            if (focused) (this.boxes.get(focused) ?? this.boxes.get("fatal")).state.focus = true;
        }
        this.root.$$(".level-item").forEach((element, i) => {
            element.classList.toggle("none", items[i].count === 0);
            const amount = element.$(".level-amount");
            if (amount.innerText !== items[i].amount) amount.innerText = items[i].amount;
        });
    }

    // The level of the item of the legend `element` is in, null if in none
    levelOf(element) {
        return element && this.root.contains(element) ? element.closest(".level-item")?.getAttribute("level") ?? null : null;
    }

    // The checkboxes as chosen; the buttons work while the choice waits to be applied
    showChoice() {
        const { hidden, changed } = this.choice;
        for (const [level, box] of this.boxes) {
            const shown = !hidden.includes(level);
            if (!!box.value === shown) continue;
            box.value = shown;
            box.requestPaint();
        }
        const buttons = this.root.$$(".level-filter > button");
        const focused = buttons.some(button => button.state.focus);
        this.root.$(".btn-levels-apply").classList.toggle("primary", changed);
        for (const button of buttons) button.state.disabled = !changed;
        if (focused && !changed) this.boxes.get("fatal").state.focus = true; // a disabled button would keep the keys
    }

    apply() {
        if (!this.choice.changed) return;
        const error = backend.hideLevels(this.docId, this.choice.hidden);
        if (error) showNotice(this.root.$(".level-filter"), error);
        this.update(); // the levels hidden are those now
    }

    // The log was opened anew in the tab: a choice not applied was made over the one before
    reopened() {
        this.choice.drop();
    }

    cancel() {
        this.choice.drop();
        this.showChoice();
    }

    bind() {
        this.root.on("click", ".btn-levels-apply", () => this.apply());
        this.root.on("click", ".btn-levels-cancel", () => this.cancel());
        const choose = (level, shown) => { this.choice.setShown(level, shown); this.showChoice(); };
        this.root.on("change", "color-checkbox", (evt, box) => choose(this.levelOf(box), !!box.value));
        // A press on the words of an item is one on its checkbox
        this.root.on("click", ".level-item", (evt, item) => {
            if (evt.target.closest("color-checkbox")) return;
            const box = this.boxes.get(this.levelOf(item));
            choose(this.levelOf(item), !box.value);
            box.state.focus = true;
        });
        this.root.on("keydown", evt => {
            if (!this.choice.changed) return false;
            const key = pressedKey(evt);
            if (key === "Escape") this.cancel();
            // Enter applies from a checkbox; a button does its own
            else if (key === "Enter" && evt.target.closest("color-checkbox")) this.apply();
            else return false;
            return true;
        });
    }
}
