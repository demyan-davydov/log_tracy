// The content of the MCP Server page of the bottom panel (docs/stories/mcp.md,
// «Этап 9»): one for the whole window, put into the panel of the document on
// screen (placeIn), so the session selected and the scroll stay whichever tab
// is shown. A summary line of the server with "Configure…", the logs and the
// findings of the server (each record a link to it, «Этап 10»), of every
// session: a block of their own till the page shows the investigations
// (docs/stories/mcp-stateless.md, stage 5d); then the sessions: a list on the
// left, the one selected on the right with the journal of its calls, those of
// an investigation of run_script in a block under its name. What it
// shows is decided by mcp-page-model.js; it renders and binds its own element.
// Under a call of run_script the code it ran (up to 16 KB, cut by the backend),
// colored as it comes into view only (markShownCode). Rendered by Element.patch
// with keys, not made anew: what didn't change keeps its layout and colors.
// The state and the logs come from backend.mcpState() on each change
// (update()); the findings from backend.mcpFindings() and the journal from
// backend.mcpSession() of the session selected, asked only while the page is
// shown, once more when it is shown again.
import * as backend from "backend.js";
import { tokenMark } from "code-marks.js";
import { tr, trn } from "i18n/i18n.js";
import { markTokens } from "platform.js";
import { showNotice } from "notice.js";
import { lastUsedText } from "recent-time.js";
import { summaryOf, pageKind, sessionTitle, sessionStatus, selectedAfter, findingReason, recordLinks, recordsLeft,
    callText, journalGroups, focusSelector, PageRenders, HiddenUpdates, scrollAnchor, anchoredTop, codeToColor }
    from "mcp-page-model.js";

export class McpPage {
    // @param host - what the page asks of the window:
    //   openSettings() - the Settings dialog on its MCP section
    //   goToFinding(id, record) - goes to the record `record` of the finding
    //     `id` (null: to the first one left)
    constructor(host) {
        this.host = host;
        this.data = { state: null, settings: null, sessions: [], logs: [] };
        this.selected = null; // the number of the session selected
        this.detail = { findings: [], journal: [] }; // of the server; the journal of the session selected
        this.listTop = 0; // the scroll of the list, kept over a move to another panel
        this.detailTop = 0; // and of the session selected
        this.renders = new PageRenders();
        this.updates = new HiddenUpdates();
        // The blocks of code colored (markShownCode), colored once: a patch keeps a block by its key, and the code
        // under a key never changes (a call's, given as it starts)
        this.colored = new WeakSet();
        this.watched = new WeakSet(); // the elements of a session selected listened to for scroll and size
        this.root = Element.create(<div class="mcp-content" />);
        this.bind();
    }

    // Asks the backend again for its state; while the page is shown, for the session selected too, and renders
    // what they say if it is anything new. Hidden, the rest waits till it is shown (HiddenUpdates)
    update() {
        const next = backend.mcpState() ?? { state: null, settings: null, sessions: [], logs: [] };
        this.selected = selectedAfter(this.data.sessions, next.sessions, this.selected);
        this.data = next;
        if (this.updates.changed(this.shown())) this.refresh();
    }

    // The session selected asked again, rendered if anything is new
    refresh() {
        this.detail = this.askDetail();
        this.renderNew();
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
        if (this.renders.needed(JSON.stringify([this.data, this.detail, this.selected]))) this.render();
    }

    // What is asked only while the page is shown: the findings and the journal of the session selected
    askDetail() {
        const { journal } = this.selected !== null ? backend.mcpSession(this.selected) : { journal: [] };
        return { findings: backend.mcpFindings(), journal };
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

    // Renders it, the session selected scrolled to the call read (journalAnchor): the oldest calls may go above it
    render() {
        this.keepScroll();
        this.renderKept(this.journalAnchor());
    }

    // Renders it, the scroll as kept (keepScroll), or that of the session at the call of `anchor` (scrollAnchor).
    // Patched, not made anew: what didn't change stays as it is (the calls of the journal by their keys, so a new
    // call doesn't lay out and color the code of the others again)
    renderKept(anchor = null) {
        const { state, settings, sessions, logs } = this.data;
        const summary = summaryOf(state, settings);
        const kind = pageKind(state, sessions);
        const focused = this.focusedPart(); // kept: a part may be made anew
        this.root.patch(<div class="mcp-content">
            <div class="mcp-summary">
                <span class={summary.failed ? "mcp-summary-text failed" : "mcp-summary-text"}>{summary.text}</span>
                <button class="mcp-configure">{tr("Configure…")}</button>
            </div>
            {state?.running ? <div class="mcp-share">
                <input type="checkbox" class="mcp-share-switch" />
                <span class="mcp-share-label">{tr("Share the app state with AI clients")}</span>
                <span class="mcp-share-hint">{tr("tabs, their filters and search, the records selected")}</span>
            </div> : []}
            {this.renderShared(logs ?? [], this.detail.findings)}
            {kind === "empty" ? <div class="mcp-empty">
                <div class="mcp-empty-title">{tr("No AI sessions")}</div>
                <div class="mcp-empty-hint">{tr("An AI client connected to the server shows up here.")}</div>
                <button class="inline-button mcp-connect">{tr("Connect a client…")}</button>
            </div> : []}
            {kind === "sessions" ? this.renderSessions(sessions) : []}
        </div>);
        const input = this.root.$(".mcp-share-switch");
        if (input) input.value = !!state.sharing; // the markup can't set it
        const again = focused && (this.root.$(focused) ?? this.root.$(".mcp-sessions"));
        if (again && !again.state.focus) again.state.focus = true;
        this.restoreScroll(anchor); // after the focus: it may scroll to what has it
        const detail = this.root.$(".mcp-session");
        if (detail) this.watchCode(detail);
    }

    // Colors the code in view of `detail` (the session selected), and again on each scroll and size of it
    watchCode(detail) {
        if (!this.watched.has(detail)) { // once an element: a patch keeps it with its handlers
            this.watched.add(detail);
            detail.on("scroll", () => this.markShownCode(detail));
            detail.on("sizechange", () => this.markShownCode(detail)); // shown, the panel or the window resized
        }
        this.markShownCode(detail);
    }

    // Colors the code of the calls shown in `detail` and a screen around them (codeToColor), not yet colored. Only
    // those: all the code of a full journal takes a second and more; the rest is colored as it is scrolled to. None
    // while the page is hidden: it is colored once shown
    markShownCode(detail) {
        const codes = detail.$$(".mcp-call-code").filter(code => !this.colored.has(code));
        const boxes = codes.map(code => code.getBoundingClientRect());
        for (const i of codeToColor(detail.getBoundingClientRect(), boxes)) {
            this.colored.add(codes[i]);
            markTokens(codes[i], "text/javascript", tokenMark);
        }
    }

    // The rows of the journal of `detail` (the session selected), each { key, top, bottom } in the coordinates of
    // its content scrolled (scrollAnchor)
    journalRows(detail) {
        const origin = detail.getBoundingClientRect().top - detail.scrollTop;
        return detail.$$("[anchor]").map(row => {
            const box = row.getBoundingClientRect();
            return { key: row.getAttribute("anchor"), top: box.top - origin, bottom: box.bottom - origin };
        });
    }

    // Where the session selected is read now, if in its journal (scrollAnchor); null if not
    journalAnchor() {
        const detail = this.root.$(".mcp-session");
        return detail ? scrollAnchor(this.journalRows(detail), detail.scrollTop) : null;
    }

    // The selector of the part that has the focus, null if none
    focusedPart() {
        const element = this.root.$(":focus");
        return element && focusSelector((element.getAttribute("class") ?? "").split(" "), {
            finding: element.getAttribute("finding"),
            number: element.closest(".mcp-session-row")?.getAttribute("number"),
        });
    }

    renderSessions(sessions) {
        const rows = sessions.map(s => {
            const status = sessionStatus(s);
            const classes = ["mcp-session-row", status.ended ? "ended" : "", s.number === this.selected ? "selected" : ""];
            return <div key={String(s.number)} class={classes.join(" ")} number={String(s.number)}>
                <div class="mcp-session-texts">
                    <div class="mcp-session-title">{sessionTitle(s)}</div>
                    <div class="mcp-session-status">{status.text}</div>
                </div>
                {status.ended ? <button class="mcp-forget" title={tr("Remove from the list")}>×</button> : []}
            </div>;
        });
        const chosen = sessions.find(s => s.number === this.selected);
        return <div class="mcp-body">
            <div class="mcp-sessions" tabindex="0">{rows}</div>
            {chosen ? this.renderSession(chosen) : <div class="mcp-session" />}
        </div>;
    }

    // The logs the investigations hold and the findings, of every session of the server: none, no block
    renderShared(logs, findings) {
        if (!logs.length && !findings.length) return [];
        return <div class="mcp-shared">
            <div class="mcp-label">{tr("Logs of all clients")}</div>
            {logs.length
                // The title, not the overflow tooltip: path-ellipsis cuts only a path with "/" (not one of Windows,
                // nor "attachment 4 of log 3"), and the tooltip of a text not cut so isn't sure
                ? logs.map(log => <div class="mcp-log" title={log.path}>{log.path}</div>)
                : [<div class="mcp-none">{tr("No logs open")}</div>]}
            <div class="mcp-label">{tr("Findings of all clients")}</div>
            {this.renderFindings(findings)}
        </div>;
    }

    renderSession(s) {
        const status = sessionStatus(s);
        return <div class="mcp-session">
            <div class="mcp-session-head">
                <div class="mcp-session-name">{sessionTitle(s)}</div>
                {status.ended ? [] : <button class="mcp-end">{tr("End Session")}</button>}
            </div>
            <div class="mcp-session-line">
                {status.text + " · " + tr("Started: {when}", { when: lastUsedText(s.started, Date.now()) })}
            </div>
            <div class="mcp-label">{tr("Calls")}</div>
            {this.renderJournal(s.number, this.detail.journal)}
        </div>;
    }

    renderFindings(findings) {
        if (!findings.length) return [<div class="mcp-none">{tr("No findings yet")}</div>];
        return findings.map(f => {
            const reason = findingReason(f.jump);
            const left = recordsLeft(f.records, f.firstRecord);
            const { parts, more } = recordLinks(left.records);
            const links = [];
            parts.forEach((part, i) => {
                if (i) links.push(<span>{", "}</span>);
                links.push(<span class="mcp-record" record={String(part.first)}>{String(part.first)}</span>);
                if (part.last === part.first) return;
                links.push(<span>{"–"}</span>);
                links.push(<span class="mcp-record" record={String(part.last)}>{String(part.last)}</span>);
            });
            if (more) links.push(<span>{" " + trn("and {n} more range", "and {n} more ranges", more)}</span>);
            return <div key={`finding ${f.id}`} class={reason ? "mcp-finding unavailable" : "mcp-finding"}
                tabindex="0" finding={String(f.id)}>
                <div class="mcp-finding-head">
                    <span class="mcp-records">{trn("Record", "Records", left.count)}{" "}{links}</span>
                    <span class="mcp-finding-file" title={f.path}>{f.name}</span>
                </div>
                <div class="mcp-finding-comment">{f.comment}</div>
                {reason ? <div class="mcp-finding-reason">{reason}</div> : []}
            </div>;
        });
    }

    // @param number - of the session (in the keys: calls of two sessions have the same ids)
    renderJournal(number, journal) {
        if (!journal.length) return [<div class="mcp-none">{tr("No calls yet")}</div>];
        // A block of an investigation: its name, a check mark once closed (.mcp-investigation-closed draws it), its
        // calls: the one that closed it marked, those after it (refused) greyed
        // Keyed by the session and the first call: a patch keeps each block and call while the journal grows, or
        // loses its oldest calls once full
        return journalGroups(journal).flatMap(group => group.kind === "call" ? this.renderCall(number, group.call)
            : [<div key={`investigation ${number} ${group.calls[0].id}`} class="mcp-investigation">
                <div class="mcp-investigation-head">
                    <span class="mcp-investigation-name">{group.name}</span>
                    {group.closed ? <span class="mcp-investigation-closed" /> : []}
                </div>
                {group.calls.flatMap((call, i) => this.renderCall(number, call, group.marks[i]))}
            </div>]);
    }

    // @param number - of the session; mark - of a call of an investigation (journalGroups): "closing", "afterClose", ""
    //   or none
    // @returns the row of the call, and under it the code it ran if any (as the model wrote it, up to maxCode of
    //   call_journal.d, 16 KB: past that cut with "…"). Each with its key as `anchor` too (journalRows)
    renderCall(number, call, mark = "") {
        const text = callText(call);
        const classes = { closing: "mcp-call closing", afterClose: "mcp-call after-close" };
        const row = (classes[mark] ?? "mcp-call") + (text.failed ? " failed" : "");
        const key = `${number} ${call.id}`;
        const line = <div key={"call " + key} anchor={"call " + key} class={row}>
            <span class="mcp-call-time">{text.time}</span>
            <span class="mcp-call-tool">{call.tool}</span>
            <span class="mcp-call-args">{call.arguments}</span>
            <span class={text.failed ? "mcp-call-state failed" : "mcp-call-state"}>{text.state}</span>
        </div>;
        if (!call.code) return [line];
        const code = mark === "afterClose" ? "mcp-call-code after-close" : "mcp-call-code";
        return [line, <div key={"code " + key} anchor={"code " + key} class={code}>{call.code}</div>];
    }

    // Goes to the record `record` of the finding of `element` (null: the first
    // one left), or says why it can't
    goTo(element, record) {
        const id = parseInt(element.getAttribute("finding"));
        const finding = this.detail.findings.find(f => f.id === id);
        const reason = finding ? findingReason(finding.jump) : null;
        if (reason) return showNotice(element, reason);
        this.host.goToFinding(id, record);
    }

    bind() {
        const on = (event, selector, handler) => this.root.on(event, selector, handler);
        this.root.on("sizechange", () => this.shownChanged()); // laid out once put into a panel
        this.root.on("mousedown", () => this.renders.press());
        // Anywhere: the press may end off the page. After the click, which comes after it
        const released = () => { if (this.renders.release()) this.renderNew(); };
        document.on("mouseup", () => { if (this.renders.pressing) setTimeout(released, 0); });
        // Released outside the window: no mouseup came here
        this.root.on("mousemove", evt => { if (this.renders.pressing && !evt.buttons) released(); });
        on("click", ".mcp-configure", () => this.host.openSettings());
        on("change", ".mcp-share-switch", (evt, input) => backend.setMcpSharing(input.value)); // onMcpChanged renders it
        on("click", ".mcp-share-label", () => {
            const input = this.root.$(".mcp-share-switch");
            backend.setMcpSharing(!input.value);
            input.state.focus = true;
        });
        on("click", ".mcp-connect", () => this.host.openSettings());
        on("click", ".mcp-session-row", (evt, row) => {
            if (evt.target.closest(".mcp-forget")) return;
            this.select(parseInt(row.getAttribute("number")));
        });
        on("click", ".mcp-forget", (evt, button) => {
            backend.forgetMcpSession(parseInt(button.closest(".mcp-session-row").getAttribute("number")));
            this.update();
        });
        on("click", ".mcp-end", () => {
            if (this.selected !== null) backend.endMcpSession(this.selected); // onMcpChanged tells when it ended
        });
        on("click", ".mcp-finding", (evt, finding) => {
            const link = evt.target.closest(".mcp-record");
            this.goTo(finding, link ? parseInt(link.getAttribute("record")) : null);
        });
        on("keydown", ".mcp-finding", (evt, finding) => {
            if (evt.code !== "Enter" && evt.code !== "NumpadEnter") return;
            this.goTo(finding, null);
            return true;
        });
        on("keydown", ".mcp-sessions", evt => {
            const step = evt.code === "ArrowDown" ? 1 : evt.code === "ArrowUp" ? -1 : 0;
            if (!step) return;
            const sessions = this.data.sessions;
            const index = sessions.findIndex(s => s.number === this.selected);
            const next = sessions[Math.min(sessions.length - 1, Math.max(0, index + step))];
            if (next) this.select(next.number);
            return true;
        });
    }

    select(number) {
        if (number === this.selected) return;
        this.keepScroll();
        this.selected = number;
        this.detail = this.askDetail();
        this.detailTop = 0; // another session: from its start
        this.renderKept();
        const list = this.root.$(".mcp-sessions");
        if (list) list.state.focus = true; // the arrows go on from it
    }

    keepScroll() {
        const list = this.root.$(".mcp-sessions"), detail = this.root.$(".mcp-session");
        if (list) this.listTop = list.scrollTop;
        if (detail) this.detailTop = detail.scrollTop;
    }

    // The scroll kept (keepScroll); of the session selected, at the call of `anchor` if it is given (scrollAnchor)
    restoreScroll(anchor = null) {
        const list = this.root.$(".mcp-sessions"), detail = this.root.$(".mcp-session");
        if (list && this.listTop) list.scrollTo(0, this.listTop);
        if (!detail) return;
        // To 0 too: a patch keeps the element of another session selected (select), scrolled as it was
        const top = anchoredTop(anchor, this.journalRows(detail)) ?? this.detailTop;
        if (detail.scrollTop !== top) detail.scrollTo(0, this.detailTop = top);
    }
}
