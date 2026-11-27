// A TCP server that sends a log as it is written, to try the streams of Log Tracy by hand: the
// app is its client (File, Open Stream...). Keys pause it, drop the connection, take the server
// down and cut a line in two. The options: `node scripts/utils/stream-server.mjs --help`.
// Tests: tests/js/stream-server.test.mjs.
import { closeSync, openSync, readSync, realpathSync } from "node:fs";
import { createServer } from "node:net";
import { emitKeypressEvents } from "node:readline";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const serverUsage = `A TCP server that sends a log to whoever connects: a try of the streams of Log Tracy.

Usage: node scripts/utils/stream-server.mjs [file] [options]

  file         what to send; without it, made-up lines of Android logcat, numbered.
               A DLT file with storage headers is sent in pieces as it is (records cut
               anywhere), any other file line by line
  --port N     where to listen, on 127.0.0.1 (default 3490)
  --rate N     lines a second (default 10); for a DLT file, KiB a second
  --head N     lines (KiB) sent at once to the first client, to tell the format by (default 50)
  --loop       the file again from its start when it ends
  -h, --help   this help

Nothing is sent while no client is connected, so no line is lost between two connections.
`;

const keysHelp = `keys:  p  pause / go on          b  a burst of 100 000 lines (10 MiB of DLT)
       h  half a line, then its rest 3 s later
       d  drop the connection (the app connects again)
       x  take the server down / up    s  how much was sent    q  quit`;

/// The command line: `{ file, port, rate, head, loop, help }`.
export function parseServerArgs(argv) {
    const options = { file: null, port: 3490, rate: 10, head: 50, loop: false, help: false };
    const least = { port: 1, rate: 1, head: 0 };
    for (let i = 0; i < argv.length; i++) {
        const [name, inline] = argv[i].split(/=(.*)/s);
        if (name === "--help" || name === "-h") options.help = true;
        else if (name === "--loop") options.loop = true;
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
            const count = source.unit === "lines" ? 100_000 : 10 << 10;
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

// A file of any size, read a block at a time
export function fileSource(path, loop) {
    const fd = openSync(path, "r");
    const block = Buffer.alloc(64 << 10);
    let position = 0, rest = Buffer.alloc(0);
    const more = () => {
        let read = readSync(fd, block, 0, block.length, position);
        if (read === 0 && loop && position > 0) {
            // A last line with no line break: not to be one with the first of the next pass
            if (!dlt && rest.length) rest = Buffer.concat([rest, Buffer.from("\n")]);
            position = 0;
            read = readSync(fd, block, 0, block.length, position);
        }
        position += read;
        rest = Buffer.concat([rest, block.subarray(0, read)]);
        return read > 0;
    };
    more();
    const dlt = isDlt(rest);
    // Where the next unit of `rest` ends from `from` on, 0 when more has to be read
    const unitEnd = dlt
        ? from => (from + 1024 <= rest.length ? from + 1024 : 0)
        : from => rest.indexOf(10, from) + 1;
    return {
        unit: dlt ? "KiB" : "lines",
        close: () => closeSync(fd),
        take(count) {
            const parts = [];
            let end = 0;
            for (let taken = 0; taken < count;) {
                const next = unitEnd(end);
                if (next > 0) {
                    end = next;
                    taken++;
                    continue;
                }
                parts.push(rest.subarray(0, end));
                rest = rest.subarray(end);
                end = 0;
                if (!more()) { // the end of the file: what is left goes as it is
                    end = rest.length;
                    break;
                }
            }
            parts.push(rest.subarray(0, end));
            rest = rest.subarray(end);
            return Buffer.concat(parts);
        },
    };
}

function serve(options) {
    const source = options.file === null ? madeUpSource() : fileSource(options.file, options.loop);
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
        () => say(`listening: open tcp://127.0.0.1:${options.port} in the app (${options.rate} ${source.unit} a second)`));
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

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
    try {
        const options = parseServerArgs(process.argv.slice(2));
        if (options.help) console.log(serverUsage);
        else serve({ ...options, file: options.file === null ? null : resolve(options.file) });
    } catch (e) {
        console.error(e.message);
        process.exitCode = 1;
    }
}
