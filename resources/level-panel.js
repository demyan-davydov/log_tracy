//! The block of the levels in the Summary of the File Info page: the records of the log by level (a bar of segments with its
// legend) and the filter by them, a slider whose range takes effect by Apply. The backend counts the records and keeps the
// range; what is shown of them is level-summary.js, this is the DOM side.

import * as backend from "backend.js";
import { Chart } from "chart.js";
import { LevelChoice, legendItems, stateText } from "level-summary.js";
import { knobsOfRange, levelSlider, rangeOfKnobs } from "levels.js";
import { showNotice } from "notice.js";
import { pressedKey } from "pressed-key.js";
import { RangeSlider } from "slider.js";
import { tr, trc } from "i18n/i18n.js";

export class LevelPanel {
    // @param root - the element of the block (.file-levels), empty; shown and hidden by its own style
    // @param docId - the id of the document in the backend
    // @param keysBack() - the keys go back to the panel of the document: the block that had them is hidden
    constructor(root, docId, keysBack) {
        this.root = root;
        this.docId = docId;
        this.keysBack = keysBack;
        this.choice = new LevelChoice;
        root.append(<div class="level-chart">
            <div class="level-figure" />
            <div class="level-legend" />
        </div>);
        // The buttons are icons (style.css); a space in them: as high as every button
        root.append(<div class="level-filter">
            <button class="btn-levels-cancel">{"\u00a0"}</button>
            <div class="file-level-range" />
            <button class="btn-levels-apply">{"\u00a0"}</button>
            <div class="level-state hint" />
        </div>);
        this.chart = new Chart(root.$(".level-figure"), { kind: "stacked" });
        this.slider = new RangeSlider(root.$(".file-level-range"), {
            ...levelSlider,
            onChange: value => { this.choice.choose(rangeOfKnobs(value)); this.showChoice(); },
        });
        this.languageChanged();
        this.bind();
    }

    // The panel is removed with its document
    destroy() { this.slider.destroy(); }

    // Shows what the backend knows of the levels now; hidden for a log that has none. The count is to be wanted before
    // (backend.wantLevels, DocumentPane.tellLevelsWanted): the backend tells no levels while it isn't, as of a log without them
    update() {
        const levels = backend.levels(this.docId);
        if (!levels) return this.hide();
        this.root.style.display = "block";
        const items = legendItems(levels.counts);
        this.chart.parts = items.map(item => ({ value: item.count, color: `level-share-${item.level}` }));
        this.renderLegend(items);
        const state = this.root.$(".level-state");
        const text = stateText(levels);
        if (state.innerText !== text) state.innerText = text;
        this.choice.take(levels.shown);
        this.showChoice();
    }

    // The keys don't stay in it: Sciter leaves the focus on an element hidden
    hide() {
        const focused = document.$(":focus");
        const hadKeys = focused && this.root.contains(focused);
        this.root.style.display = "none";
        if (hadKeys) this.keysBack();
    }

    // The language of the interface changed: the names of the buttons, in their tooltips; update() renders the rest
    languageChanged() {
        this.root.$(".btn-levels-cancel").setAttribute("title", trc("verb", "Cancel"));
        this.root.$(".btn-levels-apply").setAttribute("title", tr("Apply"));
    }

    // The items of the legend, in the order of the segments, made anew when there are other ones; else only the texts that changed
    renderLegend(items) {
        const names = JSON.stringify(items.map(item => item.name));
        if (this.legendNames !== names) {
            this.legendNames = names;
            const legend = this.root.$(".level-legend");
            legend.innerHTML = "";
            for (const { level, name } of items) legend.append(<div class="level-item">
                <div class="level-name"><div class="level-swatch" level={level} /><span>{name}</span></div>
                <div class="level-amount" />
            </div>);
        }
        this.root.$$(".level-item").forEach((element, i) => {
            element.classList.toggle("none", items[i].count === 0);
            const amount = element.$(".level-amount");
            if (amount.innerText !== items[i].amount) amount.innerText = items[i].amount;
        });
    }

    // The slider at the range chosen; the buttons work while it waits to be applied
    showChoice() {
        this.slider.value = knobsOfRange(this.choice.range);
        this.root.$(".btn-levels-apply").classList.toggle("primary", this.choice.changed);
        const focused = this.root.$("button:focus");
        for (const button of this.root.$$("button")) button.state.disabled = !this.choice.changed;
        if (focused && !this.choice.changed) this.slider.focus(); // a disabled button would keep the keys
    }

    apply() {
        if (!this.choice.changed) return;
        const error = backend.showLevels(this.docId, this.choice.filter);
        if (error) showNotice(this.root.$(".level-filter"), error);
        this.update(); // the levels shown are those now
    }

    cancel() {
        this.choice.drop();
        this.showChoice();
    }

    bind() {
        this.root.on("click", ".btn-levels-apply", () => this.apply());
        this.root.on("click", ".btn-levels-cancel", () => this.cancel());
        const onKey = (selector, wanted, act) => this.root.on("keydown", selector, evt => {
            if (!this.choice.changed || pressedKey(evt) !== wanted) return false;
            act();
            return true;
        });
        onKey(".slider-knob", "Enter", () => this.apply()); // a button takes its own
        onKey(".slider-knob", "Escape", () => this.cancel());
        onKey(".level-filter > button", "Escape", () => this.cancel());
    }
}
