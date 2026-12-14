// What the Summary of the File Info page of a document shows: its file, its size and how many
// records it has, the format it was opened with, the FIBEX it is decoded by, and
// what of a stream's log its ring let go (droppedText, for any place). Sciter-free; tests: tests/js/file-info.test.mjs.
import { tr, trn } from "./i18n/i18n.js";

// `n` with its digits grouped by three, by a no-break space: read the same in
// every language (Sciter draws no narrow one, U+202F). `separator`: another one
export function groupDigits(n, separator = "\u00a0") {
    return String(n).replace(/\B(?=(\d{3})+$)/g, separator);
}

// A size of `bytes` for people: in bytes below a kilobyte, otherwise in the
// largest unit of 1024 it reaches, with one decimal
export function sizeText(bytes) {
    if (bytes < 1024)
        return trn("{count} byte", "{count} bytes", bytes, { count: groupDigits(bytes) });
    // Each a literal for scripts/utils/i18n-extract
    const units = [
        (size) => tr("{size} KB", { size }),
        (size) => tr("{size} MB", { size }),
        (size) => tr("{size} GB", { size }),
        (size) => tr("{size} TB", { size }),
    ];
    let value = bytes / 1024;
    let unit = 0;
    // By the value shown: 1023.96 KB is shown as 1.0 MB, not 1024.0 KB
    while (Number(value.toFixed(1)) >= 1024 && unit < units.length - 1) {
        value /= 1024;
        unit++;
    }
    return units[unit](value.toFixed(1));
}

// What of the log of `info` (backend.documentInfo) is gone, null if nothing: the ring of a stream
// let its head go. "N earlier records removed" by its first record left; a log opened anew over such
// a capture counts its records from 0, so it tells only that some went, however many went since.
// Said after the size and the records kept, a text of its own (the Size row puts the separator of its
// line before it)
export function droppedText(info) {
    if (info?.openedTrimmed) return tr("earlier records removed");
    if (!(info?.firstRecord > 0)) return null;
    return trn("{count} earlier record removed", "{count} earlier records removed", info.firstRecord,
        { count: groupDigits(info.firstRecord) });
}

// The Summary of the page for `info` of backend.documentInfo ({name, path, stream,
// format, bytes, records, firstRecord, openedTrimmed, descriptions}, null if the document isn't open),
// two lines with no labels, the values tell what they are: the path (a stream's address) on the first;
// on the second `size` (and the records kept), `dropped` (droppedText, its own element), `format`
// ({name, current, detected} to open the log anew in another; null for a log with no format, its file
// lost) and `fibex` ({value, descriptions}, descriptionsPart) for a log that takes a FIBEX. null if the
// document isn't open. The name is not repeated: the tab of the document shows it, the path ends with
// it. `status`: of the main view (source/ui/main_view_fsm.d); while the file loads the records are
// those found so far, after a failed load those of the part loaded
export function fileSummary(info, status) {
    if (!info) return null;
    const count = groupDigits(info.records);
    const all = trn("{count} record", "{count} records", info.records, { count });
    const records = status === "loadingFile" ? tr("{records}, loading...", { records: all })
        : status === "loadFailed" ? tr("{records}, not loaded completely", { records: all })
        : all;
    const dropped = droppedText(info);
    return {
        path: info.path,
        size: `${sizeText(info.bytes)} · ${records}`, // of what is kept
        dropped: dropped && `· ${dropped}`, // an element of its own after the size
        format: info.format ? { name: info.format, current: info.formatId, detected: info.detectedId } : null,
        fibex: info.descriptions ? descriptionsPart(info.descriptions) : null,
    };
}

// The FIBEX part of `d` ({taken, folder, choice, read, reading, problem}): its value
// is what the log is decoded by, else the FIBEX remembered for it (muted: not
// decoded by), else none; descriptions: {kind ("file", "folder" of the one
// taken, else ""), muted, note (a read going on, or why one failed), error (the
// note is a failure), canUnload (something to drop: a FIBEX, a read, a note)}
function descriptionsPart(d) {
    const shown = d.taken || d.choice;
    const note = d.reading ? (d.read === shown ? tr("Reading...") : tr("Reading {path}...", { path: d.read }))
        : d.problem;
    return {
        value: shown || tr("None"),
        descriptions: {
            kind: !d.taken ? "" : d.folder ? tr("folder") : tr("file"),
            muted: !d.taken,
            none: !shown, // nothing to show: "None", in italics
            note,
            error: !d.reading && !!d.problem,
            hasPath: !!shown, // a FIBEX to show: its × is on the line
            canUnload: !!(shown || d.reading || d.problem), // drops a note of a failed load too
        },
    };
}
