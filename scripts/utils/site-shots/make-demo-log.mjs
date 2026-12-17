// Writes a made-up DLT log of a head unit where music from a USB stick stops playing: a demo
// investigation for screenshots. All names are invented; the same seed gives the same file.
//   node scripts/utils/site-shots/make-demo-log.mjs [out.dlt]
import { openSync, writeSync, closeSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const out = process.argv[2] ?? join(dirname(fileURLToPath(import.meta.url)), "../../../build/demo/headunit-media.dlt");

let seed = 20260312;
const rand = (n) => {
  seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
  return Math.floor((seed / 0x100000000) * n);
};
const pick = (list) => list[rand(list.length)];

const startUtc = Date.UTC(2026, 2, 12, 8, 30, 0); // ms
const bootAtStart = 95000; // ms since boot at the first record
const durationMs = 12 * 60 * 1000;
const faultMs = 7 * 60 * 1000 + 14230;
const level = { fatal: 1, error: 2, warn: 3, info: 4, debug: 5 };

const events = []; // the story: [ms, app, ctx, level, text]
const at = (ms, app, ctx, lvl, text) => events.push([ms, app, ctx, lvl, text]);

const server = "127.0.0.1:49200";
const playlist = `upnp://${server}/MediaServer/usb0`;

// The stick is mounted and plays.
at(21000, "USBM", "HOST", "info", "usb 1-1.2: new high-speed USB device, vendor=0x0951 product=0x1666");
at(21420, "USBM", "MNT", "info", "Mounted /dev/sda1 (vfat, 'ROADTRIP') at /media/usb0");
at(22100, "MIDX", "SCAN", "info", "Indexing /media/usb0 started");
at(48800, "MIDX", "SCAN", "info", "Indexing /media/usb0 finished: 1284 tracks, 96 folders");
at(49000, "MSRV", "CDS", "info", "Container 1001 'usb0' published, 1284 items");
at(61300, "HMI", "MEDIA", "info", "User selected source: USB 'ROADTRIP'");
at(61350, "MPLY", "PL", "info", `Playlist open: ${playlist} (container 1001)`);
at(61420, "MSRV", "CDS", "info", "Search(container=1001) -> 1284 items");
at(61500, "MPLY", "PL", "info", "Playlist state: PLAYING, track 1/1284");
for (let t = 61500 + 30000, track = 2; t < faultMs - 8000; t += 24000 + rand(12000), ++track) {
  at(t, "MSRV", "CDS", "debug", `Search(container=1001, offset=${track - 1}) -> 1 item`);
  at(t + 40, "MPLY", "PL", "info", `Playing track ${track}/1284`);
}

// The fault: the port is power-cycled, the stick comes back as another device and path.
at(faultMs, "PWRM", "PORT", "warn", "Port USB2: over-current detected (612 mA, limit 500 mA), power cycling port");
at(faultMs + 38, "USBM", "HOST", "info", "usb 1-1.2: USB disconnect, device number 4");
at(faultMs + 61, "USBM", "MNT", "warn", "Lazy unmount of /media/usb0: 3 file handles still open");
at(faultMs + 930, "USBM", "HOST", "info", "usb 1-1.2: new high-speed USB device, vendor=0x0951 product=0x1666");
at(faultMs + 1380, "USBM", "MNT", "info", "Mounted /dev/sdb1 (vfat, 'ROADTRIP') at /media/usb1");
at(faultMs + 1400, "MIDX", "SCAN", "warn", "Volume 'ROADTRIP' already indexed, rescan skipped");

// The consequences: the player asks for a container that is gone, again and again.
let t = faultMs + 1900;
for (let attempt = 1; attempt <= 96; ++attempt, t += 380 + rand(90)) {
  at(t, "MPLY", "PL", "info", `Playlist open: ${playlist} (container 1001), attempt ${attempt}`);
  at(t + 12, "MSRV", "CDS", "error", "Search(container=1001) failed: NoSuchContainer");
  at(t + 19, "MSRV", "HTTP", "warn", `Request aborted, closing connection ${server}`);
  at(t + 24, "MPLY", "NET", "error", `Send failed: ConnectionRefused (${server})`);
  at(t + 31, "MPLY", "PL", "error", "Playlist error: ConnectionRefused, state: IDLE");
  at(t + 55, "HMI", "MEDIA", "error", "Browse 'device_list_path.usb/' failed: Not found");
}
at(t + 800, "HMI", "MEDIA", "warn", "Media source USB 'ROADTRIP' marked as unavailable");
at(t + 2400, "HMI", "MEDIA", "info", "User selected source: Radio");
at(t + 2600, "AUDM", "ROUT", "info", "Audio route: tuner -> main speakers");
events.sort((a, b) => a[0] - b[0]);

// The background: what else a head unit keeps writing, its harmless errors too.
const noise = [
  ["NAVI", "POS", "debug", () => `GNSS fix: ${7 + rand(8)} satellites, hdop ${(8 + rand(9)) / 10}`],
  ["NAVI", "MAP", "info", () => `Tile ${100000 + rand(899999)} loaded in ${2 + rand(40)} ms`],
  ["NAVI", "MAP", "warn", () => `Tile ${100000 + rand(899999)} not in cache`],
  ["VEHS", "CAN", "debug", () => `speed=${40 + rand(50)} km/h rpm=${1200 + rand(1500)}`],
  ["VEHS", "CAN", "debug", () => `odometer=${48210 + rand(12)} km fuel=${41 + rand(2)} %`],
  ["SYSM", "MON", "info", () => `CPU total ${18 + rand(35)} %, memory free ${410 + rand(120)} MB`],
  ["SYSM", "WDG", "debug", () => `Watchdog ping from ${pick(["MPLY", "MSRV", "HMI", "NAVI", "AUDM"])}`],
  ["AUDM", "MIX", "debug", () => `Mixer period ${rand(100000)}: ${480 + rand(3)} frames`],
  ["AUDM", "MIX", "warn", () => `Underrun on stream ${pick(["nav_prompt", "system_sound"])}, ${1 + rand(4)} ms`],
  ["BTMG", "LINK", "info", () => `RSSI of paired phone: -${48 + rand(25)} dBm`],
  ["CLIM", "HVAC", "debug", () => `cabin=${(205 + rand(30)) / 10} C target=21.5 C fan=${1 + rand(4)}`],
  ["TELE", "MQTT", "info", () => `Heartbeat ${rand(100000)} acknowledged in ${30 + rand(200)} ms`],
  ["TELE", "MQTT", "error", () => `Upload of report ${rand(10000)} timed out, will retry`],
  ["HMI", "REND", "debug", () => `Frame ${rand(1000000)} rendered in ${6 + rand(12)} ms`],
];
const weights = [14, 10, 1, 18, 8, 3, 8, 14, 0.15, 3, 5, 2, 0.04, 20];
const totalWeight = weights.reduce((a, b) => a + b, 0);
const background = () => {
  let x = (rand(1000000) / 1000000) * totalWeight;
  let i = 0;
  while ((x -= weights[i]) > 0) ++i;
  const [app, ctx, lvl, text] = noise[i];
  return [app, ctx, lvl, text()];
};

const sessions = new Map();
const counters = new Map();
const fd = openSync(out, "w");
let chunk = [];
let chunkBytes = 0;
let records = 0;

function write(ms, app, ctx, lvl, text) {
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
  b[32] = 0x01 | (level[lvl] << 4);
  b[33] = 1;
  b.write(app, 34, "latin1");
  b.write(ctx, 38, "latin1");
  b.writeUInt32LE(0x8200, 42);
  b.writeUInt16LE(body.length, 46);
  body.copy(b, 48);
  chunk.push(b);
  chunkBytes += b.length;
  ++records;
  if (chunkBytes > 1 << 20) flush();
}
function flush() {
  writeSync(fd, Buffer.concat(chunk));
  chunk = [];
  chunkBytes = 0;
}

let next = 0;
for (let ms = 0; ms < durationMs; ++ms) {
  while (next < events.length && events[next][0] <= ms) write(ms, ...events[next++].slice(1));
  if (rand(10) < 9) write(ms, ...background());
  if (rand(10) < 7) write(ms, ...background());
}
flush();
closeSync(fd);
console.log(`${out}: ${records} records`);
