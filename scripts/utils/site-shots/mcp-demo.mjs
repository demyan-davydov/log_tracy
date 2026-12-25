// The made-up investigation of the site's film of MCP: an AI client asks the copy of the app on port 47299 (its settings are
// film.mjs's) why music from the USB stick stopped, by the tools a real one uses. Once per start of the copy: a second run
// stays in its list of calls.

const url = "http://127.0.0.1:47299/mcp";
let session = null, id = 0;

async function rpc(method, params, notify = false) {
    const headers = { Authorization: "Bearer screenshot-demo", "Content-Type": "application/json", Accept: "application/json, text/event-stream" };
    if (session) headers["Mcp-Session-Id"] = session;
    const body = { jsonrpc: "2.0", method, params };
    if (!notify) body.id = ++id;
    const response = await fetch(url, { method: "POST", headers, body: JSON.stringify(body) });
    session ??= response.headers.get("mcp-session-id");
    const text = await response.text();
    return text ? JSON.parse(text) : null;
}

async function call(name, args) {
    const answer = await rpc("tools/call", { name, arguments: args });
    if (!answer.result || answer.result.isError) throw new Error(`${name}: ${JSON.stringify(answer).slice(0, 900)}`);
    return answer.result.structuredContent;
}

// Runs the investigation of the log open in a tab
// @param marks - the numbers of the records of the story (make-demo-log.mjs)
// @param step - step(kind): waited for after each call, kind: "start", "program", "finding" or "result"
export async function investigation({ marks, step }) {
    session = null;
    await rpc("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "claude-code", version: "2.1.347" } });
    await rpc("notifications/initialized", {}, true);
    const { tabs } = await call("list_tabs", {});
    const logId = tabs[0].logId;

    const investigation = "USB music stopped";
    await call("create_investigation", { name: investigation, goal: "Find out why music from the USB stick stopped playing." });
    await step("start");

    const programs = [
        `const log = openLogById(${logId}); investigation.log = log;
const errors = log.records().where(col("level").between("fatal", "error"));
return errors.topMessages(10, {per: "app"});`,
        `const failed = investigation.log.records().where(col("payload").contains("NoSuchContainer"));
return {failed: failed.count(), first: failed.at(0)};`,
        `const usb = investigation.log.records().where(col("app").matches(re("PWRM|USBM|MIDX")));
return usb.select(["app", "level", "payload"]);`,
    ];
    for (const script of programs) {
        await call("run_script", { investigation, script, max_chars: 140 });
        await step("program");
    }

    const findings = [
        [marks.overCurrent, "Root cause: over-current on port USB2 (612 mA, limit 500 mA). The port is power-cycled."],
        [`${marks.disconnect},${marks.remounted}`, "The stick disconnects and comes back at /media/usb1 instead of /media/usb0."],
        [`${marks.published},${marks.scanSkipped}`, "Container 1001 was published for usb0. The indexer skips the rescan, so usb1 is never published."],
        [marks.noContainer, "The player still asks for container 1001: NoSuchContainer. First of 96 identical attempts."],
        [marks.idle, "The playlist gives up and goes IDLE. No track plays after this."],
    ];
    for (const [records, comment] of findings) {
        await call("add_finding", { investigation, logId, records, comment });
        await step("finding");
    }
}
