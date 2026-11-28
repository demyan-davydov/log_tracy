// Open Stream: what is typed in its window, see resources/stream-form.js.
// Run: node --test tests/js
import { test } from "node:test";
import assert from "node:assert/strict";
import { baudRates, defaultBaud, lastStream, startDevice, streamAddress } from "../../resources/stream-form.js";

const tcp = (host, port) => streamAddress({ kind: "tcp", host, port });
const serial = (device, baud = defaultBaud) => streamAddress({ kind: "serial", device, baud });
const udp = (udpPort) => streamAddress({ kind: "udp", udpPort, host: "ignored", port: "1" });

test("a tcp address: spaces around cut off, the host in lower case", () => {
    assert.deepEqual(tcp("  LogBox.Local  ", " 3490 "), { address: "tcp://logbox.local:3490", wrong: null });
    assert.deepEqual(tcp("127.0.0.1", "1"), { address: "tcp://127.0.0.1:1", wrong: null });
    assert.deepEqual(tcp("::1", "3490"), { address: "tcp://[::1]:3490", wrong: null }, "IPv6 in brackets");
    assert.deepEqual(tcp("[FE80::1]", "3490"), { address: "tcp://[fe80::1]:3490", wrong: null }, "typed in brackets");
});

test("a tcp address that can't be: the field that is wrong, nothing typed is no mistake yet", () => {
    assert.deepEqual(tcp("", "3490"), { address: null, wrong: null });
    assert.deepEqual(tcp("host", ""), { address: null, wrong: null });
    for (const host of ["lo st", "a\tb", "host/path", "host:80", "tcp://host", "[host", "::1]", "h?x", "cafe:3490", ":3490", "2001:1"])
        assert.deepEqual(tcp(host, "1"), { address: null, wrong: "host" }, host);
    for (const port of ["0", "65536", "-1", "12x", "1 2", "1.5"])
        assert.deepEqual(tcp("host", port), { address: null, wrong: "port" }, port);
});

test("an IPv6 address still being typed is no mistake yet", () => {
    for (const host of ["fe80:", "2001:d", "2001:db8", ":", "[", "[::1", "[fe80::1%en0"])
        assert.deepEqual(tcp(host, "3490"), { address: null, wrong: null }, host);
    assert.deepEqual(tcp("2001:d", "0"), { address: null, wrong: "port" }, "the port is wrong all the same");
});

test("a serial address: the port with its speed, written out", () => {
    assert.deepEqual(serial(" /dev/ttyUSB0 ", 9600), { address: "serial:///dev/ttyUSB0?baud=9600", wrong: null });
    assert.deepEqual(serial("COM3"), { address: "serial://COM3?baud=115200", wrong: null });
    assert.deepEqual(serial(""), { address: null, wrong: null });
    for (const device of ["a?b", "serial://COM3"])
        assert.deepEqual(serial(device), { address: null, wrong: "device" }, device);
    for (const baud of [0, -1, 1.5, NaN])
        assert.deepEqual(serial("COM3", baud), { address: null, wrong: "baud" }, String(baud));
});

test("a UDP address: a local port, every address; the fields of tcp are not taken", () => {
    assert.deepEqual(udp(" 3490 "), { address: "udp://:3490", wrong: null });
    assert.deepEqual(udp("1"), { address: "udp://:1", wrong: null });
    assert.deepEqual(udp(""), { address: null, wrong: null }, "nothing typed is no mistake yet");
    for (const port of ["0", "65536", "-1", "12x", "1 2", "1.5"])
        assert.deepEqual(udp(port), { address: null, wrong: "udpPort" }, port);
});

test("a speed the system has but the list doesn't (opened by its address) is kept", () => {
    assert.deepEqual(serial("COM3", 250000), { address: "serial://COM3?baud=250000", wrong: null });
});

test("the stream opened last: the fields of the first stream of the recent list", () => {
    const fields = { kind: "tcp", host: "h", port: "1" };
    assert.deepEqual(lastStream([{ path: "/a.log" }, { path: "tcp://h:1", stream: true, fields },
        { path: "serial://COM3", stream: true, fields: { kind: "serial", device: "COM3", baud: 9600 } }]), fields);
    assert.equal(lastStream([{ path: "/a.log" }]), null);
    assert.equal(lastStream([{ path: "tcp://x", stream: true }]), null, "a bad address has no fields");
    assert.equal(lastStream([]), null);
});

test("the serial port the window starts with: the last one, else the only one found", () => {
    const last = { kind: "serial", device: "COM7", baud: 9600 };
    assert.equal(startDevice(last, ["COM3"]), "COM7", "the last one, though it is not there now");
    assert.equal(startDevice(null, ["COM3"]), "COM3");
    assert.equal(startDevice({ kind: "tcp", host: "h", port: "1" }, ["COM3"]), "COM3");
    assert.equal(startDevice(null, ["COM3", "COM4"]), "", "the user chooses among several");
    assert.equal(startDevice(null, []), "");
});
