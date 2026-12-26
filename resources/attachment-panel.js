// The body of the File Info page of a document: on the left a list, the Summary of the log pinned at its top,
// then the files sent in the log under their caption; on the right what is selected: the Summary (filled by
// DocumentPane.updateFileInfo, shown here) or the file (its facts, the links to its first and last messages,
// what it holds); under them the line of the save of the application. The rows, what stays selected and what
// the save line says are attachment-list.js; this module renders them.
// The list is read anew when the page is shown and, at most every refreshPeriod, as the backend tells it
// changed (onAttachmentsChanged): a stream's packets tell it almost every round. A hidden page is not
// rendered, but the mark of its tab still follows the list (host.setHasFiles).
// One save at a time in the application, of whatever document (the backend runs it in the
// background: onAttachmentSaveProgress, onAttachmentSaved): its line is the same on the page of
// every document, and goes on after the tab of its document closed or its log was opened anew.

import * as backend from "backend.js";
import * as platform from "platform.js";
import { tr } from "i18n/i18n.js";
import { allFiles, fileFilter } from "file-types.js";
import { showNotice } from "notice.js";
import { attachmentRows, copyKind, filesCaption, summary, fittedSize, listWidthToApply, pixelsText, saveRefusal, saveStatus, selectionAfter, selectionByKey, copyRefusal, noText, textFrameShown, textNote, textPut, textReadDelay, textReadEnded,
    textReadSlow, textReadStarted, viewerOf } from "attachment-list.js";
import { wheelAtLimit } from "geometry.js";
import { Throttle } from "throttle.js";

// The save of the application as saveStatus takes it: the one running ({running: true, name,
// progress}), or the last one ended ({running: false, name, path, error, cancelled, missingBytes}); null if none
let save = null;

// How far the save got (onAttachmentSaveProgress: {written, packets})
export function attachmentSaveProgress(progress) {
    if (save?.running) save.progress = progress;
}

// The save ended (onAttachmentSaved: {path, error, cancelled, missingBytes}): its line tells it till the next one
// @returns what its line says now, null if nothing (a cancel)
export function attachmentSaveEnded(result) {
    save = { running: false, name: save?.name ?? "", path: result.path, error: result.error, cancelled: result.cancelled,
        missingBytes: result.missingBytes };
    return saveStatus(save);
}

// The width of the list of the files ("240dip"), the same on the page of every document: the one
// saved (settings), then the one its splitter was moved to last; null: the width of the markup
let listWidth = null;

// The width saved in the settings, at the start
export function setAttachmentListWidth(width) {
    listWidth = width;
}

// The width to save (getAppState), null if none is known
export function attachmentListWidth() {
    return listWidth;
}

// How often, at most, the list is read again while its file loads or its stream comes (ms)
const refreshPeriod = 250;

export class AttachmentPanel {
    // @param page - the File Info page: the block is its `.attachments`, the Summary its `.file-summary`; the line of
    //   the save is its `.save-status`
    // @param docId - the id of the document in the backend
    // @param host - shown() -> the page is seen now; goToMessage(index) - the main table goes to the message;
    //   keysBack() - the keys go back to the panel (what had them is hidden); setHasFiles(has) - the log has
    //   files sent in it; summarySelected(selected) - the Summary came into view (at first, after a file, of a log opened
    //   anew), or a file did in its place
    constructor(page, docId, host) {
        this.page = page;
        this.root = page.$(".attachments");
        this.docId = docId;
        this.host = host;
        this.rows = []; // shown, attachmentRow of each file
        this.selected = summary; // the Summary or the id of the file selected: never none, the Summary at first
        this.text = noText; // the text of a file the page asked, waits for and holds (attachment-list.js)
        this.readingTimer = null; // till the read waited for is slow (sayReadingLater)
        this.imageFailed = null; // the address of a picture Sciter couldn't show
        this.viewShown = null; // what the right part shows (as `selected`): scrolled to its start when another
        this.throttle = new Throttle(() => this.update(), refreshPeriod);
        // A click selects the Summary or a file and gives the list the keys: the arrows go through them
        // (selectionByKey); the caption takes no click
        const list = this.root.$(".attachment-list");
        const files = list.$(".attachment-files");
        const clicked = selection => {
            if (!list.state.focus) list.state.focus = true;
            this.select(selection);
        };
        this.root.on("click", ".attachment-summary", () => clicked(summary));
        this.root.on("click", ".attachment", (evt, element) => clicked(Number(element.getAttribute("data-id"))));
        list.on("keydown", evt => {
            const next = selectionByKey(this.selected, this.rows.map(r => r.id), evt.code);
            if (next === null) return false;
            this.select(next);
            if (next !== summary) files.$(`.attachment[data-id="${next}"]`)?.scrollIntoView(); // the Summary is pinned
            return true;
        });
        // The wheel past the end of the files is eaten: Sciter would run an empty scroll animation of each step,
        // taking the highlight off the file under the mouse for its run (wheelAtLimit)
        files.on("wheel", evt => {
            if (!wheelAtLimit(files.scrollTop, files.scrollHeight - files.clientHeight, evt.deltaY)) return false;
            evt.preventDefault();
            return true;
        });
        this.root.on("click", ".btn-first-message", () => this.goTo(row => row.record));
        this.root.on("click", ".btn-last-message", () => this.goTo(row => row.lastRecord));
        this.root.on("click", ".btn-save-attachment", (evt, button) => this.save(button));
        this.root.on("click", ".btn-copy-attachment", (evt, button) => this.copy(button));
        page.on("click", ".btn-cancel-save", () => backend.cancelAttachmentSave());
        // A picture Sciter couldn't read or decode (the backend gave nothing, its bytes are no picture): said so
        this.root.on("error", ".preview-image", (evt, image) => {
            this.imageFailed = image.getAttribute("src");
            this.renderSelected(this.selectedRow());
        });
        // The picture fitted anew when its part changes size (the window, the panel, its splitter) and when the
        // picture came (its own box changes then); its own size set by fitImage changes no size of the part
        this.root.$(".attachment-preview").on("sizechange", () => this.fitImage());
        this.root.$(".preview-image").on("sizechange", () => this.fitImage());
        // Its splitter moved: the width of the list for every document, measured as a frameset sizes it
        this.root.on("statechange", () => {
            const width = this.root.$(".attachment-list").state.box("width", "inner");
            if (width > 0) listWidth = this.appliedWidth = `${Math.round(width)}dip`;
        });
        this.appliedWidth = null; // the width of the list given to the frameset last
    }

    // The width of the list another page set (or the settings): given to the frameset, if another
    applyListWidth() {
        const width = listWidthToApply(listWidth, this.appliedWidth);
        if (!width) return;
        this.appliedWidth = width;
        this.root.frameset.state = [width, "*"];
    }

    // Puts the file selected on the clipboard: its whole text as the page read it (while it is read, the click
    // says so), or its picture; a file of no such kind has the button grey (copyKind), a click does nothing there
    copy(button) {
        const row = this.selectedRow();
        const kind = row ? copyKind(row, this.imageFailed) : null;
        if (kind === "text") {
            // The text is in its element (put at the render that took it): the script keeps no copy of it
            const refusal = copyRefusal(row.id, this.text);
            if (refusal) showNotice(button, refusal);
            else if (platform.copyText(this.text.text ?? this.root.$(".preview-text").innerText)) showNotice(button, tr("Copied"));
            else showNotice(button, tr("Can't copy to the clipboard"));
        } else if (kind === "image") {
            const src = viewerOf(row).src;
            Graphics.Image.load(src).then(image => {
                showNotice(button, platform.copyImage(image) ? tr("Copied") : tr("Can't copy to the clipboard"));
            }).catch(() => showNotice(button, tr("Can't copy to the clipboard")));
        }
    }

    // Asks where the file selected goes and starts its save; one that can't be saved now says why
    save(button) {
        const row = this.selectedRow();
        if (!row) return;
        const refusal = saveRefusal(row, save);
        if (refusal) {
            showNotice(button, refusal);
            return;
        }
        const path = platform.chooseFileToSave({ caption: tr("Save File"), path: row.saveName, filter: fileFilter([allFiles()]) });
        if (!path) return;
        const error = backend.startSaveAttachment(this.docId, row.id, path);
        if (error) {
            showNotice(button, error);
            return;
        }
        save = { running: true, name: path.replace(/^.*[\\/]/, ""), progress: null };
        this.saveChanged();
    }

    // The save of the application changed (started, got further, ended): its line and Save... anew, if seen
    saveChanged() {
        if (!this.host.shown()) return;
        this.renderSave();
        this.renderSelected(this.selectedRow());
    }

    // The backend told the files changed: read again now or at the end of the period
    changed() {
        this.throttle.call();
    }

    // Reads the list and tells the host whether it has files, the page seen or not; renders it only if the
    // page is seen (a hidden one is rendered when shown)
    update() {
        const list = backend.attachments(this.docId);
        this.host.setHasFiles(list.length > 0);
        if (!this.host.shown()) return;
        this.applyListWidth();
        this.selected = selectionAfter(this.selected, list);
        this.render(attachmentRows(list));
    }

    // The backend read the text of a file (onAttachmentText: {read, text} or {read, error}): taken if it is the
    // read the page waits for (the end of a read given up for another is not), shown if the page is seen
    textRead(told) {
        const text = textReadEnded(this.text, told);
        if (text === this.text) return;
        this.text = text;
        if (this.host.shown()) this.renderSelected(this.selectedRow());
    }

    // Once the read waited for now runs textReadDelay, the page says it reads (if it has no text of the file yet)
    sayReadingLater() {
        if (this.readingTimer !== null) clearTimeout(this.readingTimer);
        this.readingTimer = null;
        const read = this.text.waiting?.read;
        if (read === undefined) return;
        this.readingTimer = setTimeout(() => {
            this.readingTimer = null;
            const text = textReadSlow(this.text, read);
            if (text === this.text) return;
            this.text = text;
            if (this.host.shown()) this.renderSelected(this.selectedRow());
        }, textReadDelay);
    }

    // The language changed: the words of their states, and the note under a text (said at every render), in it
    languageChanged() {
        this.update();
    }

    // The log was opened anew in the tab: a catalog of its own, numbered from 0 again
    reopened() {
        this.throttle.cancel();
        this.selected = summary;
        this.viewShown = null;
        // The backend gave its read up (AppSession.reopen): this log's files are others. The element is cleared
        this.text = { ...noText, text: "" };
        this.update();
    }

    destroy() {
        this.throttle.cancel();
        if (this.readingTimer !== null) clearTimeout(this.readingTimer);
    }

    // Selects `selection`: the Summary or the id of a file
    select(selection) {
        if (selection === this.selected) return;
        this.selected = selection;
        this.render(this.rows);
    }

    // The row of the file selected, null while the Summary is (`selected` is then no id of a file)
    selectedRow() {
        return this.rows.find(r => r.id === this.selected) ?? null;
    }

    // The main table goes to the message `at(row)` of the file selected
    goTo(at) {
        const row = this.selectedRow();
        if (row) this.host.goToMessage(at(row));
    }

    render(rows) {
        const had = this.rows;
        this.rows = rows;
        const list = this.root.$(".attachment-list");
        setClass(list.$(".attachment-summary"), "selected", this.selected === summary);
        // The caption of the files: their number, none while there are none
        const caption = list.$(".attachment-caption");
        const captionText = filesCaption(rows.length);
        setShown(caption, captionText !== null);
        if (captionText !== null) setText(caption, captionText);
        const files = list.$(".attachment-files");
        // The items are made again only when the files are others: the progress of a file sets texts
        const same = had.length === rows.length && had.every((r, i) => r.id === rows[i].id);
        if (!same) {
            files.innerHTML = "";
            for (const row of rows)
                // Its name; under it its state by a mark (the state and how much came in its tooltip),
                // its size and type, and Save... while it is selected
                files.append(<li class="attachment" data-id={String(row.id)}>
                    <div class="attachment-name" />
                    <div class="attachment-line2 details">
                        <span class="attachment-mark" />
                        <span class="attachment-detail"><span class="attachment-size" /><span class="file-format" /></span>
                        <span class="btn-copy-attachment" title={tr("Copy")} />
                        <span class="btn-save-attachment" title={tr("Save...")} />
                    </div>
                </li>);
        }
        rows.forEach((row, i) => {
            const item = files.children[i];
            setText(item.$(".attachment-name"), row.unnamed ? row.name : row.path); // the full name, cut in its middle (the CSS)
            renderSizeAndType(item.$(".attachment-detail"), row);
            const mark = item.$(".attachment-mark");
            if (mark.getAttribute("mark") !== row.mark) mark.setAttribute("mark", row.mark);
            if (mark.getAttribute("title") !== row.stateTip) mark.setAttribute("title", row.stateTip);
            const saveButton = item.$(".btn-save-attachment"); // the items stay over a change of the language
            if (saveButton.getAttribute("title") !== tr("Save...")) saveButton.setAttribute("title", tr("Save..."));
            const copy = item.$(".btn-copy-attachment");
            if (copy.getAttribute("title") !== tr("Copy")) copy.setAttribute("title", tr("Copy"));
            setClass(copy, "refused", copyKind(row, this.imageFailed) === null);
            setClass(item, "unnamed", row.unnamed);
            setClass(item, "selected", row.id === this.selected);
        });
        this.renderSelected(this.selectedRow());
        this.renderSave();
    }

    // The line of the save of the application: hidden while there is nothing to tell. The keys leave
    // Cancel once the save ended (it hides)
    renderSave() {
        const line = this.page.$(".save-status");
        const status = saveStatus(save);
        const cancel = line.$(".btn-cancel-save");
        if (!status?.running && document.$(":focus") === cancel) this.host.keysBack();
        setClass(line, "none", !status);
        if (!status) return;
        setText(line.$(".save-status-text"), status.text);
        setClass(line, "running", status.running);
        setClass(line, "error", status.error);
    }

    // The right part: the file of `row` when one is selected, else the Summary (filled by DocumentPane). Both are
    // shown and hidden by their own style (setShown); the keys leave the part that hides for the list
    renderSelected(row) {
        const view = this.root.$(".attachment-view");
        const hiding = row ? view.$(".file-summary") : view.$(".attachment-head");
        // The keys leave a part that hides (a file the ring let go): to the list, which stays
        const focus = document.$(":focus");
        if (focus && hiding.contains(focus)) this.root.$(".attachment-list").state.focus = true;
        setShown(view.$(".attachment-head"), !!row);
        setShown(view.$(".file-summary"), !row);
        // Another item is shown from its start: the part kept the scroll of the one before, past the end of
        // a shorter one (the part looked empty); the same item updated keeps it
        const shown = row?.id ?? summary;
        if (shown !== this.viewShown) {
            this.viewShown = shown;
            view.scrollTo(0, 0);
            this.host.summarySelected(!row);
        }
        if (!row) return;
        const facts = view.$(".attachment-facts");
        // The type and the size are in its row of the list, its state is the mark there: here only what the
        // row doesn't say, how much came and the date (and the size in pixels, fitImage)
        const more = [row.progress, row.date].filter(Boolean).join(" · ");
        setText(facts.$(".attachment-more"), more);
        setClass(facts.$(".attachment-more"), "empty", !more);
        // Save... of its row: not off while it can't save, it says why when pressed, and shows it can't on
        // hover (ux.md 9)
        const saveLink = this.root.$(`.attachment[data-id="${row.id}"] .btn-save-attachment`);
        if (saveLink) setClass(saveLink, "refused", saveRefusal(row, save) !== null);
        const preview = view.$(".attachment-preview");
        const image = this.renderPreview(preview, row);
        // A picture fits the part in both directions: the part lays out to its height then (the CSS)
        for (const part of [view.$(".attachment-head"), preview, preview.$(".preview-frame"), preview.$(".preview-image")])
            setClass(part, "fits", image);
        this.fitImage();
    }

    // The picture shown no larger than the rest of the part and by its proportions (fittedSize): its <img>
    // capped at that size, so its frame is around the picture, not around the room (the CSS caps the width
    // and the height apart: a tall picture was drawn narrower than its <img>). The room is the part less the
    // padding and border of the frame. Its size in pixels in the facts as well. Both by the picture Sciter
    // read (imageOf): none till it came, then the <img> changes size and this runs again (sizechange)
    fitImage() {
        const preview = this.root.$(".attachment-preview");
        const frame = preview.$(".preview-frame");
        const image = preview.$(".preview-image");
        const picture = image.classList.contains("fits") ? image.style.imageOf("foreground-image") : null;
        let size = null;
        if (picture) {
            const [roomWidth, roomHeight] = preview.state.box("dimension", "inner");
            const [frameWidth, frameHeight] = frame.state.box("dimension", "border");
            const [innerWidth, innerHeight] = frame.state.box("dimension", "inner");
            size = fittedSize(picture.width, picture.height,
                roomWidth - (frameWidth - innerWidth), roomHeight - (frameHeight - innerHeight));
        }
        // The frame is as wide as the picture: its max-content kept the width of the larger picture while the
        // part got lower (its width is the content's, the padding and the border come over it)
        setStyle(frame, "width", size ? `${size.width}dip` : "");
        setStyle(image, "maxWidth", size ? `${size.width}dip` : "");
        setStyle(image, "maxHeight", size ? `${size.height}dip` : "");
        const pixels = this.root.$(".attachment-pixels");
        const text = picture ? pixelsText(picture.width, picture.height) : "";
        setText(pixels, text);
        setClass(pixels, "empty", !text);
    }

    // What the file of `row` is: its picture (Sciter reads it by its address, anew when the address
    // changes: with the state of the file), its text (read in the background when another file or state is
    // shown, put into its element once when it comes: textRead; the text of the same file stays meanwhile), or a
    // note.
    // @returns whether it is a picture
    renderPreview(preview, row) {
        let viewer = viewerOf(row);
        if (viewer.kind === "image" && viewer.src === this.imageFailed)
            viewer = { kind: "note", text: tr("The picture can't be shown") };
        let note = null; // under what is shown: {text, error}
        if (viewer.kind === "image") {
            const image = preview.$(".preview-image");
            if (image.getAttribute("src") !== viewer.src) image.setAttribute("src", viewer.src);
        } else if (viewer.kind === "note")
            note = { text: viewer.text, error: false };
        else {
            const asked = `${row.id}:${row.state}`;
            if (this.text.asked !== asked) {
                this.text = textReadStarted(this.text, row.id, asked, backend.startAttachmentText(this.docId, row.id));
                this.sayReadingLater();
            }
            if (this.text.text !== null) {
                // Assigned, not compared with what is there: reading it back would copy the whole text of before
                preview.$(".preview-text").innerText = this.text.text;
                this.text = textPut(this.text);
            }
            note = textNote(this.text);
        }
        const noteBox = preview.$(".preview-note");
        setShown(preview.$(".preview-frame"), viewer.kind === "image");
        setShown(preview.$(".preview-text"), viewer.kind === "text" && textFrameShown(this.text)); // no empty frame
        setShown(noteBox, note !== null);
        setClass(noteBox, "error", note?.error === true);
        // A note with nothing above it (Binary file, no start in the log) is a plate in the middle of the part
        setClass(noteBox, "alone", viewer.kind === "note");
        setClass(preview, "alone", viewer.kind === "note");
        if (note) setText(noteBox, note.text);
        return viewer.kind === "image";
    }
}

// The size of the file of `row` and its type on a plate (file-formats.css: the class of its type), in
// `box`, its .attachment-size and .file-format; no size for a file whose start is not in the log
function renderSizeAndType(box, row) {
    const size = box.$(".attachment-size"), plate = box.$(".file-format");
    setText(size, row.size ?? "");
    setClass(size, "empty", !row.size);
    setText(plate, row.type);
    const className = `file-format ${row.formatClass}`;
    if (plate.className !== className) plate.className = className;
}

// Sets the text of `element` only when it changed: a value being selected stays selected
function setText(element, text) {
    if (element.innerText !== text) element.innerText = text;
}

// Shows or hides a part of the view by its own style: Sciter 6.0.5.6 often kept a part hidden (the view
// empty till the next change) when it was shown by a class, of its parent or its own
function setShown(element, on) {
    element.style.display = on ? "block" : "none";
}

// Sets the property `name` of the style of `element` ("": the one of the CSS) only when it changed: a size
// set anew would lay the part out again, and its sizechange fit the picture again
function setStyle(element, name, value) {
    if (element.style[name] !== value) element.style[name] = value;
}

// Sets the class `name` of `element` only when it changed: the styles of the panel aren't computed
// again at every read of a stream's list
function setClass(element, name, on) {
    if (element.classList.contains(name) !== on) element.classList.toggle(name, on);
}
