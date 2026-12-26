// The services of the platform the scripts use, through Sciter: the file and
// modal dialogs, the parameters and the result of a dialog, the window, the
// clipboard, the OS. One place for them, as backend.js is for the backend;
// the other scripts render the DOM and call these. Sciter-only: not loaded by
// the tests.
import * as env from "@env";
import { processingWhile } from "modal-processing.js";

// ── The OS ───────────────────────────────────────────────────────────────────

// macOS: Cmd instead of Ctrl, Ctrl+click as a right click
export const isMac = () => env.PLATFORM === "OSX";
export const isWindows = () => env.PLATFORM === "Windows";

// The language of the user in the system and its country: two letters each ("ru", "KZ")
export const systemLanguage = () => ({ language: env.language() || "", country: env.country() || "" });

// Opens the page `url` in the browser of the system
export const openUrl = url => env.launch(url);

// ── The network ──────────────────────────────────────────────────────────────

// The JSON an HTTP(S) GET of `url` answers; rejects on an error of the network, an answer not
// 2xx, a body not JSON or no answer in `timeoutMs`. Works with no runtime features of Sciter
// (app.d; checked on macOS, 6.0.5.8); its own User-Agent goes. No options: `headers` of
// Sciter's fetch fails ("not a function")
export function fetchJson(url, timeoutMs = 15000) {
    const request = fetch(url).then(response => {
        if (!response.ok) throw new Error(`HTTP ${response.status} from ${url}`);
        return response.json();
    });
    // the request isn't cancelled at the timeout (its late answer is dropped): the caller tells
    // its answers apart
    let timer;
    const timeout = new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`no answer from ${url} in ${timeoutMs} ms`)), timeoutMs);
    });
    return Promise.race([request, timeout]).finally(() => clearTimeout(timer));
}

// ── Dialogs ──────────────────────────────────────────────────────────────────

let dialogs = 0; // open now, of this window

function whileDialog(open) {
    dialogs++;
    try {
        return open();
    } finally {
        dialogs--;
    }
}

// Whether a dialog of this window is open: a modal one or that of the system for a file
export const dialogOpen = () => dialogs > 0;

// The path of the file to open, null if cancelled
// @param filter - "Name (*.ext)|*.ext|..." as Sciter takes it; "" for none: any file can be chosen
export const chooseFileToOpen = filter => whileDialog(() => Window.this.selectFile(filter ? { mode: "open", filter } : { mode: "open" })) || null;

// The path of the folder chosen, null if cancelled
export const chooseFolder = () => whileDialog(() => Window.this.selectFolder({})) || null;

// The path to save to, null if cancelled
// @param options - { caption, extension, filter, path (offered, without its extension) }
export const chooseFileToSave = options => whileDialog(() => Window.this.selectFile({ ...options, mode: "save" })) || null;

// Opens the page `url` as a modal dialog in the middle of the window (alignment
// -5: the centre of the parent; 1..9 would align it on the screen): what it
// closes with (closeDialog), null if cancelled. The documents go on meanwhile (modal-processing.js)
export const showModal = (url, parameters) =>
    whileDialog(() => processingWhile(() => Window.this.modal({ url, alignment: -5, parameters })));

// In a dialog: the parameters it was opened with, undefined if opened on its own
export const dialogParameters = () => Window.this.parameters;

// In a dialog: closes it with `result` (null: cancelled)
export const closeDialog = result => Window.this.close(result);

// In a dialog: its title. Set in <title> too: Sciter takes that one once the document is loaded, after the script
// that fills the dialog in, over the caption set before (.ai/knowledge/sciter.md)
export function setDialogTitle(title) {
    const element = document.$("title");
    if (element) element.innerText = title;
    Window.this.caption = title;
}

// ── The window ───────────────────────────────────────────────────────────────

// The frame of the window on the screen: { left, top, width, height } in
// physical pixels; null while the window isn't shown normally (minimized,
// maximized, full screen: its frame then is not the one to restore)
export function windowFrame() {
    if (Window.this.state !== Window.WINDOW_SHOWN) return null;
    const [left, top, width, height] = Window.this.box("xywh", "border", "screen", true);
    return { left, top, width, height };
}

// True while the window has the input focus (no popup is shown over a window in the background)
export const windowActive = () => Window.this.isActive;

// `handler()` is called when the window loses the input focus
export const onWindowDeactivated = handler => Window.this.on("activate", evt => { if (evt.reason === 0) handler(); });

// True while the window is minimized
export const windowMinimized = () => Window.this.state === Window.WINDOW_MINIMIZED;

// The work areas of the monitors (without the taskbar, the Dock):
// [{ left, top, width, height }] in physical pixels, as windowFrame()
export function workAreas() {
    const areas = [];
    for (let i = 0; i < Window.screens; i++) {
        const [left, top, width, height] = Window.screenBox(i, "workarea", "xywh");
        areas.push({ left, top, width, height });
    }
    return areas;
}

// Moves the window to `frame` as windowFrame() gives it
export const moveWindow = frame => Window.this.move(frame.left, frame.top, frame.width, frame.height);

// The smallest size the user can resize the window to
export const setMinWindowSize = (width, height) => { Window.this.minSize = [width, height]; };

// Closes the window, as its close button does (closerequest, then close)
export const closeWindow = () => Window.this.close();

// Minimizes the window
export const minimizeWindow = () => { Window.this.state = Window.WINDOW_MINIMIZED; };

// Sets the media variable `name` of the window, which the styles ask by
// `@media name == value`
export const setMediaVar = (name, value) => Window.this.mediaVar(name, value);

// "light" | "dark": the appearance of the system (a media variable of the engine's)
export const systemTheme = () => Window.this.mediaVar("system-ambience");

// Calls `handler` when a media variable of the window changes, the appearance of the system among them; more than once
// a change
export const onMediaChange = handler => Window.this.on("mediachange", handler);

// The window is about to close: the last moment the script and the DOM are
// fully alive (not the BEHAVIOR_DETACH of the backend, see main_window.d)
export const onWindowCloseRequest = handler => Window.this.on("closerequest", handler);

// The user finished moving or resizing the window
export const onWindowFrameChanged = handler => Window.this.on("replacementend", handler);

// ── The clipboard ────────────────────────────────────────────────────────────

export const copyText = text => Clipboard.writeText(text);
// A picture (Graphics.Image) onto the clipboard; whether it was taken
export const copyImage = image => Clipboard.write({ image });
// The text on the clipboard, "" if none (Sciter ends it with NUL characters)
export const clipboardText = () => (Clipboard.readText() ?? "").replace(/\0+$/, "");
// Whether the clipboard holds text, without reading it
export const clipboardHasText = () => Clipboard.has("text");

// ── Text ─────────────────────────────────────────────────────────────────────

// Marks the tokens of the text of `element` (its whole text, of the syntax `syntax`: "text/javascript") for
// `::mark(name)` of CSS, by Sciter's Tokenizer: `markOf(type, text)` names the mark of a token, null for none
// (code-marks.js tokenMark). Marks don't change the DOM; a new text of the element has none
export function markTokens(element, syntax, markOf) {
    const tokens = new Tokenizer(element, syntax);
    let type;
    while ((type = tokens.nextToken())) {
        const mark = markOf(type, tokens.tokenValue);
        if (mark) tokens.tokenRange.applyMark(mark);
    }
}

// Takes the marks `mark` (markRanges) off the whole text of `element` (one text node). Nothing if the element has
// no text node or it fails, as with markRanges
export function clearMark(element, mark) {
    const node = element.firstChild;
    if (!node) return;
    try {
        const range = new Range();
        range.setStart(node, 0);
        range.setEnd(node, node.length);
        range.clearMark(mark);
    } catch (e) {
        console.log("clearMark:", e);
    }
}

// Marks ranges of the text of `element` (one text node, as a block of code is) for `::mark(name)` of CSS: `ranges` is
// [{ mark, from, to }], offsets in UTF-16 units of the text. The text node is not changed. Nothing if the element has
// no text node, or a range is not in it (a mark is a hint: a failure is not an error of the page)
export function markRanges(element, ranges) {
    const node = element.firstChild;
    if (!node) return;
    for (const { mark, from, to } of ranges) {
        try {
            const range = new Range();
            range.setStart(node, from);
            range.setEnd(node, to);
            range.applyMark(mark);
        } catch (e) {
            console.log("markRanges:", e);
        }
    }
}
