//! The sort of a log by time as the window shows it: the items of the menu of a tab (Sort by Time, Show in File
//! Order), the strip of a change under way under the table (what it says, when it is shown, its poll: OrderWatch), the
//! message of a change that could not be done or moved nothing. Sciter-free;
//! the state is backend.orderState, the end onOrderChangeEnded (source/ui/order_json.d). Tests:
//! tests/js/time-sort.test.mjs.
import { tr } from "./i18n/i18n.js";

// How long a change of the order may take before its strip is shown, in ms (a trial value): a quick one shows none
export const orderStripDelay = 300;

// How often the strip of a change asks its state, in ms (a trial value)
export const orderPollPeriod = 100;

// How long the notice of a change that could not be done stays, in ms (a trial value)
export const orderEndNoticeMs = 6000;

// The two items of the menu of a tab for `state` (backend.orderState): { order ("byTime" | "file", as the state
// names it), label, checked (what is true of the order shown, marked by a check: both for records that go by time
// already), enabled, why (off for a reason: shown as its tooltip; "" if on, or off only for being checked) }. A checked
// item is off. Both off while the log can't be sorted yet or goes by time already, and while a change of the order runs or
// waits (its strip's text says why; its Cancel is on the strip). None for no state (no log open), nor for a log that
// never can be sorted (a stream, no Time column) or is lost (rule 5 of ux.md: what can't be used is hidden)
export function orderMenuItems(state) {
    if (!state || ["stream", "noTimeColumn", "lost"].includes(state.unavailable)) return [];
    const changing = orderStrip(state);
    const why = state.unavailable === "loading" ? tr("Loading...")
        : state.unavailable === "noTimeRead" ? noTime()
        : state.unavailable === "alreadyByTime" ? alreadyByTime()
        : changing ? changing.text : "";
    const byTimeAlready = state.unavailable === "alreadyByTime";
    const item = (order, label) => {
        const checked = state.shown === order || byTimeAlready;
        return { order, label, checked, enabled: state.unavailable === "none" && !changing && !checked, why };
    };
    return [item("byTime", tr("Sort by Time")), item("file", tr("Show in File Order"))];
}

// Whether a change of the order is under way for `state`: its strip is to be shown (or stay)
export function orderChanging(state) {
    return !!state && state.phase !== "none";
}

// The strip under the table of the change under way in `state`: { text, share (0..1 of the sort; null where none is
// known: it waits, or goes back to the order of the file, and the strip has no bar), waiting (for a filter, a search or
// another pass: status-view.js stackStrip puts the one that runs above it) }; null for no change
export function orderStrip(state) {
    if (!orderChanging(state)) return null;
    // One text whatever it waits for (the strip of the filter or the search it waits for is next to it). The way back to
    // the order of the file says so: it isn't a sort
    if (state.phase === "waitsForPass") {
        const text = state.asked === "file" ? tr("Showing in file order: waiting") : tr("Sorting by time: waiting");
        return { text, share: null, waiting: true };
    }
    if (state.asked === "file") return { text: tr("Showing in file order..."), share: null, waiting: false };
    const share = typeof state.done === "number" ? state.done : 0;
    return { text: tr("Sorting by time... {percent}%", { percent: Math.round(share * 100) }), share, waiting: false };
}

// The changes of the order the window watches, one for a document: a change still under way after orderStripDelay
// shows its strip (show(docId, strip)) and polls its state (state(docId): backend.orderState) every orderPollPeriod
// until it ends, hidden then (show(docId, null)); one done sooner shows none. ended: one ended (onOrderChangeEnded)
export class OrderWatch {
    constructor({ state, show, timers = globalThis }) {
        this.state = state;
        this.show = show;
        this.timers = timers;
        this.watched = new Map(); // docId -> { timer, polling }
    }

    // A change of the document `docId` was asked: watched, unless it is already
    watch(docId) {
        if (this.watched.has(docId)) return; // asked again meanwhile: the strip shows the state, whatever was asked
        const watched = { timer: null, polling: false };
        this.watched.set(docId, watched);
        watched.timer = this.timers.setTimeout(() => {
            watched.polling = true;
            watched.timer = this.timers.setInterval(() => this.poll(docId), orderPollPeriod);
            this.poll(docId);
        }, orderStripDelay);
    }

    // A change of `docId` ended: no more to watch, unless another one is under way already (asked right after a Cancel,
    // while the first one wound up)
    ended(docId) {
        if (!orderChanging(this.state(docId))) this.stop(docId);
    }

    // `docId` is watched no more: its strip hidden now, not polled any more
    stop(docId) {
        const watched = this.watched.get(docId);
        if (!watched) return;
        this.watched.delete(docId);
        if (watched.polling) this.timers.clearInterval(watched.timer);
        else this.timers.clearTimeout(watched.timer);
        this.show(docId, null);
    }

    // Asks the state of the change of `docId` and shows its strip; the change over, it stops (the strip hidden)
    poll(docId) {
        const strip = orderStrip(this.state(docId));
        if (strip) this.show(docId, strip);
        else this.stop(docId);
    }
}

// Why there is no order to offer, and what a sort asked of such records says: one text
const alreadyByTime = () => tr("The records are already in time order");
const noTime = () => tr("No record has a time");

// The notice for the user of a change that ended `end` (onOrderChangeEnded): one that could not be done, or a sort that
// moved nothing (inOrder: else the table looks as before it); null when there is none to say (shown, cancelled: the user
// did it or the tab tells a lost file)
export function orderEndMessage(end) {
    switch (end) {
    case "noTimes": return noTime();
    case "inOrder": return alreadyByTime(); // not sorted: the table looks as before
    default: return null;
    }
}
