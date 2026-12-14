//! What the header of each table of a document says of its numbers (backend.viewCounts). Free of Sciter; tests:
//! tests/js/view-counts.test.mjs. A note is drawn in one line by the table, which measures a text of ASCII alone fast (a
//! monospace font, no cache): the digits are grouped by a plain space, a part of the whole is "/", not a word.
import { tr } from "./i18n/i18n.js";
import { groupDigits } from "./file-info.js";

const digits = n => groupDigits(n, " ");

// `part` / `whole`, after a comma the whole percent of them: the fraction dropped, "< 1%" for a part under one; none of nothing.
// Each a whole text: a language orders the number, the sign and the comma its own way
function share(part, whole) {
    const values = { shown: digits(part), total: digits(whole) };
    if (!whole) return tr("{shown} / {total}", values);
    const percent = Math.floor(part * 100 / whole);
    if (part && !percent) return tr("{shown} / {total}, < 1%", values);
    return tr("{shown} / {total}, {percent}%", { ...values, percent });
}

// The main table: every message, or how many of them the filter shows
export function mainNote(counts) {
    if (!counts) return "";
    return counts.filtered ? share(counts.shown, counts.total) : tr("Total: {count}", { count: digits(counts.total) });
}

// The search table: how many of the rows of the main table are listed in it; "" without a search and anchored messages (listed
// there too)
export function searchNote(counts) {
    if (!counts || (!counts.searched && !counts.found)) return "";
    return share(counts.found, counts.shown);
}
