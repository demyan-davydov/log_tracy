// Writes the made-up logs the site is filmed with: a DLT log of a head unit where music from a USB stick
// stops playing, and an archive of a ticket with that log among fourteen others. All names are invented,
// the lines are of the kinds real ones are: long, wrapped, of several lines (tables, stacks, dumps).
// The same seed gives the same bytes. Beside the log goes <log>.marks.json: the numbers of the records
// of the story, by which the scenes find them.
//   node scripts/utils/site-shots/make-demo-log.mjs [out.dlt]
import { closeSync, mkdirSync, openSync, writeFileSync, writeSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../..", import.meta.url));
const out = resolve(process.argv[2] ?? join(root, "build/demo/headunit-media.dlt"));

let seed = 20260312;
const rand = n => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return Math.floor((seed / 0x100000000) * n);
};
const pick = list => list[rand(list.length)];
const lines = (...all) => all.join("\n");
const fixed = (n, digits) => n.toFixed(digits);
const hex = (n, width) => n.toString(16).padStart(width, "0");

// ── The background: what a head unit keeps writing, its harmless errors too ──

const processes = ["hmi-main", "navi-engine", "media-player", "media-server", "audio-manager", "vehicle-gateway", "phone-link", "telematics"];
const streets = ["Birkenallee", "Hafenstrasse", "Lindenweg", "Am Alten Markt", "Ringstrasse", "Seeufer"];

function processTable() {
    const rows = processes.map(name => ({ name, pid: 900 + name.length * 137, usr: rand(180) / 10, sys: rand(50) / 10, rss: 18000 + rand(420000) }))
        .sort((a, b) => b.usr - a.usr).slice(0, 5);
    return lines(`CPU usage over the last 5000 ms: total ${18 + rand(45)}%, load ${fixed(2 + rand(30) / 10, 2)} ${fixed(2 + rand(20) / 10, 2)} ${fixed(2 + rand(10) / 10, 2)}`,
        "   PID  NAME              USR%   SYS%    RSS KB",
        ...rows.map(r => `${String(r.pid).padStart(6)}  ${r.name.padEnd(16)}${fixed(r.usr, 1).padStart(6)} ${fixed(r.sys, 1).padStart(6)} ${String(r.rss).padStart(9)}`));
}

function hexDump(count) {
    const rows = [];
    for (let at = 0; at < count; at += 16) {
        const bytes = Array.from({ length: Math.min(16, count - at) }, () => (rand(3) ? 32 + rand(94) : rand(256)));
        rows.push(`  ${hex(at, 4)}  ${bytes.map(b => hex(b, 2)).join(" ").padEnd(47)}  |${bytes.map(b => (b > 31 && b < 127 ? String.fromCharCode(b) : ".")).join("")}|`);
    }
    return rows;
}

const noise = [
    [14, "NAVI", "POS", "debug", () => `GNSS fix 3D: ${7 + rand(8)} satellites, hdop ${fixed((8 + rand(9)) / 10, 1)}, heading ${rand(360)} deg, map-matched to '${pick(streets)}' with ${90 + rand(10)}% confidence`],
    [9, "NAVI", "MAP", "info", () => `Tile ${10 + rand(6)}/${8000 + rand(900)}/${5000 + rand(900)} loaded in ${2 + rand(40)} ms (${rand(4) ? "cache" : "disk"})`],
    [2.5, "NAVI", "GUID", "info", () => `Maneuver update: {"type":"${pick(["TURN_LEFT", "TURN_RIGHT", "KEEP_RIGHT", "ROUNDABOUT"])}","distance_m":${20 * (2 + rand(60))},"street":"${pick(streets)}","lanes":[{"dir":"straight","ok":false},{"dir":"right","ok":true}],"eta":"08:${40 + rand(19)}","rerouted":false,"traffic_delay_s":${rand(240)}}`],
    [1, "NAVI", "MAP", "warn", () => `Tile ${10 + rand(6)}/${8000 + rand(900)}/${5000 + rand(900)} is not in the cache, requested from the server`],
    [16, "VEHS", "CAN", "debug", () => `VehicleState speed=${40 + rand(50)}.${rand(10)} km/h rpm=${1200 + rand(1500)} gear=D${3 + rand(4)} steering=${rand(60) - 30} deg`],
    [6, "VEHS", "CAN", "debug", () => `odometer=${48210 + rand(12)} km fuel=${41 + rand(2)}% range=${388 + rand(9)} km ambient=${fixed(4 + rand(30) / 10, 1)} C`],
    [0.35, "VEHS", "DIAG", "warn", () => lines(`ISO-TP: response 0x7E8 incomplete, ${2 + rand(3)} of ${6 + rand(3)} frames within 1000 ms, dropped`, ...hexDump(32))],
    [1.1, "SYSM", "MON", "info", processTable],
    [6, "SYSM", "WDG", "debug", () => `Watchdog: ${pick(processes)} alive, last ping ${rand(900)} ms ago, deadline 5000 ms`],
    [3, "SYSM", "JOUR", "info", () => `${pick(["dbus-daemon[412]", "init[1]", "netd[633]", "logd[288]"])}: ${pick(["Reloading configuration", "Activating via bus activation: name='org.headunit.Bluetooth1' unit='phone-link.service'", "Unit phone-link-discovery.timer: next run in 30 s", "eth0: link is up, 1000 Mbit/s, full duplex, flow control rx/tx"])}`],
    [12, "AUDM", "MIX", "debug", () => `Mixer period ${100000 + rand(100000)}: ${480 + rand(3)} frames, latency ${fixed(9 + rand(30) / 10, 1)} ms, sources: media, navigation`],
    [0.5, "AUDM", "MIX", "warn", () => `Underrun on stream '${pick(["nav_prompt", "system_sound"])}': ${1 + rand(4)} ms of silence were inserted, the producer was late`],
    [3, "BTMG", "LINK", "info", () => `Paired phone: RSSI -${48 + rand(25)} dBm, link quality ${200 + rand(55)}, profiles HFP A2DP AVRCP PBAP`],
    [5, "CLIM", "HVAC", "debug", () => `cabin=${fixed(20.5 + rand(30) / 10, 1)} C target=21.5 C fan=${1 + rand(4)} recirculation=off seat_heating={left:1,right:0}`],
    [0.8, "TELE", "MQTT", "info", () => lines(`Publish vehicle/HU01/status (QoS 1, ${280 + rand(60)} bytes):`, "{", `  "battery_v": ${fixed(13.6 + rand(8) / 10, 1)},`, `  "signal_dbm": -${70 + rand(30)},`, `  "uptime_s": ${95 + rand(700)},`, `  "last_error": null`, "}")],
    [2, "TELE", "MQTT", "info", () => `Heartbeat ${rand(100000)} acknowledged in ${30 + rand(200)} ms`],
    [0.05, "TELE", "MQTT", "error", () => `Upload of report ${1000 + rand(9000)} timed out after 30000 ms, will retry in ${30 + rand(90)} s`],
    [16, "HMI", "REND", "debug", () => `Frame ${100000 + rand(900000)} rendered in ${6 + rand(12)} ms, ${120 + rand(80)} draw calls, scene '${pick(["MapView", "MediaBar", "StatusBar"])}'`],
    [0.3, "HMI", "UI", "warn", () => lines("Binding loop on 'width' of MediaTitle, the last value is kept", "    at MediaTitle.elide (MediaTitle.ui:41)", "    at NowPlaying.onTrackChanged (NowPlaying.ui:118)", "    at SignalQueue.flush (core.ui:77)")],
    [0.7, "HMI", "NAV", "info", () => `Route summary requested by MapView: ${3 + rand(40)} km, ${8 + rand(50)} min, via ${pick(streets)}, ${pick(streets)} and ${pick(streets)}; ${rand(4)} traffic events on the way, the alternative is ${1 + rand(9)} min slower`],
];
const totalWeight = noise.reduce((sum, [weight]) => sum + weight, 0);
function background() {
    let x = (rand(1000000) / 1000000) * totalWeight, i = 0;
    while (i < noise.length - 1 && (x -= noise[i][0]) > 0) ++i;
    const [, app, ctx, level, text] = noise[i];
    return [app, ctx, level, text()];
}

// ── The story ──

const durationMs = 12 * 60 * 1000;
const faultMs = 7 * 60 * 1000 + 14230;
const events = []; // [ms, app, ctx, level, text, mark]
const at = (ms, app, ctx, level, text, mark) => events.push([ms, app, ctx, level, text, mark]);
const server = "127.0.0.1:49200";
const playlist = `upnp://${server}/MediaServer/usb0`;

// The stick is mounted and plays
at(21000, "SYSM", "KERN", "info", "usb 1-1.2: new high-speed USB device number 4 using xhci-hcd, idVendor=0951, idProduct=1666, 'ROADTRIP'");
at(21420, "USBM", "MNT", "info", "Mounted /dev/sda1 (vfat, 'ROADTRIP', 28.8 GB) at /media/usb0");
at(22100, "MIDX", "SCAN", "info", "Indexing of /media/usb0 started");
at(48800, "MIDX", "SCAN", "info", "Indexing of /media/usb0 finished: 1284 tracks in 96 folders, 26.7 s");
at(49000, "MSRV", "CDS", "info", "Container 1001 'usb0' published for /media/usb0, 1284 items", "published");
at(61300, "HMI", "MEDIA", "info", "User selected source: USB 'ROADTRIP'");
at(61350, "MPLY", "PL", "info", `Playlist open: ${playlist} (container 1001)`);
at(61420, "MSRV", "CDS", "info", "Search(container=1001) -> 1284 items");
at(61500, "MPLY", "PL", "info", "Playlist state: PLAYING, track 1/1284");
for (let t = 91500, track = 2; t < faultMs - 8000; t += 24000 + rand(12000), ++track) {
    at(t, "MSRV", "CDS", "debug", `Search(container=1001, offset=${track - 1}) -> 1 item`);
    at(t + 40, "MPLY", "PL", "info", `Playing track ${track}/1284 from USB 'ROADTRIP'`);
}

// The fault: the port is power-cycled, the stick comes back as another device at another path
at(faultMs, "PWRM", "PORT", "warn", lines("Port USB2: over-current detected, power cycling the port",
    "  measured 612 mA, limit 500 mA, above the limit for 38 ms",
    "  attached: usb 1-1.2 'ROADTRIP' (0951:1666), 3 open files",
    "  action:   VBUS off for 800 ms, attempt 1 of 3"), "overCurrent");
at(faultMs + 2, "SYSM", "KERN", "info", "usb 1-1.2: USB disconnect, device number 4", "disconnect");
at(faultMs + 5, "USBM", "MNT", "warn", "Lazy unmount of /media/usb0: 3 file handles are still open (media-player[2544], media-server[2544])");
at(faultMs + 930, "SYSM", "KERN", "info", "usb 1-1.2: new high-speed USB device number 5 using xhci-hcd, idVendor=0951, idProduct=1666, 'ROADTRIP'");
at(faultMs + 1380, "USBM", "MNT", "info", "Mounted /dev/sdb1 (vfat, 'ROADTRIP', 28.8 GB) at /media/usb1", "remounted");
at(faultMs + 1400, "MIDX", "SCAN", "warn", "Volume 'ROADTRIP' is already indexed, the scan of /media/usb1 is skipped", "scanSkipped");

// The consequences: the player asks for a container that is gone, again and again; an attempt is a burst of
// neighbouring records
let t = faultMs + 1900;
for (let attempt = 1; attempt <= 96; ++attempt, t += 380 + rand(90)) {
    const first = attempt === 1;
    at(t, "MPLY", "PL", "info", `Playlist open: ${playlist} (container 1001)`, first ? "retry" : undefined);
    at(t + 1, "MSRV", "CDS", "error", `Search(container=1001) failed: NoSuchContainer, no volume is mounted at /media/usb0`, first ? "noContainer" : undefined);
    if (attempt % 8 === 1)
        at(t + 2, "MPLY", "PL", "error", lines("ContainerError in the playlist worker: NoSuchContainer (1001)",
            "  #0  ControlPoint::throwOnFault(Response&)   control_point.cpp:412",
            "  #1  ControlPoint::search(Id, Range)         control_point.cpp:298",
            "  #2  Playlist::fetch(unsigned, unsigned)     playlist.cpp:187",
            "  #3  PlaylistWorker::run()                   playlist_worker.cpp:64"), first ? "stack" : undefined);
    at(t + 3, "MSRV", "HTTP", "warn", `Request aborted by the client, closing the connection ${server}`);
    at(t + 3, "MPLY", "NET", "error", `Send failed: ConnectionRefused (${server})`);
    at(t + 4, "MPLY", "PL", "error", "Playlist error: ConnectionRefused, state: IDLE", first ? "idle" : undefined);
    at(t + 5, "MPLY", "PL", "warn", `Retry ${attempt} of 96 in ${380 + rand(90)} ms`, first ? "retryIn" : undefined);
    at(t + 7, "HMI", "MEDIA", "error", "Browse 'device_list_path.usb/' failed: Not found");
}
at(t + 800, "HMI", "MEDIA", "warn", "Media source USB 'ROADTRIP' is marked as unavailable");
at(t + 2400, "HMI", "MEDIA", "info", "User selected source: Radio");
at(t + 2600, "AUDM", "ROUT", "info", "Audio route: tuner -> main speakers");
events.sort((a, b) => a[0] - b[0]);

// ── DLT ──

const levels = { fatal: 1, error: 2, warn: 3, info: 4, debug: 5 };
const bootAtStart = 95000; // ms since boot at the first record

/// Writes a DLT file: what `each(write)` gives it, write(ms, app, ctx, level, text) -> the number of the record
function writeDlt(path, startUtc, each) {
    const sessions = new Map(), counters = new Map();
    const fd = openSync(path, "w");
    let chunk = [], chunkBytes = 0, records = 0;
    const flush = () => { writeSync(fd, Buffer.concat(chunk)); chunk = []; chunkBytes = 0; };
    each((ms, app, ctx, level, text) => {
        if (!sessions.has(app)) sessions.set(app, 400 + sessions.size * 37);
        const counter = ((counters.get(app) ?? -1) + 1) & 0xff;
        counters.set(app, counter);
        const body = Buffer.from(text + "\0", "utf8");
        const length = 4 + 12 + 10 + 6 + body.length;
        const b = Buffer.alloc(16 + length);
        const utc = startUtc + ms;
        b.write("DLT\x01", 0, "latin1");
        b.writeUInt32LE(Math.floor(utc / 1000), 4);
        b.writeUInt32LE((utc % 1000) * 1000 + rand(1000), 8);
        b.write("HU01", 12, "latin1");
        b[16] = 0x3d;
        b[17] = counter;
        b.writeUInt16BE(length, 18);
        b.write("HU01", 20, "latin1");
        b.writeUInt32BE(sessions.get(app), 24);
        b.writeUInt32BE((bootAtStart + ms) * 10 + rand(10), 28);
        b[32] = 0x01 | (levels[level] << 4);
        b[33] = 1;
        b.write(app, 34, "latin1");
        b.write(ctx, 38, "latin1");
        b.writeUInt32LE(0x8200, 42); // a verbose string argument in UTF-8
        b.writeUInt16LE(body.length, 46);
        body.copy(b, 48);
        chunk.push(b);
        chunkBytes += b.length;
        if (chunkBytes > 1 << 20) flush();
        return records++;
    });
    flush();
    closeSync(fd);
    return records;
}

mkdirSync(dirname(out), { recursive: true });
const start = Date.UTC(2026, 2, 12, 8, 30, 0);
const marks = {}; // and `total`: how many records there are
const count = writeDlt(out, start, write => {
    let next = 0;
    for (let ms = 0; ms < durationMs; ++ms) {
        for (; next < events.length && events[next][0] <= ms; ++next) {
            const [, app, ctx, level, text, mark] = events[next];
            const record = write(ms, app, ctx, level, text);
            if (mark) marks[mark] = record;
        }
        if (rand(10) < 9) write(ms, ...background());
        if (rand(10) < 7) write(ms, ...background());
    }
});
marks.total = count;
writeFileSync(`${out}.marks.json`, JSON.stringify(marks, null, 2));
console.log(`${out}: ${count} records`);

// ── The archive of the ticket: fifteen logs, one of them the one above ──

const ticket = join(dirname(out), "ticket-4711");
const inTicket = name => { const path = join(ticket, name); mkdirSync(dirname(path), { recursive: true }); return path; };

const quiet = (path, minutes, day) => writeDlt(path, Date.UTC(2026, 2, day, 7, 5, 0), write => {
    for (let ms = 0; ms < minutes * 60000; ms += 3 + rand(5)) write(ms, ...background());
});
const kernelTopics = [
    [6, () => `usb 1-${1 + rand(4)}: new high-speed USB device number ${2 + rand(20)} using xhci-hcd`],
    [6, () => "mmc0: new HS400 MMC card at address 0001"],
    [6, () => `EXT4-fs (mmcblk0p${1 + rand(9)}): mounted filesystem with ordered data mode`],
    [6, () => "eth0: Link is Up - 1Gbps/Full - flow control rx/tx"],
    [5, () => `thermal thermal_zone${rand(4)}: ${pick(["cpu", "gpu", "ddr"])} at ${48 + rand(30)} C, cooling state ${rand(3)}`],
    [7, () => `cpufreq: policy${rand(4)}: ${pick(["1008000", "1416000", "1800000"])} kHz`],
];
const kernelTroubles = [
    [4, () => `usb 1-${1 + rand(4)}: device descriptor read/64, error -110`],
    [3, () => `watchdog: soft lockup - CPU#${rand(4)} stuck for 22s! [display-worker:${600 + rand(300)}]`],
];
function kernelLog(path, count) {
    let seconds = 0;
    writeFileSync(path, Array.from({ length: count }, () => {
        seconds += rand(90000) / 1e6;
        const [level, text] = pick(rand(40) ? kernelTopics : kernelTroubles);
        return `<${level}>[${fixed(seconds, 6).padStart(12)}] ${text()}`;
    }).join("\n") + "\n");
}
function phoneLog(path, count) {
    let ms = Date.UTC(2026, 2, 12, 8, 30, 0);
    writeFileSync(path, Array.from({ length: count }, () => {
        ms += rand(400);
        return `${new Date(ms).toISOString().slice(5, 23).replace("T", " ")}  ${1200 + rand(9)}  ${1200 + rand(400)} ${pick(["D", "I", "I", "W"])} ${pick(["CarLink", "MediaSession", "Bluetooth", "NetworkMonitor"]).padEnd(14)}: ${pick(["playback state changed to 3, position 0", "onCharacteristicRead status=0", "session token refreshed", "projection frame dropped, encoder is late by 14 ms"])}`;
    }).join("\n") + "\n");
}
spawnSync("cp", ["-c", out, inTicket("headunit/media.dlt")]);
quiet(inTicket("headunit/boot.dlt"), 2, 12);
quiet(inTicket("headunit/navigation.dlt"), 3, 12);
quiet(inTicket("headunit/previous/media-0311.dlt"), 3, 11);
quiet(inTicket("headunit/previous/media-0310.dlt"), 2, 10);
kernelLog(inTicket("headunit/kernel.log"), 24000);
kernelLog(inTicket("cluster/kernel.log"), 16000);
kernelLog(inTicket("cluster/display.log"), 9000);
quiet(inTicket("cluster/cluster.dlt"), 2, 12);
quiet(inTicket("gateway/network.dlt"), 2, 12);
kernelLog(inTicket("gateway/kernel.log"), 7000);
quiet(inTicket("telematics/modem.dlt"), 1, 12);
phoneLog(inTicket("telematics/mqtt.log"), 8000);
phoneLog(inTicket("phone/logcat.txt"), 40000);
phoneLog(inTicket("phone/bugreport.txt"), 6000);
const zipped = spawnSync("zip", ["-q", "-r", "-FS", "../ticket-4711.zip", "."], { cwd: ticket, stdio: "inherit" });
if (zipped.status !== 0) process.exit(1);
console.log(`${ticket}.zip: fifteen logs`);
