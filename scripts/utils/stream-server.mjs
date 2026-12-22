// A TCP server that sends a log as it is written, to try the streams of Log Tracy by hand: the
// app is its client (File, Open Stream...). Keys pause it, drop the connection, take the server
// down and cut a unit in two. With --udp it sends datagrams to the port the app listens on
// instead, a line or a DLT record each; --no-storage-header sends the records of a DLT file
// without their storage headers. The options: `node scripts/utils/stream-server.mjs --help`.
// Tests: tests/js/stream-server.test.mjs.
import { closeSync, openSync, readSync, realpathSync } from "node:fs";
import { createSocket } from "node:dgram";
import { createServer } from "node:net";
import { emitKeypressEvents } from "node:readline";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const serverUsage = `A TCP server that sends a log to whoever connects: a try of the streams of Log Tracy.
With --udp it sends datagrams to a port instead.

Usage: node scripts/utils/stream-server.mjs [file] [options]

What is sent:
  (no file)    made-up lines of Android logcat, numbered, one after another
  a text file  line by line
  a DLT file   with storage headers (of version 1 or 2, messages of version 1 or 2, mixed):
               over TCP in pieces of 1 KiB as it is, records cut anywhere, as a file is
               copied; over UDP a whole record a datagram; with --no-storage-header a whole
               record at a time without its storage header, over TCP and UDP alike

Options:
  --port N     where to listen, on 127.0.0.1 (default 3490); with --udp, where to send
  --rate N     units a second (default 10): lines, records, or KiB of a DLT file over TCP
  --head N     units sent at once to the first client, to tell the format by (default 50)
  --loop       the file again from its start when it ends
  --udp        not a server: sends datagrams to 127.0.0.1:<port>, where the app listens
               (open udp://:<port>): a line each, without its line break, or a whole DLT
               record each
  --no-storage-header
               a DLT file sent as a DLT daemon (over TCP) or an ECU (over UDP) sends it:
               each record without its storage header; --rate and --head count records
  -h, --help   this help

Keys, in the terminal it runs in:
  p  pause / go on            b  a burst: 100 000 lines or records, or 10 MiB of DLT pieces
  h  half a unit (a line, a record, a piece), then its rest 3 s later: a cut first message
  d  drop the connection      the app connects again
  x  take the server down / up
  s  how much was sent        q  quit (Ctrl+C too)
  With --udp only p, s and q.

Nothing is sent while no client is connected, so no unit is lost between two connections.
With --udp it is sent whether the app listens or not: UDP can't tell.

Examples:
  node scripts/utils/stream-server.mjs
      logcat lines over TCP: open tcp://127.0.0.1:3490 in the app
  node scripts/build.mjs gen-log build/v2.dlt --format dlt-v2 --count 10000
  node scripts/utils/stream-server.mjs build/v2.dlt --no-storage-header --rate 20
      DLT of version 2 as a DLT daemon sends it, 20 messages a second
  node scripts/utils/stream-server.mjs build/v2.dlt --udp --port 3491 --no-storage-header
      the same as datagrams: open udp://:3491 in the app
`;

const keysHelp = `keys:  p  pause / go on          b  a burst (100 000 lines or records, 10 MiB of DLT)
       h  half a unit, then its rest 3 s later
       d  drop the connection (the app connects again)
       x  take the server down / up    s  how much was sent    q  quit    (--help: all of it)`;

/// The command line: `{ file, port, rate, head, loop, udp, help }`.
export function parseServerArgs(argv) {
    const options = { file: null, port: 3490, rate: 10, head: 50, loop: false, udp: false, noStorageHeader: false,
        help: false };
    const least = { port: 1, rate: 1, head: 0 };
    for (let i = 0; i < argv.length; i++) {
        const [name, inline] = argv[i].split(/=(.*)/s);
        const flag = { "--help": "help", "-h": "help", "--loop": "loop", "--udp": "udp",
            "--no-storage-header": "noStorageHeader" }[name];
        if (flag) {
            if (inline !== undefined) throw new Error(`${name} takes no value`);
            options[flag] = true;
        }
        else if (name.startsWith("--") && name.slice(2) in least) {
            const key = name.slice(2);
            const value = inline ?? argv[++i];
            const n = Number(value);
            if (!/^\d+$/.test(value ?? "") || n < least[key] || (key === "port" && n > 65535))
                throw new Error(`${name} needs a number, not "${value ?? ""}"`);
            options[key] = n;
        } else if (name.startsWith("-")) throw new Error(`unknown option ${argv[i]} (--help)`);
        else if (options.file !== null) throw new Error("one file only");
        else options.file = argv[i];
    }
    return options;
}

const tags = ["ActivityManager", "WifiService", "AudioFlinger", "BatteryStats", "NetworkMonitor"];
const texts = ["request done", "state changed", "retrying the call", "buffer is nearly full", "timed out"];
// Mostly the quiet levels, an error now and then
const levels = "VDDDIIIIIIWWE";

/// Line `n` of the made-up log, in the `threadtime` format of logcat, with its line break.
export function logcatLine(n, now) {
    const two = value => String(value).padStart(2, "0");
    const time = `${two(now.getMonth() + 1)}-${two(now.getDate())} ${two(now.getHours())}:`
        + `${two(now.getMinutes())}:${two(now.getSeconds())}.${String(now.getMilliseconds()).padStart(3, "0")}`;
    const pid = 1000 + (n % tags.length) * 111;
    return `${time} ${String(pid).padStart(5)} ${String(pid + n % 3).padStart(5)} `
        + `${levels[(n * 7) % levels.length]} ${tags[n % tags.length]}: ${texts[(n * 3) % texts.length]} #${n}\n`;
}

/// The whole units due after `msecs` more at `rate` a second; `pace.owed` keeps the fraction.
export function takeDue(pace, rate, msecs) {
    pace.owed += rate * msecs / 1000;
    const due = Math.floor(pace.owed + 1e-9);
    pace.owed -= due;
    return due;
}

/// Whether these first bytes are those of a DLT file with storage headers.
export function isDlt(bytes) {
    return bytes.length >= 4 && bytes.toString("latin1", 0, 3) === "DLT" && (bytes[3] === 1 || bytes[3] === 2);
}

// What is sent: `take(n)` gives the next n units (lines, or KiB of DLT) as one Buffer, an empty
// one when there is no more
function madeUpSource() {
    let n = 0;
    return {
        unit: "lines",
        take(count) {
            const now = new Date();
            let text = "";
            for (let i = 0; i < count; i++) text += logcatLine(++n, now);
            return Buffer.from(text);
        },
    };
}

/// The lines or records of a burst; a source counted in KiB (a DLT file sent in pieces) bursts 10 MiB instead
export const burstUnits = 100_000;

/// What goes to the clients: `send(n)` the next n units of `source`, `burst()` many at once,
/// `half()` half a unit now and its rest later. `gone(client)` when one disconnects. `clients`
/// is the set of those connected, `say` tells the person, `later` runs the rest of a half
export function createFeed(source, clients, say, later = run => setTimeout(run, 3000)) {
    // Who has the first half of a line and waits for its rest, null when no line is cut
    let waiting = null;
    let ended = false, sent = 0;
    const write = (bytes, to = clients) => {
        sent += bytes.length;
        for (const client of to) client.write(bytes);
    };
    const take = count => {
        const bytes = source.take(count);
        if (count > 0 && !bytes.length && !ended) {
            ended = true;
            say("no more to send: the file has ended (--loop sends it again)");
        }
        return bytes;
    };
    const next = count => {
        const bytes = take(count);
        if (bytes.length) write(bytes);
    };
    return {
        get halved() {
            return waiting !== null;
        },
        get sent() {
            return sent;
        },
        send(count) {
            if (!waiting) next(count);
        },
        burst() {
            if (!clients.size) return say("no client");
            if (waiting) return say("half a line is out: its rest first");
            const count = source.unit === "KiB" ? 10 << 10 : burstUnits;
            next(count);
            say(`a burst of ${count} ${source.unit}`);
        },
        half() {
            if (!clients.size) return say("no client");
            if (waiting) return say("half a line already");
            const bytes = take(1);
            if (!bytes.length) return;
            const middle = bytes.length >> 1;
            const mine = waiting = new Set(clients);
            write(bytes.subarray(0, middle), mine);
            say("half a line sent, its rest in 3 s");
            later(() => {
                if (waiting !== mine) return; // they are all gone
                waiting = null;
                write(bytes.subarray(middle), mine);
                say("the rest of the line sent");
            });
        },
        gone(client) {
            if (waiting?.delete(client) && !waiting.size) {
                waiting = null;
                say("the rest of the line is dropped with its connection");
            }
        },
    };
}

/// The datagram of a unit: a line without its line break (the app gives it one), a DLT record
/// as it is.
export function datagramOf(unit, dlt) {
    return !dlt && unit.length && unit[unit.length - 1] === 10 ? unit.subarray(0, -1) : unit;
}

// The size of the storage header at `from` of `bytes`: 16 bytes of version 1; 14 of version 2
// and its ECU ID, whose length is its byte 13; 0 if it is not all there
function storageSizeAt(bytes, from) {
    if (from + 4 > bytes.length) return 0;
    if (bytes[from + 3] === 1) return from + 16 <= bytes.length ? 16 : 0;
    if (from + 14 > bytes.length) return 0;
    const size = 14 + bytes[from + 13];
    return from + size <= bytes.length ? size : 0;
}

// The end of the DLT record at `from` of `bytes`: its storage header (storageSizeAt), then its
// message, whose length counts it from its start: big-endian, bytes 2..3 of the standard header
// of version 0 and 1, bytes 5..6 of the base header of version 2 (the version: the bits 5..7 of
// its first byte); 0 if it is not all there
function dltRecordEnd(bytes, from) {
    const storage = storageSizeAt(bytes, from);
    if (storage === 0) return 0;
    const message = from + storage;
    const v2 = message < bytes.length && bytes[message] >> 5 === 2;
    const base = v2 ? 7 : 4;
    if (message + base > bytes.length) return 0;
    const end = message + Math.max(base, bytes.readUInt16BE(message + (v2 ? 5 : 2)));
    return end <= bytes.length ? end : 0;
}

// Where the first storage header of `bytes` that lies whole in `from`..`to` starts: its pattern
// "DLT" and a version of 1 or 2; -1 if none (yet)
function storageHeaderFrom(bytes, from, to = bytes.length) {
    for (let i = from; i + 4 <= to; i++)
        if (bytes[i] === 0x44 && bytes[i + 1] === 0x4C && bytes[i + 2] === 0x54 && (bytes[i + 3] === 1 || bytes[i + 3] === 2))
            return i;
    return -1;
}

// The DLT record of `bytes` at `from` or after it, as the app splits a file: what is not a
// storage header is stepped over, and a record that no storage header follows (a length too
// long) ends at the first storage header inside it. `final`: no more bytes will come.
// @returns { start, end }, null when more bytes have to be read (or, final, there is none)
function recordFrom(bytes, from, final) {
    const start = storageHeaderFrom(bytes, from);
    if (start < 0) return null;
    const storage = storageSizeAt(bytes, start);
    let end = dltRecordEnd(bytes, start);
    if (end === 0) { // cut by the end of what there is: at the end of the file, cut inside it
        if (!final || storage === 0) return null;
        const inside = storageHeaderFrom(bytes, start + storage);
        return inside < 0 ? null : { start, end: inside };
    }
    const after = bytes.length - end;
    if (after > 0 && after < 4 && !final) return null; // what follows can't be told yet
    // A few bytes at the end of the file are no header to look for: the record is as it is
    if (after >= 4 && storageHeaderFrom(bytes, end, end + 4) !== end) {
        const inside = storageHeaderFrom(bytes, start + storage, end);
        if (inside >= 0) end = inside;
    }
    return { start, end };
}

// A file of any size, read a block at a time; `records`: a DLT file by whole records (for
// datagrams), not by KiB; `noStorageHeader`: by whole records, each without its storage header
// (what a DLT daemon or an ECU sends)
export function fileSource(path, loop, { records = false, noStorageHeader = false } = {}) {
    const fd = openSync(path, "r");
    const block = Buffer.alloc(64 << 10);
    let position = 0, rest = Buffer.alloc(0);
    let unitsThisPass = 0; // a file whose pass gives none is not read again (no whole record)
    // The last record of a pass, whole, that waited for what follows it: sent before the next pass
    let passTail = null;
    const more = () => {
        let read = readSync(fd, block, 0, block.length, position);
        if (read === 0 && loop && position > 0) {
            const last = byRecords ? recordFrom(rest, 0, true) : null;
            if (byRecords && unitsThisPass === 0 && !last) return false; // the rest of a text file is a line
            unitsThisPass = 0;
            // A last line with no line break: not to be one with the first of the next pass
            if (!dlt && rest.length) rest = Buffer.concat([rest, Buffer.from("\n")]);
            else if (byRecords) { // a record cut by the end is no record
                passTail = last ? rest.subarray(last.start, last.end) : null;
                rest = Buffer.alloc(0);
            }
            position = 0;
            read = readSync(fd, block, 0, block.length, position);
        }
        position += read;
        rest = Buffer.concat([rest, block.subarray(0, read)]);
        return read > 0;
    };
    more();
    const dlt = isDlt(rest);
    if (noStorageHeader && !dlt) {
        closeSync(fd);
        throw new Error("--no-storage-header takes a DLT file with storage headers (gen-log --format dlt or dlt-v2)");
    }
    const byRecords = dlt && (records || noStorageHeader);
    // Where the next unit of `rest` ends from `from` on, 0 when more has to be read
    const unitEnd = dlt ? from => (from + 1024 <= rest.length ? from + 1024 : 0)
        : from => rest.indexOf(10, from) + 1;
    // Lines or pieces: the units go on in one, what is left at the end of the file as it is
    const takeUnits = count => {
        let end = 0;
        const parts = [];
        for (let taken = 0; taken < count;) {
            const next = unitEnd(end);
            if (next > 0) {
                end = next;
                taken++;
                unitsThisPass++;
                continue;
            }
            parts.push(rest.subarray(0, end));
            rest = rest.subarray(end);
            end = 0;
            if (!more()) {
                end = rest.length;
                break;
            }
        }
        parts.push(rest.subarray(0, end));
        rest = rest.subarray(end);
        return Buffer.concat(parts);
    };
    // Whole records, each a part of its own (without its storage header, if so): what is between
    // them is not sent, nor a record cut by the end of the file
    const takeRecords = count => {
        const parts = [];
        let from = 0, final = false;
        for (let taken = 0; taken < count;) {
            const record = recordFrom(rest, from, final);
            if (record) {
                parts.push(rest.subarray(noStorageHeader ? record.start + storageSizeAt(rest, record.start) : record.start,
                    record.end));
                from = record.end;
                taken++;
                unitsThisPass++;
                continue;
            }
            if (final) break;
            // Kept: what may still be a record, from its storage header on, or the last bytes that
            // may start one
            const start = storageHeaderFrom(rest, from);
            rest = rest.subarray(start >= 0 ? start : Math.max(from, rest.length - 3));
            from = 0;
            if (!more()) final = true;
            if (passTail) {
                parts.push(noStorageHeader ? passTail.subarray(storageSizeAt(passTail, 0)) : passTail);
                passTail = null;
                taken++;
                unitsThisPass++;
            }
        }
        rest = rest.subarray(from);
        return Buffer.concat(parts);
    };
    return {
        unit: byRecords ? "records" : dlt ? "KiB" : "lines",
        close: () => closeSync(fd),
        take: byRecords ? takeRecords : takeUnits,
    };
}

// What the options send: made-up lines, or the file; `records`: a DLT file by whole records
function sourceOf(options, records) {
    if (options.file === null) {
        if (options.noStorageHeader) throw new Error("--no-storage-header takes a DLT file (gen-log --format dlt or dlt-v2)");
        return madeUpSource();
    }
    return fileSource(options.file, options.loop, { records, noStorageHeader: options.noStorageHeader });
}

function serve(options) {
    const source = sourceOf(options, false);
    const clients = new Set();
    const pace = { owed: 0 };
    let paused = false, headSent = false;
    const say = text => console.log(`${new Date().toLocaleTimeString("en-GB")}  ${text}`);
    const feed = createFeed(source, clients, say);

    const server = createServer(client => {
        clients.add(client);
        say(`a client connected (${clients.size} now)`);
        client.on("error", () => {});
        client.on("close", () => {
            clients.delete(client);
            say(`a client is gone (${clients.size} now)`);
            feed.gone(client);
        });
        if (!headSent) feed.send(options.head);
        headSent = true;
    });
    const listen = () => server.listen(options.port, "127.0.0.1",
        () => say(`listening: open tcp://127.0.0.1:${options.port} in the app (${options.rate} ${source.unit} a second`
            + `${options.noStorageHeader ? ", without storage headers" : ""})`));
    const drop = () => {
        for (const client of clients) client.destroy();
    };
    server.on("error", e => {
        console.error(`can't listen on port ${options.port}: ${e.message}`);
        process.exit(1);
    });

    let last = Date.now();
    setInterval(() => {
        const now = Date.now(), passed = now - last;
        last = now;
        // A client that doesn't keep up is waited for
        if (paused || feed.halved || !clients.size || [...clients].some(c => c.writableLength > 8 << 20)) return;
        feed.send(takeDue(pace, options.rate, passed));
    }, 100);
    listen();

    if (!process.stdin.isTTY) return; // no terminal, no keys
    console.log(keysHelp);
    emitKeypressEvents(process.stdin);
    process.stdin.setRawMode(true);
    process.stdin.on("keypress", (_, key) => {
        const name = key?.ctrl && key.name === "c" ? "q" : key?.name;
        if (name === "q") {
            process.stdin.setRawMode(false);
            process.exit(0);
        } else if (name === "p") {
            paused = !paused;
            say(paused ? "paused" : "going on");
        } else if (name === "b") {
            feed.burst();
        } else if (name === "h") {
            feed.half();
        } else if (name === "d") {
            say("dropping the connection");
            drop();
        } else if (name === "x") {
            if (server.listening) {
                server.close();
                drop();
                say("the server is down");
            } else listen();
        } else if (name === "s") say(`${feed.sent} bytes sent, ${clients.size} client(s)`);
    });
}

// Sends to 127.0.0.1:port, where the app listens: a unit a datagram, at the rate of the options
function sendDatagrams(options) {
    const source = sourceOf(options, true);
    const dlt = source.unit === "records";
    const socket = createSocket("udp4");
    const pace = { owed: 0 };
    let paused = false, ended = false, sent = 0, datagrams = 0;
    const say = text => console.log(`${new Date().toLocaleTimeString("en-GB")}  ${text}`);
    socket.on("error", e => say(`can't send: ${e.message}`));
    const send = count => {
        for (let i = 0; i < count; i++) {
            const unit = source.take(1);
            if (!unit.length) {
                if (!ended) say("no more to send: the file has ended (--loop sends it again)");
                ended = true;
                return;
            }
            const datagram = datagramOf(unit, dlt);
            if (datagram.length > 65507) {
                say(`a unit of ${datagram.length} bytes is longer than a datagram: skipped`);
                continue;
            }
            socket.send(datagram, options.port, "127.0.0.1");
            sent += datagram.length;
            datagrams++;
        }
    };
    say(`sending to 127.0.0.1:${options.port}: open udp://:${options.port} in the app `
        + `(${options.rate} ${source.unit} a second, a datagram each`
        + `${options.noStorageHeader ? ", without storage headers" : ""})`);
    send(options.head);
    let last = Date.now();
    setInterval(() => {
        const now = Date.now(), passed = now - last;
        last = now;
        if (!paused) send(takeDue(pace, options.rate, passed));
    }, 100);

    if (!process.stdin.isTTY) return;
    console.log("keys:  p  pause / go on    s  how much was sent    q  quit");
    emitKeypressEvents(process.stdin);
    process.stdin.setRawMode(true);
    process.stdin.on("keypress", (_, key) => {
        const name = key?.ctrl && key.name === "c" ? "q" : key?.name;
        if (name === "q") {
            process.stdin.setRawMode(false);
            process.exit(0);
        } else if (name === "p") {
            paused = !paused;
            say(paused ? "paused" : "going on");
        } else if (name === "s") say(`${sent} bytes sent in ${datagrams} datagram(s)`);
    });
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
    try {
        const options = parseServerArgs(process.argv.slice(2));
        if (options.help) console.log(serverUsage);
        else {
            const run = options.udp ? sendDatagrams : serve;
            run({ ...options, file: options.file === null ? null : resolve(options.file) });
        }
    } catch (e) {
        console.error(e.message);
        process.exitCode = 1;
    }
}
