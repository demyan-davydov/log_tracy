import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { burstUnits, createFeed, datagramOf, fileSource, isDlt, logcatLine, parseServerArgs, serverUsage, takeDue }
    from "../../scripts/utils/stream-server.mjs";

test("parseServerArgs: the defaults, then every option", () => {
    const { rate, head } = parseServerArgs([]);
    assert.ok(rate > 0 && head > 0, "sends by itself, and first enough to tell the format by");
    assert.ok(serverUsage.includes(`(default ${rate})`) && serverUsage.includes(`(default ${head})`), "told by the usage");
    assert.deepEqual(parseServerArgs([]),
        { file: null, port: 3490, rate, head, loop: false, udp: false, noStorageHeader: false, help: false });
    assert.deepEqual(parseServerArgs(["a.log", "--port", "4000", "--rate=500", "--head", "0", "--loop", "--udp",
        "--no-storage-header"]),
        { file: "a.log", port: 4000, rate: 500, head: 0, loop: true, udp: true, noStorageHeader: true, help: false });
});

test("parseServerArgs: a flag takes no value", () => {
    assert.throws(() => parseServerArgs(["--no-storage-header=false"]), /--no-storage-header/);
    assert.throws(() => parseServerArgs(["--loop=1"]), /--loop/);
});

test("parseServerArgs: refuses what it doesn't know", () => {
    assert.throws(() => parseServerArgs(["--speed", "1"]), /unknown option/);
    assert.throws(() => parseServerArgs(["--rate", "fast"]), /--rate/);
    assert.throws(() => parseServerArgs(["--port", "0"]), /--port/);
    assert.throws(() => parseServerArgs(["a", "b"]), /\bfile\b/, "a second file is refused");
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

// A DLT v1 record: a storage header of 16 bytes, then a standard header whose length (bytes
// 2..3, big-endian) counts it and the rest of the record
function dltRecord(payload) {
    const storage = Buffer.from("DLT\x01\0\0\0\0\0\0\0\0ECU\0", "latin1");
    const standard = Buffer.from([0x21, 0, 0, 0]);
    standard.writeUInt16BE(4 + payload.length, 2);
    return Buffer.concat([storage, standard, Buffer.from(payload)]);
}

// A message of protocol version 2 (no storage header): its base header of 7 bytes, the length
// (bytes 5..6, big-endian) counting it and the rest
function messageV2(payload) {
    const base = Buffer.from([0x40, 0, 0, 0x00, 0, 0, 0]);
    base.writeUInt16BE(7 + payload.length, 5);
    return Buffer.concat([base, Buffer.from(payload)]);
}

// A storage header of version 2: pattern, nanoseconds (4), seconds (5), the length of the ECU ID
function storageV2(ecu) {
    return Buffer.concat([Buffer.from("DLT\x02\0\0\0\0\0\0\0\0\0", "latin1"), Buffer.from([ecu.length]),
        Buffer.from(ecu)]);
}

function recordsOf(content, count, loop = false, options = { records: true }) {
    const folder = mkdtempSync(join(tmpdir(), "stream-server-"));
    const path = join(folder, "a.dlt");
    writeFileSync(path, content);
    const source = fileSource(path, loop, options);
    const taken = [];
    for (let i = 0; i < count; i++) taken.push(source.take(options.take ?? 1));
    source.close();
    rmSync(folder, { recursive: true });
    return taken;
}

test("fileSource: by records, a DLT file one whole record at a time, a cut last one not sent", () => {
    const one = dltRecord("first"), two = dltRecord("second record");
    const [a, b, rest] = recordsOf(Buffer.concat([one, two, one.subarray(0, 21)]), 3);
    assert.deepEqual(a, one);
    assert.deepEqual(b, two);
    assert.equal(rest.length, 0, "a record cut by the end of the file is not half sent");
});

test("fileSource: by records in a loop, a DLT file with no whole record ends, it is not read again forever", () => {
    const [none] = recordsOf(dltRecord("only").subarray(0, 21), 1, true);
    assert.equal(none.length, 0);
    const one = dltRecord("first");
    const [a, b, rest] = recordsOf(Buffer.concat([one, one.subarray(0, 21)]), 3, true);
    assert.deepEqual(a, one);
    assert.deepEqual(b, one, "a file with a whole record goes round");
    assert.deepEqual(rest, one);
});

test("fileSource: by records, storage headers and messages of both versions, mixed", () => {
    const v2 = Buffer.concat([storageV2("ECU1"), messageV2("two")]);
    const v1InV2 = Buffer.concat([storageV2("E"), dltRecord("one").subarray(16)]);
    const v2InV1 = Buffer.concat([dltRecord("").subarray(0, 16), messageV2("mixed")]);
    const taken = recordsOf(Buffer.concat([v2, v1InV2, v2InV1, v2.subarray(0, 20)]), 4);
    assert.deepEqual(taken.slice(0, 3), [v2, v1InV2, v2InV1]);
    assert.equal(taken[3].length, 0, "a cut last one is not sent");
});

test("fileSource: without storage headers, each record goes as its message alone", () => {
    const one = dltRecord("first"), two = Buffer.concat([storageV2("ECU1"), messageV2("second")]);
    const taken = recordsOf(Buffer.concat([one, two]), 3, false, { noStorageHeader: true });
    assert.deepEqual(taken.slice(0, 2), [one.subarray(16), messageV2("second")]);
    assert.equal(taken[2].length, 0);
    const [both] = recordsOf(Buffer.concat([one, two]), 1, false, { noStorageHeader: true, take: 2 });
    assert.deepEqual(both, Buffer.concat([one.subarray(16), messageV2("second")]), "several at once, one after another");
});

test("fileSource: without storage headers, a file that is not DLT with them is refused", () => {
    const folder = mkdtempSync(join(tmpdir(), "stream-server-"));
    const path = join(folder, "a.log");
    writeFileSync(path, "a line\n");
    try {
        assert.throws(() => fileSource(path, false, { noStorageHeader: true }), /storage headers/);
    } finally {
        rmSync(folder, { recursive: true });
    }
});

test("datagramOf: a line without its line break (the app adds one), a record as it is", () => {
    assert.equal(datagramOf(Buffer.from("a line\n"), false).toString(), "a line");
    assert.equal(datagramOf(Buffer.from("no break"), false).toString(), "no break");
    const record = dltRecord("x\n");
    assert.deepEqual(datagramOf(record, true), record);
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
    const half = client.got;
    assert.ok(half.length > 0 && half.length < "line-1\n".length && "line-1\n".startsWith(half), `a part of the line: ${half}`);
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
    assert.equal(said.length, 1, said.join("; "));
});

test("fileSource: by records, garbage is stepped over, a length too long is cut at the next storage header", () => {
    const one = dltRecord("first"), two = Buffer.concat([storageV2("ECU1"), messageV2("second")]);
    const long = dltRecord("long");
    long.writeUInt16BE(4 + 4 + 30, 18); // its length reaches into the records after it
    const garbage = Buffer.from("noise DL", "latin1");
    const taken = recordsOf(Buffer.concat([one, garbage, two, long, one, two]), 6, false, { noStorageHeader: true });
    assert.deepEqual(taken, [one.subarray(16), messageV2("second"), long.subarray(16), one.subarray(16),
        messageV2("second"), Buffer.alloc(0)]);
});

test("createFeed: over records without storage headers, a halved record joins back, a burst sends them all", () => {
    const folder = mkdtempSync(join(tmpdir(), "stream-server-"));
    const path = join(folder, "a.dlt");
    const one = dltRecord("first"), two = Buffer.concat([storageV2("ECU1"), messageV2("second")]);
    writeFileSync(path, Buffer.concat([one, two, one]));
    try {
        const source = fileSource(path, false, { noStorageHeader: true });
        const said = [], timers = [], clients = new Set();
        const client = { got: [], write(bytes) { this.got.push(Buffer.from(bytes)); } };
        clients.add(client);
        const feed = createFeed(source, clients, text => said.push(text), run => timers.push(run));
        feed.half();
        const half = Buffer.concat(client.got), message = one.subarray(16);
        assert.ok(half.length > 0 && half.length < message.length, "a part of the first message");
        assert.deepEqual(half, message.subarray(0, half.length), "its start");
        timers[0]();
        assert.deepEqual(Buffer.concat(client.got), one.subarray(16));
        feed.burst();
        assert.deepEqual(Buffer.concat(client.got), Buffer.concat([one.subarray(16), messageV2("second"), one.subarray(16)]));
        assert.ok(said.some(text => text.includes(`${burstUnits} records`)), said.join("; "));
        source.close();
    } finally {
        rmSync(folder, { recursive: true });
    }
});

test("fileSource: by records, a last record before a few stray bytes is whole, its payload not searched", () => {
    const carrier = dltRecord("x DLT\x01 inside"); // a storage pattern in its payload
    const stray = Buffer.from([0x11, 0x22]);
    const taken = recordsOf(Buffer.concat([carrier, stray]), 2);
    assert.deepEqual(taken, [carrier, Buffer.alloc(0)]);
});

test("fileSource: by records in a loop, a last record before a few stray bytes is sent on every pass", () => {
    const one = dltRecord("first"), last = dltRecord("last");
    const taken = recordsOf(Buffer.concat([one, last, Buffer.from([0x11, 0x22])]), 4, true);
    assert.deepEqual(taken, [one, last, one, last]);
});
