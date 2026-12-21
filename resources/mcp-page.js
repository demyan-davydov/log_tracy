// The content of the MCP Server page of the bottom panel (docs/stories/mcp.md,
// «Этап 9»; docs/stories/mcp-stateless.md, 5d): one for the whole window, put
// into the panel of the document on screen (placeIn), so the item selected and
// the scroll stay whichever tab is shown. A summary line of the server with
// the link "Configure...", the clients that called within the hour;
// then a list on the left (the findings of the server, its investigations open
// and closed, the calls outside them) and the item selected on the right: of
// an investigation its goal, times, its logs, findings
// (each range of records a link selecting it, «Этап 10») and calls, those of each time it was
// made parted from the others by a line, with no head of their own. What it
// shows is decided by
// mcp-page-model.js; it renders and binds its own element. Under a call of
// run_script the code it ran (up to 16 KB, cut by the backend), colored as it
// comes into view only (markShownCode). Rendered by Element.patch with keys,
// not made anew: what didn't change keeps its layout and colors. Its element
// itself is made anew (renew) before a panel it has been in is removed: Sciter
// drops the handlers of an element with any element it was in. The state, the
// logs and the investigations come from backend.mcpState() on each change
// (update()); the findings from backend.mcpFindings() and the journal from
// backend.mcpJournal(), asked only while the page is shown, once more when it
// is shown again; the journal only once its revision (mcpState "journal")
// changed.
import * as backend from "backend.js";
import { tokenMark } from "code-marks.js";
import { tr, trc, trn } from "i18n/i18n.js";
import { isMac, markTokens, markRanges } from "platform.js";
import { showNotice } from "notice.js";
import { wheelAtLimit } from "geometry.js";
import { summaryOf, pageKind, listItems, listAreas, dismissKey, itemLine, waitingTasks, canClose, itemTitle, callKey, selectedAfter, clientsLine, callsOf, findingsOf, logsOf,
    investigationLine, investigationCost, findingOwner, findingNumber, findingReason, recordLinks, recordsLeft, callText, journalGroups, focusSelector,
    linkClicked, PageRenders, HiddenUpdates, scrollAnchor, anchoredTop, codeToColor, errorPlaceText, errorPlace, errorSpans } from "mcp-page-model.js";

// The link of a range of a finding a press or release `evt` is on (null: none) and where, as linkClicked takes them
function recordAt(evt) {
    return { link: evt.target?.closest?.(".mcp-record") ?? null, x: evt.clientX, y: evt.clientY };
}

// Whether the press `evt` may click a link: the left button, not the press of a context menu (Ctrl on a Mac)
function leftPress(evt) {
    return (evt.button === 0 || evt.button === undefined) && !(isMac() && evt.ctrlKey);
}

const noInvestigations = { investigations: [], closed: [], clients: [] };

// The word of a call's plate of state (callText's stateMark): the word, an icon and a color say it together
const stateWords = {
    running: () => trc("call", "Running"),
    done: () => trc("call", "Done"),
    failed: () => trc("call", "Failed"),
    cancelled: () => trc("call", "Cancelled"),
};

// The place of the error of the call whose code block is `block` (the attribute of renderCall), as errorPlaceText: ""
// if the call has none
function placeOf(block) {
    return block.getAttribute("error-place") ?? "";
}

export class McpPage {
    // @param host - what the page asks of the window:
    //   openSettings() - the Settings dialog on its MCP section
    //   goToFinding(id, range) - goes to the records `range` ({ first, last }) of the finding `id`, selected (null: its
    //     first range left)
    constructor(host) {
        this.host = host;
        this.data = { state: null, settings: null, logs: [], investigations: noInvestigations, journal: 0 };
        this.detail = { findings: [], journal: [] }; // of the server, asked while the page is shown
        this.journalRevision = 0; // of detail.journal: asked again only for another (data.journal)
        this.recordPress = null; // a press on the link of a range of a finding (recordAt), till its release: a click or a drag
        this.items = []; // of the list on the left (listItems) in the order of its areas (listAreas), as rendered last
        this.selected = null; // the key of the item selected
        this.dismissed = new Set(); // the closed investigations removed from the page (dismissKey)
        this.listTop = 0; // the scroll of the list, kept over a move to another panel
        this.detailTop = 0; // and of the item selected
        this.renders = new PageRenders();
        this.updates = new HiddenUpdates();
        // The blocks of code colored (markShownCode), colored once: a patch keeps a block by its key, and the code
        // under a key never changes (a call's, given as it starts)
        this.colored = new WeakSet();
        // The place of the error each block of code has marked (markError): "" for one with none, no entry for one not
        // looked at yet. A call may fail after its code was colored, so this is apart from `colored`
        this.errorMarked = new WeakMap();
        this.watched = new WeakSet(); // the elements of the item selected listened to for scroll and size
        this.wheeled = new WeakSet(); // the list and the item selected listened to for the wheel (eatWheelAtLimit)
        this.slots = new WeakSet(); // the places its element has been in (placeIn): one removed takes its handlers (renew)
        // Anywhere: the press may end off the page. After the click, which comes after it. Once, on the document: not
        // made again with the element (renew)
        document.on("^mouseup", () => { if (this.renders.pressing) setTimeout(() => this.released(), 0); });
        this.root = Element.create(<div class="mcp-content" />);
        this.bind();
    }

    // The press on the page ended: what came during it is rendered
    released() {
        if (this.renders.release()) this.renderNew();
    }

    // True if its element has been in `slot` (placeIn): it is to be made anew (renew) before `slot` is removed
    wasIn(slot) {
        return this.slots.has(slot);
    }

    // Makes the element of the page anew in `park` (the hidden #mcp-park, never a panel shown: it is rendered only
    // once shown, by placeIn): a panel it has been in goes (wasIn), wherever it is now. Sciter drops the handlers of
    // an element once an element it was ever in is removed, though it was moved out long before
    // (.ai/knowledge/sciter.md): the old one goes with that panel. Rendered once shown, as a page that lost its
    // content: laid out, so its scroll kept here is restored (a render in the park would scroll nothing, and placeIn
    // would keep that)
    renew(park) {
        this.keepScroll();
        this.slots = new WeakSet(); // the new element has been in no panel
        this.root.remove(); // it may be in the park or another panel, not in the one that goes
        this.root = Element.create(<div class="mcp-content" />);
        this.bind();
        this.renders.stale();
        this.updates.lost();
        park.append(this.root);
    }

    // Asks the backend again for its state; while the page is shown, for the findings and the journal too, and
    // renders what they say if it is anything new. Hidden, the rest waits till it is shown (HiddenUpdates)
    update() {
        const next = backend.mcpState();
        this.data = { state: next?.state ?? null, settings: next?.settings ?? null, logs: next?.logs ?? [],
            investigations: next?.investigations ?? noInvestigations, journal: next?.journal ?? 0 };
        if (this.updates.changed(this.shown())) this.refresh();
    }

    // The findings asked again, the journal once its revision changed, the item selected kept, rendered if anything is
    // new
    refresh() {
        if (this.data.journal !== this.journalRevision) {
            this.detail.journal = this.data.journal ? backend.mcpJournal() : [];
            this.journalRevision = this.data.journal;
        }
        this.detail = { findings: backend.mcpFindings(), journal: this.detail.journal };
        this.reselect();
        this.renderNew();
    }

    // The items of the list as the data says now, the one selected kept (selectedAfter)
    reselect() {
        const after = listAreas(listItems(this.data.investigations, this.detail.journal, this.dismissed)).order;
        this.selected = selectedAfter(this.items, after, this.selected);
        this.items = after;
    }

    // True while the page is on screen: in a panel shown, not collapsed, its page selected. By `state.visible`, not
    // the size alone: in a collapsed panel (its pages display: none) the page keeps the box it had. No state: not in
    // the document yet
    shown() {
        const box = this.root.getBoundingClientRect();
        return !!this.root.state?.visible && box.width > 0 && box.height > 0;
    }

    // The page may have been shown or hidden (put elsewhere, laid out, its page of the panel selected or not, the
    // panel collapsed or not: the window tells the last two, which change no size and fire no event here): what it
    // missed while hidden is rendered once it is shown
    shownChanged() {
        if (this.updates.shownChanged(this.shown())) this.refresh();
    }

    renderNew() {
        const content = [this.data, this.detail.findings, this.journalRevision, this.selected, [...this.dismissed]];
        if (this.renders.needed(JSON.stringify(content))) this.render();
    }

    // The element of the finding `id` shown, null if none: what a notice of it is by
    findingElement(id) {
        return this.root.$(`.mcp-finding[finding="${id}"]`);
    }

    // True while the server runs (the dot of the MCP Server tab)
    running() {
        return !!this.data.state?.running;
    }

    // Puts the page into `slot` (the MCP Server page of a panel), or a hidden
    // place while no panel is shown; its scroll stays
    placeIn(slot) {
        this.slots.add(slot);
        if (this.root.parentElement === slot) return;
        this.keepScroll();
        slot.append(this.root);
        this.restoreScroll();
        this.shownChanged(); // its sizechange may come later, or not at all for the same size
    }

    languageChanged() {
        this.renders.stale();
        if (this.updates.changed(this.shown())) this.refresh();
    }

    // Renders it, the item selected scrolled to the call read (journalAnchor): the oldest calls may go above it
    render() {
        this.keepScroll();
        this.renderKept(this.journalAnchor());
    }

    // Renders it, the scroll as kept (keepScroll), or that of the item selected at the call of `anchor`
    // (scrollAnchor). Patched, not made anew: what didn't change stays as it is (the calls of the journal by their
    // keys, so a new call doesn't lay out and color the code of the others again)
    renderKept(anchor = null) {
        const { state, settings, investigations } = this.data;
        const summary = summaryOf(state, settings);
        const kind = pageKind(state, { ...investigations, ...this.detail });
        const clients = clientsLine(investigations.clients);
        const focused = this.focusedPart(); // kept: a part may be made anew
        this.root.patch(<div class="mcp-content">
            <div class="mcp-summary">
                <span class={summary.failed ? "mcp-summary-text failed" : "mcp-summary-text"}>{summary.text}</span>
                <span class="mcp-summary-bar" />
                <span class="text-link mcp-configure">{tr("Configure...")}</span>
                {clients ? <span class="mcp-summary-bar" /> : []}
                {clients ? <span class="mcp-clients">{clients}</span> : []}
            </div>
            {kind === "empty" ? <div class="mcp-empty">
                <div class="mcp-empty-title">{tr("No investigations")}</div>
                <div class="mcp-empty-hint">{tr("An AI client connected to the server creates them itself.")}</div>
                <button class="inline-button mcp-connect">{tr("Connect a client…")}</button>
            </div> : []}
            {kind === "work" ? this.renderWork() : []}
        </div>);
        const again = focused && (this.root.$(focused) ?? this.root.$(".mcp-items"));
        if (again && !again.state.focus) again.state.focus = true;
        this.restoreScroll(anchor); // after the focus: it may scroll to what has it
        const detail = this.root.$(".mcp-detail");
        if (detail) this.watchCode(detail);
        for (const scrolled of this.root.$$(".mcp-items-scroll, .mcp-detail")) this.eatWheelAtLimit(scrolled);
    }

    // The wheel past the limit of `scrolled` (the list or the item selected) is eaten: Sciter would run an empty
    // scroll animation of each step, taking the highlight off the row under the mouse for its run (wheelAtLimit).
    // On the element itself: by the time the wheel bubbles to the page it has started the animation
    eatWheelAtLimit(scrolled) {
        if (this.wheeled.has(scrolled)) return; // once an element: a patch keeps it with its handlers
        this.wheeled.add(scrolled);
        scrolled.on("wheel", evt => {
            if (!wheelAtLimit(scrolled.scrollTop, scrolled.scrollHeight - scrolled.clientHeight, evt.deltaY)) return false;
            evt.preventDefault();
            return true;
        });
    }

    // Colors the code in view of `detail` (the item selected), and again on each scroll and size of it
    watchCode(detail) {
        if (!this.watched.has(detail)) { // once an element: a patch keeps it with its handlers
            this.watched.add(detail);
            detail.on("scroll", () => this.markShownCode(detail));
            detail.on("sizechange", () => this.markShownCode(detail)); // shown, the panel or the window resized
        }
        this.markShownCode(detail);
    }

    // Colors the code of the calls shown in `detail` and a screen around them (codeToColor), not yet colored or whose
    // place of the error is not yet marked (a call fails after its code was colored: markError). Only those: all the code of a full journal takes a
    // second and more; the rest is colored as it is scrolled to. None while the page is hidden: it is colored once shown
    markShownCode(detail) {
        const codes = detail.$$(".mcp-call-code").filter(code => !this.colored.has(code) || this.errorMarked.get(code) !== placeOf(code));
        const boxes = codes.map(code => code.getBoundingClientRect());
        for (const i of codeToColor(detail.getBoundingClientRect(), boxes)) {
            if (!this.colored.has(codes[i])) {
                this.colored.add(codes[i]);
                markTokens(codes[i], "text/javascript", tokenMark);
            }
            this.markError(codes[i]);
        }
    }

    // Marks in `code` the line and the character where its call failed (its attribute error-place): the line with a
    // ground (`::mark(error-line)`), the character in the error color (`::mark(error-char)`). After the colors of the
    // syntax, which it covers. Once for a place: the error of a call is set once (running, then failed), so the marks
    // of an earlier place are not taken off. Nothing if the place is not in the code (cut past 16 KB)
    markError(code) {
        const text = placeOf(code);
        this.errorMarked.set(code, text);
        const place = errorPlace(text);
        if (!place) return; // before the text of the code is read: most blocks have none
        // The offsets are those of the text node markRanges marks: a block of code is one text node (the syntax colors
        // of markTokens are marks, they don't split it), and its innerText is that node's data, \r\n kept (pre-wrap)
        const spans = errorSpans(code.innerText, place);
        if (!spans) return;
        const [from, to] = spans.line;
        const char = spans.char;
        markRanges(code, char
            ? [{ mark: "error-line", from, to: char[0] }, { mark: "error-char", from: char[0], to: char[1] },
                { mark: "error-line", from: char[1], to }]
            : [{ mark: "error-line", from, to }]);
    }

    // The rows of the journal of `detail` (the item selected), each { key, top, bottom } in the coordinates of its
    // content scrolled (scrollAnchor)
    journalRows(detail) {
        const origin = detail.getBoundingClientRect().top - detail.scrollTop;
        return detail.$$("[anchor]").map(row => {
            const box = row.getBoundingClientRect();
            return { key: row.getAttribute("anchor"), top: box.top - origin, bottom: box.bottom - origin };
        });
    }

    // Where the item selected is read now, if in its journal (scrollAnchor); null if not
    journalAnchor() {
        const detail = this.root.$(".mcp-detail");
        return detail ? scrollAnchor(this.journalRows(detail), detail.scrollTop) : null;
    }

    // The selector of the part that has the focus, null if none
    focusedPart() {
        const element = this.root.$(":focus");
        return element && focusSelector((element.getAttribute("class") ?? "").split(" "), {
            item: element.closest(".mcp-item")?.getAttribute("item"),
        });
    }

    // The list on the left and the item selected on the right. The findings pinned at the top of the list and the
    // calls outside investigations at its bottom, each with its icon at the left of its title; only the investigations between them scroll
    renderWork() {
        const now = Date.now();
        const waiting = waitingTasks(this.detail.journal);
        const row = item => {
            const gone = item.kind === "investigation" && !item.info; // closed: greyed, the bin removes it from the page
            const classes = ["mcp-item", gone ? "closed" : "", item.key === this.selected ? "selected" : ""];
            const line = itemLine(item, waiting, now);
            return <div key={item.key} class={classes.join(" ")} item={item.key}>
                <div class="mcp-item-texts">
                    <div class="mcp-item-title">
                        {item.kind === "investigation" ? [] : <span class="mcp-item-icon" kind={item.kind} />}
                        <span class="mcp-item-name">{itemTitle(item)}</span>
                    </div>
                    {line ? <div class="mcp-item-line">{line}</div> : []}
                </div>
                {gone ? <button class="mcp-dismiss" title={tr("Remove from the list")} /> : []}
                {canClose(item) ? <button class="mcp-close-investigation" title={tr("Close Investigation")} /> : []}
            </div>;
        };
        const areas = listAreas(this.items);
        const chosen = this.items.find(item => item.key === this.selected);
        return <div class="mcp-body">
            <div class="mcp-items" tabindex="0">
                {areas.top.map(row)}
                <div class="mcp-items-scroll">{areas.scrolled.map(row)}</div>
                {areas.bottom.map(row)}
            </div>
            <div class="mcp-detail">{chosen ? this.renderItem(chosen, now) : []}</div>
        </div>;
    }

    // What the item `item` shows at `now`. Three parts of it are selectable text, each on its own: the head, the
    // findings and the calls (several calls at once); the links of the ranges of the findings are pressed in the
    // sinking phase (bind), as a selectable element keeps the click
    renderItem(item, now) {
        const { findings, journal } = this.detail;
        if (item.kind === "findings") return this.renderFindings(findingsOf(findings, item), { owners: true });
        const calls = [<div class="mcp-label">{tr("Calls")}</div>,
            <div class="mcp-calls">{this.renderJournal(callsOf(journal, item), now)}</div>];
        if (item.kind === "outside") return calls;
        const logs = logsOf(this.data.logs, item);
        // The head, a plate of selectable text: the goal, the times, the logs by the names of their files, each its
        // path in its title (user, 2026-12-17)
        const cost = investigationCost(item); // its hint on it alone
        const names = [];
        logs.forEach((log, i) => {
            if (i) names.push(", "); // text, not a span: Sciter drops the space at the end of a span
            names.push(<span class="mcp-log" title={log.path}>{log.name}</span>);
        });
        return [
            <div class="mcp-detail-head">
                <div class="mcp-detail-goal">{(item.info ?? item.closed).goal}</div>
                <div class="mcp-detail-line">{investigationLine(item)}{cost ? [", ", <span title={cost.title}>{cost.text}</span>] : []}</div>
                <div class="mcp-detail-line">{logs.length ? [tr("Logs:") + " ", ...names] : tr("Logs: none")}</div>
            </div>,
            <div class="mcp-label">{tr("Findings")}</div>,
            ...this.renderFindings(findingsOf(findings, item), { owners: false }),
            ...calls,
        ];
    }

    // The findings as a numbered list of selectable text, each by its own number (findingNumber: they skip, so no <ol>):
    // its records, the ranges links (recordPress), the name of its log at the right, its comment under them. Nothing
    // else is pressed: no copy button, no click or focus of a finding (user, 2026-12-17)
    // @param owners - each finding says whose it is (findingOwner): all of them are shown
    renderFindings(findings, { owners }) {
        if (!findings.length) return [<div class="mcp-none">{tr("No findings yet")}</div>];
        return [<div class="mcp-findings">{findings.map(f => {
            const reason = findingReason(f.jump);
            const left = recordsLeft(f.records, f.firstRecord);
            const { parts, more } = recordLinks(left.records);
            const links = [];
            parts.forEach((part, i) => {
                if (i) links.push(", "); // text, not a span: Sciter drops the space at the end of a span
                const text = part.last === part.first ? String(part.first) : `${part.first}–${part.last}`;
                links.push(<span class="mcp-record" record={String(part.first)} last={String(part.last)}>{text}</span>);
            });
            if (more) links.push(" " + trn("and {n} more range", "and {n} more ranges", more));
            return <div key={`finding ${f.id}`} class={reason ? "mcp-finding unavailable" : "mcp-finding"} finding={String(f.id)}>
                <span class="mcp-finding-number" title={tr("Name this number to the AI to point to this finding")}>{findingNumber(f)}</span>
                <div class="mcp-finding-body">
                    <div class="mcp-finding-head">
                        <span class="mcp-records"><span class="mcp-records-icon" title={trn("Record", "Records", left.count)} />{links}</span>
                        <span class="mcp-finding-file" title={f.path}>{f.name}</span>
                    </div>
                    <div class="mcp-finding-comment">{f.comment}</div>
                    {owners ? <div class="mcp-finding-owner">{findingOwner(f)}</div> : []}
                    {reason ? <div class="mcp-finding-reason">{reason}</div> : []}
                </div>
            </div>;
        })}</div>];
    }

    // The calls `journal` at `now`, of one investigation or of none: under the name in the head of the item, so no
    // name of their own; the one that closed it marked, those after it (refused) greyed; the calls of each time it
    // was made apart, a line between them (journalGroups). Keyed by the calls: a patch keeps each while the journal
    // grows, or loses its oldest calls once full
    renderJournal(journal, now) {
        if (!journal.length) return [<div class="mcp-none">{tr("No calls yet")}</div>];
        return journalGroups(journal).flatMap((group, i) => group.kind === "call" ? this.renderCall(group.call, now)
            : [...(i ? [<div key={"break " + callKey(group.calls[0])} class="mcp-calls-break" />] : []),
                ...group.calls.flatMap((call, n) => this.renderCall(call, now, group.marks[n]))]);
    }

    // @param mark - of a call of an investigation (journalGroups): "closing", "afterClose", "" or none
    // @returns the plate of the call: its row, under it a failed call's error on lines of its own (wrapped, whole), and
    //   the code it ran if any (as the model wrote it, up to maxCode of call_journal.d, 16 KB: past that cut with "…").
    //   The row, the error and the code with their keys as `anchor` too (journalRows)
    renderCall(call, now, mark = "") {
        const text = callText(call, now);
        const word = stateWords[text.stateMark]?.() ?? "";
        const classes = { closing: "mcp-call closing", afterClose: "mcp-call after-close" };
        const row = classes[mark] ?? "mcp-call";
        const key = callKey(call);
        const line = <div key={"call " + key} anchor={"call " + key} class={row}>
            <span class="mcp-call-time">{text.time}</span>
            <span class="mcp-call-tool">{call.tool}</span>
            <span class="mcp-call-badge" mark={text.stateMark}><span class="mcp-call-mark" />{word}</span>
            <span class="mcp-call-args">{call.arguments}</span>
            {text.took ? <span class="mcp-call-state">{text.took}</span> : []}
            {text.task ? <span class="mcp-call-task">{text.task}</span> : []}
        </div>;
        const code = mark === "afterClose" ? "mcp-call-code after-close" : "mcp-call-code";
        const error = mark === "afterClose" ? "mcp-call-error after-close" : "mcp-call-error";
        return [<div key={"plate " + key} class="mcp-call-plate">
            {line}
            {text.error ? <div key={"error " + key} anchor={"error " + key} class={error}>{text.error}</div> : []}
            {call.code ? <div key={"code " + key} anchor={"code " + key} class={code} error-place={errorPlaceText(call)}>{call.code}</div> : []}
        </div>];
    }

    // Goes to the records `range` ({ first, last }) of the finding of `element`, selected, or says why it can't
    goTo(element, range) {
        const id = parseInt(element.getAttribute("finding"));
        const finding = this.detail.findings.find(f => f.id === id);
        const reason = finding ? findingReason(finding.jump) : null;
        if (reason) return showNotice(element, reason);
        this.host.goToFinding(id, range);
    }

    bind() {
        const on = (event, selector, handler) => this.root.on(event, selector, handler);
        this.root.on("sizechange", () => this.shownChanged()); // laid out once put into a panel
        // Sinking: parts of the item selected are selectable, and a selectable element keeps the press and the release
        // from its parents (.ai/knowledge/sciter.md); a render in the middle of a drag would lose the text it selects
        this.root.on("^mousedown", evt => {
            this.renders.press();
            this.recordPress = leftPress(evt) ? recordAt(evt) : null; // a right click jumps nowhere
        });
        // A range of a finding: the list is selectable and keeps the click from it, so the link is pressed and released
        // in the sinking phase, where a selectable element lets them by; a drag from it selects text, no jump
        this.root.on("^mouseup", evt => {
            const press = this.recordPress;
            this.recordPress = null;
            const release = recordAt(evt);
            if (!linkClicked(press, release)) return;
            const link = release.link;
            this.goTo(link.closest(".mcp-finding"), { first: parseInt(link.getAttribute("record")), last: parseInt(link.getAttribute("last")) });
        });
        // Released outside the window: no mouseup came here
        this.root.on("mousemove", evt => { if (this.renders.pressing && !evt.buttons) this.released(); });
        on("click", ".mcp-configure", () => this.host.openSettings());
        on("click", ".mcp-connect", () => this.host.openSettings());
        on("click", ".mcp-item", (evt, row) => {
            if (evt.target.closest(".mcp-dismiss, .mcp-close-investigation")) return;
            this.select(row.getAttribute("item"));
        });
        on("click", ".mcp-dismiss", (evt, button) => {
            const item = this.items.find(i => i.key === button.closest(".mcp-item").getAttribute("item"));
            if (!item?.closed) return;
            this.dismissed.add(dismissKey(item.closed));
            this.reselect();
            this.renderNew();
        });
        // The stop of an open investigation in the list: of its row, selected or not
        on("click", ".mcp-close-investigation", (evt, button) => {
            const item = this.items.find(i => i.key === button.closest(".mcp-item").getAttribute("item"));
            if (item && canClose(item)) backend.closeMcpInvestigation(item.name); // onMcpChanged tells once closed
        });
        on("keydown", ".mcp-items", evt => {
            const step = evt.code === "ArrowDown" ? 1 : evt.code === "ArrowUp" ? -1 : 0;
            if (!step) return;
            const index = this.items.findIndex(i => i.key === this.selected);
            const next = this.items[Math.min(this.items.length - 1, Math.max(0, index + step))];
            if (!next) return true;
            this.select(next.key);
            this.root.$(`.mcp-item[item="${next.key}"]`)?.scrollIntoView(); // the list follows the arrows
            return true;
        });
    }

    select(key) {
        if (key === this.selected) return;
        this.keepScroll();
        this.selected = key;
        this.detailTop = 0; // another item: from its start
        this.renderKept();
        const list = this.root.$(".mcp-items");
        if (list) list.state.focus = true; // the arrows go on from it
    }

    keepScroll() {
        const list = this.root.$(".mcp-items-scroll"), detail = this.root.$(".mcp-detail");
        if (list) this.listTop = list.scrollTop;
        if (detail) this.detailTop = detail.scrollTop;
    }

    // The scroll kept (keepScroll); of the item selected, at the call of `anchor` if it is given (scrollAnchor)
    restoreScroll(anchor = null) {
        const list = this.root.$(".mcp-items-scroll"), detail = this.root.$(".mcp-detail");
        if (list && this.listTop) list.scrollTo(0, this.listTop);
        if (!detail) return;
        // To 0 too: a patch keeps the element of another item selected (select), scrolled as it was
        const top = anchoredTop(anchor, this.journalRows(detail)) ?? this.detailTop;
        if (detail.scrollTop !== top) detail.scrollTo(0, this.detailTop = top);
    }
}
