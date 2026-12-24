// What the Summary of the File Info page of a document shows: its file, the time range of its log, its
// size and how many records it has, the format it was opened with, the FIBEX it is decoded by, and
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

// The parts of a duration of `ms` milliseconds as people say it: its largest unit of days, hours, minutes
// and seconds and at most the two after it, a unit of zero left out, each { count, unit: "d", "h", "min"
// or "s" }; none if it is less than a second. The texts are of whoever shows it (durationText)
export function durationParts(ms) {
    const units = [[86_400_000, "d"], [3_600_000, "h"], [60_000, "min"], [1000, "s"]];
    const first = units.findIndex(([length]) => ms >= length);
    if (first < 0) return [];
    const parts = [];
    let rest = ms;
    for (const [length, unit] of units.slice(first, first + 3)) {
        const count = Math.floor(rest / length);
        rest -= count * length;
        if (count > 0) parts.push({ count, unit });
    }
    return parts;
}

// A duration of `ms` milliseconds for people (durationParts): "1 d 15 h 35 min", "2 h 5 s"; what is less
// than a second is said so
export function durationText(ms) {
    // Each a literal for scripts/utils/i18n-extract
    const texts = {
        d: (count) => tr("{count} d", { count }),
        h: (count) => tr("{count} h", { count }),
        min: (count) => tr("{count} min", { count }),
        s: (count) => tr("{count} s", { count }),
    };
    const parts = durationParts(ms);
    return parts.length ? parts.map(p => texts[p.unit](p.count)).join(" ") : tr("less than a second");
}

// The time range of a log, `range` of backend.timeRange ({from, to, ms, inOrder?}), as the Summary shows it:
// the earliest and the latest time and the duration between them, the one time alone when they are the
// same and nothing is between them (a log without dates may come to the same time of another day); null if it
// isn't known. `inOrder` (absent while the time summary doesn't tell it) adds a last piece that never breaks,
// "times in order" or "times out of order". A time keeps its date and its time of day on one line: a no-break
// space between them, the line wraps only at the separators
export function timeRangeText(range) {
    if (!range) return null;
    const whole = (time) => time.replaceAll(" ", "\u00a0");
    const order = typeof range.inOrder !== "boolean" ? null
        : whole(range.inOrder ? tr("times in order") : tr("times out of order"));
    const times = range.from === range.to && !range.ms ? whole(range.from)
        : `${whole(range.from)} — ${whole(range.to)} · ${durationText(range.ms)}`;
    return order ? `${times} · ${order}` : times;
}

// What of the log of `info` (backend.documentInfo) is gone, null if nothing: the ring of a stream
// let its head go. "N earlier records removed" by its first record left; a log opened anew over such
// a capture counts its records from 0, so it tells only that some went, however many went since.
// Said after the size and the records kept, a text of its own, with no separator of the line
export function droppedText(info) {
    if (info?.openedTrimmed) return tr("earlier records removed");
    if (!(info?.firstRecord > 0)) return null;
    return trn("{count} earlier record removed", "{count} earlier records removed", info.firstRecord,
        { count: groupDigits(info.firstRecord) });
}

// What is wrong with the log of `info` (backend.documentInfo) though it was read whole, null if nothing: its bytes aren't
// those once put in the archive (their checksum differs). For the strip under the table and the Summary
export function damageText(info) {
    return info?.damaged ? tr("The archive is damaged: some records may be wrong") : null;
}

// The Summary of the page for `info` of backend.documentInfo ({name, path, stream,
// format, bytes, records, firstRecord, openedTrimmed, damaged, descriptions}, null if the document isn't open),
// lines with no labels, the values tell what they are: the path (a stream's address) on the first; on the
// second, its pieces separated by commas (each ends with its own, so none starts a wrapped line), `size`
// (and the records kept), `dropped` (droppedText, its own element), `format`
// ({name, current, detected, unfit} to open the log anew in another; null for a log with no format, its file
// lost) and `fibex` ({value, descriptions}, descriptionsPart) for a log that takes a FIBEX; `damage` (damageText) under
// them; the time
// range of the log comes apart (timeRangeText of backend.timeRange) on the last. null if the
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
    // The comma that ends the size part, if a piece follows it on the line
    const next = info.format || info.descriptions ? "," : "";
    return {
        path: info.path,
        size: `${sizeText(info.bytes)}, ${records}${dropped ? "," : next}`, // of what is kept
        dropped: dropped && `${dropped}${next}`, // an element of its own after the size
        format: info.format ? { name: info.format, current: info.formatId, detected: info.detectedId, unfit: info.unfit ?? [] } : null,
        fibex: info.descriptions ? descriptionsPart(info.descriptions) : null,
        damage: damageText(info),
    };
}

// The FIBEX part of `d` ({taken, folder, leftOut, choice, read, reading, problem}): its value
// is what the log is decoded by, else the FIBEX remembered for it (muted: not
// decoded by), else none; descriptions: {kind ("file", "folder" of the one
// taken, else ""), muted, notes (lines under it, {text, look}: "incomplete", the files of the folder taken
// that were left out; "", a read going on; "error", why one failed), canUnload (something to drop: a FIBEX, a read,
// a failed one)}
function descriptionsPart(d) {
    const shown = d.taken || d.choice;
    const notes = [];
    if (d.leftOut) notes.push({ text: d.leftOut, look: "incomplete" });
    if (d.reading) notes.push({ text: d.read === shown ? tr("Reading...") : tr("Reading {path}...", { path: d.read }), look: "" });
    else if (d.problem) notes.push({ text: d.problem, look: "error" });
    return {
        value: shown || tr("None"),
        descriptions: {
            kind: !d.taken ? "" : d.folder ? tr("folder") : tr("file"),
            muted: !d.taken,
            none: !shown, // nothing to show: "None", in italics
            notes,
            hasPath: !!shown, // a FIBEX to show: its × is on the line
            canUnload: !!(shown || d.reading || d.problem), // drops a note of a failed load too
        },
    };
}
