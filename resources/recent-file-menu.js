// The menu of a file of the recent list, or of a recent folder (the "⋮" button of its row): its
// commands, which of them apply to it. The labels are the script's.
// Tests: tests/js/recent-file-menu.test.mjs.

// [{ command, enabled }] for a file { exists, opened, stream } of backend.recentFiles()
// in the order shown; Remove is last, apart from the others, and an open file
// has none (it would be listed again at once), nor is it reopened from here: its tab has
// that. Open as is for a file that is there and was not refused by the system: the format
// is not what stops a file from opening then
// (`failureKind`: why the file failed to open, if it did: "system", "unrecognized", "unreadable")
export function recentFileMenu({ exists, opened, failureKind, stream }) {
    const items = [
        // A stream has no folder to show it in: not there at all
        ...(stream ? [] : [{ command: "show-in-folder", enabled: exists }]),
        { command: "copy-path", enabled: true },
        { command: "open-as", enabled: exists && !opened && failureKind !== "system" },
    ];
    if (!opened) items.push({ command: "remove", enabled: true });
    return items;
}

// The same for a folder { exists } of backend.recentFolders()
export function recentFolderMenu({ exists }) {
    return [
        { command: "show-in-folder", enabled: exists },
        { command: "copy-path", enabled: true },
        { command: "remove", enabled: true },
    ];
}

// Whether a recent folder is opened (by a click, Enter), listed as found or not (`listed`): one not found may have come
// back since (a drive connected), so it is looked for again (`isThere()`). One found isn't: the disk may be a network
// share that doesn't answer, and it would hold the window
export function recentFolderOpens(listed, isThere) {
    return listed || isThere();
}

// Whether a click on a row of the recent files or folders opens it: not when it is on
// the row's "⋮" button or its menu. Sciter may give a click no `target` (seen
// once the list was drawn again under the pointer): where it was is unknown, it
// may have been a command of the menu, so it opens nothing.
export function clickOpensRecent(target) {
    return target != null && !target.closest(".recent-item-menu");
}
