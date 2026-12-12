// The content of the MCP Server page of the bottom panel (docs/stories/mcp.md,
// «Этап 9»): one for the whole window, put into the panel of the document on
// screen (placeIn), so the session selected and the scroll stay whichever tab
// is shown. A summary line of the server with "Configure…", then the sessions:
// a list on the left, the one selected on the right with its logs, findings
// (each record a link to it, «Этап 10») and the journal of its calls, those of
// a task of run_script in a block under its name. What it
// shows is decided by mcp-page-model.js; it renders and binds its own element.
// The state comes from backend.mcpState() and backend.mcpSession() of the
// session selected, asked again on each change (update()).
import * as backend from "backend.js";
import { tr, trn } from "i18n/i18n.js";
import { showNotice } from "notice.js";
import { lastUsedText } from "recent-time.js";
import { summaryOf, pageKind, sessionTitle, sessionStatus, selectedAfter, findingReason, recordLinks, recordsLeft,
    callText, journalGroups, focusSelector, PageRenders } from "mcp-page-model.js";

export class McpPage {
    // @param host - what the page asks of the window:
    //   openSettings() - the Settings dialog on its MCP section
    //   goToFinding(number, id, record) - goes to the record `record` of the
    //     finding `id` of the session `number` (null: to the first one left)
    constructor(host) {
        this.host = host;
        this.data = { state: null, settings: null, sessions: [] };
        this.selected = null; // the number of the session selected
        this.detail = { findings: [], journal: [] }; // of the session selected (backend.mcpSession)
        this.listTop = 0; // the scroll of the list, kept over a move to another panel
        this.detailTop = 0; // and of the session selected
        this.renders = new PageRenders();
        this.root = Element.create(<div class="mcp-content" />);
        this.bind();
    }

    // Asks the backend again and renders what it says, if it is anything new
    update() {
        const next = backend.mcpState() ?? { state: null, settings: null, sessions: [] };
        this.selected = selectedAfter(this.data.sessions, next.sessions, this.selected);
        this.data = next;
        this.detail = this.askDetail();
        this.renderNew();
    }

    renderNew() {
        if (this.renders.needed(JSON.stringify([this.data, this.detail, this.selected]))) this.render();
    }

    askDetail() {
        return this.selected !== null ? backend.mcpSession(this.selected) : { findings: [], journal: [] };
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
    }

    languageChanged() {
        this.render();
    }

    render() {
        this.keepScroll();
        this.renderKept();
    }

    // Renders it, the scroll as kept (keepScroll)
    renderKept() {
        const { state, settings, sessions } = this.data;
        const summary = summaryOf(state, settings);
        const kind = pageKind(state, sessions);
        const focused = this.focusedPart(); // kept: it is made anew
        this.root.content(<div class="mcp-summary">
            <span class={summary.failed ? "mcp-summary-text failed" : "mcp-summary-text"}>{summary.text}</span>
            <button class="mcp-configure">{tr("Configure…")}</button>
        </div>);
        if (state?.running) {
            this.root.append(<div class="mcp-share">
                <input type="checkbox" class="mcp-share-switch" />
                <span class="mcp-share-label">{tr("Share the app state with AI clients")}</span>
                <span class="mcp-share-hint">{tr("tabs, their filters and search, the records selected")}</span>
            </div>);
            const input = this.root.$(".mcp-share-switch");
            input.value = !!state.sharing; // the markup can't set it
        }
        if (kind === "empty") this.root.append(<div class="mcp-empty">
            <div class="mcp-empty-title">{tr("No AI sessions")}</div>
            <div class="mcp-empty-hint">{tr("An AI client connected to the server shows up here.")}</div>
            <button class="inline-button mcp-connect">{tr("Connect a client…")}</button>
        </div>);
        if (kind === "sessions") this.root.append(this.renderSessions(sessions));
        const again = focused && (this.root.$(focused) ?? this.root.$(".mcp-sessions"));
        if (again) again.state.focus = true;
        this.restoreScroll(); // after the focus: it may scroll to what has it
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
            return <div class={classes.join(" ")} number={String(s.number)}>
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

    renderSession(s) {
        const status = sessionStatus(s);
        const logs = s.logs.length
            // The title, not the overflow tooltip: path-ellipsis cuts only a path with "/" (not one of Windows,
            // nor "attachment 4 of log 3"), and the tooltip of a text not cut so isn't sure
            ? s.logs.map(log => <div class="mcp-log" title={log.path}>{log.path}</div>)
            : [<div class="mcp-none">{tr("No logs open")}</div>];
        return <div class="mcp-session">
            <div class="mcp-session-head">
                <div class="mcp-session-name">{sessionTitle(s)}</div>
                {status.ended ? [] : <button class="mcp-end">{tr("End Session")}</button>}
            </div>
            <div class="mcp-session-line">
                {status.text + " · " + tr("Started: {when}", { when: lastUsedText(s.started, Date.now()) })
                    + " · " + trn("{n} finding", "{n} findings", s.findings)}
            </div>
            <div class="mcp-label">{tr("Logs")}</div>
            {logs}
            <div class="mcp-label">{tr("Findings")}</div>
            {this.renderFindings(this.detail.findings)}
            <div class="mcp-label">{tr("Calls")}</div>
            {this.renderJournal(this.detail.journal)}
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
            return <div class={reason ? "mcp-finding unavailable" : "mcp-finding"} tabindex="0" finding={String(f.id)}>
                <div class="mcp-finding-head">
                    <span class="mcp-records">{trn("Record", "Records", left.count)}{" "}{links}</span>
                    <span class="mcp-finding-file" title={f.path}>{f.name}</span>
                </div>
                <div class="mcp-finding-comment">{f.comment}</div>
                {reason ? <div class="mcp-finding-reason">{reason}</div> : []}
            </div>;
        });
    }

    renderJournal(journal) {
        if (!journal.length) return [<div class="mcp-none">{tr("No calls yet")}</div>];
        // A block of a task: its name, a check mark once closed (.mcp-task-closed draws it), its calls: the one that
        // closed it marked, those after it (refused) greyed
        return journalGroups(journal).map(group => group.kind === "call" ? this.renderCall(group.call)
            : <div class="mcp-task">
                <div class="mcp-task-head">
                    <span class="mcp-task-name">{group.name}</span>
                    {group.closed ? <span class="mcp-task-closed" /> : []}
                </div>
                {group.calls.map((call, i) => this.renderCall(call, group.marks[i]))}
            </div>);
    }

    // @param mark - of a call of a task (journalGroups): "closing", "afterClose", "" or none
    renderCall(call, mark = "") {
        const text = callText(call);
        const classes = { closing: "mcp-call closing", afterClose: "mcp-call after-close" };
        return <div class={classes[mark] ?? "mcp-call"}>
            <span class="mcp-call-time">{text.time}</span>
            <span class="mcp-call-tool">{call.tool}</span>
            <span class="mcp-call-args">{call.arguments}</span>
            <span class={text.failed ? "mcp-call-state failed" : "mcp-call-state"}>{text.state}</span>
        </div>;
    }

    // Goes to the record `record` of the finding of `element` (null: the first
    // one left), or says why it can't
    goTo(element, record) {
        const id = parseInt(element.getAttribute("finding"));
        const finding = this.detail.findings.find(f => f.id === id);
        const reason = finding ? findingReason(finding.jump) : null;
        if (reason) return showNotice(element, reason);
        this.host.goToFinding(this.selected, id, record);
    }

    bind() {
        const on = (event, selector, handler) => this.root.on(event, selector, handler);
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

    restoreScroll() {
        const list = this.root.$(".mcp-sessions"), detail = this.root.$(".mcp-session");
        if (list && this.listTop) list.scrollTo(0, this.listTop);
        if (detail && this.detailTop) detail.scrollTo(0, this.detailTop);
    }
}
