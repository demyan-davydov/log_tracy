//! Open Stream: what is typed in its window (stream-dialog.htm) as the address of a stream,
//! and what the window starts with (the backend reads addresses: log_core/stream_address).
//! Sciter-free; tests: tests/js/stream-form.test.mjs.

// The speeds the window offers
export const baudRates = [1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600];
export const defaultBaud = 115200;

const incomplete = { address: null, wrong: null };
const wrong = field => ({ address: null, wrong: field });

// The host of a tcp address from what is typed (spaces around cut off, in lower case: names of
// hosts don't differ by case), the brackets of an IPv6 address put on; null if it can't be one,
// "" while it may be an IPv6 address still being typed
function hostOf(typed) {
    let host = typed.toLowerCase();
    const bracketed = host.startsWith("[");
    if (bracketed) {
        if (!host.endsWith("]")) return /^\[[0-9a-f:.]*(%[\w.-]*)?$/.test(host) ? "" : null;
        host = host.slice(1, -1);
        if (!host.includes(":")) return null;
    }
    if (!host || /[\s/\\?\[\]]/.test(host)) return null;
    if (!host.includes(":")) return host;
    // An IPv6 address: groups of hex digits, "::" and maybe a zone; a name with one colon is a
    // host and a port typed together
    if (/^[0-9a-f]*(:[0-9a-f.]*){2,}(%[\w.-]+)?$/.test(host)) return `[${host}]`;
    // One colon between groups of hex digits may start an address ("2001:d"); with digits only
    // after it, it reads as a host and a port typed together ("cafe:3490"), said wrong
    return !bracketed && /^[0-9a-f]{0,4}:([0-9a-f]{0,4})$/.test(host) && !/:\d+$/.test(host) ? "" : null;
}

// Whether `typed` (cut of spaces around) is a port: a number from 1 to 65535
function isPort(typed) {
    return /^\d{1,5}$/.test(typed) && Number(typed) >= 1 && Number(typed) <= 65535;
}

// What is typed in `fields` ({ kind: "tcp" | "udp" | "serial", host, port, udpPort, device,
// baud }) as { address, wrong }: the address of the stream; else null, and the field that is
// wrong ("host", "port", "udpPort", "device", "baud"), null while something is still to be typed
export function streamAddress(fields) {
    if (fields.kind === "udp") {
        // A local port, listened on every address (a group of multicast would be typed here too)
        const typedPort = String(fields.udpPort ?? "").trim();
        if (!typedPort) return incomplete;
        if (!isPort(typedPort)) return wrong("udpPort");
        return { address: `udp://:${Number(typedPort)}`, wrong: null };
    }
    if (fields.kind === "serial") {
        const device = String(fields.device ?? "").trim();
        if (!device) return incomplete;
        if (device.includes("?") || device.includes("://")) return wrong("device");
        const baud = Number(fields.baud ?? defaultBaud);
        // One of the list, or the one the stream opened last had (a speed the system has)
        if (!Number.isInteger(baud) || baud <= 0) return wrong("baud");
        return { address: `serial://${device}?baud=${baud}`, wrong: null };
    }
    const typedHost = String(fields.host ?? "").trim();
    const typedPort = String(fields.port ?? "").trim();
    const host = typedHost ? hostOf(typedHost) : "";
    if (host === null) return wrong("host");
    if (typedPort && !isPort(typedPort)) return wrong("port");
    if (!host || !typedPort) return incomplete;
    return { address: `tcp://${host}:${Number(typedPort)}`, wrong: null };
}

// The fields of the stream opened last, as the backend read them from its address: those of
// the first stream among the files of the recent list (backend.recentFiles()), null if none
export function lastStream(recentFiles) {
    return recentFiles.find(file => file.stream && file.fields)?.fields ?? null;
}

// The serial port the window starts with: that of the stream opened last (`last`, as lastStream
// gives it), else the only one of `ports` (backend.serialPorts()), "" for the user to choose
export function startDevice(last, ports) {
    if (last?.kind === "serial") return last.device;
    return ports.length === 1 ? ports[0] : "";
}
