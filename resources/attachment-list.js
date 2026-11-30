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
    return tr("{received} of {packets} packets, {percent}%", {
        received: groupDigits(a.received),
        packets: groupDigits(a.packets),
        percent: Math.floor(a.received * 100 / a.packets), // 100 only once all came
    });
}

// The row of the file `a` of backend.attachments: {id, name (without its folders), path (as the
// writer gave it), unnamed (its start is not in the log), size (null if unknown), state, progress
// (progressText), date, record, lastRecord (its first and last messages)}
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
