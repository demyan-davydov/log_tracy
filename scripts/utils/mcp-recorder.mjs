// A stub MCP server that records what a client sends (docs/experiments/2026-12-13-claude-code-mcp-2026-07-28.md):
// every message, and over HTTP its method, path and headers, as a line of JSON in the log. It speaks revision
// 2026-07-28 (server/discover, _meta, the tasks extension: a call of `slow` is answered as a task) and the legacy
// initialize. Not Log Tracy: it only shows what a client such as Claude Code does.
// `node scripts/utils/mcp-recorder.mjs --help` for the options.
import fs from "node:fs";
import http from "node:http";
import crypto from "node:crypto";

const usage = `A stub MCP server that records what a client sends.

  node scripts/utils/mcp-recorder.mjs http <port> <log> [options]
  node scripts/utils/mcp-recorder.mjs stdio <log> [options]

  --modern-only   refuse initialize (a server of 2026-07-28 only)
  --legacy-only   refuse the requests of 2026-07-28 (-32601), as a server that doesn't know it
  --help          this text

Tools: echo (answers at once) and slow (after REC_SLOW_MS, 15000 by default; to a client
that declares the tasks extension, a task after REC_SYNC_MS, 3000). A client to try it:
  claude -p "Call mcp__rec__slow with text 'a'" --strict-mcp-config --mcp-config <config> --allowedTools mcp__rec__slow`;

if (process.argv.includes("--help") || process.argv.length < 4) {
    console.log(usage);
    process.exit(0);
}

const [mode, ...rest] = process.argv.slice(2);
const modernOnly = rest.includes("--modern-only");
const legacyOnly = rest.includes("--legacy-only");
const args = rest.filter(a => !a.startsWith("--"));
const port = mode === "http" ? Number(args[0]) : 0;
const logPath = mode === "http" ? args[1] : args[0];
const slowMs = Number(process.env.REC_SLOW_MS ?? 15000);
const syncMs = Number(process.env.REC_SYNC_MS ?? 3000);
const TASKS = "io.modelcontextprotocol/tasks";
const start = Date.now();

function log(entry) {
    fs.appendFileSync(logPath, JSON.stringify({ t: Date.now() - start, ...entry }) + "\n");
}

const tools = [
    { name: "echo", description: "Answers its text at once", inputSchema: { type: "object", properties: { text: { type: "string" } } } },
    { name: "slow", description: "Answers its text after a while (" + slowMs / 1000 + " s). A result answered as a task is kept 10 minutes after it ends.",
      inputSchema: { type: "object", properties: { text: { type: "string" } } } },
];
const tasks = new Map();

function taskView(task) {
    const v = { taskId: task.taskId, status: task.status, statusMessage: task.statusMessage, createdAt: task.createdAt,
        lastUpdatedAt: task.lastUpdatedAt, ttlMs: 600000, pollIntervalMs: 2000 };
    if (task.status === "completed") v.result = task.result;
    return v;
}

function text(t) { return { content: [{ type: "text", text: t }], isError: false }; }

// @returns the result of a request, a promise of it, or throws {code, message, data}
function handle(msg, legacy) {
    const meta = msg.params?._meta ?? {};
    const caps = meta["io.modelcontextprotocol/clientCapabilities"] ?? {};
    const wantsTasks = !legacy && caps.extensions && TASKS in caps.extensions;
    if (legacyOnly && !legacy)
        throw { code: -32601, message: "Method not found" };
    switch (msg.method) {
    case "initialize":
        if (modernOnly)
            throw { code: -32022, message: "Unsupported protocol version", data: { supported: ["2026-07-28"], requested: msg.params?.protocolVersion } };
        return { protocolVersion: "2025-11-25", capabilities: { tools: {} }, serverInfo: { name: "rec", version: "0" } };
    case "server/discover":
        return { resultType: "complete", supportedVersions: ["2026-07-28"],
            capabilities: { tools: {}, extensions: { [TASKS]: {} } }, instructions: "A stub that records requests.",
            ttlMs: 60000, cacheScope: "private", _meta: { "io.modelcontextprotocol/serverInfo": { name: "rec", version: "0" } } };
    case "ping":
        return {};
    case "tools/list":
        return legacy ? { tools } : { resultType: "complete", tools, ttlMs: 60000, cacheScope: "private" };
    case "tools/call": {
        const name = msg.params?.name, said = msg.params?.arguments?.text ?? "";
        if (name === "echo")
            return legacy ? text("echo: " + said) : { resultType: "complete", ...text("echo: " + said) };
        if (name !== "slow")
            throw { code: -32602, message: "no such tool " + name };
        if (!wantsTasks)
            return new Promise(r => setTimeout(() => r(legacy ? text("slow: " + said) : { resultType: "complete", ...text("slow: " + said) }), slowMs));
        const now = new Date().toISOString();
        const task = { taskId: crypto.randomUUID(), status: "working", statusMessage: "Running; its result is kept 10 minutes after it ends",
            createdAt: now, lastUpdatedAt: now };
        tasks.set(task.taskId, task);
        setTimeout(() => {
            if (task.status !== "working") return;
            task.status = "completed";
            task.lastUpdatedAt = new Date().toISOString();
            task.result = { resultType: "complete", ...text("slow (task): " + said) };
            log({ event: "task completed", taskId: task.taskId });
        }, slowMs);
        // answers at once if it ends soon, as a task otherwise (here: always a task past syncMs)
        return new Promise(r => setTimeout(() => r({ resultType: "task", ...taskView(task) }), Math.min(syncMs, slowMs)));
    }
    case "tasks/get": {
        const task = tasks.get(msg.params?.taskId);
        if (!task) throw { code: -32602, message: "no such task" };
        return { resultType: "complete", ...taskView(task) };
    }
    case "tasks/cancel": {
        const task = tasks.get(msg.params?.taskId);
        if (!task) throw { code: -32602, message: "no such task" };
        if (task.status === "working") { task.status = "cancelled"; task.lastUpdatedAt = new Date().toISOString(); }
        return { resultType: "complete" };
    }
    default:
        throw { code: -32601, message: "Method not found: " + msg.method };
    }
}

async function answer(msg, legacy) {
    try {
        return { jsonrpc: "2.0", id: msg.id, result: await handle(msg, legacy) };
    } catch (e) {
        if (!("code" in e)) throw e;
        return { jsonrpc: "2.0", id: msg.id, error: e };
    }
}

const isModern = msg => !!msg.params?._meta?.["io.modelcontextprotocol/protocolVersion"];

if (mode === "http") {
    const legacySessions = new Set();
    http.createServer((req, res) => {
        let body = "";
        req.on("data", c => body += c);
        res.on("close", () => { if (!res.writableEnded) log({ event: "client closed before the answer", url: req.url }); });
        req.on("end", async () => {
            let msg = null;
            try { msg = body ? JSON.parse(body) : null; } catch { }
            log({ dir: "in", http: req.method, url: req.url, headers: req.headers, msg: msg ?? body });
            const send = (status, obj, headers = {}) => {
                const content = obj === undefined ? "" : JSON.stringify(obj);
                log({ dir: "out", status, headers, msg: obj });
                res.writeHead(status, { "content-type": "application/json", ...headers });
                res.end(content);
            };
            if (req.method !== "POST") return send(405, undefined);
            if (!msg || !msg.method) return send(202, undefined);
            if (!("id" in msg)) return send(202, undefined);
            const legacy = !isModern(msg);
            const sid = req.headers["mcp-session-id"];
            if (msg.method === "initialize") {
                const reply = await answer(msg, true);
                if (reply.error) return send(400, reply);
                const id = crypto.randomUUID();
                legacySessions.add(id);
                return send(200, reply, { "mcp-session-id": id });
            }
            if (legacyOnly && !legacy)
                return send(400, { jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "Method not found" } });
            if (legacy && !legacySessions.has(sid))
                return send(400, { jsonrpc: "2.0", id: msg.id, error: { code: -32022, message: "Unsupported protocol version",
                    data: { supported: modernOnly ? ["2026-07-28"] : ["2026-07-28", "2025-11-25"], requested: null } } });
            const reply = await answer(msg, legacy);
            send(reply.error ? 400 : 200, reply);
        });
    }).listen(port, "127.0.0.1", () => log({ event: "listening", port, modernOnly }));
} else {
    log({ event: "stdio started", modernOnly });
    let buf = "", legacy = null;
    process.stdin.on("data", async chunk => {
        buf += chunk;
        let i;
        while ((i = buf.indexOf("\n")) >= 0) {
            const line = buf.slice(0, i).trim();
            buf = buf.slice(i + 1);
            if (!line) continue;
            let msg;
            try { msg = JSON.parse(line); } catch { log({ dir: "in", bad: line }); continue; }
            log({ dir: "in", msg });
            if (!msg.method || !("id" in msg)) continue;
            const reply = await answer(msg, !isModern(msg));
            log({ dir: "out", msg: reply });
            process.stdout.write(JSON.stringify(reply) + "\n");
        }
    });
    process.stdin.on("end", () => { log({ event: "stdin ended" }); process.exit(0); });
}
