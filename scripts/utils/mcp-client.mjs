// A client of MCP over the stdio of a process (`log_tracy --mcp --headless`), for the scripts that drive the server
// as a client would (mcp-smoke, script-passes, mcp-eval): requests and their answers by id, a line of JSON each, the
// whole stdout kept to check it holds nothing else.

const statelessVersion = "2026-07-28";
const tasksExtension = "io.modelcontextprotocol/tasks";

export class McpClient {
    /// `child`: a process with stdin and stdout streams. `name`: the client's name the server is told; `timeoutMs`:
    /// how long a request waits for its answer by default; `throwOnError`: call() throws the answer of a tool that is
    /// an error instead of returning it
    constructor(child, { name = "log-tracy-script", timeoutMs = 30000, throwOnError = false } = {}) {
        this.child = child;
        this.name = name;
        this.timeoutMs = timeoutMs;
        this.throwOnError = throwOnError;
        this.stdout = "";
        this.pending = new Map();
        this.nextId = 0;
        child.stdout.setEncoding("utf8");
        let buffer = "";
        child.stdout.on("data", (chunk) => {
            this.stdout += chunk;
            buffer += chunk;
            let end;
            while ((end = buffer.indexOf("\n")) >= 0) {
                const line = buffer.slice(0, end);
                buffer = buffer.slice(end + 1);
                let message;
                try {
                    message = JSON.parse(line);
                } catch {
                    continue; // not a message: the caller looks at this.stdout if it cares
                }
                const waiting = this.pending.get(message.id);
                if (waiting) {
                    this.pending.delete(message.id);
                    waiting(message);
                }
            }
        });
    }

    notify(method, params = {}) {
        this.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n");
    }

    /// Fails every request still waiting: the process ended
    failAll(reason) {
        for (const waiting of this.pending.values()) waiting({ error: { message: reason } });
        this.pending.clear();
    }

    /// Sends a request. @returns its result; fails on an error answer or none in `timeoutMs`
    ask(method, params = {}, timeoutMs = this.timeoutMs) {
        const id = this.nextId++;
        return new Promise((done, fail) => {
            const timer = setTimeout(() => {
                this.pending.delete(id);
                fail(new Error(`no answer to ${method} in ${timeoutMs / 1000} s`));
            }, timeoutMs);
            this.pending.set(id, (message) => {
                clearTimeout(timer);
                if (message.error) fail(new Error(`${method}: ${message.error.message}`));
                else done(message.result);
            });
            this.child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
        });
    }

    /// A session of revision 2025-06-18: initialize, then notifications/initialized. @returns the answer of initialize
    async initialize() {
        const result = await this.ask("initialize", { protocolVersion: "2025-06-18", capabilities: {},
            clientInfo: { name: this.name, version: "1" } });
        this.notify("notifications/initialized");
        return result;
    }

    /// A request of revision 2026-07-28: no session, its version, capabilities and client in its _meta. `tasks`: the
    /// client takes tasks of MCP; `timeoutMs`: how long to wait for the answer
    askStateless(method, params = {}, { tasks = false, timeoutMs } = {}) {
        const capabilities = tasks ? { extensions: { [tasksExtension]: {} } } : {};
        const _meta = {
            "io.modelcontextprotocol/protocolVersion": statelessVersion,
            "io.modelcontextprotocol/clientCapabilities": capabilities,
            "io.modelcontextprotocol/clientInfo": { name: this.name, version: "1" },
        };
        return this.ask(method, { ...params, _meta }, timeoutMs);
    }

    /// Calls a tool. @returns its text (the parts joined by lines), its data (structuredContent) and whether it is an
    /// error: a refusal is a result unless throwOnError
    async call(name, args) {
        const result = await this.ask("tools/call", { name, arguments: args });
        const text = result.content.map((c) => c.text).join("\n");
        if (result.isError && this.throwOnError) throw new Error(`${name}: ${text}`);
        return { text, data: result.structuredContent, error: !!result.isError };
    }
}
