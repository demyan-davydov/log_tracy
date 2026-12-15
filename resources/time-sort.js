//! The sort of a log by time as the window shows it: the items of the menu of a tab (Sort by Time, Show in File
//! Order), whether the wait is shown and what it says, the message of a change that could not be done. Sciter-free;
//! the state is backend.timeSortState, the end onOrderChangeEnded (source/ui/order_json.d). Tests:
//! tests/js/time-sort.test.mjs.
import { tr } from "./i18n/i18n.js";

// How long a change of the order may take before its wait is shown, in ms (a trial value)
export const orderDialogDelay = 300;

// How long the notice of a change that could not be done stays, in ms (a trial value)
export const orderEndNoticeMs = 6000;

// The two items of the menu of a tab for `state` (backend.timeSortState): { order ("byTime" | "file", as the state
// names it), label, current (the order shown, drawn bold as the format a log is open in), enabled, why (off: the reason,
// shown as its tooltip; "" if on) }. None for no state (no log open), nor for a log that never can be sorted (a stream, no
// Time column) or is lost (rule 5 of ux.md: what can't be used is hidden)
export function orderMenuItems(state) {
    if (!state || ["stream", "noTimeColumn", "lost"].includes(state.unavailable)) return [];
    const why = state.unavailable === "loading" ? tr("Loading...")
        : state.unavailable === "noTimeRead" ? tr("No record has a time") : "";
    const enabled = state.unavailable === "none";
    return [
        { order: "byTime", label: tr("Sort by Time"), current: state.shown === "byTime", enabled, why },
        { order: "file", label: tr("Show in File Order"), current: state.shown === "file", enabled, why },
    ];
}

// The title of the wait of the change under way in `state`: the item it was asked by
export const orderWaitTitle = state => state?.asked === "file" ? tr("Show in File Order") : tr("Sort by Time");

// The share of the change under way in `state` its bar shows, 0..1; null where none is known (it waits, or goes back
// to the order of the file): the bar runs with no end
export const orderWaitShare = state => typeof state?.done === "number" ? state.done : null;

// Whether a change of the order is under way for `state`: its wait is to be shown (or stay)
export function orderChanging(state) {
    return !!state && state.phase !== "none";
}

// What the wait says for `state` of a change under way
export function orderWaitText(state) {
    if (state?.phase === "waitsForViews") {
        if (state.waitsFor === "filter") return tr("Waiting for the filter to finish...");
        if (state.waitsFor === "search") return tr("Waiting for the search to finish...");
        return tr("Waiting for the log...");
    }
    return state?.asked === "file" ? tr("Showing in file order...") : tr("Sorting by time...");
}

// The notice for the user of a change that ended `end` (onOrderChangeEnded): null when there is none to say
// (shown, cancelled: the user did it or the tab tells a lost file)
export function orderEndMessage(end) {
    switch (end) {
    case "tooBig": return tr("The log is too big to sort by time.");
    case "noMemory": return tr("Not enough memory to sort by time.");
    case "noTimes": return tr("No record of the log has a time.");
    default: return null;
    }
}
