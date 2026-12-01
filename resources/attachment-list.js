// The list of the files sent in a log (backend.attachments, docs/stories/file-transfer.md) as the
// File Info page shows it: a row of each file, and what stays selected when the list changes.
// Sciter-free; tests: tests/js/attachment-list.test.mjs.
import { tr, trc, trn } from "./i18n/i18n.js";
import { groupDigits, sizeText } from "./file-info.js";

// The state of a file in words (attachment.state)
function stateText(state) {
    switch (state) {
        case "sending": return trc("file", "receiving");
        case "complete": return trc("file", "complete");
        case "failed": return tr("transfer failed");
        default: return trc("file", "incomplete");
    }
}

// How much of the file `a` came: while it comes and when it is incomplete; null for a whole or
// failed one. Without its start the number of its packets is not known
function progressText(a) {
    if (a.state !== "sending" && a.state !== "incomplete") return null;
    if (!a.packets)
        return trn("{count} packet", "{count} packets", a.received, { count: groupDigits(a.received) });
    // By the number of the packets: "1 of 21 packet" is "1 из 21 пакета" in russian
    return trn("{received} of {packets} packet, {percent}%", "{received} of {packets} packets, {percent}%", a.packets, {
        received: groupDigits(a.received),
        packets: groupDigits(a.packets),
        percent: Math.floor(a.received * 100 / a.packets), // 100 only once all came
    });
}

// The row of the file `a` of backend.attachments: {id, name (without its folders), path (as the
// writer gave it), unnamed (its start is not in the log), size (null if unknown), state, progress
// (progressText), mark (the state as the list marks it: "sending", "complete", "incomplete", "failed"),
// stateTip (the tooltip of the mark: the state and how much came), date, record, lastRecord (its first
// and last messages), canSave, saveName (saveName), type (in words), formatClass (the class of the plate
// of its type: file-formats.css), kind and preview (utils/file_type, viewerOf)}
export function attachmentRow(a) {
    const unnamed = !a.name;
    const state = stateText(a.state);
    const progress = progressText(a);
    return {
        id: a.id,
        name: unnamed ? tr("No name, its start is not in the log") : a.name.replace(/^.*[\\/]/, ""),
        path: a.name,
        unnamed,
        size: unnamed ? null : sizeText(a.size),
        bytes: a.size,
        state,
        progress,
        mark: ["sending", "complete", "failed"].includes(a.state) ? a.state : "incomplete", // as stateText
        stateTip: [state, progress].filter(Boolean).join(" · "),
        date: a.date,
        record: a.record,
        lastRecord: a.lastRecord,
        canSave: canSave(a),
        saveName: saveName(a),
        type: typeText(a),
        formatClass: formatClass(a),
        kind: a.kind,
        preview: a.preview,
    };
}

// The rows of the list `list` of backend.attachments, in its order
export function attachmentRows(list) {
    return (list ?? []).map(attachmentRow);
}

// The file selected after the list changed to `list`: `selected` while it is there, else none (the
// ring of a stream let it go)
export function selectionAfter(selected, list) {
    return selected !== null && list.some(a => a.id === selected) ? selected : null;
}

// The file the arrow `code` (evt.code) selects in the list of `ids` (in its order) from `selected`:
// the next one or the one before; with none selected Down takes the first, Up the last
// @returns its id, null if nothing moves (an end of the list, no files, another key)
export function selectionByKey(selected, ids, code) {
    const step = code === "ArrowDown" ? 1 : code === "ArrowUp" ? -1 : 0;
    if (!step || ids.length === 0) return null;
    const at = ids.indexOf(selected);
    const next = at < 0 ? (step > 0 ? 0 : ids.length - 1) : at + step;
    return next >= 0 && next < ids.length ? ids[next] : null;
}

// The name the file `a` is saved by, offered by the dialog: its own without its folders (its
// serial without one); ".incomplete" before its extension (a.ext, found by the backend, a
// compound one whole) unless it is whole, so the type stays seen by its programs:
// trigger.incomplete.tar.lz4
export function saveName(a) {
    const name = a.name ? a.name.replace(/^.*[\\/]/, "") : `file-${a.serial ?? a.id}`;
    if (a.state === "complete") return name;
    const ext = a.ext ? `.${a.ext}` : "";
    const stem = name.length - ext.length;
    // The extension as the name writes it (in any case); a name that is its extension alone has none
    if (ext && stem > 0 && name.slice(stem).toLowerCase() === ext.toLowerCase())
        return `${name.slice(0, stem)}.incomplete${name.slice(stem)}`;
    return `${name}.incomplete`;
}

// True if something of the file `a` can be saved: its packets from the first one, or it is an
// empty file
function canSave(a) {
    return a.inTurn > 0 || (a.state === "complete" && a.packets === 0 && a.size === 0);
}

// The progress of the save of the file `name` in words: {written, packets} of
// onAttachmentSaveProgress, null before the first one
export function savingText(progress, name) {
    if (!progress?.packets) return tr("Saving {name}...", { name });
    return tr("Saving {name}... {percent}%", { name, percent: Math.floor(progress.written * 100 / progress.packets) });
}

// The line of the save of the application, shown on the File Info page of every document (one save
// at a time): `save` is the one running ({running: true, name, progress}) or the last one ended
// ({running: false, name, path, error, cancelled}), null if none. {text, running (Cancel is
// offered), error}; null when there is nothing to tell (none, or the user cancelled it)
export function saveStatus(save) {
    if (!save) return null;
    if (save.running) return { text: savingText(save.progress, save.name), running: true, error: false };
    if (save.cancelled) return null;
    if (save.error) return { text: save.error, running: false, error: true };
    return { text: tr("{name} saved: {path}", { name: save.name, path: save.path }), running: false, error: false };
}

// Why Save... can't save the file of `row` (attachmentRow) now, null if it can: its start is not
// in the log, or another file is being saved (`save`, as saveStatus takes it)
export function saveRefusal(row, save) {
    if (!row.canSave) return tr("The start of this file is not in the log");
    if (save?.running) return tr("Another file is being saved");
    return null;
}

// The type of a file in words: a text and a binary file by words, else its id (utils/file_type) as
// it is written, upper case and not translated on purpose: "PNG", "TAR.LZ4" are the names of
// formats in every language
function typeText(a) {
    if (a.type === "text") return trc("file type", "text");
    if (!a.type || a.type === "binary") return trc("file type", "binary");
    return a.type.toUpperCase();
}

// The class of the plate of the type of the file `a` (file-formats.css): its id (utils/file_type), a dash
// for a dot ("tar.lz4" is tar-lz4); "binary" for a file of no type known
function formatClass(a) {
    if (!a.type || a.type === "binary") return "binary";
    return a.type.toLowerCase().replace(/[^a-z0-9]+/g, "-");
}

// What the right part shows of the file of `row`: {kind: "image", src} its picture (by the address
// the backend gave), {kind: "text"} its text (backend.attachmentText), {kind: "note", text} a note
export function viewerOf(row) {
    if (!row.canSave || (row.kind === "image" && !row.preview))
        return { kind: "note", text: tr("The start of this file is not in the log") }; // as Save... says
    if (row.kind === "image") return { kind: "image", src: row.preview };
    if (row.kind === "text") return { kind: "text" };
    return { kind: "note", text: tr("Binary file") };
}

// The size of a picture in pixels as its facts say it: "320×240"; "" for a size that is none
export function pixelsText(width, height) {
    if (!(width > 0) || !(height > 0)) return "";
    return `${Math.round(width)}\u00d7${Math.round(height)}`;
}

// What of the file of `row` goes to the clipboard: "text" (the whole text), "image" (the picture) or null,
// nothing (a file of no such kind, its start not in the log, a picture Sciter couldn't show: `failed`, the
// address of it)
export function copyKind(row, failed) {
    const viewer = viewerOf(row);
    if (viewer.kind === "image") return viewer.src === failed ? null : "image";
    return viewer.kind === "text" ? "text" : null;
}

// The note under the text of a file (backend.attachmentText: {text} or {error}): {text, error} — why it
// can't be read, an empty file; null for a text
export function textNote(told) {
    if (told.error) return { text: told.error, error: true };
    if (!told.text) return { text: tr("Empty file"), error: false };
    return null;
}

// The width of the list a page gives its frameset now: the one `known` (saved, or moved on any page)
// unless it gave it already (`applied`); null: none to give
export function listWidthToApply(known, applied) {
    return known && known !== applied ? known : null;
}
