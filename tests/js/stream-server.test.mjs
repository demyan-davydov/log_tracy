import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { createFeed, fileSource, isDlt, logcatLine, parseServerArgs, takeDue } from "../../scripts/utils/stream-server.mjs";

test("parseServerArgs: the defaults, then every option", () => {
    assert.deepEqual(parseServerArgs([]),
        { file: null, port: 3490, rate: 10, head: 50, loop: false, help: false });
    assert.deepEqual(parseServerArgs(["a.log", "--port", "4000", "--rate=500", "--head", "0", "--loop"]),
        { file: "a.log", port: 4000, rate: 500, head: 0, loop: true, help: false });
});

test("parseServerArgs: refuses what it doesn't know", () => {
    assert.throws(() => parseServerArgs(["--speed", "1"]), /unknown option/);
    assert.throws(() => parseServerArgs(["--rate", "fast"]), /--rate/);
    assert.throws(() => parseServerArgs(["--port", "0"]), /--port/);
    assert.throws(() => parseServerArgs(["a", "b"]), /one file/);
});

test("logcatLine: a threadtime line that carries its number", () => {
    const line = logcatLine(7, new Date(2026, 0, 2, 3, 4, 5, 6));
    assert.match(line, /^01-02 03:04:05\.006 +\d+ +\d+ [VDIWE] \w+: .*#7\n$/);
});

test("takeDue: whole units of the time passed, the fraction carried over", () => {
    const pace = { owed: 0 };
    assert.equal(takeDue(pace, 3, 100), 0);
    assert.equal(takeDue(pace, 3, 100), 0);
    assert.equal(takeDue(pace, 3, 400), 1);
    assert.equal(takeDue(pace, 1000, 100), 100);
});

test("isDlt: by the pattern of a storage header", () => {
    assert.equal(isDlt(Buffer.from("DLT\x01rest")), true);
    assert.equal(isDlt(Buffer.from("DLT\x02rest")), true);
    assert.equal(isDlt(Buffer.from("DLT started\n")), false);
});

function linesOf(content, loop, count) {
    const folder = mkdtempSync(join(tmpdir(), "stream-server-"));
    const path = join(folder, "a.log");
    writeFileSync(path, content);
    const source = fileSource(path, loop);
    const text = source.take(count).toString();
    source.close();
    rmSync(folder, { recursive: true });
    return text;
}

test("fileSource: a last line with no line break is not glued to the first of the next pass", () => {
    assert.equal(linesOf("a\nlast", true, 4), "a\nlast\na\nlast\n");
    assert.equal(linesOf("a\nlast", false, 4), "a\nlast");
});

// A feed over numbered lines, with clients that keep what they got and a timer run by hand
function feedOf(lines) {
    const said = [], timers = [];
    let n = 0;
    const source = { unit: "lines", take: count => {
        let text = "";
        for (let i = 0; i < count && n < lines; i++) text += `line-${++n}\n`;
        return Buffer.from(text);
    } };
    const clients = new Set();
    const feed = createFeed(source, clients, text => said.push(text), run => timers.push(run));
    const join_ = () => {
        const client = { got: "", write(bytes) { this.got += bytes; } };
        clients.add(client);
        return client;
    };
    const leave = client => { clients.delete(client); feed.gone(client); };
    return { feed, join: join_, leave, said, timers };
}

test("createFeed: nothing gets between the halves of a line, a burst neither", () => {
    const { feed, join, timers } = feedOf(10);
    const client = join();
    feed.half();
    feed.burst();
    feed.send(2);
    assert.equal(client.got, "lin");
    timers[0]();
    assert.equal(client.got, "line-1\n");
});

test("createFeed: the rest of a halved line is not for a connection made after its first half", () => {
    const { feed, join, leave, timers } = feedOf(10);
    const first = join();
    feed.half();
    leave(first);
    const second = join();
    feed.send(1);
    assert.equal(second.got, "line-2\n", "the feed goes on at once");
    timers[0]();
    assert.equal(second.got, "line-2\n");
});

test("createFeed: the end of what there is to send is told once", () => {
    const { feed, join, said } = feedOf(1);
    join();
    feed.send(1);
    feed.send(0);
    assert.deepEqual(said, []);
    feed.send(1);
    feed.send(1);
    assert.equal(said.filter(text => /no more/.test(text)).length, 1);
});
