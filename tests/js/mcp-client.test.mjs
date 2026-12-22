import { test } from "node:test";
import assert from "node:assert/strict";
import { PassThrough } from "node:stream";
import { McpClient } from "../../scripts/utils/mcp-client.mjs";

/// A child process of streams only: what the client writes to its stdin is read back as lines
function fakeChild() {
    const child = { stdin: new PassThrough(), stdout: new PassThrough() };
    child.sent = [];
    child.stdin.setEncoding("utf8");
    child.stdin.on("data", (chunk) => child.sent.push(...chunk.split("\n").filter(Boolean).map((l) => JSON.parse(l))));
    child.answer = (message) => child.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
    return child;
}

const tick = () => new Promise((done) => setImmediate(done));

test("McpClient.ask: a request with its id, its answer by that id, even split across chunks", async () => {
    const child = fakeChild();
    const client = new McpClient(child);
    const asked = client.ask("tools/list", { a: 1 });
    await tick();
    const { id } = child.sent[0];
    assert.deepEqual(child.sent[0], { jsonrpc: "2.0", id, method: "tools/list", params: { a: 1 } });
    const line = JSON.stringify({ jsonrpc: "2.0", id, result: { tools: [] } }) + "\n";
    child.stdout.write(line.slice(0, 10));
    child.stdout.write(line.slice(10));
    assert.deepEqual(await asked, { tools: [] });
    assert.equal(client.stdout, line, "the whole stdout is kept");
});

test("McpClient.ask: an error answer and a process that ended fail the request", async () => {
    const child = fakeChild();
    const client = new McpClient(child);
    const refused = client.ask("x");
    await tick();
    child.answer({ id: child.sent[0].id, error: { code: -32601, message: "no such method" } });
    await assert.rejects(refused, /x: no such method/);
    const waiting = client.ask("y");
    client.failAll("the process ended with 1");
    await assert.rejects(waiting, /the process ended with 1/);
});

test("McpClient.ask: no answer in time fails", async () => {
    const client = new McpClient(fakeChild(), { timeoutMs: 10 });
    await assert.rejects(client.ask("slow"), /no answer to slow in 0.01 s/);
});

test("McpClient.call: the text, the data and whether it is an error; throwOnError throws it", async () => {
    const child = fakeChild();
    const client = new McpClient(child);
    const ok = client.call("run_script", { script: "return 1;" });
    await tick();
    assert.deepEqual(child.sent[0].params, { name: "run_script", arguments: { script: "return 1;" } });
    child.answer({ id: child.sent[0].id, result: { content: [{ type: "text", text: "1" }, { type: "text", text: "note" }],
        structuredContent: { value: 1 } } });
    assert.deepEqual(await ok, { text: "1\nnote", data: { value: 1 }, error: false });
    const bad = client.call("run_script", {});
    await tick();
    assert.notEqual(child.sent[1].id, child.sent[0].id, "an id a request: the answers are told apart by it");
    child.answer({ id: child.sent[1].id, result: { content: [{ type: "text", text: "Error in openLog" }], isError: true } });
    assert.deepEqual(await bad, { text: "Error in openLog", data: undefined, error: true });

    const strict = new McpClient(child, { throwOnError: true });
    const thrown = strict.call("add_finding", {});
    await tick();
    child.answer({ id: 0, result: { content: [{ type: "text", text: "no log 3" }], isError: true } });
    await assert.rejects(thrown, /add_finding: no log 3/);
});

test("McpClient.initialize: the version and the client's name, then initialized", async () => {
    const child = fakeChild();
    const client = new McpClient(child, { name: "mcp-eval" });
    const init = client.initialize();
    await tick();
    assert.equal(child.sent[0].method, "initialize");
    assert.deepEqual(child.sent[0].params.clientInfo, { name: "mcp-eval", version: "1" });
    child.answer({ id: 0, result: { protocolVersion: "2025-06-18" } });
    assert.deepEqual(await init, { protocolVersion: "2025-06-18" });
    await tick();
    assert.deepEqual(child.sent[1], { jsonrpc: "2.0", method: "notifications/initialized", params: {} });
});

test("McpClient.askStateless: the version, capabilities and client in _meta, tasks when asked", async () => {
    const child = fakeChild();
    const client = new McpClient(child, { name: "mcp-smoke" });
    const asked = client.askStateless("tools/list", {}, { tasks: true });
    await tick();
    assert.deepEqual(child.sent[0].params._meta, {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": { extensions: { "io.modelcontextprotocol/tasks": {} } },
        "io.modelcontextprotocol/clientInfo": { name: "mcp-smoke", version: "1" },
    });
    client.failAll("done");
    await assert.rejects(asked, /done/);
});
