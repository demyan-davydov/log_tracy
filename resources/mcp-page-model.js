// What the MCP Server page shows (docs/stories/mcp.md, «Этап 9»; docs/stories/mcp-stateless.md, 5d), without
// Sciter (tests/js): the summary of the server, which view the page has, the clients that called, the list on the
// left (the findings, the investigations, the calls outside them: listItems) and what each item says of itself
// (itemLine, the answers waiting found in one pass of the journal: waitingTasks), whether it may be closed, which item stays selected, what the item selected shows (its calls, findings, logs, its result: resultView), the text of a call (a task of
// MCP too) and the blocks of the calls of an investigation (journalGroups); when the page renders (PageRenders, not
// while hidden: HiddenUpdates), what keeps its scroll on the call read (scrollAnchor) and which code it colors
// (codeToColor), where the script of a failed call failed (errorPlaceText, errorPlace, errorSpans).
// The state, settings, logs and investigations are those of backend.mcpState(); the findings of
// backend.mcpFindings(), the results of backend.mcpResults(), the journal of backend.mcpJournal().
import { tr, trc, trn } from "./i18n/i18n.js";
import { durationParts } from "./file-info.js";

// The summary line: { text, failed (said in the error color) }. Whole texts
// joined by "·", each translated as it is. Not whether the app state is shared:
// it is from the start (docs/backlog.md)
export function summaryOf(state, settings) {
    if (!state?.enabled) return { failed: false, text: tr("Server off: AI clients can't connect") };
    if (!state.running) return { failed: true, text: tr("Server not running: {error}", { error: state.error ?? "" }) };
    const threads = settings?.agentThreads;
    const parts = [
        tr("Server running"), // no port: clients find it themselves (--mcp)
        Number.isInteger(threads) ? trn("{n} thread", "{n} threads", threads)
            : threads === "max" ? tr("all cores") : tr("half of the cores"),
        settings?.agentPriority === "normal" ? tr("normal priority") : tr("low priority"),
    ];
    return { failed: false, text: parts.join(" · ") };
}

// What the page shows under the summary: "off" (the server is off, nothing of it kept: what it is for), "summary"
// (nothing more: it failed to run, or its state is not known yet), "empty" (it runs, no work yet), "work". `work`: { investigations, closed, findings, results, journal }; the
// findings and the results outlive the server
export function pageKind(state, work) {
    const { investigations, closed, findings, results, journal } = work;
    if ([investigations, closed, findings, results, journal].some(part => part.length)) return "work";
    if (state && !state.enabled) return "off";
    return state?.running ? "empty" : "summary";
}

// HH:MM of `ms` (since 1970), local
export function clockText(ms) {
    const at = new Date(ms);
    return [at.getHours(), at.getMinutes()].map(n => String(n).padStart(2, "0")).join(":");
}

// A client as the page names it: its name and version, as the backend writes them
function clientName(client) {
    return client || tr("unnamed client");
}

// The line of the clients that called within the hour (backend: the latest first), each with the time of its last
// call; "" if none
export function clientsLine(clients) {
    if (!clients.length) return "";
    return tr("Clients: {list}", { list: clients.map(c => `${clientName(c.client)} (${clockText(c.lastCall)})`).join(" · ") });
}

// What the server knows of the investigation of `item` (listItems): "open", "closing" (closed, a program of it runs
// still), "closed", "forgotten" (the server started again, or closed too many since: only its result is left, and
// nothing is known of its close, logs and calls); "" of an item of another kind
export function itemState({ kind, info, closed }) {
    if (kind !== "investigation") return "";
    if (info) return info.closing ? "closing" : "open";
    return closed ? "closed" : "forgotten";
}

// When the investigation of `item` was closed or given its result, the later of the two (ms). One the user removes from
// the page (not from the server) is kept by it (`dismissed` of listItems): closed or concluded again, it is shown again
export function closedOrConcludedAt({ closed, result }) {
    return Math.max(closed?.when ?? 0, result?.when ?? 0);
}

// The items of the list on the left, in order:
// - { key: "findings", kind: "findings" };
// - the investigations, { key: "inv:" + name, kind: "investigation", name, info (of backend investigations; null: not
//   open), closed (its record of backend closed; null: none, or open), result (of `results`, backend.mcpResults; null:
//   none) }, one a name, their states by itemState: the open and closing ones as created, then the closed and the
//   forgotten ones, the latest first (closedOrConcludedAt). Those of `dismissed` (a Map of the names the user removed from the page
//   to their closedOrConcludedAt then) only if closed or concluded again since;
// - { key: "outside", kind: "outside" } if a call of `journal` is of no investigation.
// Keyed by the name: an investigation closed stays the same item
export function listItems({ investigations, closed, results }, journal, dismissed) {
    const items = [{ key: "findings", kind: "findings" }];
    const open = [...investigations].sort((a, b) => a.created - b.created);
    const closedOf = name => closed.filter(c => c.name === name).pop() ?? null;
    const resultOf = new Map(results.map(r => [r.investigation, r]));
    const item = (name, info, closed) => ({ key: "inv:" + name, kind: "investigation", name, info, closed, result: resultOf.get(name) ?? null });
    for (const info of open) items.push(item(info.name, info, info.closing ? closedOf(info.name) : null));
    const shown = new Set(open.map(i => i.name));
    const gone = [...closed.filter(c => !shown.has(c.name)).map(c => item(c.name, null, c)),
        ...results.filter(r => !shown.has(r.investigation) && !closedOf(r.investigation)).map(r => item(r.investigation, null, null))];
    items.push(...gone.filter(i => closedOrConcludedAt(i) > (dismissed.get(i.name) ?? -1))
        .sort((a, b) => closedOrConcludedAt(b) - closedOrConcludedAt(a)));
    if (journal.some(call => !call.investigation)) items.push({ key: "outside", kind: "outside" });
    return items;
}

// The areas of the list of `items` (listItems): { top (the findings, pinned), scrolled (the investigations), bottom (the
// calls outside, pinned), order (the three one after another: as the screen shows them, the order of the arrows) }
export function listAreas(items) {
    const top = items.filter(item => item.kind === "findings");
    const bottom = items.filter(item => item.kind === "outside");
    const scrolled = items.filter(item => !top.includes(item) && !bottom.includes(item));
    return { top, scrolled, bottom, order: [...top, ...scrolled, ...bottom] };
}

// Why an investigation was closed: its by of the backend ("model", "idle", "sessionEnded", "user"); a reason not known
// is only that it was
function closedText(by) {
    switch (by) {
        case "model": return tr("closed by the model");
        case "idle": return tr("closed: no calls for long");
        case "sessionEnded": return tr("closed: its session ended");
        case "user": return tr("closed by you");
    }
    return tr("closed");
}

// When and why an investigation was closed: its by as closedText, at `time` (HH:MM); the time before the reason
function closedAtText(by, time) {
    switch (by) {
        case "model": return tr("closed by the model at {time}", { time });
        case "idle": return tr("closed at {time}: no calls for long", { time });
        case "sessionEnded": return tr("closed at {time}: its session ended", { time });
        case "user": return tr("closed by you at {time}", { time });
    }
    return tr("closed at {time}", { time });
}

// The answers of calls that became tasks of MCP waiting for the client (not the result of an investigation), of
// `journal` in one pass: a Map of the name of an investigation to the latest time (keptUntil) one of them waits till; calls of no investigation left out. Whether that time
// passed is itemLine's
export function waitingTasks(journal) {
    const waiting = new Map();
    for (const c of journal)
        if (c.investigation && c.task === "waiting" && c.keptUntil > (waiting.get(c.investigation) ?? 0))
            waiting.set(c.investigation, c.keptUntil);
    return waiting;
}

// The line under an item of the list (listItems) at `now`, the first of these that is so; "" for the items that are no
// investigation:
// - of one open or closing: that it closes while its program runs; that a program of it runs; till when the answer of a
//   call of it waits for the client (`waiting`: waitingTasks; the time is told, not that it still waits: the line isn't
//   rendered again when it passes); the outcome of its result (outcomeLine); who called it last and when;
// - of one closed or forgotten: the outcome of its result; why it was closed; of one forgotten, that its result may be
//   out of date (else it had an outcome)
export function itemLine(item, waiting, now) {
    const state = itemState(item);
    if (!state) return "";
    const { info } = item;
    const outcome = outcomeLine(item.result);
    if (state === "closed") return outcome || closedText(item.closed.by);
    if (state === "forgotten") return outcome || tr("its result may be out of date");
    if (state === "closing") return tr("closing: a program runs");
    if (info.running) return tr("a program runs");
    const until = waiting.get(item.name) ?? 0;
    if (until > now) return tr("an answer waits till {time}", { time: clockText(until) });
    return outcome || `${clientName(info.lastCallBy)} · ${clockText(info.lastCallAt)}`;
}

// The word of the outcome of a result (backend); one not known as it is
function outcomeText(outcome) {
    switch (outcome) {
        case "found": return trc("result", "answer found");
        case "suspected": return trc("result", "suspicions");
        case "nothing_found": return trc("result", "nothing found");
        case "not_enough_data": return trc("result", "not enough data");
    }
    return outcome;
}

// The outcome of `result` in the list and when it was set; "" for none, or one that may be of the past
function outcomeLine(result) {
    return result && !result.wentOn ? `${outcomeText(result.outcome)} · ${clockText(result.when)}` : "";
}

// How sure a conclusion is, a word as the model said it: the server doesn't check it, so the page doesn't color it
function confidenceText(confidence) {
    switch (confidence) {
        case "proven": return trc("conclusion", "proven");
        case "likely": return trc("conclusion", "likely");
        case "guess": return trc("conclusion", "a guess");
    }
    return confidence;
}

// The goal of the investigation of `item`: of one forgotten (itemState), as its result keeps it
export function itemGoal({ info, closed, result }) {
    return (info ?? closed ?? result).goal;
}

// The result of the item shown, its texts ready; null: it has none. { time (it was set), outcome, past (that it may be
// out of date; "" if not), question (it answers, if it is not the goal shown over it; else ""), answer, conclusions:
// [{ statement, confidence (a word), doubts ("" if none said), findings: [{ id, place (its own in the result: a finding
// may be named twice), against (it speaks against the conclusion; those for it come first), finding (of `findings`;
// null: removed), reason (why it leads nowhere now, null if it leads to its records) }] }], lists (those of short texts
// that have any: the hypotheses rejected, undecided, what was checked, what not): [{ title, items: [{ text, note (why,
// of a hypothesis; "" if none) }] }] }. `findings`: all of backend.mcpFindings, as a result may name one of another
// investigation. Not the client that set it: a client is named in the head of the investigation
// (investigationLine; user, 2026-12-21)
export function resultView(item, findings) {
    const { result } = item;
    if (!result) return null;
    let places = 0;
    const named = (ids, against) => ids.map(id => {
        const finding = findings.find(f => f.id === id) ?? null;
        return { id, place: String(places++), against, finding,
            reason: finding ? findingReason(finding.jump) : tr("This finding was removed") };
    });
    const hypotheses = status => result.hypotheses.filter(h => h.status === status).map(h => ({ text: h.statement, note: h.why }));
    const texts = items => items.map(text => ({ text, note: "" }));
    return {
        time: clockText(result.when),
        outcome: outcomeText(result.outcome),
        past: result.wentOn ? tr("The investigation went on since: the result may be out of date") : "",
        question: result.question === itemGoal(item) ? "" : result.question,
        answer: result.answer,
        conclusions: result.conclusions.map(c => ({ statement: c.statement, confidence: confidenceText(c.confidence),
            doubts: c.doubts, findings: [...named(c.findings, false), ...named(c.against, true)] })),
        lists: [{ title: tr("Hypotheses rejected"), items: hypotheses("rejected") }, { title: tr("Hypotheses undecided"), items: hypotheses("undecided") },
            { title: tr("Checked"), items: texts(result.checked) }, { title: tr("Not checked"), items: texts(result.unchecked) }]
            .filter(list => list.items.length),
    };
}

// The characters of the calls (backend totals.characters: what the model wrote and read) to one token, the same for
// every model: an estimate of the tokens MCP gave the model, not of all it spent (a trial value; docs/stories/mcp.md,
// «Время и токены расследования»)
export const charactersPerToken = 3.5;

// The estimate `n` of tokens shortly: the number up to a thousand, "4.2K" below ten thousands, "42K", from a million
// "1.3M"; ".0" left out
export function tokensText(n) {
    const short = (value, unit) => `${Number(value.toFixed(1))}${unit}`;
    if (n < 1000) return String(n);
    if (n < 10_000) return short(Math.round(n / 100) / 10, "K");
    const thousands = Math.round(n / 1000);
    if (thousands < 1000) return `${thousands}K`;
    return short(Math.round(n / 100_000) / 10, "M");
}

// A duration of `ms` for the line of an investigation: its units next to their numbers, the parts kept on one
// line ("17min 3s", durationParts); "under 1s" if less than a second
function shortDurationText(ms) {
    // Each a literal for scripts/utils/i18n-extract
    const texts = {
        d: (count) => tr("{count}d", { count }),
        h: (count) => tr("{count}h", { count }),
        min: (count) => tr("{count}min", { count }),
        s: (count) => tr("{count}s", { count }),
    };
    const parts = durationParts(ms);
    return parts.length ? parts.map(p => texts[p.unit](p.count)).join("\u00a0") : tr("under 1s");
}

// What the calls of the investigation of `item` came to (backend totals, of info or of closed): { text (the time from
// its first call to the end of its latest, the time of the server in brackets, the estimate of tokens), title (what
// they are) }; null if no call of it ended or it is forgotten (itemState). The form of the word of tokens is of the number shown: "1K" and "4.2K"
// say a thousand
export function investigationCost({ info, closed }) {
    const totals = (info ?? closed)?.totals;
    if (!totals) return null;
    const tokens = Math.round(totals.characters / charactersPerToken);
    const time = tr("{spent} (server: {busy})", { spent: shortDurationText(totals.spent), busy: shortDurationText(totals.busy) });
    const estimate = trn("≈\u00a0{tokens} token (estimate)", "≈\u00a0{tokens} tokens (estimate)", tokens < 1000 ? tokens : 1000,
        { tokens: tokensText(tokens) });
    return {
        text: `${time}, ${estimate}`,
        title: tr("The time from the first call to the end of the latest, pauses included; in brackets, the work of the server. Tokens: estimated by the characters of the arguments and results of the tools, the model spends more"),
    };
}

// The line of the investigation selected under its goal: when it was made (while it is open) and its last call,
// when and why it was closed; what its calls came to follows it (investigationCost); of one forgotten
// (itemState) only who set its result and when is known
export function investigationLine({ info, closed, result }) {
    const parts = [];
    if (info) parts.push(tr("Created {created}, last call by {client} at {time}", { created: clockText(info.created),
        client: clientName(info.lastCallBy), time: clockText(info.lastCallAt) }));
    else if (closed) parts.push(tr("Last call by {client} at {time}", { client: clientName(closed.lastCallBy), time: clockText(closed.lastCallAt) }));
    else parts.push(tr("Result set by {client} at {time}", { client: clientName(result.client), time: clockText(result.when) }));
    if (closed) parts.push(closedAtText(closed.by, clockText(closed.when)));
    return parts.join(", ");
}

// Whether the user may close the investigation of `item` ("Close Investigation"): one open, not closing
export function canClose(item) {
    return itemState(item) === "open";
}

// Whether the user may remove `item` from the page (the bin): an investigation closed or forgotten
export function canDismiss(item) {
    return ["closed", "forgotten"].includes(itemState(item));
}

// The name of an item of the list
export function itemTitle(item) {
    if (item.kind === "findings") return tr("Findings");
    return item.kind === "outside" ? tr("Outside investigations") : item.name;
}

// What a call is kept by in a patch: its id with its start, since the ids begin anew with a server restarted
export function callKey(call) {
    return `${call.id} ${call.started}`;
}

// The key of the item selected once the items `before` are `after`: `selected` while it is there; when it went,
// the one after it, or the one before if it was the last; at the start (none selected) the first open investigation,
// else the first item; null if none
export function selectedAfter(before, after, selected) {
    if (!after.length) return null;
    if (selected === null || selected === undefined)
        return (after.find(i => i.kind === "investigation" && i.info) ?? after[0]).key;
    if (after.some(i => i.key === selected)) return selected;
    const index = before.findIndex(i => i.key === selected);
    const next = before.slice(index + 1).find(i => after.some(a => a.key === i.key));
    return next ? next.key : after[after.length - 1].key;
}

// The calls of `journal` the item shows: of its investigation (of the name: one made again under it too, a block of
// its own: journalGroups), those of none for "outside"; none for the findings
export function callsOf(journal, item) {
    if (item.kind === "investigation") return journal.filter(c => c.investigation === item.name);
    return item.kind === "outside" ? journal.filter(c => !c.investigation) : [];
}

// The findings the item shows: of its investigation, all of them for the findings
export function findingsOf(findings, item) {
    if (item.kind === "findings") return findings;
    return item.kind === "investigation" ? findings.filter(f => f.investigation === item.name) : [];
}

// Whose the finding `f` is, shown among all of them: its investigation, the client that added it, when
export function findingOwner(f) {
    return [f.investigation || tr("no investigation"), clientName(f.addedBy), clockText(f.added)].join(" · ");
}

// The number of the finding `f` as the card shows it, the user's to name it to the AI ("5."): the id of the server,
// the one its tools answer with
export function findingNumber(f) {
    return `${f.id}.`;
}

// Whether a press and its release were a click on a link: { link, x, y } each, the link the mouse was on (null: none)
// and where; the same link, moved by `slop` dip at most (a hand shakes), else it selected text. A press off any link: null
export function linkClicked(press, release, slop = 3) {
    return !!press && !!release.link && release.link === press.link && Math.hypot(release.x - press.x, release.y - press.y) <= slop;
}

// The logs its investigation holds (backend logs: { investigations })
export function logsOf(logs, item) {
    return item.kind === "investigation" ? logs.filter(l => (l.investigations ?? []).includes(item.name)) : [];
}

// ── Findings and the journal (docs/stories/mcp.md, «Этап 10») ──────────────

// Why a finding leads nowhere now ("jump" of backend.mcpFindings), null if it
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
// (one link for the whole interval: its records selected), and how many intervals more are not shown
export function recordLinks(records, max = 8) {
    const parts = records.slice(0, max).map(([first, last]) => ({ first, last }));
    return { parts, more: records.length - parts.length };
}

// A call of the journal at `now`: { time (HH:MM:SS of its start), took (how long a done one took; "" else), error (the error
// of a failed one; "" else), task (of a call that became a task of MCP: that it is one, till when its result waits for the client, that it was
// fetched or let go unfetched, by its time or before it; "" else), stateMark (the state of the call itself for the plate
// after its tool, a word with an icon, and "failed": said in the error color; call.state "running", "failed" or "cancelled" as it is, anything
// else "done") }. `took` in ms. The time a result waits is told once: no timer
export function callText(call, now = Date.now()) {
    const at = new Date(call.started);
    const time = [at.getHours(), at.getMinutes(), at.getSeconds()].map(n => String(n).padStart(2, "0")).join(":");
    const task = taskText(call, now);
    switch (call.state) {
        case "running": return { time, took: "", error: "", task, stateMark: "running" };
        case "cancelled": return { time, took: "", error: "", task, stateMark: "cancelled" };
        case "failed": return { time, took: "", error: call.error ?? "", task, stateMark: "failed" };
    }
    const took = call.took < 1000 ? tr("{ms} ms", { ms: call.took })
        : tr("{seconds} s", { seconds: (call.took / 1000).toFixed(1) });
    return { time, took, error: "", task, stateMark: "done" };
}

// What became of the task of MCP a call became, at `now`; "" if none
function taskText(call, now) {
    switch (call.task) {
        case "running": return tr("task");
        case "waiting": return call.keptUntil > now ? tr("waits for the client till {time}", { time: clockText(call.keptUntil) })
            : tr("not fetched, deleted");
        case "fetched": return tr("fetched");
        case "dropped": return tr("not fetched, deleted"); // evicted, or its session ended, before its time
    }
    return "";
}

// The journal as the page shows it, in its order: { kind: "call", call } for a call
// of no investigation, { kind: "investigation", name, calls, marks, closed } for the calls of an investigation
// of run_script (call.investigation), the block where its first call was; marks[i] of
// calls[i]: "closing" (the call that closed it), "afterClose" (a call after that:
// refused; not one that set its result, which is taken), "" else. What a call did to
// its investigation is the backend's word (call.investigationStep): "opens" begins a block of its
// own, "closes" closes it; a call of the name of an investigation closed, made again by
// nothing, goes with that investigation (it was refused, or set its result)
export function journalGroups(journal) {
    const groups = [];
    const blocks = new Map(); // the last block of each name, closed or not
    for (const call of journal) {
        if (!call.investigation) {
            groups.push({ kind: "call", call });
            continue;
        }
        let block = blocks.get(call.investigation);
        if (!block || call.investigationStep === "opens") {
            block = { kind: "investigation", name: call.investigation, calls: [], marks: [], closed: false };
            blocks.set(call.investigation, block);
            groups.push(block);
        }
        block.calls.push(call);
        // A close of an investigation closed already closed nothing ("nothing to close"): after it, as the others
        block.marks.push(call.investigationStep === "concludes" ? "" : block.closed ? "afterClose"
            : call.investigationStep === "closes" ? "closing" : "");
        if (call.investigationStep === "closes") block.closed = true;
    }
    return groups;
}

// What a jump to the records `record`..`last` (one record unless `last` is after it) does with the main view of its log now:
// "go" (the row of `record`), "hidden" (filtered out: the row Go to Message lands on),
// "wait" (not loaded, or not filtered yet, or loaded but not in the order of a sorted log yet; of a range: its last record has no row yet while the view is not ready or
// that record is not in the order yet, so the range selected would be cut where the load, the filter or the order is), "missing" (the log has no such
// record), "trimmed" (it was removed with the head of the stream), "drop" (the view shows no rows: failed, cancelled, lost). A record
// not in the view is told hidden or missing only once the view is ready.
// status - of the main view; tableShown - its table shows rows; exact, exactLast - the
// rows of `record` and of `last`, null if none; records - loaded so far and not removed,
// from firstRecord on (not 0 for a stream whose head went); unshown - how many of them, the last ones, the view sorted by
// time doesn't show yet (backend.viewCounts)
export function findingJumpStep({ status, tableShown, exact, exactLast = null, records, firstRecord = 0, unshown = 0 }, record, last = record) {
    if (!["ready", "loadingFile", "filtering"].includes(status)) return "drop";
    if (!tableShown) return "wait";
    if (record < firstRecord) return "trimmed";
    const has = row => row !== null && row !== undefined;
    const end = firstRecord + records;
    const waitsForOrder = index => index < end && index >= end - unshown;
    if (has(exact)) {
        if (last <= record || has(exactLast)) return "go";
        // A range past the end of the log ends at its last record
        return status === "ready" && !waitsForOrder(Math.min(last, end - 1)) ? "go" : "wait";
    }
    if (status !== "ready") return "wait";
    if (record >= end) return "missing";
    return waitsForOrder(record) ? "wait" : "hidden";
}

// The notice of a jump that didn't land on its record: "hidden", "missing", "trimmed",
// a refusal of backend.goToMcpFinding ("gone", a jump of findingReason)
export function jumpNotice(step, record) {
    switch (step) {
        case "hidden": return tr("Record {n} is hidden by the filters", { n: record });
        case "missing": return tr("The log has no record {n}", { n: record });
        case "trimmed": return tr("Record {n} was removed with the earlier ones", { n: record });
        case "gone": return tr("The finding is gone");
    }
    return findingReason(step) ?? "";
}

// ── The page made anew ─────────────────────────────────────────────────────

// The selector that finds what had the focus once the page is made anew, null
// if it is none of its parts: `classes` of the element focused, the key of the
// `item` of the list it is in
export function focusSelector(classes, { item }) {
    for (const button of ["mcp-dismiss", "mcp-close-investigation"])
        if (classes.includes(button)) return `.mcp-item[item="${item}"] .${button}`;
    const known = ["mcp-items", "mcp-configure", "mcp-connect"]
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

    // What is shown is to be made anew, the same content too: its texts are of another language, or the element is
    // new and empty (McpPage.renew)
    stale() {
        this.shown = null;
    }

    // The press ended; true if other content waits for it
    release() {
        const waited = this.waiting;
        this.pressing = this.waiting = false;
        return waited;
    }
}

// Whether a change of the server is rendered now: only while the page is shown (has a size). Hidden,
// it isn't, nor are the findings and the journal asked for (megabytes of JSON for a full journal on each call that
// starts or ends); once shown again (shownChanged), what it missed is rendered once
export class HiddenUpdates {
    missed = false; // a change came while the page was hidden

    // A change came while the page is `shown`: true if it is rendered now
    changed(shown) {
        this.missed = !shown;
        return shown;
    }

    // The page lost what it showed (its element made anew, hidden): rendered once shown, as a change missed
    lost() {
        this.missed = true;
    }

    // The page may have been shown or hidden, `shown` now: true if a change it missed while hidden is to be rendered now
    shownChanged(shown) {
        const now = shown && this.missed;
        if (now) this.missed = false;
        return now;
    }
}

// The row seen first in a view scrolled to `top`, to keep it in place while rows above it go: { key, offset (how far
// into it the view begins) }; null if the view begins above the rows or past them. `rows`: { key, top, bottom } in
// the order shown, in the coordinates of the content scrolled
export function scrollAnchor(rows, top) {
    if (!rows.length || rows[0].top > top) return null;
    const row = rows.find(r => r.bottom > top);
    return row ? { key: row.key, offset: top - row.top } : null;
}

// The scroll that shows the row of `anchor` (scrollAnchor) as it was, among `rows` (as there); if it went, the first
// row from its top. null: no anchor or no rows
export function anchoredTop(anchor, rows) {
    if (!anchor || !rows.length) return null;
    const row = rows.find(r => r.key === anchor.key);
    return row ? row.top + anchor.offset : rows[0].top;
}

// The indices of the blocks of code to color among `boxes` ({ top, bottom }), in a view `view` ({ top, bottom,
// height }): those within a screen above or below it (colored before they are scrolled to). None while the view has
// no size: it is hidden, and every block would count as seen
export function codeToColor(view, boxes) {
    if (view.height <= 0) return [];
    const top = view.top - view.height, bottom = view.bottom + view.height;
    return boxes.flatMap((box, i) => box.bottom < top || box.top > bottom ? [] : [i]);
}

// Where the script of the failed `call` failed, as the text `line:column` ("3:5", "7:0": the line only) that the block of its
// code carries as an attribute (mcp-page.js renderCall); "" for a call that didn't fail, or whose error tells no place
// (a timeout, an error of the call). The place is the engine's (CallEntry.errorPlace), not read from the error text.
// `call`: an item of backend.mcpJournal(), its errorLine and errorColumn (source/ui/mcp_json.d, journalJson; 0: none)
export function errorPlaceText(call) {
    return call.state === "failed" && call.errorLine > 0 ? `${call.errorLine}:${call.errorColumn > 0 ? call.errorColumn : 0}` : "";
}

// The place `text` (of errorPlaceText) says: { line, column } (column 0: none), null for "" or a text that is no place
export function errorPlace(text) {
    const found = /^(\d+):(\d+)$/.exec(text ?? "");
    return found && parseInt(found[1]) > 0 ? { line: parseInt(found[1]), column: parseInt(found[2]) } : null;
}

// What to mark in `code` (the text as the page shows it) for `place` ({ line, column } of errorPlace, null for none):
// { line: [from, to), char: [from, to) or null } as offsets in UTF-16 units. Lines end by \n or \r\n, as the engine's
// (\v and \f don't); the column counts characters. char is null with no column, or a column past the end of the line.
// null if the place is not in the code (cut, or another text), or there is no place
export function errorSpans(code, place) {
    if (!place || !code || place.line < 1) return null;
    let from = 0;
    for (let n = 1; n < place.line; n++) {
        const end = code.indexOf("\n", from);
        if (end < 0) return null;
        from = end + 1;
    }
    let to = code.indexOf("\n", from);
    if (to < 0) to = code.length;
    if (to > from && code[to - 1] === "\r") to--;
    if (to === from && from >= code.length) return null; // the empty rest after the last \n
    let at = from, mark = null;
    for (let column = 1; at < to; column++) {
        const size = code.codePointAt(at) > 0xFFFF ? 2 : 1;
        if (column === place.column) { mark = [at, at + size]; break; }
        at += size;
    }
    return { line: [from, to], char: mark };
}
