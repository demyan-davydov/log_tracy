// Films the app for the site: starts a copy of its own over the made-up logs (make-demo-log.mjs), plays each scene in it
// and keeps the pictures with the script of the pointer and the zoom in build/demo/film/<scene>/. cut.mjs makes the
// films and the pictures of site/media of them. The steps: .ai/workflows/site-screenshots.md.
//   node scripts/utils/site-shots/film.mjs [scene ...]
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { openStage, pause, root } from "./stage.mjs";
import { investigation } from "./mcp-demo.mjs";

const args = process.argv.slice(2);
const log = root + "build/demo/headunit-media.dlt";
const marks = JSON.parse(readFileSync(`${log}.marks.json`, "utf8"));

// The settings of the copy: a port of its own, the developer's running app has the default one
const recent = (path, more = {}) => ({ path: root + "build/demo/" + path, format: null, variant: 0, lastUsed: Date.now(), ...more });
const allColumns = ["time", "timestamp", "counter", "ecu", "app", "ctx", "session", "type", "level", "msgid"];
const settings = {
    bottomPanelCollapsed: false, dateOrder: "ymd", language: "en", theme: "light", monospacePayload: true, singleLineRows: false,
    tableFontSize: 105, searchPanelHeight: "300dip", windowRect: { left: 60, top: 60, width: 1000, height: 672 },
    mcp: { enabled: true, port: 47299, token: "screenshot-demo" },
    columnLayouts: { dlt: allColumns.map(id => ({ id, visible: ["time", "app", "ctx", "level"].includes(id) })) },
    recentFiles: [recent("ticket-4711.zip"), recent("headunit-media.dlt", { format: "dlt" }),
        recent("ticket-4711/headunit/navigation.dlt", { format: "dlt" }), recent("ticket-4711/headunit/kernel.log")],
};

function app(...command) {
    return execFileSync(process.execPath, ["scripts/utils/app.mjs", ...command], { cwd: root, encoding: "utf8" });
}

// Starts the copy anew with `more` settings; @returns its stage
async function start(more = {}) {
    const file = "build/demo/film/settings.json";
    mkdirSync(root + "build/demo/film", { recursive: true });
    writeFileSync(root + file, JSON.stringify({ ...settings, ...more }, null, 2));
    app("start", "--release", "--no-build", "--settings", file);
    const stage = await openStage();
    await stage.until(`document.$(".recent-file")`);
    // The folder of this machine is nobody's business
    await stage.run(`for (const dir of document.$$(".recent-file-dir")) dir.innerText = "~/tickets/"; 1`);
    return stage;
}

// A scene: its pictures in order, each with how long it is shown (ms), where the pointer comes by its end (`at`, points of
// the window), whether it is pressed at its start (`click`), what the camera looks at (`zoom` [x, y, times], null: all of it)
class Scene {
    constructor(stage, name) {
        this.stage = stage;
        this.name = name;
        this.folder = `${root}build/demo/film/${name}/`;
        this.frames = [];
        this.pictures = 0;
        mkdirSync(this.folder, { recursive: true });
    }

    async take(ms, more = {}) {
        const { dialog, ...script } = more;
        const frame = { file: `${String(++this.pictures).padStart(3, "0")}.png`, ms, ...script };
        this.size = await this.stage.shoot(this.folder + frame.file);
        if (dialog) {
            frame.dialog = frame.file.replace(".", "d.");
            frame.dialogSize = await this.stage.shoot(this.folder + frame.dialog, "dialog");
        }
        this.frames.push(frame);
    }

    // The last picture goes on
    hold(ms, more = {}) {
        const { file, dialog, dialogSize } = this.frames.at(-1);
        this.frames.push({ file, dialog, dialogSize, ms, ...more });
    }

    end() {
        writeFileSync(this.folder + "scene.json", JSON.stringify({ size: this.size, frames: this.frames }, null, 1));
        console.log(`${this.name}: ${this.frames.length} frames, ${this.frames.reduce((sum, f) => sum + f.ms, 0) / 1000} s`);
    }
}

// ── What the scenes do in the window ──

const openLog = async stage => {
    await stage.open("headunit-media.dlt");
    await stage.until(`stage.pane && stage.table(0)`);
    await stage.until(`JSON.parse(Window.this.xcall("getViewCounts", stage.pane.docId)).total === ${marks.total}`);
    await pause(300);
};
const counts = `JSON.parse(Window.this.xcall("getViewCounts", stage.pane.docId))`;
const search = async stage => {
    await stage.run(`stage.bar.editor.onKeyDown({ code: "Enter" }); 1`);
    await pause(700);
};

// Types into the search bar, a picture a character: a new chip when the caret is between chips
async function type(scene, text, more = {}) {
    const { stage } = scene;
    for (let i = 0; i < text.length; ++i) {
        const char = JSON.stringify(text[i]);
        await stage.run(`{ const editor = stage.bar.editor, pos = editor.state.pos;
            if (pos.gap !== undefined) editor.onKeyChar({ char: ${char} });
            else {
                const edit = editor.chipEdit(pos.chip);
                edit.value += ${char};
                edit.edit.selectRange(edit.value.length, edit.value.length);
                editor.onInput(edit);
            } 1 }`);
        await scene.take(text[i] === " " ? 90 : 50 + (i * 37) % 40, more);
    }
}

// The row `row` of a table comes `points` below its top, at once
async function place(stage, table, message, points = 60) {
    await stage.run(`stage.call(${table}, "reveal", stage.call(${table}, "rowOf", ${message}, 1), 0); 1`);
    await pause(250);
    for (let i = 0; i < 4; ++i) {
        const y = await rowAt(stage, table, message);
        const top = (await stage.json(`stage.table(${table}).state.box("xywh", "border", "window")`))[1] + 24;
        const by = y - top - points;
        if (Math.abs(by) < 3) return;
        await stage.run(`stage.call(${table}, "pan", ${by}, 0); 1`);
        await pause(60);
    }
}

// Where the row of `message` is in the window: the middle of what is seen of it
async function rowAt(stage, table, message) {
    return stage.run(`{
        const [x, y, w, h] = stage.table(${table}).state.box("xywh", "border", "window");
        let first = null, last = null;
        for (let at = 26; at < h; at += 4) {
            const hit = JSON.parse(stage.call(${table}, "hitTest", 200, at));
            if (hit.id === ${message}) { first = first ?? at; last = at; }
        }
        first === null ? -1 : y + (first + last) / 2;
    }`);
}

// ── The scenes ──

const scenes = {
    // Chips typed one after another: any of them, "&" for both, the results under the log
    async search(stage) {
        await openLog(stage);
        await place(stage, 0, marks.retry, 40);
        const scene = new Scene(stage, "search");
        const [barX, barY] = await stage.json(`stage.spot(".chip-search")`);
        const near = [barX - 160, barY + 40, 1.5];
        const field = [barX + 60, barY];
        await scene.take(700, { at: [620, 210] });
        scene.hold(700, { at: field });
        await stage.run(`stage.bar.editor.placeFocus(); 1`);
        await scene.take(300, { click: true, at: field, zoom: near });
        await type(scene, "NoSuchContainer", { zoom: near });
        await search(stage);
        await scene.take(1100, { zoom: near });
        await type(scene, "playlist", { zoom: near });
        await scene.take(250, { zoom: near });
        await stage.run(`stage.bar.editor.closeChip(); 1`);
        await scene.take(200, { zoom: near });
        await type(scene, "&", { zoom: near });
        await scene.take(250, { zoom: near });
        await type(scene, "idle", { zoom: near });
        await search(stage);
        await scene.take(1500, { zoom: near });
        const y = await rowAt(stage, 1, marks.idle);
        scene.hold(900, { at: [560, y] });
        await stage.run(`stage.call(1, "pickRow", stage.call(1, "rowOf", ${marks.idle}, 0)); stage.pane.followSelection(stage.pane.search); 1`);
        await pause(700);
        await scene.take(2600, { click: true, at: [560, y] });
        scene.end();
    },

    // Messages like one, whatever its numbers
    async like(stage) {
        await openLog(stage);
        await place(stage, 0, marks.stack, 40);
        const scene = new Scene(stage, "like");
        const [barX, barY] = await stage.json(`stage.spot(".chip-search")`);
        const near = [barX - 160, barY + 40, 1.5];
        const row = [430, await rowAt(stage, 0, marks.retryIn)];
        const text = await stage.run(`Window.this.xcall("getLikeText", stage.pane.docId, ${marks.retryIn})`);
        await scene.take(900, { at: row });
        await stage.run(`stage.call(0, "contextPick", ${marks.retryIn}); 1`);
        await scene.take(500, { click: true, at: row });
        await stage.run(`stage.bar.editor.placeFocus(); 1`);
        await scene.take(500, { at: [barX + 60, barY], zoom: near });
        await type(scene, "like", { zoom: near });
        await scene.take(900, { zoom: near });
        await stage.run(`stage.bar.editor.onKeyDown({ code: "Tab" }); 1`);
        await scene.take(500, { zoom: near });
        await stage.run(`{ const editor = stage.bar.editor, edit = editor.chipEdit(0); edit.value = ${JSON.stringify(text)}; edit.edit.selectRange(edit.value.length, edit.value.length); editor.onInput(edit); 1 }`);
        await scene.take(900, { zoom: near });
        await search(stage);
        await scene.take(1600, { zoom: near });
        scene.hold(3000);
        scene.end();
    },

    // An anchor set stays among the results whatever is searched for, a click on it brings the log there
    async anchors(stage) {
        await openLog(stage);
        await place(stage, 0, marks.overCurrent, 90);
        const scene = new Scene(stage, "anchors");
        const row = [12, await rowAt(stage, 0, marks.overCurrent)];
        const near = [250, row[1], 1.7];
        await scene.take(600, { at: [420, 420] });
        scene.hold(900, { at: row, zoom: near });
        await stage.run(`Window.this.xcall("setAnchor", stage.pane.docId, ${marks.overCurrent}, true); 1`);
        await pause(250);
        await scene.take(1300, { click: true, at: row, zoom: near });
        const [barX, barY] = await stage.json(`stage.spot(".chip-search")`);
        const bar = [barX - 160, barY + 60, 1.5];
        await stage.run(`stage.bar.editor.placeFocus(); 1`);
        await scene.take(700, { at: [barX + 60, barY], zoom: bar });
        await type(scene, "NoSuchContainer", { zoom: bar });
        await place(stage, 0, marks.retry, 40);
        await search(stage);
        await scene.take(1700, { zoom: bar });
        const found = [420, await rowAt(stage, 1, marks.overCurrent)];
        scene.hold(900, { at: found });
        await stage.run(`stage.call(1, "pickRow", stage.call(1, "rowOf", ${marks.overCurrent}, 0)); stage.pane.followSelection(stage.pane.search); 1`);
        await pause(700);
        await scene.take(2600, { click: true, at: found });
        scene.end();
    },

    // An archive opens like a folder: its logs in a tree, the chosen ones in tabs
    async archive(stage) {
        const scene = new Scene(stage, "archive");
        const item = `document.$$(".recent-file")[0]`;
        const [x, y] = await stage.json(`(() => { const [x, y, w, h] = ${item}.state.box("xywh", "border", "window"); return [x + 120, y + h / 2]; })()`);
        await scene.take(500, { at: [700, 560] });
        scene.hold(900, { at: [x, y] });
        await stage.open("ticket-4711.zip");
        await stage.until(`[...Window.all].length > 1 && stage.documents.dialog().$("#files input")`);
        await stage.run(`stage.documents.dialog().$("#name").innerText = "~/tickets/ticket-4711.zip"; 1`);
        await pause(400);
        await scene.take(1100, { click: true, at: [x, y], dialog: true });
        const boxOf = name => `[...stage.documents.dialog().$$("#files label.row")].filter(e => e.innerText.trim() === "${name}")[0]`;
        for (const name of ["media.dlt", "kernel.log"]) {
            const spot = await stage.json(`(() => { const [x, y, w, h] = ${boxOf(name)}.$("input").state.box("xywh", "border", "window"); return [x + w / 2, y + h / 2]; })()`);
            scene.hold(750, { inDialog: spot });
            await stage.run(`{ const box = ${boxOf(name)}.$("input"); box.value = true; stage.fire(box, "change"); 1 }`);
            await scene.take(450, { click: true, inDialog: spot, dialog: true });
        }
        const ok = await stage.json(`(() => { const [x, y, w, h] = stage.documents.dialog().$("#btn-ok").state.box("xywh", "border", "window"); return [x + w / 2, y + h / 2]; })()`);
        scene.hold(700, { inDialog: ok });
        await stage.run(`{ const button = stage.documents.dialog().$("#btn-ok"); setTimeout(() => stage.fire(button, "click"), 30); 1 }`);
        await stage.until(`document.$$(".tab").length === 2`);
        await scene.take(700, { click: true, inDialog: ok });
        await pause(500);
        await scene.take(700);
        const tab = await stage.json(`stage.spot(".tab:first-child")`);
        scene.hold(800, { at: tab.slice(0, 2) });
        await stage.run(`stage.showTab(0); 1`);
        await pause(900);
        await scene.take(2400, { click: true, at: tab.slice(0, 2) });
        scene.end();
    },

    // An AI client investigates: its programs, its findings come one by one, a click on one shows its record
    async mcp(stage) {
        await openLog(stage);
        await place(stage, 0, marks.idle, 0);
        await stage.run(`stage.fire(".bottom-tab[data-page=mcp]", "click"); 1`);
        const scene = new Scene(stage, "mcp");
        const shown = { start: 1100, program: 950, finding: 650, result: 1500 };
        await investigation({ marks, async step(kind) {
            await pause(300);
            if (kind === "start") {
                await stage.run(`stage.fire(document.$$(".mcp-items-scroll .mcp-item")[0], "click"); 1`);
                await pause(200);
            }
            await scene.take(shown[kind], { at: [760, 520] });
        } });
        const [headX, headY, headWidth] = await stage.json(`stage.spot(".mcp-finding-head")`);
        const link = [headX - headWidth / 2 + 45, headY]; // the number of its first record
        scene.hold(900, { at: link });
        await stage.run(`stage.pane.goToMessage(${marks.overCurrent}); 1`);
        await pause(900);
        await scene.take(2600, { click: true, at: link });
        scene.end();
    },

    // Not a film: the picture of the first screen, most of what the app does at once
    async main(stage) {
        const newTab = () => stage.run(`stage.fire("#btn-add-tab", "click"); 1`);
        await openLog(stage);
        for (const name of ["navigation.dlt", "kernel.log"]) {
            await newTab();
            await stage.open(name);
            await pause(700);
        }
        await stage.run(`stage.showTab(0); 1`);
        await pause(400);
        for (const record of [marks.overCurrent, marks.retry, marks.stack])
            await stage.run(`Window.this.xcall("setAnchor", stage.pane.docId, ${record}, true); 1`);
        await stage.run(`stage.bar.editor.setChips([stage.chip("NoSuchContainer"), stage.chip("playlist"),
            stage.chip("idle", { withPrevious: true }), stage.chip("Retry 1 of 96 in 466 ms", { kind: "like" })]); stage.bar.run(); 1`);
        await pause(900);
        await place(stage, 0, marks.retry, 24);
        await place(stage, 1, marks.overCurrent, 0);
        await stage.run(`stage.call(0, "pickRow", ${marks.idle}); 1`);
        await pause(200);
        const scene = new Scene(stage, "main");
        await scene.take(1000);
        scene.end();
    },
};

// Settings of a scene of its own: the main picture is of a larger window with every usual column
const of = {
    main: { columnLayouts: {}, searchPanelHeight: "343dip", windowRect: { left: 60, top: 60, width: 1184, height: 874 } },
    archive: { bottomPanelCollapsed: true },
    mcp: { searchPanelHeight: "430dip" },
};
const wanted = args.length ? args : ["search", "like", "anchors", "archive", "mcp", "main"];
for (const name of wanted) {
    const stage = await start(of[name]);
    try {
        await scenes[name](stage);
    } catch (error) {
        console.error(`${name}: ${error.message}`);
        process.exitCode = 1;
    } finally {
        await stage.close();
        app("stop");
    }
}
