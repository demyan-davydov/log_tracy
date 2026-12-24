// The list of the File Info page: the Summary of the log pinned at its top, then the files sent in the log
// (backend.attachments, docs/stories/file-transfer.md) under their caption: a row of each file, and what stays
// selected when the list changes (the Summary or a file).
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
    // A packet that came again past a missing one is counted: never more than there are
    const received = Math.min(a.received, a.packets);
    return trn("{received} of {packets} packet, {percent}%", "{received} of {packets} packets, {percent}%", a.packets, {
        received: groupDigits(received),
        packets: groupDigits(a.packets),
        percent: Math.floor(received * 100 / a.packets), // 100 only once all came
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

// The item of the list that is the Summary of the log, as a selection (a file is selected by its id, a number):
// something is always selected, the Summary at first
export const summary = "summary";

// The caption over the files of the list for `count` of them: "Files (3)"; null with none (no caption then)
export function filesCaption(count) {
    return count > 0 ? tr("Files ({count})", { count: groupDigits(count) }) : null;
}

// What is selected after the list changed to `list`: the file `selected` while it is there, else the Summary
// (the ring of a stream let the file go, the log was opened anew)
export function selectionAfter(selected, list) {
    return selected !== summary && list.some(a => a.id === selected) ? selected : summary;
}

// What the arrow `code` (evt.code) selects from `selected` in the list: the Summary, then the files of `ids` (in
// their order); the next one or the one before
// @returns the Summary or the id of a file; null if nothing moves (an end of the list, another key, `selected` not in the list)
export function selectionByKey(selected, ids, code) {
    const step = code === "ArrowDown" ? 1 : code === "ArrowUp" ? -1 : 0;
    if (!step) return null;
    const order = [summary, ...ids];
    const at = order.indexOf(selected);
    const next = at + step;
    return at >= 0 && next >= 0 && next < order.length ? order[next] : null;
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

// True if something of the file `a` can be saved: its packets from the first one, or it is complete with none (an
// empty file)
function canSave(a) {
    return a.inTurn > 0 || a.state === "complete";
}

// The progress of the save of the file `name` in words: {written, packets} of
// onAttachmentSaveProgress, null before the first one
export function savingText(progress, name) {
    if (!progress?.packets) return tr("Saving {name}...", { name });
    return tr("Saving {name}... {percent}%", { name, percent: Math.floor(progress.written * 100 / progress.packets) });
}

// The line of the save of the application, shown on the File Info page of every document (one save
// at a time): `save` is the one running ({running: true, name, progress}) or the last one ended
// ({running: false, name, path, error, cancelled, missingBytes (backend.startSaveAttachment)}), null if none. {text, running (Cancel is
// offered), error}; null when there is nothing to tell (none, or the user cancelled it)
export function saveStatus(save) {
    if (!save) return null;
    if (save.running) return { text: savingText(save.progress, save.name), running: true, error: false };
    if (save.cancelled) return null;
    if (save.error) return { text: save.error, running: false, error: true };
    const { name, path } = save;
    const text = save.missingBytes // the path last: it is copied from the line
        ? tr("{name} saved, but it is {size} shorter than the log says: {path}",
            { name, path, size: sizeText(save.missingBytes) })
        : tr("{name} saved: {path}", { name, path });
    return { text, running: false, error: false };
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
// the backend gave), {kind: "text"} its text (backend.startAttachmentText), {kind: "note", text} a note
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

// The size of a picture of `width` x `height` shown in a room of `roomWidth` x `roomHeight`: by its
// proportions, no larger than its own size, rounded down so it never runs out of the room
// @returns {width, height}, null while a size is not known (0: the picture not read, the room not laid out)
export function fittedSize(width, height, roomWidth, roomHeight) {
    if (!(width > 0) || !(height > 0) || !(roomWidth > 0) || !(roomHeight > 0)) return null;
    const scale = Math.min(1, roomWidth / width, roomHeight / height);
    return { width: Math.floor(width * scale), height: Math.floor(height * scale) };
}

// What of the file of `row` goes to the clipboard: "text" (the whole text), "image" (the picture) or null,
// nothing (a file of no such kind, its start not in the log, a picture Sciter couldn't show: `failed`, the
// address of it)
export function copyKind(row, failed) {
    const viewer = viewerOf(row);
    if (viewer.kind === "image") return viewer.src === failed ? null : "image";
    return viewer.kind === "text" ? "text" : null;
}

// The text of a file on the File Info page, as a state the page renders (attachment-panel.js) and these
// functions change: { asked: "<id>:<state>" of the file whose text was asked last (read anew when it changes);
// waiting: the read the page waits for, {read (its number), id (of the file)}, null if none; shown: the id of
// the file whose text the page holds, null if none; text: what to put into the element of the text ("" clears
// it), null if it is as it should be: put once, then dropped (textPut), so the script keeps no copy of a big
// text; status: "reading", "text", "empty" or "error"; error: why it can't be read, for the user; slow: the read
// waited for runs longer than textReadDelay }
export const noText = { asked: null, waiting: null, shown: null, text: null, status: "text", error: "", slow: false };

// How long a read runs before the page says it reads (ms): a quick one says nothing, no flicker
export const textReadDelay = 500;

// The state once the read of the text of the file `id` started (backend.startAttachmentText: {read} or {error}),
// asked as `asked`. Read anew (its state changed), its text of before stays till the new one comes; the text of
// another file goes at once: never under another's name
export function textReadStarted(state, id, asked, started) {
    if (started.error) return { asked, waiting: null, shown: null, text: "", status: "error", error: started.error, slow: false };
    const keep = state.shown === id;
    return { asked, waiting: { read: started.read, id }, shown: keep ? id : null, text: keep ? state.text : "", status: "reading",
        error: "", slow: false };
}

// The state once the read `read` ran textReadDelay: the same state if it is not the one waited for any more
export function textReadSlow(state, read) {
    if (state.waiting === null || state.waiting.read !== read) return state;
    return { ...state, slow: true };
}

// Whether the element of the text is shown: once the page holds a text of the file that is not empty, never
// an empty frame (before the text comes, or above "Empty file")
export function textFrameShown(state) {
    return state.shown !== null && state.status !== "empty";
}

// The state once a read ended (onAttachmentText: {read, text} or {read, error}): the same state, if it is not
// the read the page waits for (one given up for another, one of the log before it was opened anew)
export function textReadEnded(state, told) {
    if (state.waiting === null || told.read !== state.waiting.read) return state;
    if (told.error) return { ...state, waiting: null, shown: null, text: "", status: "error", error: told.error };
    return { ...state, waiting: null, shown: state.waiting.id, text: told.text, status: told.text ? "text" : "empty", error: "" };
}

// The state once its text is in the element: the script lets it go
export function textPut(state) {
    return { ...state, text: null };
}

// The note under the text, said anew at every render (in the language of the moment; an error as the backend
// said it): {text, error} — why it can't be read, an empty file, a slow read of a file the page has no text of
// yet (a text of before is there while it is read anew: nothing to say); null for a text
export function textNote(state) {
    if (state.status === "error") return { text: state.error, error: true };
    if (state.status === "reading")
        return state.slow && state.shown === null ? { text: tr("Reading..."), error: false } : null;
    if (state.status === "empty") return { text: tr("Empty file"), error: false };
    return null;
}

// Why Copy can't put the text of the file `id` on the clipboard now, null if it can: only the text the page holds
// of it, not while it is read anew (the text of before is not the file now)
export function copyRefusal(id, state) {
    if (state.waiting === null && state.shown === id) return null;
    return textNote(state)?.text || tr("Reading...");
}

// The width of the list a page gives its frameset now: the one `known` (saved, or moved on any page)
// unless it gave it already (`applied`); null: none to give
export function listWidthToApply(known, applied) {
    return known && known !== applied ? known : null;
}
