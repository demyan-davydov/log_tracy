// The stage of the site's pictures and films: a running copy of the app (scripts/utils/app.mjs start) driven through its
// debug channel, and pictures of its window at twice its size. The window draws them itself (Graphics.Image), so neither
// the screen nor the desktop's mouse, keyboard and focus are needed: it may stand behind others or be minimized.
import { createConnection } from "node:net";
import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { crc32, deflate } from "node:zlib";

export const root = fileURLToPath(new URL("../../..", import.meta.url));
export const pause = ms => new Promise(done => setTimeout(done, ms));
const scale = 2;

// What the scenes use in the window
const helpers = `globalThis.stage = globalThis.stage ?? {
    seen: css => document.$$(css).filter(e => e.state.box("width") > 0)[0],
    table: search => stage.seen('.log-table-view[search="' + (search ? 1 : 0) + '"]'),
    call: (search, name, ...args) => Window.this.xcall("logTableCall", Number(stage.table(search).getAttribute("table")), name, ...args),
    fire: (target, name) => (typeof target === "string" ? stage.seen(target) : target).dispatchEvent(new Event(name, { bubbles: true, cancelable: true })),
    // The panels of the documents opened from now on: caught as each keeps its search bar
    panes: [],
    get pane() { return stage.panes.filter(p => p.root.state.box("width") > 0)[0]; },
    get bar() { return stage.pane.searchBar; },
    chip: (text, more) => ({ text, kind: "text", matchCase: false, withPrevious: false, ...more }),
    // Shows the tab number "at" of the strip (a press on it can't be made)
    showTab: at => { const id = Number(document.$$(".tab")[at].id); Window.this.xcall("switchTab", id); onDocumentOpened(id); },
    // The middle of an element and its size, in points of the window: where the pointer of a film goes
    spot: css => { const [x, y, w, h] = stage.seen(css).state.box("xywh", "border", "window"); return [x + w / 2, y + h / 2, w, h]; },
    // A document as pixels, "scale" times its size, sent to the address. Its layout is held at its own size; what has a layer
    // of its own (the scrolled strip of the tabs) would not be scaled, so it has none meanwhile
    send(address, of) {
        const doc = stage.documents[of]();
        const [w, h] = doc.state.box("dimension"), body = doc.body.style, tabs = doc.$("#tabs-container")?.style;
        body.width = w + "px"; body.height = h + "px";
        body.transformOrigin = "0 0"; body.transform = "scale(${scale})";
        if (tabs) tabs.position = "static";
        const pixels = new Graphics.Image(w * ${scale}, h * ${scale}, doc).toBytes("bgra");
        body.width = body.height = body.transform = body.transformOrigin = "";
        if (tabs) tabs.position = "";
        fetch(address + "?" + w * ${scale} + "x" + h * ${scale}, { method: "POST", body: pixels });
    },
    documents: { window: () => document, dialog: () => [...Window.all].filter(w => w !== Window.this && w.document)[0].document },
};
if (!Object.getOwnPropertyDescriptor(Object.prototype, "searchBar"))
    Object.defineProperty(Object.prototype, "searchBar", { configurable: true, set(bar) {
        Object.defineProperty(this, "searchBar", { value: bar, writable: true, configurable: true, enumerable: true });
        stage.panes.push(this);
    } });
1`;

// PNG of rows of BGRA pixels, the alpha dropped: a window has none
async function png(pixels, width, height) {
    const rows = Buffer.alloc((width * 3 + 1) * height);
    for (let y = 0, from = 0, to = 0; y < height; ++y) {
        rows[to++] = 0;
        for (let x = 0; x < width; ++x, from += 4) {
            rows[to++] = pixels[from + 2];
            rows[to++] = pixels[from + 1];
            rows[to++] = pixels[from];
        }
    }
    const chunk = (name, data) => {
        const body = Buffer.concat([Buffer.from(name, "latin1"), data]), b = Buffer.alloc(body.length + 8);
        b.writeUInt32BE(data.length, 0);
        body.copy(b, 4);
        b.writeUInt32BE(crc32(body), body.length + 4);
        return b;
    };
    const head = Buffer.alloc(13);
    head.writeUInt32BE(width, 0);
    head.writeUInt32BE(height, 4);
    head.set([8, 2, 0, 0, 0], 8);
    return Buffer.concat([Buffer.from("\x89PNG\r\n\x1a\n", "latin1"), chunk("IHDR", head),
        chunk("IDAT", await promisify(deflate)(rows, { level: 4 })), chunk("IEND", Buffer.alloc(0))]);
}

export async function openStage() {
    const { port } = JSON.parse(readFileSync(root + "build/app/state.json", "utf8"));
    const socket = createConnection({ host: "127.0.0.1", port });
    await new Promise((done, failed) => { socket.once("connect", done); socket.once("error", failed); });
    let text = "";
    const waiting = [];
    socket.setEncoding("utf8");
    socket.on("data", chunk => {
        text += chunk;
        for (let end; (end = text.indexOf("\n")) >= 0; text = text.slice(end + 1)) waiting.shift()?.(JSON.parse(text.slice(0, end)));
    });

    // Runs JavaScript in the window; @returns its value
    async function run(code) {
        const answer = await new Promise((done, failed) => {
            waiting.push(done);
            socket.write(JSON.stringify({ eval: code }) + "\n");
            setTimeout(() => failed(new Error(`No answer in 10 s: ${code}`)), 10000).unref();
        });
        if ("error" in answer) throw new Error(`${answer.error}\n${code}`);
        return answer.result;
    }

    // Waits until `code` is true in the window
    async function until(code, ms = 15000) {
        for (const end = Date.now() + ms; !(await run(`!!(${code})`)); await pause(60))
            if (Date.now() > end) throw new Error(`Never came: ${code}`);
    }

    // Opens a file of the recent ones, as a click on it does
    async function open(name) {
        const item = `document.$$(".recent-file").filter(e => e.getAttribute("path").endsWith("/${name}"))[0]`;
        await until(item);
        await run(`stage.fire(${item}, "click"); 1`);
    }

    // The pictures come here from the window, one at a time
    let took = null;
    const server = createServer((request, response) => {
        const parts = [];
        request.on("data", part => parts.push(part));
        request.on("end", () => { response.end(); took?.(Buffer.concat(parts), request.url.split("?")[1].split("x").map(Number)); });
    });
    await new Promise(done => server.listen(0, "127.0.0.1", done));
    const writing = [];

    // Takes the picture of the window, or of the dialog over it (`of`), to `file`; written later, close() waits for it.
    // @returns its size
    async function shoot(file, of = "window") {
        const came = new Promise(done => { took = (...picture) => done(picture); });
        await run(`stage.send("http://127.0.0.1:${server.address().port}/", "${of}"); 1`);
        const [pixels, [width, height]] = await came;
        writing.push(png(pixels, width, height).then(bytes => writeFile(file, bytes)));
        return [width, height];
    }

    async function close() {
        await Promise.all(writing);
        server.close();
        // Gone before the copy is told to stop: its channel serves one at a time
        await new Promise(done => { socket.once("close", done); socket.destroy(); });
    }

    await run(helpers);
    return { run, until, open, shoot, close, json: async code => JSON.parse(await run(`JSON.stringify(${code})`)) };
}
