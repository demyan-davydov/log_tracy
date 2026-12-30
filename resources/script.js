import { $ } from "@sciter";
import { dateOrderSetting } from "date-order.js";
import { logTableDismissTips, logTableLookChanged, logTableShownDocument } from "log-table-view.js";
import { plusShown, failureNote, unlistedFailure } from "new-tab.js";
import { wheelAtLimit } from "geometry.js";
import { lastStream } from "stream-form.js";
import {
    initialWindow, workspaceChanged, newTabRequested, newTabPressed, newTabClosed, documentPressed,
    documentOpened, openFailed, documentClosed, recentFileRemoved, recentFoldersChanged, shown, activeDocId,
    startViewChosen, mcpFollowed
} from "window-state.js";
import { lastUsedText } from "recent-time.js";
import { clickOpensRecent, recentFileMenu, recentFolderMenu, recentFolderOpens } from "recent-file-menu.js";
import { pressedKey } from "pressed-key.js";
import { openAsListItems } from "open-as-menu.js";
import { OrderWatch, orderEndMessage, orderEndNoticeMs, orderMenuItems } from "time-sort.js";
import { DocumentPane } from "document-pane.js";
import { attachmentListWidth, attachmentSaveEnded, attachmentSaveProgress, setAttachmentListWidth } from "attachment-panel.js";
import { McpPage } from "mcp-page.js";
import { findingJumpStep, jumpNotice } from "mcp-page-model.js";
import { paneChanges, tabProgress } from "pane-state.js";
import { TabStrip, NEW_TAB_ID } from "tabs.js";
import { PressFocus } from "press-focus.js";
import * as backend from "backend.js";
import * as platform from "platform.js";
import { menuOpensByMouse, watchMenuInput } from "menu-gate.js";
import { applyTheme } from "theme.js";
import { effectiveTheme, themeSetting } from "theme-choice.js";
import { showMainMenu } from "main-menu.js";
import { commandOfKey, shortcutsOf, shortcutTextOf } from "menu-shortcuts.js";
import { currentCatalog, pseudoLocale, setCatalog, tr, trc, trParts } from "i18n/i18n.js";
import { translateTree } from "i18n/dom.js";
import { logFileFilter } from "file-types.js";
import { FileDrop, dropOutcome, filesToOpen } from "file-drop.js";
import { dialogOpen } from "open-dialogs.js";
import { hidePagePlates, showWindowPlate, showZoomPlate } from "notice-plate.js";
import { requestedLocale } from "i18n/languages.js";
import { showNotice } from "notice.js";
import { wheelZoomWay, zoomedSize, zoomOfKey, wheelZooms, deferredZoomSave, zoomTurns } from "zoom.js";
import { restorableFrame } from "window-frame.js";
import { defaultRows, savedSizesOf, splittersOf } from "panel-sizes.js";
import { liveJumps } from "go-to-message.js";
import { archiveRows } from "archive-tree.js";
import { ArchiveOpenings, listingDialogDelay } from "archive-open.js";


let chosenTheme = "system"; // the setting: "system", "light" or "dark"
let currentTheme = "light"; // what the windows are shown in
let currentLanguage = ""; // the setting: a BCP 47 tag, "": the language of the system
// Font size of the log tables, % of the normal one (Settings)
let tableFontSize = 100;
// Every row of the log tables one line high, the payload cut (Settings)
let singleLineRows = false;
// The payload of the log tables in the monospace font of the levels (Settings)
let monospacePayload = false;
// The numbers, strings, keys... of the payload of the log tables told apart by color (Settings)
let payloadSyntax = true;
// The order of the dates of the log tables, as the setting names it (Settings)
let dateOrder = "system";
// The state of the window (window-state.js): the documents, the New Tab, the
// file that failed to open. Changed by its events only, rendered by refreshTabs()
let win = initialWindow;
// The placeholder rendered last: { mode, view, version, rewinds, failure } (see shown(),
// startView, placeholderVersion, recentsRewinds), null while a document is shown
let renderedPlaceholder = null;

document.on("ready", function () {
    console.log("Starting Log Tracy UI...");
    initApp();
});

// Save UI state while the window and DOM are still fully alive.
// Must not be done from native BEHAVIOR_DETACH: calling scripts during view teardown crashes Sciter.
platform.onWindowCloseRequest(() => {
    try {
        backend.saveAppState(getAppState());
    } catch (e) {
        console.error("saveAppState failed:", e);
    }
});

// The frame is written once the user is done with it: a Quit that can't ask
// the script any more (the Dock, logging out) or a crash keeps it
platform.onWindowFrameChanged(() => backend.settingsChanged());

function initApp() {
    let settings = null;
    try {
        settings = backend.settings();
    } catch (e) {
        console.error("Failed to read the settings:", e);
    }
    platform.setMinWindowSize(640, 480);
    // Not before "ready": a window moved while the document loads is laid out
    // again by Sciter, its frame then is not the one given
    restoreWindowFrame(settings?.windowRect);
    restoreSplitters(settings);
    restoreSettings(settings);
    restoreLanguage(settings?.language || "");
    setupMainMenu();
    // the styles of the interface of the platform (main-menu.css); once: the
    // platform doesn't change while the window lives
    platform.setMediaVar("ui-platform", windowMenu.platform);
    setupEvents();
    mcpPage.update();
    markMcp();
    refreshTabs();
    for (const path of backend.startFiles()) openFile(path);
}

// The frame of the window as saved, unless none was or it is out of reach now
// (window-frame.js); the markup sizes the window otherwise
function restoreWindowFrame(saved) {
    try {
        const frame = restorableFrame(saved, platform.workAreas());
        if (frame) platform.moveWindow(frame);
    } catch (e) {
        console.error("Failed to restore the window frame:", e);
    }
}

// The size of the bottom panel as saved on exit (searchPanelHeight of the
// settings) and whether it was collapsed (bottomPanelCollapsed), for the first
// panel; the default of `splitters` if not saved. The menu labels its command by it
function restoreSplitters(settings) {
    splitters = { ...splittersOf(settings, splitters), rowsState: null };
    backend.setBottomPanelShown(splitters.collapsed !== true);
}

// The bottom panel of the documents was collapsed or expanded: the menu says
// the other (the native one retitled by the backend, the menu of the button
// drawn again once the event is done: the command may come from a click on it, and a
// list drawn again under the pointer mid-click is a trap of Sciter, see refreshTabsSoon)
function bottomPanelChanged(shown) {
    backend.setBottomPanelShown(shown);
    mcpPage.shownChanged(); // a page hidden by a collapsed panel keeps its size: told, not seen
    redrawMainMenu();
}

// What the menu says or lets choose changed: the list drawn by the script is drawn again once the event is done (the
// native menu of macOS is changed by the backend)
function redrawMainMenu() {
    if (windowMenu.drawn) document.post(() => setupMainMenu());
}

// The theme and the font size of the settings as saved (null: none)
function restoreSettings(settings) {
    try {
        setTheme(settings?.theme); // with no settings too: the system's
        if (settings) {
            if (settings.tableFontSize) setTableFontSize(settings.tableFontSize);
            setSingleLineRows(settings.singleLineRows === true);
            setMonospacePayload(settings.monospacePayload === true);
            setPayloadSyntax(settings.payloadSyntax !== false);
            setDateOrder(settings.dateOrder);
            setAttachmentListWidth(settings.attachmentListWidth || null);
        }
    } catch (e) {
        console.error("Failed to restore settings:", e);
    }
}

// Recent files shown by the placeholder, the newest first: [{path, exists,
// opened, format: {shortName, name} if the file was opened before,
// lastUsed: ms since the Unix epoch if known}].
// The backend keeps the list: it adds a file once it is opened and saves the
// list at once. Files not found stay listed (a removed drive may come back).
function getRecentFiles() {
    try {
        return backend.recentFiles();
    } catch (e) {
        console.error("Failed to get recent files:", e);
        return [];
    }
}

// The recent folders, the latest first: a list of the backend's own, as the files (backend.recentFolders)
function getRecentFolders() {
    try {
        return backend.recentFolders();
    } catch (e) {
        console.error("Failed to get recent folders:", e);
        return [];
    }
}

// Fills the placeholder: the start screen while no document is open, the
// content of the New Tab otherwise
function renderPlaceholder() {
    const head = $("#placeholder-head");
    const openShortcut = shortcutTextOf(windowMenu.menus, "file.open");
    const file = <span class="text-link" id="btn-placeholder-open">{trc("start screen", "file")}</span>;
    const stream = <span class="text-link" id="btn-placeholder-stream">{trc("start screen", "stream")}</span>;
    head.content(<div class="placeholder-column">
        <div class="placeholder-logo" />
        <div class="placeholder-title">{openShortcut
            ? trParts("Open a {file} {shortcut} or a {stream} (UART, TCP, UDP)",
                { file, stream, shortcut: <kbd>{openShortcut}</kbd> })
            : trParts("Open a {file} or a {stream} (UART, TCP, UDP)", { file, stream })}
        </div>
    </div>);
    const recentFiles = getRecentFiles();
    const unlisted = unlistedFailure(win.failure, recentFiles);
    if (unlisted) head.$(".placeholder-column").append(<div class="placeholder-failure" title={unlisted.path}>
        <div class="placeholder-failure-name">{unlisted.name}</div>
        <div class="placeholder-failure-note error-note">{unlisted.note}</div>
    </div>);
    const filesPane = $("#placeholder-scroll");
    const recentFolders = getRecentFolders();
    // The left side is empty: with it the files are in the middle, the folders at their right (style.css)
    filesPane.content(<div class="placeholder-recents">
        <div class="recent-side left" />
        <div class="placeholder-column" />
        <div class="recent-side right" />
    </div>);
    if (recentFolders.length) {
        // Without files (all removed from the list) the folders take their place in the middle
        const place = filesPane.$(recentFiles.length ? ".recent-side.right" : ".placeholder-column");
        if (recentFiles.length) filesPane.$(".placeholder-recents").classList.add("with-folders");
        place.append(<div class="recent-folders" />);
        renderRecentFolders(place.$(".recent-folders"), recentFolders);
    }
    if (!recentFiles.length) return;
    const formats = backend.formats(); // for the menus of the files: one call for all of them

    // Items one by one: append() of JSX is known to work, nested arrays aren't
    filesPane.$(".placeholder-column").append(<div class="recent-files">
        <div class="recent-header">{tr("Recent files")}</div>
    </div>);
    const list = filesPane.$(".recent-files");
    const now = Date.now();
    for (const { path, name, dir, stream, exists, opened, format, lastUsed, detected, unfit } of recentFiles) {
        // The badge of the format remembered for the file; an empty one keeps the names aligned
        const badge = format
            ? <div class="recent-file-badge" title={format.name}>{format.shortName}</div>
            : <div class="recent-file-badge empty"></div>;
        const item = <div class="recent-item recent-file" path={path} title={path} tabindex="0">
            {badge}
            <div class="recent-item-text">
                <div class="recent-item-head">
                    <div class="recent-item-name">{name}</div>
                </div>
                <div class="recent-item-dir details">{dir}</div>
            </div>
            {recentMenuButton(recentFileMenu({ exists, opened, stream, failureKind: failureKindOf(path) }),
                { stream, formatId: format?.id, detectedId: detected, unfit, formats })}
        </div>;
        list.append(item);
        const added = list.lastElementChild;
        // Right of the name: an open file is only switched to; the others show
        // when they were worked with last, if that is known
        if (opened)
            added.$(".recent-item-head").append(<div class="recent-file-when details opened">{tr("Opened")}</div>);
        else if (lastUsed)
            added.$(".recent-item-head").append(<div class="recent-file-when details">{lastUsedText(lastUsed, now)}</div>);
        // Under the path: why the file can't be opened
        const failure = win.failure;
        const failed = failure && failure.path === path;
        if (failed || !exists) {
            added.classList.add(failed ? "failed" : "missing");
            const note = failed ? failureNote(failure) : tr("File not found");
            added.$(".recent-item-text").append(<div class="recent-item-note details">{note}</div>);
        }
    }
}

// Fills `list` with the recent folders: a click on one asks for a file of it
function renderRecentFolders(list, folders) {
    list.append(<div class="recent-header">{tr("Recent folders")}</div>);
    for (const { path, name, dir, exists } of folders) {
        list.append(<div class="recent-item recent-folder" path={path} title={path} tabindex="0">
            <div class="recent-folder-icon"></div>
            <div class="recent-item-text">
                <div class="recent-item-name">{name}</div>
                <div class="recent-item-dir details">{dir}</div>
            </div>
            {recentMenuButton(recentFolderMenu({ exists }))}
        </div>);
        if (exists) continue;
        const added = list.lastElementChild;
        added.classList.add("missing");
        added.$(".recent-item-text").append(<div class="recent-item-note details">{tr("Folder not found")}</div>);
    }
}

// Where the recent files stand after a rendering, `rendered` being the one before (null: the screen
// is entered): from the first one on entering and on "+", else where they were; a file that has just
// failed to open is brought into view, it may be anywhere in the list
// @returns the row of that file, null if none has just failed
function placeRecentFiles(rendered) {
    const filesPane = $("#placeholder-scroll");
    if (rendered?.rewinds !== win.recentsRewinds) filesPane.scrollTo(0, 0);
    const failed = win.failure && rendered?.failure !== win.failure ? filesPane.$(".recent-file.failed") : null;
    failed?.scrollIntoView();
    return failed;
}

// Why `path` failed to open now ("system", "unrecognized", "unreadable"), undefined if it didn't
function failureKindOf(path) {
    return win.failure && win.failure.path === path ? win.failure.kind : undefined;
}

// The "Open as" item of a menu: the list of the formats as a submenu, the one the log is open
// in current, detecting it again first; `unfit`: those that can't open it. `docId`: the tab's, for a menu of a tab
function openAsMenuItem(label, formats, formatId, detectedId, unfit, docId) {
    return <li command="open-as"><span>{label}</span><menu>{openAsListItems(formats, formatId, detectedId, unfit, docId)}</menu></li>;
}

// The "⋮" button at the right of a recent file or folder, shown on hover: a dropdown of
// `commands` (recent-file-menu.js); of a file also { stream, formats, formatId, detectedId, unfit }: what "copy-path" and
// "open-as" need (openAsMenuItem)
function recentMenuButton(commands, file = {}) {
    const labels = {
        "show-in-folder": tr("Show in Folder"),
        "copy-path": file.stream ? tr("Copy Address") : tr("Copy Path"), // a stream has no file
        "open-as": tr("Open as"),
        "remove": tr("Remove from Recent"),
    };
    // Flat: nested arrays of JSX aren't known to work; Remove apart from the others
    const items = [];
    for (const { command, enabled } of commands) {
        if (command === "remove") items.push(<hr />);
        if (command === "open-as" && enabled) {
            items.push(openAsMenuItem(tr("Open as"), file.formats, file.formatId, file.detectedId, file.unfit));
            continue;
        }
        items.push(enabled
            ? <li command={command}>{labels[command]}</li>
            : <li command={command} disabled>{labels[command]}</li>);
    }
    // Its icon is its foreground (style.css), not a :before, which ignores visibility (sciter-quirks)
    // Out of the Tab order: it is hidden until the file is hovered
    return <button type="menu" class="recent-item-menu" tabindex="-1">
        <menu class="popup">{items}</menu>
    </button>;
}

// A command of the menu of the recent file `path` (`item`: the item clicked)
function recentFileCommand(command, path, item) {
    switch (command) {
        case "open-as-format":
            openFileAs(path, item.getAttribute("format") ?? ""); // an empty attribute may come back as none: "" is detection
            break;
        case "remove":
            if (backend.removeRecentFile(path)) {
                win = recentFileRemoved(win, path);
                refreshTabsSoon();
            }
            break;
        default: recentPathCommand(command, path);
    }
}

// The commands the menus of a file and of a folder share
function recentPathCommand(command, path) {
    if (command === "copy-path") platform.copyText(path);
    else if (command === "show-in-folder") {
        const error = backend.showInFolder(path);
        if (error) console.error("Can't show", path, "in its folder:", error);
    }
}

// A recent folder was just removed: the keys go to the folders once they are rendered anew, not to the files
let keysToFolders = false;

// A command of the menu of the recent folder `path`
function recentFolderCommand(command, path) {
    if (command !== "remove") {
        recentPathCommand(command, path);
        return;
    }
    backend.removeRecentFolder(path);
    win = recentFoldersChanged(win);
    keysToFolders = true;
    refreshTabsSoon();
}

// Opens what the row of the recent files or folders stands for: a file, or the dialog in the folder; nothing for a
// folder that is still not found (recentFolderOpens)
function openRecent(item) {
    const path = item.getAttribute("path");
    if (item.classList.contains("recent-file")) {
        openFile(path);
        return;
    }
    const listed = !item.classList.contains("missing");
    if (!recentFolderOpens(listed, () => backend.isFolder(path))) return;
    openFileAction(path);
    if (listed) return;
    win = recentFoldersChanged(win); // it came back: no longer grey
    refreshTabsSoon();
}

// Opens a file in a new tab. On failure the backend keeps it in the recent
// files (where it was, or on top if it is new there; a copy of a file sent in a log
// isn't listed), and the placeholder (brought up if needed) shows why: under it, or apart.
// As it was last time, or detected
function openFile(path) {
    opened(path, backend.openFile(path), null);
}

// In the format the user picked, "" detects it again (not as it was last time)
function openFileAs(path, formatId) {
    opened(path, backend.openFileAs(path, formatId), formatId);
}

// The archives being listed, and how their files are to be opened
const archiveOpenings = new ArchiveOpenings();

// What came of opening `path` (with `formatId`, null: as it was last time): an archive is listed (its
// files are opened once it is, the same way: onArchiveListed), else it was opened or failed
function opened(path, result, formatId) {
    if (result.listing) followListing(result.archive, formatId);
    else showOpenFailure(path, result);
}

// The backend began to list `archive`, the path it tells (not a file URL; onArchiveListed tells that one at the end):
// remembers how to open its files (`formatId`, null: each as it was last time), and shows the progress if it takes long
function followListing(archive, formatId) {
    if (archiveOpenings.started(archive, formatId)) showListingLater(archive);
}

// The listing of an archive that takes long shows its progress in a modal window, with Cancel: a zip, a
// tar is listed sooner and shows none. Its end comes after the window (onArchiveListed). Never over another
// dialog (of several archives dropped at once, that of the one before): it waits till that one is closed
function showListingLater(archive) {
    setTimeout(() => {
        if (backend.archiveListing(archive).ended) return;
        if (dialogOpen()) return showListingLater(archive);
        const done = platform.showModal("archive-progress.htm", {
            theme: currentTheme, catalog: currentCatalog(), archive,
            poll: () => backend.archiveListing(archive)
        });
        if (done !== true) backend.cancelArchive(archive); // Cancel, or the window closed
    }, listingDialogDelay);
}

// The items of the order of the tab `docId` in its menu, after a line (time-sort.js orderMenuItems): a check at
// the right of what is true of the order shown; no items for a log that never can be sorted; a checked one is off, and
// all are, with the reason in their tooltip (`title`), while it can't be sorted yet or its order changes (the text of the
// strip, as the menu opens)
function orderMenuElements(docId, state) {
    const items = orderMenuItems(state);
    if (!items.length) return [];
    return [<hr />, ...items.map(item => {
        const check = item.checked ? <span class="menu-check"></span> : [];
        if (item.enabled) return <li command="change-order" order={item.order} docid={docId}>{item.label}{check}</li>;
        // No empty tooltip for an item off only for being checked
        return item.why ? <li disabled title={item.why}>{item.label}{check}</li> : <li disabled>{item.label}{check}</li>;
    })];
}

// A change of the order of a document that takes long shows its strip under its table, with Cancel, polled till it
// ends (time-sort.js OrderWatch); one done sooner shows none
const orderWatch = new OrderWatch({
    state: docId => backend.orderState(docId),
    show: (docId, strip) => panes.get(docId)?.showOrderChange(strip),
});

// Native: a change of the order of the document `docId` ended. json: its end, "shown" | "cancelled" | "noTimes" |
// "inOrder" (source/ui/order_json.d): one that could not be done, or a sort of records in order
// already, is told by a notice under its tab
// (none if the tab is closed meanwhile)
globalThis.onOrderChangeEnded = function (docId, json) {
    orderWatch.ended(docId);
    const message = orderEndMessage(JSON.parse(json));
    const tab = tabStrip.tabOf(docId);
    if (message && tab) showNotice(tab, message, { at: "under", ms: orderEndNoticeMs });
};

// Native: an archive opened was listed. json: { archive, and files (the paths of its logs, as if it were
// a folder), or cancelled, or failure (as of a file that can't be opened) }. One log is opened at once;
// of more, those the user checks, in the order of the tree: the last one's tab is shown
globalThis.onArchiveListed = function (_, json) {
    const told = JSON.parse(json);
    const next = archiveOpenings.ended(told);
    const open = path => next.formatId === null ? openFile(path) : openFileAs(path, next.formatId);
    switch (next.kind) {
        case "failure":
            showOpenFailure(told.archive, { failure: next.failure });
            break;
        case "open":
            next.files.forEach(open);
            break;
        case "choose": {
            const chosen = platform.showModal("archive-dialog.htm", {
                theme: currentTheme, catalog: currentCatalog(), archive: told.archive,
                rows: archiveRows(told.archive, next.files)
            });
            (chosen || []).forEach(open);
            break;
        }
    }
};

function showOpenFailure(path, { failure }) {
    if (!failure) return; // opened
    console.error("Can't open", path, ":", failure.error);
    win = openFailed(win, failure); // shown in the placeholder
    refreshTabsSoon();
}

// The setting of the theme, shown at once
function setTheme(setting) {
    chosenTheme = themeSetting(setting);
    showTheme(effectiveTheme(chosenTheme, platform.systemTheme()));
}

// The appearance of the system may have changed: followed if the setting says so
function followSystemTheme() {
    const theme = effectiveTheme(chosenTheme, platform.systemTheme());
    if (theme !== currentTheme) showTheme(theme);
}

function showTheme(theme) {
    applyTheme(theme);
    currentTheme = theme;
    // the table drawn by D reads the colors of the theme once its styles are applied
    setTimeout(() => logTableLookChanged(), 0);
}

// The language of the settings, apart from the rest of them: whatever fails
// there, the setting must be known, or closing would save the system's instead
function restoreLanguage(setting) {
    currentLanguage = setting;
    try {
        setLanguage(setting);
    } catch (e) {
        console.error("Failed to set the language:", e);
        setCatalog(null); // english, but the marked texts and titles still there
        translateTree(document);
    }
}

// The texts are in the language `setting` asks for (see i18n/languages.js)
function setLanguage(setting) {
    const { language, country } = platform.systemLanguage();
    const locale = requestedLocale(setting, language, country);
    const catalog = backend.useLanguage(locale); // the menu of the backend too
    currentLanguage = setting;
    setCatalog(locale === pseudoLocale ? { locale, messages: {} } : catalog);
    translateTree(document); // what is built once: the markup, the skeletons of the panels
    if (!menuSetUp) return; // starting: the rest is rendered in this language anyway
    // Rendered already: anew, in this language
    setupMainMenu();
    renderedPlaceholder = null;
    refreshTabs();
    for (const pane of panes.values()) pane.languageChanged();
    mcpPage.languageChanged();
}

// Scales the log tables: the font of each column keeps its proportion to the
// others (the cells set theirs in % of the table's). The columns follow: the
// auxiliary ones are as wide as their values, which stay on one line
function setTableFontSize(percent) {
    tableFontSize = percent;
    globalThis.logTableFontSize = percent; // for a table that starts later
    setTimeout(() => logTableLookChanged(), 0);
}

// Makes every row of the log tables one line high (the payload cut at the
// edge of the table) or lets the payload wrap
function setSingleLineRows(on) {
    singleLineRows = on;
    backend.logTableSingleLine(on); // D keeps it for every table, those that start later too
}

// Tells the numbers, strings, keys... of the payload of the log tables apart by
// color or shows all of it in one
function setPayloadSyntax(on) {
    payloadSyntax = on;
    backend.logTablePayloadSyntax(on); // D keeps it for every table, those that start later too
}

// Sets the order of the dates of the log tables
function setDateOrder(setting) {
    dateOrder = dateOrderSetting(setting);
    backend.logTableDateOrder(dateOrder); // D keeps it for every table, those that start later too
}

// Sets the payload of the log tables in the monospace font of the levels or
// in the font of the window: a change of the fonts, as of their size
function setMonospacePayload(on) {
    monospacePayload = on;
    globalThis.logTableMonospacePayload = on; // for a table that starts later
    setTimeout(() => logTableLookChanged(), 0);
}


// The settings are written once the plate of the zoom is gone, not at each step, and only for a size changed
const zoomSave = deferredZoomSave(() => backend.settingsChanged());

// Changes the size of the text of the tables, the one of the Settings, as `asked`: a step "in" or "out", or "reset"
// to the normal one; nothing without a document. The plate says the size even when it stays (an end of the range)
function zoomTables(asked) {
    if (!shownPane) return;
    const size = zoomedSize(tableFontSize, asked);
    zoomSave.note(tableFontSize, size);
    if (size !== tableFontSize) setTableFontSize(size);
    // What stands by a place of a table that moves goes: the tips, and a notice, which the plate replaces
    logTableDismissTips();
    showZoomPlate(size, zoomSave.saveIfChanged);
}

// The zoom by the keys and the wheel, with Cmd on macOS and Ctrl elsewhere
function setupZoomInput() {
    document.on("keydown", evt => {
        // The menu drawn by the script runs its own keys. On macOS a press with Cmd is never found here (commandOfKey
        // knows no Cmd): the native menu takes its keys before the script, the rest come here
        if (commandOfKey(shortcutsOf(windowMenu.menus), evt)) return false;
        const asked = zoomOfKey(evt, platform.isMac());
        if (!asked || !shownPane) return false;
        zoomTables(asked);
        return true;
    });
    // On the document, to take it before the table scrolls by it; elsewhere the wheel
    // does what it does without the zoom (wheelZooms). The wheel up, away from the user, is in
    const turns = zoomTurns(wheelZoomWay);
    document.on("^wheel", evt => {
        if (!shownPane || !wheelZooms(evt, platform.isMac())) return false;
        const direction = turns.add(-evt.deltaY);
        if (direction) zoomTables(direction);
        evt.preventDefault();
        return true;
    });
}

// The Settings dialog, on its `section` (Appearance by default); Save applies
// all its sections at once
function openSettingsAction(section = "appearance") {
    const result = showSettings(section);
    if (result?.mcp) mcpPage.update(); // the summary as saved
}

function showSettings(section) {
    const result = platform.showModal("settings.htm", {
        section, theme: chosenTheme, tableFontSize, singleLineRows, monospacePayload,
        payloadSyntax, dateOrder, systemDateOrder: backend.systemDateOrder(),
        language: currentLanguage, languages: backend.languages(), catalog: currentCatalog(),
        columns: backend.columnSettings(), mcp: backend.mcpSettings(),
        mcpCalls: { connect: backend.mcpConnect, checkPort: backend.checkMcpPort, newToken: backend.newMcpToken }
    });
    if (!result) return null; // Cancel
    if (result.theme) setTheme(result.theme);
    if (typeof result.language === "string" && result.language !== currentLanguage) setLanguage(result.language);
    if (result.tableFontSize) setTableFontSize(result.tableFontSize);
    if (typeof result.singleLineRows === "boolean") setSingleLineRows(result.singleLineRows);
    if (typeof result.monospacePayload === "boolean" && result.monospacePayload !== monospacePayload)
        setMonospacePayload(result.monospacePayload);
    if (typeof result.payloadSyntax === "boolean") setPayloadSyntax(result.payloadSyntax);
    if (result.dateOrder) {
        setDateOrder(result.dateOrder);
        for (const pane of panes.values()) pane.updateFileInfo(); // its time range; a hidden page is filled when shown
    }
    if (result.mcp) backend.setMcpSettings(result.mcp);
    if (result.columnLayouts) {
        backend.setColumnLayouts(result.columnLayouts); // the log tables hear of it from the backend
    }
    return result;
}

// Go to Message of the active document: its window asks for the index of a
// message, its main table goes to it (DocumentPane.goToMessage). Nothing
// without a document, or before a record is found. The indexes go from the
// first message left (the head of a stream's log goes); the jumps to messages
// gone leave the history. A message that goes while the window is open is
// gone to as the nearest one left (the first)
function goToMessageAction() {
    const pane = shownPane;
    const info = pane ? backend.documentInfo(pane.docId) : null;
    const count = info?.records ?? 0; // the live ones
    if (!count) return;
    const first = info.firstRecord ?? 0;
    pane.jumps = liveJumps(pane.jumps, first, Infinity);
    const index = platform.showModal("go-to-message.htm", {
        theme: currentTheme, catalog: currentCatalog(), first, end: first + count, current: pane.currentMessageIndex(),
        jumps: pane.jumps
    });
    if (Number.isFinite(index) && pane === shownPane && !pane.destroyed) pane.goToMessage(index);
}

// About: the program, its version, its license
function openAboutAction() {
    platform.showModal("about-dialog.htm", { theme: currentTheme, catalog: currentCatalog(), version: backend.appVersion() });
}

// Open Stream...: its window asks where the stream comes from, starting with the one
// opened last; the address is opened as a file is
function openStreamAction() {
    const last = lastStream(getRecentFiles());
    const address = platform.showModal("stream-dialog.htm", {
        theme: currentTheme, catalog: currentCatalog(), last, ports: backend.serialPorts()
    });
    if (typeof address === "string") openFile(address);
}

// `folder`: the one the dialog starts in, none: the system's choice
function openFileAction(folder = "") {
    const fn = platform.chooseFileToOpen(logFileFilter(platform.isMac()), folder);
    if (fn) openFile(fn);
}

// Files dragged from the system are opened wherever in the window they are dropped; while they are over it, a layer over
// the whole window says so (.file-drop in style.css). An event of a drag the window doesn't take (a text over a field) is
// left to others
function setupFileDrop() {
    const drop = new FileDrop({ isFile: backend.isFile, blocked: dialogOpen });
    const page = document.body;
    let layer = null; // while files are over the window
    const show = () => {
        if (layer) return;
        layer = Element.create(<div class="file-drop"><div class="file-drop-text">{tr("Drop to open")}</div></div>);
        page.append(layer);
    };
    const hide = () => {
        layer?.remove();
        layer = null;
    };
    // The layer follows the answer: a dialog may open and close while the files are over the window
    const over = evt => {
        const taken = drop.accepts(evt.detail);
        if (taken) show();
        else hide();
        return taken;
    };
    const left = () => {
        hide();
        drop.left();
        return false; // nothing waits for the answer
    };
    page.on("dragaccept", evt => drop.accepts(evt.detail)); // true: the window is the target of the drag
    page.on("dragenter", over);
    page.on("drag", over); // each move is answered too: refused at the last one, the system sends no drop
    page.on("dragleave", left);
    page.on("dragcancel", left);
    page.on("drop", evt => {
        hide();
        const paths = drop.dropped(evt.detail);
        console.log("Files dropped:", paths.length);
        if (!paths.length) return false;
        // On the next turn: not inside the drag of the system, which goes on until the handler returns
        setTimeout(() => openDropped(paths), 0);
        return true;
    });
}

// Opens what was dropped: one file as Open File does; of several, a plate says what was left out and what failed. The start
// screen is told of a failure last, and only if no tab came: a file opened later would clear the reason
function openDropped(paths) {
    const { files, total } = filesToOpen(paths, backend.isFile);
    if (total === 1) return openFile(files[0]);
    const results = files.map(path => backend.openFile(path));
    for (const { listing, archive } of results) if (listing) followListing(archive, null);
    const { text, failure } = dropOutcome(results, total);
    if (failure) showOpenFailure(failure.path, { failure });
    if (text) showWindowPlate(text);
}

// Called from the main menu (source/ui/app_menu.d): the native one on macOS
globalThis.onMenuCommand = function (id) {
    switch (id) {
        case "app.about":
            openAboutAction();
            break;
        case "app.settings":
            openSettingsAction();
            break;
        case "file.open":
            openFileAction();
            break;
        case "file.openStream":
            openStreamAction();
            break;
        case "app.quit": // Windows, Linux (macOS: terminate: of the native menu)
            platform.closeWindow();
            break;
        case "window.minimize":
            platform.minimizeWindow();
            break;
        case "navigation.find":
            if (shownPane) shownPane.focusSearch();
            break;
        case "navigation.goToMessage":
            goToMessageAction();
            break;
        case "view.zoomIn":
            zoomTables("in");
            break;
        case "view.zoomOut":
            zoomTables("out");
            break;
        case "view.zoomReset":
            zoomTables("reset");
            break;
        case "view.bottomPanel":
            if (shownPane) shownPane.toggleBottomPanel();
            break;
        default:
            console.warn("Unhandled menu command:", id);
    }
};

function setupEvents() {
    platform.onMediaChange(followSystemTheme);
    setupZoomInput();
    setupFileDrop();
    document.on("click", "#btn-placeholder-open", () => openFileAction());
    document.on("click", "#btn-placeholder-stream", openStreamAction);
    document.on("click", "#start-views > button", (evt, button) => {
        const view = button.getAttribute("value");
        if (view === win.startView) return;
        win = startViewChosen(win, view);
        refreshTabs();
    });
    // The view shown already chosen again: nothing to render, but "files" shown for a failure are the user's choice
    // now (mcpBehindFailure). By the press: a radio button checked already may send no click
    const chooseAgain = evt => {
        const view = evt.target?.closest?.("#start-views > button")?.getAttribute("value");
        if (view && view === win.startView) win = startViewChosen(win, view);
        return false;
    };
    $("#start-views").on("^mousedown", chooseAgain);
    $("#start-views").on("^keydown", evt => evt.code === "Space" ? chooseAgain(evt) : false);
    // The wheel past the limit of the recent files is eaten, else the file under the mouse blinks
    // (wheelAtLimit); on the element itself, by the time it bubbles the scroll animation is on
    const filesPane = $("#placeholder-scroll");
    filesPane.on("wheel", evt => {
        if (!wheelAtLimit(filesPane.scrollTop, filesPane.scrollHeight - filesPane.clientHeight, evt.deltaY)) return false;
        evt.preventDefault();
        return true;
    });

    document.on("click", ".recent-item", (evt, item) => {
        if (clickOpensRecent(evt.target)) openRecent(item);
    });
    // The file or folder with the focus: Enter opens it (one scrolled out of sight is shown first, the next Enter opens
    // it), Up and Down give the focus to the one beside, Right and Left to the folders and back. Its menu open has the keys
    document.on("keydown", ".recent-item", (evt, item) => {
        if (item.$(".recent-item-menu:owns-popup")) return false;
        const key = pressedKey(evt);
        if (key === "Enter") {
            const view = filesPane.getBoundingClientRect(), row = item.getBoundingClientRect();
            const middle = (row.top + row.bottom) / 2;
            if (middle > view.top && middle < view.bottom) openRecent(item);
            else item.scrollIntoView();
        }
        else if (key === "ArrowDown") focusRecent(item.nextElementSibling);
        else if (key === "ArrowUp") focusRecent(item.previousElementSibling);
        else if (key === "ArrowRight" && item.classList.contains("recent-file")) focusRecentAcross(item);
        else if (key === "ArrowLeft" && item.classList.contains("recent-folder")) focusRecentAcross(item);
        else return false;
        return true;
    });
    // Down with the focus on none of them (a press beside them took it) enters the list
    document.on("keydown", evt => {
        const focused = document.$(":focus");
        if (shownPane || win.startView !== "files" || pressedKey(evt) !== "ArrowDown"
            || focused && !focused.matches("#empty-placeholder, #placeholder-scroll")) return false;
        focusStartView();
        return true;
    });
    document.on("click", ".recent-item-menu li[command]", (evt, li) => {
        if (li.hasAttribute("disabled")) return;
        const item = li.closest(".recent-item"), path = item.getAttribute("path");
        if (item.classList.contains("recent-folder")) recentFolderCommand(li.getAttribute("command"), path);
        else recentFileCommand(li.getAttribute("command"), path, li);
    });

    // Context menus open by the mouse only, not by the keyboard (menu-gate.js)
    watchMenuInput(document);
    // Context menu of a document's tab (not the + one): Copy Path and Copy File Name of its file;
    // of a stream, which has no file, Copy Address and Copy Name
    document.on("contextmenu", `#tabs-container > .tab:not(#${NEW_TAB_ID})`, (evt, tab) => {
        if (!menuOpensByMouse()) return true; // the Menu key, Shift+F10: no menu
        const info = backend.documentInfo(parseInt(tab.id));
        const stream = info?.stream === true;
        evt.source = Element.create(<menu class="context">
            <li class="copy-tab-path" docid={tab.id}>{stream ? tr("Copy Address") : tr("Copy Path")}</li>
            <li class="copy-tab-name" docid={tab.id}>{stream ? tr("Copy Name") : tr("Copy File Name")}</li>
            {info?.format ? <hr /> : []}
            {info?.format ? openAsMenuItem(tr("Reopen as"), backend.formats(), info.formatId, info.detectedId, info.unfit, tab.id) : []}
            {info?.format ? orderMenuElements(tab.id, backend.orderState(parseInt(tab.id))) : []}
        </menu>);
        return true;
    });
    // A format picked for the log of a tab: it is opened anew in that tab, which is shown first
    // (a refusal is a notice on its panel, and the user sees what the pick did)
    document.on("click", "menu.context li[command=open-as-format]", (evt, li) => {
        if (li.hasAttribute("disabled")) return;
        const docId = parseInt(li.getAttribute("docid"));
        const format = li.getAttribute("format") ?? "";
        // On the next turn: not under the click that is still being handled inside the menu
        setTimeout(() => {
            switchTab(docId);
            panes.get(docId)?.reopenAs(format);
        }, 0);
    });
    // Sort by Time, Show in File Order of a tab: asked on the next turn (not under the click handled inside the
    // menu), its strip shown if the change takes long
    document.on("click", "menu.context li[command=change-order]", (evt, li) => {
        const docId = parseInt(li.getAttribute("docid"));
        const byTime = li.getAttribute("order") === "byTime";
        setTimeout(() => {
            if (byTime) backend.startTimeSort(docId);
            else backend.showFileOrder(docId);
            orderWatch.watch(docId);
        }, 0);
    });
    document.on("click", "menu.context > li.copy-tab-path, menu.context > li.copy-tab-name", (evt, item) => {
        const info = backend.documentInfo(parseInt(item.getAttribute("docid")));
        const text = item.classList.contains("copy-tab-name") ? info?.name : info?.path;
        if (text) platform.copyText(text);
    });
    document.on("click", "menu.context > li.column-settings", () => openSettingsAction("table"));
}

// The menu of the window, as the backend describes it: its shortcut texts are
// shown in hints, and on Windows and Linux it is drawn as the list of the menu
// button (macOS: the native menu, for which only the shortcut texts are right here: the
// backend changes its labels and what can be chosen without telling the script)
let windowMenu = { drawn: false, platform: "mac", menus: [] };
let menuSetUp = false; // by setupMainMenu: set up again when the language changes

function setupMainMenu() {
    windowMenu = backend.menu();
    menuSetUp = true;
    if (windowMenu.drawn) showMainMenu($("#main-menu"), windowMenu.menus, id => onMenuCommand(id));
}

// The panels of the open documents: docId -> DocumentPane (document-pane.js).
// Each keeps the views its document shows, the snapshot comes from
// getWorkspaceInfo in refreshTabs(), the changes from onMainViewChanged and
// onSearchViewChanged.
const panes = new Map();
// The content of the MCP Server page: one for the window, in the panel shown
const mcpPage = new McpPage({
    openSettings: () => openSettingsAction("mcp"),
    goToFinding: (id, range, place) => goToFinding(id, range, place),
});

// A jump to records of a finding of the MCP server not done yet: { docId,
// record, last (the records record..last selected), finding (its id),
// place (its notices are by McpPage.noticeElement(finding, place)) }. It waits for its panel to
// be shown and for the record to be loaded (and filtered); `bringing`: and for the finding to be
// scrolled into view, its notice is by it (showDocument). Another tab shown
// drops it (docs/stories/mcp.md, «Этап 10»)
let pendingJump = null;

// Goes to the records `range` ({ first, last }) of the finding `id` of the MCP server, selected: the tab of its log is shown (its file opened in the finding's format if no
// tab has it), the bottom panel stays on the MCP Server page. `place`: where it was pressed (McpPage.noticeElement)
function goToFinding(id, range, place) {
    const result = backend.goToMcpFinding(id);
    const owner = () => mcpPage.noticeElement(id, place) ?? mcpPage.root;
    if (result.refused) {
        mcpPage.update(); // the finding greyed, why said under it
        return showNotice(owner(), jumpNotice(result.refused, range.first));
    }
    if (result.failure) return showNotice(owner(), result.failure.error);
    pendingJump = { docId: result.docId, record: range.first, last: range.last, finding: id, place };
    tryPendingJump(); // its tab shown already; else when onDocumentOpened shows it
}

// Does the pending jump if its record can be gone to now, drops it if it
// never can
function tryPendingJump() {
    if (!pendingJump || pendingJump.bringing) return;
    const { docId, record, last, finding, place } = pendingJump;
    const pane = panes.get(docId);
    if (!pane || pane !== shownPane) return; // its panel comes with onDocumentOpened
    const info = backend.documentInfo(docId);
    const step = findingJumpStep({
        status: pane.main.view?.status, tableShown: pane.main.shown.loaded,
        exact: pane.main.positionOf(record), exactLast: last > record ? pane.main.positionOf(last) : null,
        records: info?.records ?? 0, firstRecord: info?.firstRecord ?? 0,
        unshown: backend.viewCounts(docId)?.unshown ?? 0,
    }, record, last);
    if (step === "wait") return;
    pendingJump = null;
    if (step === "go" || step === "hidden") pane.goToMessage(record, last); // the keys go to its table
    if (step === "trimmed") mcpPage.update(); // its links to the records removed go
    if (step === "hidden" || step === "missing" || step === "trimmed")
        showNotice(mcpPage.noticeElement(finding, place) ?? mcpPage.root, jumpNotice(step, record));
}

// Where the keys go when a press on a tab shows a panel: to it once the press
// ends (press-focus.js)
const pressFocus = new PressFocus();

// The tabs (tabs.js): what pressing, closing and moving them does
const tabStrip = new TabStrip({
    pressTab: (docId) => {
        pressFocus.press();
        const before = win;
        win = documentPressed(win);
        if (docId !== activeDocId(before)) switchTab(docId); // keeps the tab elements
        else if (before.newTab.active) refreshTabs(); // the document is shown again
        else shownPane?.takeKeys(); // the press moved the keys to the strip: back when it ends
    },
    pressNewTab: () => {
        pressFocus.press();
        if (win.newTab.active) return; // shown already
        win = newTabPressed(win);
        refreshTabs();
    },
    addTab: () => {
        win = newTabRequested(win);
        refreshTabs();
        tabStrip.bringActiveIn(); // the New Tab may be the active one already, scrolled out of view
    },
    closeNewTab: () => {
        win = newTabClosed(win);
        refreshTabs();
    },
    closeTab: (docId) => closeTab(docId),
    moveTab: (docId, index) => {
        backend.reorderTab(docId, index);
        refreshTabs(); // renders the tabs in the new order, without shifts
    },
    refresh: () => refreshTabs(),
    released: () => pressFocus.release(),
});

// A key while a press on a tab seems to last: its release was lost outside the
// window. The focus it asked is given now, before what the key does (Cmd+O
// opening a file must get the keys at once), the strip told
document.on("^keydown", () => {
    if (!pressFocus.pressing) return;
    pressFocus.release();
    tabStrip.pressLost();
});

// Shows the status of the document (its panel) on its tab
function showTabStatus(docId, pane) {
    tabStrip.setStatus(docId, pane.main.view?.status, pane.search.view?.status, tabProgress(pane.main.view),
        pane.stream);
}

// What a panel asks of the window
const paneHost = {
    closeTab: (docId) => closeTab(docId),
    focus: (take) => pressFocus.request(take),
    refreshTabs: () => refreshTabs(),
    // The panel shows another document of its tab (DocumentPane.retarget): found by that one's id
    // from now on, so refreshTabs() keeps it
    moved: (from, to) => {
        const pane = panes.get(from);
        panes.delete(from);
        panes.set(to, pane);
        if (pendingJump?.docId === from) pendingJump = null; // its record is of the document before
        if (pane === shownPane) mcpPage.update(); // where the findings lead depends on the format of the tab
    },
    theme: () => currentTheme,
    tableFontSize: () => tableFontSize,
    singleLineRows: () => singleLineRows,
    shortcutText: (command) => shortcutTextOf(windowMenu.menus, command),
    bottomPanelChanged: (shown) => bottomPanelChanged(shown),
    bottomPageChanged: () => mcpPage.shownChanged(), // a page not selected keeps its size too
};

function refreshTabs() {
    if (tabStrip.holdWhileDragging()) return; // rendered after the drop
    const docs = backend.workspaceInfo();
    if (!docs) return;
    win = workspaceChanged(win, docs);
    // A panel per open document
    const changes = paneChanges([...panes.keys()], docs.map(doc => doc.id));
    for (const docId of changes.remove) {
        const pane = panes.get(docId);
        // Not destroyed with it: made anew, the old element would keep no handlers once a panel it has been in goes,
        // though it is elsewhere now (McpPage.renew); put back into the panel shown by showDocument()
        if (mcpPage.wasIn(pane.mcpSlot())) mcpPage.renew($("#placeholder-mcp"));
        if (pane === shownPane) {
            splitters = pane.hide(); // the next panel looks the same
            setShownPane(null);
        }
        pane.destroy();
        panes.delete(docId);
    }
    for (const docId of changes.create) {
        const pane = new DocumentPane(docId, $("#document-panes"), splitters, paneHost);
        pane.markMcpTab(mcpPage.running());
        panes.set(docId, pane);
    }
    for (const doc of docs)
        panes.get(doc.id).setViews({ mainView: doc.mainView, searchView: doc.searchView, path: doc.path,
            stream: doc.stream }, false); // rendered by showDocument() below

    tabStrip.render(win.docs, win.newTab, plusShown(win.docs.length));
    for (const doc of docs) showTabStatus(doc.id, panes.get(doc.id));

    showDocument();
}

// Gives the keys to the view of the start screen shown, the recent files and folders or the MCP Server page, so they never stay
// in a table hidden. Nothing if a document is on
// screen: it may have come since this was asked (pressFocus waits for the end of a press)
// `failed`: the row of the file that has just failed to open, it gets them; none: the first one seen
function focusStartView(failed = null) {
    if (shownPane) return;
    if (win.startView !== "files") mcpPage.takeKeys();
    else {
        // The first file seen whole (a folder without files, or if one was just removed): Sciter scrolls to what gets
        // the focus, the list stays where it is
        const filesPane = $("#placeholder-scroll");
        const top = filesPane.getBoundingClientRect().top;
        const firstSeen = selector => filesPane.$$(selector).find(row => row.getBoundingClientRect().top >= top);
        const seen = (keysToFolders ? firstSeen(".recent-folder") : null) ?? firstSeen(".recent-item");
        keysToFolders = false;
        (failed ?? seen ?? filesPane).state.focus = true;
    }
}

// Gives the focus to `row` of the recent files or folders and shows it; nothing past the ends of the list (none, or its header)
function focusRecent(row) {
    if (!row?.classList.contains("recent-item")) return;
    row.state.focus = true;
    row.scrollIntoView();
}

// From the row `item` of the recent files gives the focus to the row of the folders at the same place, or to the last
// one, and from the folders to the files; nothing if the other list is empty
function focusRecentAcross(item) {
    const filesPane = $("#placeholder-scroll");
    const files = filesPane.$$(".recent-file"), folders = filesPane.$$(".recent-folder");
    const [own, other] = item.classList.contains("recent-file") ? [files, folders] : [folders, files];
    focusRecent(other[Math.min(own.indexOf(item), other.length - 1)]);
}

// refreshTabs() once the event being handled is done, one for any number of
// calls till then. For a change made by a click on the recent files: the list
// drawn again under the pointer in the middle of a click is suspected to leave
// Sciter's next click with no target, or lost (seen once, not reproduced again:
// .ai/knowledge/sciter.md)
let refreshPosted = false;
function refreshTabsSoon() {
    if (refreshPosted) return;
    refreshPosted = true;
    document.post(() => {
        refreshPosted = false;
        refreshTabs();
    });
}

function switchTab(docId) {
    const id = parseInt(docId);
    backend.switchTab(id);
    refreshTabs(); // reloads the table of the other document if it is ready
}

function closeTab(docId) {
    const id = parseInt(docId);
    const mcpBelow = shownPane?.showsMcp() ?? false;
    backend.closeTab(id);
    win = documentClosed(win, mcpBelow);
    refreshTabs();
}

// The panel shown: that of the document of the active tab, none while the
// placeholder is (no document, or the New Tab)
let shownPane = null;
// The splitter of the panel shown last: a panel shown next gets it, so the
// panels look the same (see DocumentPane.show)
let splitters = { rows: defaultRows, rowsState: null };

// Another page from now on: the panel `pane`, null for the placeholder. The one place that changes what is shown; the
// menu learns of it from tellDocumentShown, at the end of showDocument
function setShownPane(pane) {
    shownPane = pane;
    logTableShownDocument(pane ? pane.docId : null); // the log tables read the look from its main table
    hidePagePlates(); // said of the page left; a notice by an element (a tab) or of the window may stay
}

let toldDocumentShown = false; // what the backend heard last (setDocumentShown)

// The menu offers the commands of a document while one is on the screen: told once what is shown is settled, not on
// the way from a tab closed to the next one
function tellDocumentShown() {
    const shown = shownPane !== null;
    if (shown === toldDocumentShown) return;
    toldDocumentShown = shown;
    backend.setDocumentShown(shown);
    redrawMainMenu();
}

// Where the MCP Server page is: in the panel shown `pane`, or on the start screen (null)
function mcpSlot(pane) {
    return pane ? pane.mcpSlot() : $("#placeholder-mcp");
}

// The view of the start screen chosen (startView), its button checked
function showStartView() {
    const mcp = win.startView === "mcp";
    $("#placeholder-files").style.display = mcp ? "none" : "";
    $("#placeholder-mcp").style.display = mcp ? "" : "none";
    for (const button of $("#start-views").$$("button"))
        button.state.checked = button.getAttribute("value") === win.startView;
}

// Marks what leads to the MCP Server page while the server runs
function markMcp() {
    const running = mcpPage.running();
    for (const pane of panes.values()) pane.markMcpTab(running);
    $("#start-views > button[value=mcp]").classList.toggle("marked", running);
}

// Shows the panel of the active document, or the placeholder instead of all
// the panels while no document is shown
function showDocument() {
    const view = shown(win);
    const pane = view.placeholder ? null : panes.get(view.docId) ?? null;
    const empty = $("#empty-placeholder");
    empty.style.display = pane ? "none" : "";
    if (!pane) showStartView();
    // Hidden before its container is: hide() measures the panels it shows
    if (pane !== shownPane && shownPane) splitters = shownPane.hide();
    $("#document-panes").style.display = pane ? "" : "none";
    if (pane !== shownPane) {
        setShownPane(pane);
        if (pendingJump && pane?.docId !== pendingJump.docId) pendingJump = null; // the user went elsewhere
        mcpPage.placeIn(mcpSlot(pane)); // before show(): it may open the page
        mcpPage.update(); // where the findings lead depends on the tabs
        if (pane) pane.show(splitters.rowsState ? splitters : null);
    } else {
        mcpPage.placeIn(mcpSlot(pane)); // the first time, or back from the start screen, if made anew there (refreshTabs); else nothing
        if (pane) pane.refresh();
    }
    tellDocumentShown();
    mcpPage.shownChanged(); // the view of the start screen may be another one now
    if (pane) {
        renderedPlaceholder = null;
        const follows = win.mcpFollows;
        if (follows) {
            win = mcpFollowed(win);
            pane.showBottomPage("mcp");
        }
        // The file was opened by a finding of the start screen: the page is lower here, the finding is brought into its
        // view first, then the jump, whose notice is by the finding (its record may be loaded before that)
        const jump = pendingJump;
        if (follows && jump) {
            jump.bringing = true;
            mcpPage.bringIntoView(jump.finding, jump.place, () => {
                jump.bringing = false;
                tryPendingJump(); // another jump by now, or none: that one's turn
            });
        } else tryPendingJump();
        return;
    }
    // Rendered on entering it, or when what it shows changed (placeholderVersion):
    // not on every event of a hidden document, which would rebuild the list
    // under the mouse
    const mode = view.placeholder ?? "start"; // "start" too for a document without its panel yet
    if (renderedPlaceholder?.mode !== mode || renderedPlaceholder.version !== win.placeholderVersion) {
        renderPlaceholder();
    }
    // Only while they are seen: a list hidden is not scrolled. Else once their view is chosen
    const files = win.startView === "files";
    const failed = files ? placeRecentFiles(renderedPlaceholder) : null;
    // Keys don't go to a hidden panel but to the recent files, or to the list of the MCP Server
    // page; when the press on a tab that shows them ends
    if (renderedPlaceholder?.mode !== mode || renderedPlaceholder.version !== win.placeholderVersion
        || renderedPlaceholder.view !== win.startView) pressFocus.request(() => focusStartView(failed));
    const placed = files ? { rewinds: win.recentsRewinds, failure: win.failure }
        : { rewinds: renderedPlaceholder?.rewinds, failure: renderedPlaceholder?.failure };
    renderedPlaceholder = { mode, view: win.startView, version: win.placeholderVersion, ...placed };
}

// Native: the search view of a document shows something else now.
// json: { status, canCancel, <fields of the view> }, see source/ui/search_view_fsm.d
// Arrives for every document; a hidden panel renders it when shown.
globalThis.onSearchViewChanged = function (docId, json) {
    const pane = panes.get(docId);
    if (!pane) return; // tab not rendered yet: refreshTabs() will take the snapshot

    const vm = JSON.parse(json);
    pane.setViews({ searchView: vm });
    showTabStatus(docId, pane);
};

// Native: the main view of a document shows something else now.
// json: { status, canCancel, <fields of the view> }, see source/ui/main_view_fsm.d
// Arrives for every document; a hidden panel renders it when shown.
globalThis.onMainViewChanged = function (docId, json) {
    const pane = panes.get(docId);
    if (!pane) return; // tab not rendered yet: refreshTabs() will take the snapshot

    const vm = JSON.parse(json);
    pane.setViews({ mainView: vm });
    showTabStatus(docId, pane);
    if (pendingJump?.docId === docId) tryPendingJump(); // its record may be there now
};

// Native: the mark of a stream's tab changed. json: { indicator, byPort }, see
// source/ui/stream_indicator.d. A tab not rendered yet takes it from the snapshot (refreshTabs)
globalThis.onStreamStatusChanged = function (docId, json) {
    const pane = panes.get(docId);
    if (!pane) return;
    pane.setViews({ stream: JSON.parse(json) }, false);
    showTabStatus(docId, pane);
};

// Native: the files sent in the log of a document changed (backend.attachments):
// told while the file loads, as their packets come; its File Info page lists them
// (attachment-panel.js, docs/stories/file-transfer.md)
globalThis.onAttachmentsChanged = function (docId) {
    panes.get(docId)?.attachments.changed();
};

// Native: how far the save of a file sent in the log got: json {id, written, packets}
// The line of the save is on the page of every document: the one shown follows it, the others
// render it when shown
globalThis.onAttachmentSaveProgress = function (docId, json) {
    attachmentSaveProgress(JSON.parse(json));
    shownPane?.attachments.saveChanged();
};

// Native: the save of a file sent in the log ended: json {id, path, error, cancelled, missingBytes}. Its tab
// may be closed already: the line of the tab shown tells it; with no tab, only the log does
globalThis.onAttachmentSaved = function (docId, json) {
    const status = attachmentSaveEnded(JSON.parse(json));
    if (shownPane) shownPane.attachments.saveChanged();
    else if (status) console.log(`The save ended with no tab open: ${status.text}`);
};

// Native: the text of a file sent in the log of a document was read in the background
// (backend.startAttachmentText): json {read} and its text apart (a string as big as the file: never in the
// JSON, which would be parsed whole), or {read, error} and no text. Its File Info page takes it if it still
// waits for that read
globalThis.onAttachmentText = function (docId, json, text) {
    const told = JSON.parse(json);
    if (text !== undefined) told.text = text;
    panes.get(docId)?.attachments.textRead(told);
};

// Native: what the File Info page shows of a document changed: its FIBEX is read,
// failed, taken or dropped, or the ring let the head of a stream go. A hidden page is
// filled when shown. The counts in the table headers follow: a head may go with no new
// records (once an agent lets go of it), and nothing else would tell them
globalThis.onFileInfoChanged = function (docId) {
    const pane = panes.get(docId);
    pane?.updateFileInfo();
    pane?.updateCounts();
};

// Native: the filters of a document changed, whichever place asked it (AppSession.filterCommand)
globalThis.onFiltersChanged = function (docId) {
    panes.get(docId)?.filtersChanged();
};

// Native: a row came into a view or left it, as an anchor was set or cleared (at once or, set while a load, a filter or a
// search ran, now) or as the text of the last message grew (the tables were told by D). An anchored message is listed in the search results
globalThis.onRowMoved = function (docId) {
    panes.get(docId)?.updateCounts();
};

// Native: a document was opened anew in its tab, from its start: its file was truncated (a
// rotation by copying it and emptying it) or written anew in place, or its first bytes, or the lines that came since, told
// another format (json "true": the same log read another way)
globalThis.onDocumentReopened = function (docId, json) {
    panes.get(docId)?.reopened(json === "true");
};

// Native: the MCP server, its investigations or its journal changed: the page asks again, the
// tabs of the page say whether it runs
globalThis.onMcpChanged = function () {
    mcpPage.update();
    markMcp();
};

// Native: a file was opened, in a new document or in the one that had it open
// already (then that one is the current document again)
globalThis.onDocumentOpened = function (docId) {
    win = documentOpened(win); // opened from the New Tab: takes its place
    refreshTabs(); // the table reloads when the file is loaded
    tabStrip.bringActiveIn(); // its tab may be the active one already, scrolled out of view
};

globalThis.getAppState = function () {
    // Left out (the saved one kept) while the window isn't shown normally
    const windowRect = platform.windowFrame() ?? undefined;
    // Of the panel shown, or as the last one shown left them: written with the
    // rest, not on each move of a splitter. Not measured on a minimized window:
    // its panels have no size then (a collapsed one needs no measure)
    const measured = shownPane && !shownPane.collapsed && !platform.windowMinimized() ? shownPane.measuredHeight() : null;
    const sizes = savedSizesOf(splitters, shownPane, measured);
    return JSON.stringify({
        windowRect,
        theme: chosenTheme,
        tableFontSize,
        singleLineRows,
        monospacePayload,
        payloadSyntax,
        dateOrder,
        language: currentLanguage,
        attachmentListWidth: attachmentListWidth() ?? undefined, // the one saved stays while none was moved
        ...sizes
    });
}
