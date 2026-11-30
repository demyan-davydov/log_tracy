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
// (progressText), date, record, lastRecord (its first and last messages), canSave, saveName (saveName)}
export function attachmentRow(a) {
    const unnamed = !a.name;
    return {
        id: a.id,
        name: unnamed ? tr("No name, its start is not in the log") : a.name.replace(/^.*[\\/]/, ""),
        path: a.name,
        unnamed,
        size: unnamed ? null : sizeText(a.size),
        state: stateText(a.state),
        progress: progressText(a),
        date: a.date,
        record: a.record,
        lastRecord: a.lastRecord,
        canSave: canSave(a),
        saveName: saveName(a),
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

// The extensions of a compression: the one before them belongs to the name's extension too
// (.tar.gz, .txt.gz, .tar.lz4)
const compressions = new Set(["gz", "bz2", "xz", "lz4", "zst", "lzma", "z", "lz"]);

// The name the file `a` is saved by, offered by the dialog: its own without its folders (its
// serial without one); ".incomplete" before its extension unless it is whole, so the type
// stays seen by its programs: trigger.incomplete.tar.lz4
export function saveName(a) {
    const name = a.name ? a.name.replace(/^.*[\\/]/, "") : `file-${a.serial ?? a.id}`;
    if (a.state === "complete") return name;
    const parts = name.split(".");
    // parts[0] is the name before its first dot: empty for ".profile"
    let stem = parts.length - 1;
    if (stem < 1 || (stem === 1 && parts[0] === "")) return `${name}.incomplete`;
    if (stem > 1 && compressions.has(parts[stem].toLowerCase())) stem--;
    if (stem === 1 && parts[0] === "") return `${name}.incomplete`;
    return [...parts.slice(0, stem), "incomplete", ...parts.slice(stem)].join(".");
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
