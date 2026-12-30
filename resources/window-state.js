// The state of the window: the open documents as the backend reports them
// (backend.workspaceInfo), the New Tab (new-tab.js), the file that failed to
// open last, and from them what is on screen. Each event is a function that
// returns the new state; script.js renders the state. Kept free of Sciter:
// tests/js/window-state.test.mjs.
//
// State: {
//   docs - [{ id, name, path, active, mainView, searchView }] in the order of the tabs
//   newTab - { open, active }
//   failure - { path (spelled as in the recent files), name, error, kind ("system", "unrecognized",
//             "unreadable"), format (the name of the one picked, if any) } of the file that
//             failed to open last, shown in the placeholder; null if none
//   placeholderVersion - grows when what the placeholder shows changed (it is
//             rendered again then, not on every change of the documents: that
//             would rebuild the recent files under the mouse)
//   recentsRewinds - grows when the recent files are to be shown from the first
//             one again; else a rendering leaves them where they were scrolled to
//   startView - what the start screen shows: "files" (Open, the recent files) or "mcp" (the
//             MCP Server page, which is in the bottom panel of a document else)
//   mcpBehindFailure - "files" is shown only to tell of a file that failed to open over "mcp":
//             the next file opened takes the page below it all the same
//   mcpFollows - true from a file opened over the MCP Server view till its document is on screen
//             with the page in its bottom panel, expanded (script.js does it, then mcpFollowed()):
//             what is read stays on screen
// }
// "The start screen" in the names and comments is the New Tab too, unless the New Tab is named
// apart: both show the same (shown()).
import {
    noNewTab, openNewTab, activateNewTab, activateDocument, closeNewTab,
    documentOpened as newTabOnOpened, fileFailed, documentsCounted, shownDocument
} from "./new-tab.js";

export const initialWindow = Object.freeze({
    docs: [], newTab: noNewTab, failure: null, placeholderVersion: 0, recentsRewinds: 0,
    startView: "files", mcpBehindFailure: false, mcpFollows: false
});

const next = (state, changes) => Object.freeze({ ...state, ...changes });
const renderPlaceholder = state => state.placeholderVersion + 1;
// The start screen on `view`, chosen anew: nothing is left of a failure before
const startOn = view => ({ startView: view, mcpBehindFailure: false });
// What changes in `state` when a file just opened takes the place of the start screen: the MCP Server
// page, if it was there, goes on below the file
const startLeftForFile = state => state.startView === "mcp" || state.mcpBehindFailure
    ? { ...startOn("files"), mcpFollows: true } : {};

// The documents as the backend reports them now. The first ones take the place of the start
// screen here, not in documentOpened(): either may come first
export function workspaceChanged(state, docs) {
    const first = !state.docs.length && docs.length;
    return next(state, {
        docs, newTab: documentsCounted(state.newTab, docs.length), ...(first ? startLeftForFile(state) : {})
    });
}

// The files or the MCP Server page chosen on the start screen or the New Tab: `view` as startView
export function startViewChosen(state, view) {
    return next(state, startOn(view));
}

// The document shown has the MCP Server page in its bottom panel now (mcpFollows)
export function mcpFollowed(state) {
    return next(state, { mcpFollows: false });
}

// "+": the New Tab, a fresh start, on the files
export function newTabRequested(state) {
    return next(state, {
        ...startOn("files"),
        newTab: openNewTab(), failure: null, placeholderVersion: renderPlaceholder(state),
        recentsRewinds: state.recentsRewinds + 1
    });
}

// The tab of the New Tab was pressed
export function newTabPressed(state) {
    return next(state, { newTab: activateNewTab(state.newTab) });
}

export function newTabClosed(state) {
    return next(state, { newTab: closeNewTab() });
}

// The tab of a document was pressed: the New Tab stays, hidden. The document
// itself becomes active in the backend (the caller asks it if activeDocId isn't
// it), and so here with the next workspaceChanged
export function documentPressed(state) {
    return next(state, { newTab: activateDocument(state.newTab) });
}

// A file was opened, or its open tab shown: from the New Tab if it was shown, which goes, its MCP
// Server page on below the file (mcpFollows; on the start screen without documents it is
// workspaceChanged() that sees to it). A failure shown in the placeholder goes too.
export function documentOpened(state) {
    return next(state, {
        ...(state.newTab.active ? startLeftForFile(state) : {}),
        newTab: newTabOnOpened(state.newTab), failure: null,
        placeholderVersion: state.failure ? renderPlaceholder(state) : state.placeholderVersion
    });
}

// A file failed to open: its reason is shown in the placeholder (under the file in the
// recent files, or apart: unlistedFailure of new-tab.js), brought up if a document is shown.
// Other files opened with it may be on their way: the MCP Server page it failed over is
// remembered for them (mcpBehindFailure)
export function openFailed(state, failure) {
    const mcpWasThere = shown(state).docId === undefined && (state.startView === "mcp" || state.mcpBehindFailure);
    return next(state, {
        startView: "files", mcpBehindFailure: mcpWasThere, newTab: fileFailed(state.newTab, state.docs.length), failure,
        placeholderVersion: renderPlaceholder(state)
    });
}

// A document was closed (called before workspaceChanged() tells the ones left): the recent files
// show when its file was used now, not "Opened". If it was the last one and on screen, the start
// screen comes instead of it: on the MCP Server page if `mcpBelow` (the page was on screen in the
// bottom panel), else on the files. Closed under the New Tab shown, the New Tab stays as it is
export function documentClosed(state, mcpBelow = false) {
    const startComes = state.docs.length === 1 && shown(state).docId !== undefined;
    return next(state, {
        placeholderVersion: renderPlaceholder(state),
        ...(startComes ? startOn(mcpBelow ? "mcp" : "files") : {})
    });
}

// A file was removed from the recent files: they are rendered without it; a
// failure of that file goes with it
export function recentFileRemoved(state, path) {
    return next(state, {
        failure: state.failure?.path === path ? null : state.failure,
        placeholderVersion: renderPlaceholder(state)
    });
}

// The recent folders are not as rendered (one was removed, or one not found came back): they are rendered anew
export function recentFoldersChanged(state) {
    return next(state, { placeholderVersion: renderPlaceholder(state) });
}

// The active document of the backend; null if none
export function activeDocId(state) {
    return state.docs.find(doc => doc.active)?.id ?? null;
}

// What is on screen: { docId } of a document, or { placeholder: "start" |
// "newTab" } (the start screen without documents, the New Tab with them)
export function shown(state) {
    const docId = shownDocument(state.newTab, state.docs.length, activeDocId(state));
    if (docId !== null) return { docId };
    return { placeholder: state.newTab.active ? "newTab" : "start" };
}
