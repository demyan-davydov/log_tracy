// The files sent in the log of a document, at the bottom of its File Info page: their list on the
// left, the one selected on the right (its facts and the links to its first and last messages; its
// viewer later). The rows and what stays selected are attachment-list.js; this module renders them.
// The list is read anew when the page is shown and, while it is, at most every refreshPeriod as the
// backend tells it changed (onAttachmentsChanged): a stream's packets tell it almost every round.

import * as backend from "backend.js";
import { attachmentRows, selectionAfter } from "attachment-list.js";
import { Throttle } from "throttle.js";

// How often, at most, the list is read again while its file loads or its stream comes (ms)
const refreshPeriod = 250;

export class AttachmentPanel {
    // @param page - the File Info page: the block is its `.attachments`, `has-files` its class while there are files
    // @param docId - the id of the document in the backend
    // @param host - shown() -> the page is seen now; goToMessage(index) - the main table goes to the message
    constructor(page, docId, host) {
        this.page = page;
        this.root = page.$(".attachments");
        this.docId = docId;
        this.host = host;
        this.rows = []; // shown, attachmentRow of each file
        this.selected = null; // the id of the file selected
        this.throttle = new Throttle(() => this.update(), refreshPeriod);
        this.root.on("click", ".attachment", (evt, item) => this.select(Number(item.getAttribute("data-id"))));
        this.root.on("click", ".btn-first-message", () => this.goTo(row => row.record));
        this.root.on("click", ".btn-last-message", () => this.goTo(row => row.lastRecord));
    }

    // The backend told the files changed: read again now or at the end of the period, if seen
    changed() {
        if (this.host.shown()) this.throttle.call();
    }

    // Reads the list and shows it, if the page is seen (a hidden one is read when shown)
    update() {
        if (!this.host.shown()) return;
        const list = backend.attachments(this.docId);
        this.selected = selectionAfter(this.selected, list);
        this.render(attachmentRows(list));
    }

    // The page is hidden: no read waits for it
    hide() {
        this.throttle.cancel();
    }

    // The log was opened anew in the tab: a catalog of its own, numbered from 0 again
    reopened() {
        this.throttle.cancel();
        this.selected = null;
        this.update();
    }

    destroy() {
        this.throttle.cancel();
    }

    select(id) {
        if (id === this.selected) return;
        this.selected = id;
        this.render(this.rows);
    }

    // The main table goes to the message `at(row)` of the file selected
    goTo(at) {
        const row = this.rows.find(r => r.id === this.selected);
        if (row) this.host.goToMessage(at(row));
    }

    render(rows) {
        const had = this.rows;
        this.rows = rows;
        setClass(this.page, "has-files", rows.length > 0);
        const list = this.root.$(".attachment-list");
        // The items are made again only when the files are others: the progress of a file sets texts
        const same = had.length === rows.length && had.every((r, i) => r.id === rows[i].id);
        if (!same) {
            list.innerHTML = "";
            for (const row of rows)
                list.append(<li class="attachment" data-id={String(row.id)}>
                    <div class="attachment-name" />
                    <div class="attachment-detail" />
                </li>);
        }
        rows.forEach((row, i) => {
            const item = list.children[i];
            setText(item.$(".attachment-name"), row.name);
            setText(item.$(".attachment-detail"), [row.size, row.state].filter(Boolean).join(" · "));
            setClass(item, "unnamed", row.unnamed);
            setClass(item, "selected", row.id === this.selected);
        });
        this.renderSelected(rows.find(r => r.id === this.selected) ?? null);
    }

    // The right part: the file selected, else what to do
    renderSelected(row) {
        const view = this.root.$(".attachment-view");
        setClass(view, "none", !row);
        if (!row) return;
        setText(view.$(".attachment-title"), row.unnamed ? row.name : row.path);
        setClass(view.$(".attachment-title"), "unnamed", row.unnamed);
        setText(view.$(".attachment-facts"), [row.size, row.state, row.progress].filter(Boolean).join(" · "));
        setText(view.$(".attachment-date"), row.date);
    }
}

// Sets the text of `element` only when it changed: a value being selected stays selected
function setText(element, text) {
    if (element.innerText !== text) element.innerText = text;
}

// Sets the class `name` of `element` only when it changed: the styles of the panel aren't computed
// again at every read of a stream's list
function setClass(element, name, on) {
    if (element.classList.contains(name) !== on) element.classList.toggle(name, on);
}
