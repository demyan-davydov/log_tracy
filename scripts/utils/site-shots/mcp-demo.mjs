// Drives the demo investigation of the MCP screenshot over HTTP against the copy on port 47299
// (settings-mcp.json of prepare.mjs). Run once per start of the copy: .ai/workflows/site-screenshots.md.
import { fileURLToPath } from "node:url";

const url = "http://127.0.0.1:47299/mcp";
const log = fileURLToPath(new URL("../../../build/demo/headunit-media.dlt", import.meta.url));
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
  console.log(name, JSON.stringify(answer.result?.structuredContent ?? answer.result ?? answer.error).slice(0, 700));
  return answer.result?.structuredContent;
}

await rpc("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "claude-code", version: "2.1.347" } });
await rpc("notifications/initialized", {}, true);

const old = "media playback failure";
await call("create_investigation", { name: old, goal: "Look at the media errors of the head unit." });
await call("close_investigation", { name: old });

const investigation = "USB music stopped";
await call("create_investigation", { name: investigation, goal: "Find out why music from the USB stick stopped playing." });

const run = script => call("run_script", { investigation, script, max_chars: 140 });
const opened = await run(`const log = openLog("${log}"); investigation.log = log;
const errs = log.records().where(col("level").range("fatal","error"));
return {logId: log.id(), errors: errs.topMessages(10, {per: "app"})};`);
await run(`const all = investigation.log.records();
const failed = all.where(col("payload").contains("NoSuchContainer"));
return {failed: failed.count(), first: failed.at(0)};`);
await run(`const all = investigation.log.records();
const story = all.where(col("app").matches(re("PWRM|USBM|MIDX")));
return story.materialize(["app", "level", "payload"]);`);

const logId = opened.opened[0].logId;
const findings = [
  [694479, "Root cause: over-current on port USB2 (612 mA, limit 500 mA), the port is power cycled."],
  ["694540,696703", "The stick disconnects and comes back as /dev/sdb1, now mounted at /media/usb1 instead of /media/usb0."],
  ["78411,696734", "Container 1001 was published for usb0. After the remount the indexer skips the rescan, so the new mount is never published."],
  [697547, "The player still asks for container 1001: NoSuchContainer. First of 96 identical attempts."],
  [697578, "The playlist gives up with ConnectionRefused and goes IDLE. No track plays after this."],
];
for (const [records, comment] of findings) await call("add_finding", { investigation, logId, records, comment });
