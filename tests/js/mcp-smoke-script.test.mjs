import { test } from "node:test";
import assert from "node:assert/strict";
import { parseSmokeArgs, strayLines } from "../../scripts/utils/mcp-smoke.mjs";

test("strayLines: every line a JSON-RPC 2.0 message passes; anything else is stray", () => {
    assert.deepEqual(strayLines('{"jsonrpc":"2.0","id":0,"result":{}}\n{"jsonrpc":"2.0","method":"x"}\n'), []);
    assert.deepEqual(strayLines(""), []);
    assert.deepEqual(strayLines('Sciter library loaded\n{"jsonrpc":"2.0","id":0,"result":{}}\n'), ["Sciter library loaded"]);
    assert.deepEqual(strayLines('{"id":0}\n[]\n\n'), ['{"id":0}', "[]", ""], "not 2.0, not an object, an empty line");
});

test("parseSmokeArgs: the log, no build, help; an unknown option fails", () => {
    assert.deepEqual(parseSmokeArgs([]), { log: null, build: true, help: false });
    assert.deepEqual(parseSmokeArgs(["--log", "a.dlt", "--no-build"]), { log: "a.dlt", build: false, help: false });
    assert.equal(parseSmokeArgs(["--help"]).help, true);
    assert.throws(() => parseSmokeArgs(["--log"]), /takes a file/);
    assert.throws(() => parseSmokeArgs(["--x"]), /unknown option/);
});
