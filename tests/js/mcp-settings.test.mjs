// The MCP section of the Settings dialog, see resources/mcp-settings.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { draftOf, settingsOf, restartNeeded, changed, portOf, maskedToken, maskedCommand, stateOf, noteOf,
    threadCounts }
    from "../../resources/mcp-settings.js";

const saved = {
    enabled: true, port: 47231, token: "0123456789abcdef", agentThreads: "half", agentPriority: "low",
    agentFullSpeed: true, state: { running: true, port: 47231, sessions: 0, error: "" }
};

test("the draft of the section is the settings as the form edits them, and back", () => {
    const draft = draftOf(saved);
    assert.deepEqual(draft, { enabled: true, port: 47231, token: "0123456789abcdef", threads: "half", count: 1,
        lowPriority: true, fullSpeed: true });
    assert.deepEqual(settingsOf(draft), { enabled: true, port: 47231, token: "0123456789abcdef", agentThreads: "half",
        agentPriority: "low", agentFullSpeed: true });
    const numbered = draftOf({ ...saved, agentThreads: 3, agentPriority: "normal" });
    assert.equal(numbered.threads, "count");
    assert.equal(numbered.count, 3);
    assert.equal(numbered.lowPriority, false);
    assert.equal(settingsOf(numbered).agentThreads, 3, "a number of threads as a number");
    assert.equal(settingsOf(numbered).agentPriority, "normal");
    assert.equal(settingsOf({ ...numbered, count: 0 }).agentThreads, "half", "no number: half");
});

test("the server restarts only if whether it is on, its port or its token changed", () => {
    const draft = draftOf(saved);
    assert.equal(changed(saved, draft), false);
    assert.equal(restartNeeded(saved, { ...draft, threads: "max", lowPriority: false, fullSpeed: false }), false,
        "the agent pool: no restart");
    assert.equal(changed(saved, { ...draft, threads: "max" }), true);
    assert.equal(restartNeeded(saved, { ...draft, port: 48000 }), true);
    assert.equal(restartNeeded(saved, { ...draft, token: "new" }), true);
    assert.equal(restartNeeded(saved, { ...draft, enabled: false }), true);
});

test("a port is a whole number up to 65535", () => {
    assert.equal(portOf(" 47231 "), 47231);
    for (const text of ["", "abc", "12.5", "0", "70000", "-1", "1e3"]) assert.equal(portOf(text), null, text);
});

test("the token is never shown: masked, the same length whatever it is, in the commands too", () => {
    assert.equal(maskedToken("0123456789abcdef"), maskedToken("x"));
    assert.ok(!maskedToken("0123456789abcdef").includes("0"));
    const command = `claude mcp add ... --header "Authorization: Bearer 0123456789abcdef"`;
    assert.equal(maskedCommand(command, "0123456789abcdef"), `claude mcp add ... --header "Authorization: Bearer ${maskedToken("t")}"`);
    assert.equal(maskedCommand("no token here", ""), "no token here");
});

test("the state of the server as the section tells it", () => {
    assert.deepEqual(stateOf({ enabled: true, running: true, port: 47231, sessions: 2, error: "" }),
        { kind: "running", port: 47231, sessions: 2, error: "" });
    assert.equal(stateOf({ enabled: false, running: false, port: 47231, sessions: 0, error: "" }).kind, "off");
    assert.deepEqual(stateOf({ enabled: true, running: false, port: 47231, sessions: 0, error: "Port 47231 is busy" }),
        { kind: "failed", port: 47231, sessions: 0, error: "Port 47231 is busy" });
    assert.equal(stateOf(null).kind, "off", "no server: off");
});

test("the note under the switch: why a server on isn't running, or the sessions a switch off ends", () => {
    const running = (sessions) => ({ enabled: true, running: true, port: 1, sessions, error: "" });
    assert.deepEqual(noteOf(running(2), true), { kind: "none" }, "on and running: nothing to say");
    assert.deepEqual(noteOf(running(2), false), { kind: "ends", sessions: 2 }, "switched off: its sessions end on Save");
    assert.deepEqual(noteOf(running(0), false), { kind: "none" }, "switched off, no session: nothing ends");
    const failed = { enabled: true, running: false, port: 1, error: "Port 1 is busy" };
    assert.deepEqual(noteOf(failed, true), { kind: "failed", error: "Port 1 is busy" });
    assert.deepEqual(noteOf(failed, false), { kind: "none" }, "switched off: why it failed doesn't matter");
    assert.deepEqual(noteOf({ enabled: false }, true), { kind: "none" }, "off till Save");
    assert.deepEqual(noteOf(null, true), { kind: "none" });
});

test("a number of threads is chosen from 1 to the cores; none saved, half of them is offered", () => {
    assert.deepEqual(threadCounts(4), [1, 2, 3, 4]);
    assert.deepEqual(threadCounts(0), [1], "cores unknown: one");
    assert.deepEqual(threadCounts(undefined), [1]);
    const eight = { ...saved, cores: 8 };
    assert.equal(draftOf(eight).count, 4, "half the cores offered while the threads are half");
    assert.equal(draftOf({ ...eight, agentThreads: "max" }).count, 4);
    assert.deepEqual([draftOf({ ...eight, agentThreads: 6 }).threads, draftOf({ ...eight, agentThreads: 6 }).count],
        ["count", 6], "a number saved is kept");
    const tooMany = draftOf({ ...eight, agentThreads: 12 });
    assert.deepEqual([tooMany.threads, tooMany.count], ["half", 4],
        "more than the cores: half of them, as the server takes it");
});
