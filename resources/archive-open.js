//! The archives being opened, from the script's side: which are listed in the background, how their
//! files are to be opened (as the archive was: by the format picked for it, or as each was last time),
//! and what to do once a listing ended: one log opened at once, the user chooses of more, a failure
//! told as that of a file. Sciter-free; tests: tests/js/archive-open.test.mjs.

// How long the listing of an archive goes before its window of progress shows (ms): a zip, a tar is
// listed sooner and shows none
export const listingDialogDelay = 300;

export class ArchiveOpenings {
    #formats = new Map(); // archive → the format its files are opened in: null as each was last time

    // The archive at `archive` (the path the backend told) is listed: opened with `formatId`
    // (openFileAs: "" detects again) or null (openFile). Opened again while it is listed, its files are
    // opened the way it was opened last. Returns whether its window of progress is to be shown later:
    // not if it is listed already, the first one's window then shows it
    started(archive, formatId) {
        const first = !this.#formats.has(archive);
        this.#formats.set(archive, formatId);
        return first;
    }

    // Its listing ended, `told` as onArchiveListed tells it: { archive, and files, or cancelled, or
    // failure }. Returns what to do: { kind: "failure", failure }, { kind: "open", files, formatId }
    // (one log: opened at once), { kind: "choose", files, formatId } (more: the user chooses), or
    // { kind: "none" } (cancelled, or nothing to open)
    ended(told) {
        const formatId = this.#formats.has(told.archive) ? this.#formats.get(told.archive) : null;
        this.#formats.delete(told.archive);
        if (told.failure) return { kind: "failure", failure: told.failure };
        const files = told.files || [];
        if (files.length === 1) return { kind: "open", files, formatId };
        if (files.length > 1) return { kind: "choose", files, formatId };
        return { kind: "none" };
    }
}
