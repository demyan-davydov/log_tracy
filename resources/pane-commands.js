// The flows of the commands of a document panel (document-pane.js and its parts), free of
// Sciter: what the backend and the dialogs are asked comes in as functions.
// Tests: tests/js/pane-commands.test.mjs.
import { tr, trn } from "./i18n/i18n.js";
import { allFiles } from "./file-types.js";
import { lostTitle } from "./status-view.js";
import { makeChip } from "./search-query.js";

// ── Search ───────────────────────────────────────────────────────────────────
// The query is committed only by Enter or the Search button; editing it doesn't
// touch the results, the toolbar just shows that what's typed isn't what the
// results were found by (searchPending). See docs/stories/advanced-search.md.
// Search: { committed: JSON of the chips the shown results were found by }

export const noSearch = Object.freeze({ committed: "[]" });

// Runs the search for `chips`: an invalid regex is refused here (firstError()
// -> its error, "" if none), the rest by the backend (start(chips) -> its error,
// "" if the search started). The backend gets each chip with its match color
// (colors(): by the place of the chip), which colors what the chip finds; the
// colors are no part of the committed query (kept beside it, for a rerun).
// @returns { search: committed now, started, message: for the toolbar, "" if none }
export function runSearch(search, chips, colors, firstError, start) {
    let error = firstError();
    let ran = [];
    if (!error) {
        const shades = colors();
        ran = chips.map((chip, i) => shades[i] ?? i);
        error = start(chips.map((chip, i) => ({ ...chip, color: ran[i] })));
    }
    if (error) return { search, started: false, message: tr("Search error: {error}", { error }) };
    return { search: Object.freeze({ committed: JSON.stringify(chips), colors: ran }), started: true, message: "" };
}

// The query of `search` (the one the results were found by) run again, in the colors it ran
// with, for a document opened anew over the same log (its first bytes told another format).
// `start` as of runSearch. Returns { search, message } as runSearch does, noSearch if no query
// was run or it doesn't start any more
export function rerunSearch(search, start) {
    if (!searchActive(search)) return { search: noSearch, message: "" };
    const run = runSearch(noSearch, JSON.parse(search.committed), () => search.colors ?? [], () => "", start);
    return { search: run.search, message: run.message };
}

// The search a Cancel left when it dropped one that waited for the sort: `kept` is its chips as the backend tells
// them (backend.cancelSearchView), each with its color. @returns { search: as runSearch commits it, chips: for the
// editor, in the colors their matches are shown in }
export function keptSearch(kept) {
    if (kept.length === 0) return { search: noSearch, chips: [] };
    const query = kept.map(chip => makeChip(chip.text, chip));
    const colors = kept.map(chip => chip.color);
    return { search: Object.freeze({ committed: JSON.stringify(query), colors }),
        chips: query.map((chip, i) => ({ ...chip, color: colors[i] })) };
}

// Whether the chips typed aren't those the results were found by
export function searchPending(search, chips) {
    return JSON.stringify(chips) !== search.committed;
}

// Whether a query is run (the mark of the Search tab), whatever it found
export function searchActive(search) {
    return search.committed !== noSearch.committed;
}

// ── Rules ────────────────────────────────────────────────────────────────────

// Edits a rule: open(values, error) shows the editor (-> what it closes with,
// null if cancelled), apply(result) gives it to the backend (-> its error, ""
// if taken). A rule the backend refuses (e.g. an invalid regular expression)
// opens the editor again with what was typed and the error.
// @returns true if the rule was applied, false if the editor was cancelled
export function editRule(values, open, apply) {
    let error = "";
    for (;;) {
        const result = open(values, error);
        if (!result) return false;
        error = apply(result);
        if (!error) return true;
        values = result;
    }
}

// ── Filter files ─────────────────────────────────────────────────────────────
// A filter file of Log Tracy (.logfilter) for any log, a .dlf for a log that can take one (canDlf of the filters of the document).

// The types of files the dialog to load a filter offers: [[name, patterns], ...]
export function filterFilesToLoad(canDlf) {
    const native = [tr("Log Tracy Filters"), "*.logfilter"];
    return canDlf
        ? [[tr("Filter Files"), "*.logfilter;*.dlf"], native, [tr("dlt-viewer Filters"), "*.dlf"], allFiles()]
        : [native, allFiles()];
}

// The dialog to export a set whose file (loaded from or exported to last) is
// `fileName` ("" if none): { caption, extension, types, path (absent: none) }
export function filterExportDialog(canDlf, fileName) {
    // The kind of its file is offered first; a .dlf only where the log takes one
    const dlf = canDlf && /\.dlf$/i.test(fileName);
    const native = [tr("Log Tracy Filters"), "*.logfilter"];
    const dlt = [tr("dlt-viewer Filters"), "*.dlf"];
    const kinds = !canDlf ? [native] : dlf ? [dlt, native] : [native, dlt];
    const dialog = { caption: tr("Export Filter"), extension: dlf ? "dlf" : "logfilter", types: [...kinds, allFiles()] };
    // Without its extension: the dialog adds it itself (name.dlf.dlf otherwise)
    if (fileName) dialog.path = fileName.replace(/\.(dlf|logfilter)$/i, "");
    return dialog;
}

// ── A copy of the log table ──────────────────────────────────────────────────

// What the user is told when the limit of a copy cut it: { copied, total } rows; part: only the beginning of the first of them
// was taken, longer than a copy by itself
export function copyCutText({ copied, total, part }) {
    if (part && total > 1) return tr("Copied only the beginning of the first of {total} rows: a copy holds at most a million characters", { total });
    if (part) return tr("Copied only the beginning of the row: a copy holds at most a million characters");
    return tr("Copied {copied} of {total} rows: a copy holds at most a million characters", { copied, total });
}

// ── Anchors ──────────────────────────────────────────────────────────────────

// What the user is told when the backend refused an anchor: its answer
// { refused: "limit" | "unavailable" | "gone" | null, max, stream }; "" if it wasn't refused
export function anchorRefusalText(answer) {
    if (answer.refused === "limit") return trn("{n} anchor at most", "{n} anchors at most", answer.max);
    if (answer.refused === "gone") return tr("The message was removed with the earlier records");
    if (answer.refused === "unavailable") return lostTitle(answer.stream);
    return "";
}
