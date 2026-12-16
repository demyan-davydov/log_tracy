// The status views of a document panel and the progress under its tables, see
// source/ui/main_view_fsm.d and source/ui/search_view_fsm.d. A view without
// content (a cancel, a failure, a search waiting for the log view) covers its
// table with a status view (an element of .status-view): a title and the line
// under it, no progress, no Cancel. An operation filling a table (a filter, a
// search) shows its progress and Cancel in the strip under it (.view-progress),
// the table showing what it found so far: never over it (pane-state.js tableStep).
// The strips of a table go in the order they began, the one that runs on top
// (stackStrip); one that waits for the sort by time has no bar.

import { tr } from "./i18n/i18n.js";

export function percent(progress) {
    return Math.round(progress * 100);
}

// The title of the view of a log that can't be read any more: of a file, or of a stream
export function lostTitle(stream) {
    return stream ? tr("The stream is no longer available") : tr("The file is no longer available");
}

// The main view: the texts of each status covering the table (but the lost
// file, a view of its own) and of each operation filling it
export const mainViewStatus = {
    // The status over the table: its title, and the line under it (what the
    // user can do, or the error)
    covers: {
        loadFailed: {
            title: (vm) => vm.stream ? tr("Failed to read the stream") : tr("Failed to load the file"),
            detail: (vm) => vm.error || "",
        },
        filterCancelled: {
            title: () => tr("Filter cancelled"),
            detail: () => tr("Change or clear the filters to show messages again"),
        },
        filterFailed: { title: () => tr("Filter failed"), detail: (vm) => vm.error || "" },
        // A stream with no record: the server is not there or is silent; for one had from a port
        // (udp, serial: vm.byPort), the port can't be opened yet, or nothing is sent to it
        streamConnecting: {
            title: (vm) => vm.byPort ? tr("Opening the port...") : tr("Connecting..."),
            detail: (vm) => vm.byPort
                ? tr("The port is tried again until it opens")
                : tr("The connection is tried again until it succeeds"),
        },
        // A stream with no record whose bytes can't be kept (its spool can't be written)
        streamUnkept: {
            title: () => tr("The stream can't be kept"),
            detail: () => tr("Close the tab and open the stream again"),
        },
        streamWaiting: {
            title: () => tr("Waiting for the first message..."),
            detail: (vm) => vm.byPort ? tr("The port is open, no complete message yet")
                : tr("Connected, no complete message yet"),
        },
    },
    // The text of the progress under the table
    progress: {
        // One that waits for the sort by time (vm.waiting): no share yet, the strip has no bar
        filtering: (vm) => vm.waiting ? tr("Filtering: waiting") : tr("Filtering... {percent}%", { percent: percent(vm.progress) }),
    },
};

// The search view: likewise
export const searchViewStatus = {
    covers: {
        waitingForView: { title: () => tr("Waiting for the log view...") },
        searchCancelled: { title: () => tr("Search cancelled"), detail: () => tr("Run the search again to see results") },
        searchFailed: { title: () => tr("Search failed"), detail: (vm) => vm.error || "" },
        sourceLost: { title: (vm) => lostTitle(vm.stream) },
    },
    progress: {
        searching: (vm) => vm.waiting ? tr("Searching: waiting") : tr("Searching... {percent}%", { percent: percent(vm.progress) }),
    },
};

// Shows a strip of progress under a table (an element of .view-progress), or hides it. The strips of a table are
// siblings in one box under it, in the order they began (rule 21a of .ai/rules/ux.md): one shown goes under those
// shown before it, but above one that waits (`waiting`: it waits for the one that runs, shown first when this one's
// strip comes after a delay). One shown is marked first: waiting or not, with a bar or not (no share known: its text
// takes the room, its Cancel at the right as in the other strips); the marks of one hidden are none
export function stackStrip(strip, shown, { waiting = false, bar = true } = {}) {
    if (shown) markStrip(strip, waiting, bar);
    if (shown && strip.style.display === "none") {
        const parent = strip.parentElement;
        let waiting = null;
        for (let i = 0; i < parent.children.length && !waiting; ++i) {
            const other = parent.children[i];
            if (other !== strip && other.style.display !== "none" && other.hasAttribute("waiting")) waiting = other;
        }
        parent.insertBefore(strip, waiting);
    }
    strip.style.display = shown ? "" : "none";
}

function markStrip(strip, waiting, bar) {
    if (waiting) strip.setAttribute("waiting", "");
    else strip.removeAttribute("waiting");
    if (bar) strip.removeAttribute("nobar");
    else strip.setAttribute("nobar", "");
    strip.$("progress").style.display = bar ? "" : "none";
}

// Fills the progress of a table (an element of .view-progress, under a table
// that shows what an operation found so far) with the view `vm` as `status`
// (mainViewStatus, searchViewStatus) tells it: its text and progress; its Cancel is always there. A status with no
// text shows its name
export function showProgress(strip, vm, status) {
    const text = status.progress[vm.status];
    strip.$(".view-progress-text").innerText = text ? text(vm) : vm.status;
    strip.$("progress").value = percent(vm.progress ?? 0);
}

// How stackStrip marks the strip of the view `vm` of a filter or a search: one that waits for the sort by time
// (vm.waiting) waits, with no bar
export function progressMarks(vm) {
    return { waiting: !!vm.waiting, bar: !vm.waiting };
}

// Fills a status view (an element of .status-view) with the view `vm` as
// `status` tells it: its title (its name if it has none) and the line under it
export function showStatus(view, vm, status) {
    const cover = status.covers[vm.status];
    view.$(".status-title").innerText = cover ? cover.title(vm) : vm.status;
    const detailText = cover?.detail ? cover.detail(vm) : "";
    const detailView = view.$(".status-detail");
    detailView.innerText = detailText;
    // Not left to .status-detail:empty: Sciter doesn't restyle it when the
    // text changes, only on the next state change (a click on the panel)
    detailView.style.display = detailText ? "block" : "none";
}
