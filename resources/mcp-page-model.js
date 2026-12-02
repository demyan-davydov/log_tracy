// What the MCP Server page shows (docs/stories/mcp.md, «Этап 9»), without
// Sciter (tests/js): the summary of the server, which view the page has, how a
// session is named and what it says of itself, which session stays selected.
// The state, settings and sessions are those of backend.mcpState().
import { tr, trn } from "./i18n/i18n.js";

// The summary line: { text, failed (said in the error color) }. Whole texts
// joined by "·", each translated as it is. Not whether the app state is shared:
// its switch is right under the line
export function summaryOf(state, settings) {
    if (!state?.enabled) return { failed: false, text: tr("Server off: AI clients can't connect") };
    if (!state.running) return { failed: true, text: tr("Server not running: {error}", { error: state.error ?? "" }) };
    const threads = settings?.agentThreads;
    const parts = [
        tr("Server running"), // no port: clients find it themselves (--mcp)
        Number.isInteger(threads) ? tr("threads: {count}", { count: threads })
            : threads === "max" ? tr("threads: all cores") : tr("threads: half of the cores"),
        settings?.agentPriority === "normal" ? tr("priority: normal") : tr("priority: low"),
    ];
    return { failed: false, text: parts.join(" · ") };
}

// What the page shows under the summary: "summary" (nothing more: the server
// is off or failed, no session to see), "empty" (it runs, no session yet),
// "sessions"
export function pageKind(state, sessions) {
    if (sessions.length) return "sessions";
    return state?.enabled && state.running ? "empty" : "summary";
}

// The name of a session: its client and version, else its number
export function sessionTitle(session) {
    if (!session.client) return tr("Session {number}", { number: session.number });
    return session.clientVersion ? `${session.client} ${session.clientVersion}` : session.client;
}

// What a session says of itself: { ended, text }
export function sessionStatus(session) {
    switch (session.end) {
        case "client": return { ended: true, text: tr("The client disconnected") };
        case "idle": return { ended: true, text: tr("Ended: no requests for an hour") };
        case "user": return { ended: true, text: tr("Ended by you") };
        case "server": return { ended: true, text: tr("Ended: the server stopped") };
    }
    return {
        ended: false, text: session.calls
            ? trn("{n} call running", "{n} calls running", session.calls) : tr("Waiting for the client")
    };
}

// The number of the session selected once the sessions `before` are `after`:
// `selected` while it is there; when it went, the one after it, or the one
// before if it was the last; the first if none was selected; null if none
export function selectedAfter(before, after, selected) {
    if (!after.length) return null;
    if (selected === null || selected === undefined) return after[0].number;
    if (after.some(s => s.number === selected)) return selected;
    const index = before.findIndex(s => s.number === selected);
    const next = before.slice(index + 1).find(s => after.some(a => a.number === s.number));
    if (next) return next.number;
    return after[after.length - 1].number;
}

// ── Findings and the journal (docs/stories/mcp.md, «Этап 10») ──────────────

// Why a finding leads nowhere now ("jump" of backend.mcpSession), null if it
// leads to its records
export function findingReason(jump) {
    switch (jump) {
        case "formatDiffers": return tr("Its tab reads the file in another format");
        case "fileChanged": return tr("The log changed since the AI read it");
        case "fileMissing": return tr("File not found");
        case "streamClosed": return tr("The stream was closed or reopened");
        case "trimmed": return tr("Removed with the earlier records");
    }
    return null;
}

// The intervals of the records of a finding left of a stream whose records
// before `firstRecord` were removed (0: each is there): { records, count }
export function recordsLeft(records, firstRecord) {
    const left = records.filter(([, last]) => last >= firstRecord)
        .map(([first, last]) => [Math.max(first, firstRecord), last]);
    return { records: left, count: left.reduce((sum, [first, last]) => sum + last - first + 1, 0) };
}

// The records of a finding as links: the intervals shown, each { first, last }
// (each end a link of its own), and how many intervals more are not shown
export function recordLinks(records, max = 8) {
    const parts = records.slice(0, max).map(([first, last]) => ({ first, last }));
    return { parts, more: records.length - parts.length };
}

// A call of the journal: { time (HH:MM:SS of its start), state (how it ended, or
// that it runs), failed }. `took` in ms
export function callText(call) {
    const at = new Date(call.started);
    const time = [at.getHours(), at.getMinutes(), at.getSeconds()].map(n => String(n).padStart(2, "0")).join(":");
    switch (call.state) {
        case "running": return { time, state: tr("running…"), failed: false };
        case "cancelled": return { time, state: tr("cancelled"), failed: false };
        case "failed": return { time, state: call.error ?? "", failed: true };
    }
    const state = call.took < 1000 ? tr("{ms} ms", { ms: call.took })
        : tr("{seconds} s", { seconds: (call.took / 1000).toFixed(1) });
    return { time, state, failed: false };
}

// What a jump to the record `record` does with the main view of its log now:
// "go" (its row), "hidden" (filtered out: the row Go to Message lands on),
// "wait" (not loaded, or not filtered yet), "missing" (the log has no such
// record), "trimmed" (it was removed with the head of the stream), "drop" (the view shows no rows: failed, cancelled, lost). A record
// not in the view is told hidden or missing only once the view is ready.
// status - of the main view; tableShown - its table shows rows; exact - the
// row of the record, null if none; records - loaded so far and not removed,
// from firstRecord on (not 0 for a stream whose head went)
export function findingJumpStep({ status, tableShown, exact, records, firstRecord = 0 }, record) {
    if (!["ready", "loadingFile", "filtering"].includes(status)) return "drop";
    if (!tableShown) return "wait";
    if (record < firstRecord) return "trimmed";
    if (exact !== null && exact !== undefined) return "go";
    if (status !== "ready") return "wait";
    return record < firstRecord + records ? "hidden" : "missing";
}

// The notice of a jump that didn't land on its record: "hidden", "missing", "trimmed",
// a refusal of backend.goToMcpFinding ("gone", a jump of findingReason)
export function jumpNotice(step, record) {
    switch (step) {
        case "hidden": return tr("Record {n} is hidden by the filters", { n: record });
        case "missing": return tr("The log has no record {n}", { n: record });
        case "trimmed":
            if (record === null) break; // the whole finding
            return tr("Record {n} was removed with the earlier ones", { n: record });
        case "gone": return tr("The finding is gone");
    }
    return findingReason(step) ?? "";
}

// ── The page made anew ─────────────────────────────────────────────────────

// The selector that finds what had the focus once the page is made anew, null
// if it is none of its parts: `classes` of the element focused, the number of
// its `finding`, the `number` of the session of its row
export function focusSelector(classes, { finding, number }) {
    if (classes.includes("mcp-finding")) return `.mcp-finding[finding="${finding}"]`;
    if (classes.includes("mcp-forget")) return `.mcp-session-row[number="${number}"] .mcp-forget`;
    const known = ["mcp-sessions", "mcp-share-switch", "mcp-configure", "mcp-connect", "mcp-end"]
        .find(name => classes.includes(name));
    return known ? "." + known : null;
}

// When the page is made anew: for other content than it shows (a text that
// tells one from another), and never while a mouse button is down on it: the
// element pressed would be gone and its click lost
export class PageRenders {
    shown = null; // the content on the page
    pressing = false;
    waiting = false; // other content came during the press

    // `content` is what the page is to show; true: make it anew now
    needed(content) {
        this.waiting = this.pressing && content !== this.shown;
        if (content === this.shown || this.pressing) return false;
        this.shown = content;
        return true;
    }

    press() {
        this.pressing = true;
    }

    // The press ended; true if other content waits for it
    release() {
        const waited = this.waiting;
        this.pressing = this.waiting = false;
        return waited;
    }
}
