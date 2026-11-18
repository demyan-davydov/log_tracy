// The MCP section of the Settings dialog, without Sciter (tests/js): the draft
// the form edits, whether saving it restarts the server, the token never shown,
// the state of the server (docs/stories/mcp.md, «Этап 8»). The settings are
// those of backend.mcpSettings().

// The draft of the section: { enabled, port, token, threads ("half", "max",
// "count"), count (of "count": the one saved, else half the cores), lowPriority,
// fullSpeed }. A number above the cores is half of them, as the server takes it
// (mcp/agent_scans, threadCount)
export function draftOf(settings) {
    const threads = settings.agentThreads;
    const half = Math.max(1, Math.floor(coresOf(settings.cores) / 2));
    const counted = Number.isInteger(threads) && threads > 0 && threads <= coresOf(settings.cores, threads);
    return {
        enabled: !!settings.enabled, port: settings.port, token: settings.token ?? "",
        threads: counted ? "count" : threads === "max" ? "max" : "half", count: counted ? threads : half,
        lowPriority: settings.agentPriority !== "normal", fullSpeed: settings.agentFullSpeed !== false
    };
}

// The numbers of threads to choose from: 1 to `cores`
export function threadCounts(cores) {
    return Array.from({ length: coresOf(cores) }, (_, i) => i + 1);
}

// `cores` if known, else `otherwise` (1: none)
function coresOf(cores, otherwise = 1) {
    return Number.isInteger(cores) && cores > 0 ? cores : otherwise;
}

// The settings of `draft` as backend.setMcpSettings takes them
export function settingsOf(draft) {
    const counted = draft.threads === "count" && Number.isInteger(draft.count) && draft.count > 0;
    return {
        enabled: draft.enabled, port: draft.port, token: draft.token,
        agentThreads: counted ? draft.count : draft.threads === "max" ? "max" : "half",
        agentPriority: draft.lowPriority ? "low" : "normal", agentFullSpeed: draft.fullSpeed
    };
}

// True if saving `draft` restarts the server: whether it is on, its port or
// its token changed (the agent pool changes without a restart)
export function restartNeeded(settings, draft) {
    const before = draftOf(settings);
    return before.enabled !== draft.enabled || before.port !== draft.port || before.token !== draft.token;
}

// True if `draft` differs from the settings in anything
export function changed(settings, draft) {
    return JSON.stringify(settingsOf(draftOf(settings))) !== JSON.stringify(settingsOf(draft));
}

// The port of `text`: a whole number from 1 to 65535, null if it isn't one
// (below 1024 the backend refuses it, saying why)
export function portOf(text) {
    const trimmed = String(text).trim();
    if (!/^\d+$/.test(trimmed)) return null;
    const port = Number(trimmed);
    return port >= 1 && port <= 65535 ? port : null;
}

// Unused for now: the section shows no token and no HTTP command (HTTP clients aren't offered)

// The token as shown: dots, as many whatever it is
export function maskedToken(token) {
    return "•".repeat(12);
}

// `command` with `token` in it masked
export function maskedCommand(command, token) {
    return token ? command.split(token).join(maskedToken(token)) : command;
}

// The state of the server as the section tells it: { kind ("off", "running",
// "failed": on, not serving, `error` says why), port, sessions, error }
export function stateOf(state) {
    if (!state || !state.enabled) return { kind: "off", port: state?.port ?? 0, sessions: 0, error: "" };
    return {
        kind: state.running ? "running" : "failed", port: state.port, sessions: state.sessions ?? 0,
        error: state.error ?? ""
    };
}

// What the section says under the switch, from the server's state as saved and whether the
// draft has it on: { kind: "none" }, { kind: "failed", error } (on, but not running), or
// { kind: "ends", sessions } (switched off: its AI sessions end on Save)
export function noteOf(state, enabled) {
    const now = stateOf(state);
    if (!enabled) return now.sessions ? { kind: "ends", sessions: now.sessions } : { kind: "none" };
    return now.kind === "failed" ? { kind: "failed", error: now.error } : { kind: "none" };
}
