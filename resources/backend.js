// The calls of the backend: one function per xcall of MainWindow.handleEvent
// (source/ui/main_window.d), each done by AppSession (source/ui/app_session.d), but those of the
// log tables, which MainWindow does itself for now (.ai/knowledge/architecture.md, Script ↔ Backend).
// The id of the document comes first in the calls of a document. JSON results
// come parsed, with the value of "nothing" when the backend gives none; the
// functions named ...Json give the text as it is. Messages for the user are ""
// when there is none. The backend tells the script
// what changed by calling the global functions of script.js (onDocumentOpened,
// onMainViewChanged, onSearchViewChanged, onRowMoved, onAttachmentsChanged,
// onAttachmentSaveProgress, onAttachmentSaved, onAttachmentText, onArchiveListed,
// onFileInfoChanged, onFiltersChanged, onStreamStatusChanged, onDocumentReopened, onOrderChangeEnded, getAppState),
// never from inside one of these calls. Kept free of Sciter but for Window:
// tests/js.

const xcall = (name, ...args) => Window.this.xcall(name, ...args);
const parsed = (text, nothing) => text ? JSON.parse(text) : nothing;
const message = text => text || "";

// ── Settings and the window ──────────────────────────────────────────────────

// The settings as saved: { theme, tableFontSize, recentFiles, ... }, null if none
export const settings = () => parsed(xcall("getSettings"), null);
// The window closes: the settings are written with the state of the script,
// the text getAppState() gives (the backend asks for the same text itself)
export const saveAppState = appStateJson => xcall("saveAppState", appStateJson);
// What the script keeps of the settings changed (the window moved or resized, the size of the text zoomed): they are
// written from the next idle round, with the state of the script
export const settingsChanged = () => xcall("settingsChanged");
// The menu of the window: { drawn: whether the script draws it (Windows, Linux;
// macOS: the native menu), platform: "mac" | "windows" | "linux", the interface
// of which platform, menus: [item] }. An item { command, label, shortcut? },
// { separator: true } or { label, items } (a submenu: macOS only, the list of
// Windows and Linux is flat); a shortcut { text, code
// (KeyboardEvent.code), ctrl, shift, alt, bySystem (the OS handles it) }
export const menu = () => parsed(xcall("getMenu"), { drawn: false, platform: "mac", menus: [] });
// The bottom panel of the documents is shown (true) or collapsed: the menu
// labels its command by it (the native menu of macOS is retitled; menu() gives
// the new labels)
export const setBottomPanelShown = shown => xcall("setBottomPanelShown", shown);
// A document is on the screen (true), or the start screen or the New Tab (false, as at the start). The commands of a
// document in the menu can be chosen only with one: menu() gives them disabled otherwise
export const setDocumentShown = shown => xcall("setDocumentShown", shown);
// The languages there are translations to: [{ locale, name }] (english, the
// source, is none of them)
export const languages = () => parsed(xcall("getLanguages"), []);
// The paths of the files to open at start (OPEN_AT_START, for a look at the app
// with a log): [path]
export const startFiles = () => parsed(xcall("getStartFiles"), []);
// The texts of the backend (the menu) are in the language `locale` (BCP 47 tag:
// "ru-KZ", the pseudo locale) from now on. Gives the catalog of translations
// it takes for the script: { locale, name, messages }, see i18n/i18n.js; null:
// none, the english source (or the pseudo locale: the script makes it itself)
export const useLanguage = locale => parsed(xcall("useLanguage", locale), null);
// The Columns section of Settings: { current, formats: [...] }, null if none
export const columnSettings = () => parsed(xcall("getColumnSettings"), null);
// The layouts the Settings dialog closed with: layoutsOf of column-settings.js
export const setColumnLayouts = layouts => xcall("setColumnLayouts", JSON.stringify(layouts));

// ── The MCP server ───────────────────────────────────────────────────────────

// The shapes of these answers are written by source/ui/mcp_json.d; times in ms since 1970, durations in ms.
// The MCP section of Settings: { enabled, port, token, agentThreads ("half", "max" or a number), agentPriority ("low",
// "normal"), agentFullSpeed, cores, state: { enabled (as applied to the server last), running, port, sessions (open
// now), error, sharing } } (settingsJson). Before the window has its server: state.enabled false
export const mcpSettings = () => parsed(xcall("getMcpSettings"), null);
// The commands that connect an AI client with `port` and `token` (saved or not): { stdio (Claude Code), codex, gemini,
// vscode, opencode, json, http }, {} if there is no server or no such port; Settings doesn't show http for now
// (connectJson)
export const mcpConnect = (port, token) => parsed(xcall("getMcpConnect", port, token), {});
// Why the server can't listen on `port`, "" if it can. Unused for now: Settings
// shows no port
export const checkMcpPort = port => message(xcall("checkMcpPort", port));
// A new token, kept only once the settings are saved. Unused for now: Settings shows no
// token (HTTP clients aren't offered)
export const newMcpToken = () => message(xcall("newMcpToken"));
// The MCP section the Settings dialog closed with, as mcpSettings() gives it
// (without state): the server restarts only if needed
export const setMcpSettings = settings => xcall("setMcpSettings", JSON.stringify(settings));
// The MCP Server page: { state (as in mcpSettings()), settings (as mcpSettings(), without the token and state), logs:
// [{ id, path, name (as its tab's), investigations (the names of those that hold it) }], investigations: {
// investigations: [{ name, goal, created, lastCallBy, lastCallAt, running, closing, totals }], closed: [{ name, goal, by
// ("model", "idle", "sessionEnded", "user"), when, lastCallBy, lastCallAt, totals }], clients: [{ client, lastCall }] }
// (totals, once a call of it ended: { spent, busy, characters }), journal, results (the revisions of mcpJournal() and
// mcpResults(): another once they changed) } (pageJson). Before the window has its server: state.enabled false,
// the lists empty, the revisions 0. onMcpChanged() tells when it changed
export const mcpState = () => parsed(xcall("getMcpState"), null);
// The findings of the MCP server, of every session: [{ id, path, name (as its tab's), records: [[first, last]], count,
// comment, jump ("tab", "open", "formatDiffers", "fileChanged", "fileMissing", "streamClosed", "trimmed": where it leads
// now), firstRecord (the first left of the stream it leads to, else 0), investigation ("" if none given), addedBy ("" if
// unnamed), added }] (findingsJson). The file of each is looked at: asked while the page is shown only
export const mcpFindings = () => parsed(xcall("getMcpFindings"), []);
// The results of the investigations of the MCP server, also of those it knows no more, the one set the longest ago
// first: [{ investigation, goal, question, outcome ("found", "suspected", "nothing_found", "not_enough_data"), answer,
// conclusions: [{ statement, confidence ("proven", "likely", "guess"), findings, against (ids of mcpFindings, or of
// ones removed), doubts }], hypotheses: [{ statement, status ("rejected", "undecided"), why }], checked, unchecked
// (texts), client (that set it; "" if unnamed), when, wentOn (it may be of the past) }] (resultsJson). Asked while the page
// is shown only, once their revision (mcpState "results") changed
export const mcpResults = () => parsed(xcall("getMcpResults"), []);
// The journal of the calls of the MCP server, of every client, the oldest first: [{ id, tool, client, investigation,
// investigationStep ("none", "opens", "closes", "concludes"), arguments, code, started, took, state ("running", "done",
// "failed", "cancelled"), error, errorLine, errorColumn (where its script failed, 0: not told), task ("none", "running",
// "waiting", "fetched", "dropped"), keptUntil (of "waiting" only) }] (journalJson). Up to megabytes: asked while the page
// is shown only, once its revision (mcpState "journal") changed
export const mcpJournal = () => parsed(xcall("getMcpJournal"), []);
// Closes the MCP investigation `name` as the user asks: its programs stop;
// onMcpChanged() tells once it is closed. false while no server runs
export const closeMcpInvestigation = name => !!xcall("closeMcpInvestigation", name);
// The state of the app (the tabs, their filters, search and rows selected) is
// shared with the AI clients while `on`: on from the start, never saved, no
// switch on the page (docs/backlog.md); onMcpChanged() tells the state
// ("sharing") once changed
export const setMcpSharing = on => xcall("setMcpSharing", !!on);
// Goes to the finding `id` of the MCP server: { docId }:
// the document whose tab now shows its log (opened in the finding's format if no
// tab had it), { refused } (a jump of mcpFindings, or "gone") or { failure:
// { path, error } } as openFile()
export const goToMcpFinding = id => parsed(xcall("goToMcpFinding", id), { refused: "gone" });

// ── Files and tabs ───────────────────────────────────────────────────────────

// The recent files, the newest first: [{ path, name, dir, stream, fields (of a stream), exists,
// opened, format (the one remembered), lastUsed, detected, unfit }]
export const recentFiles = () => parsed(xcall("getRecentFiles"), []);
// The paths of the serial ports of the machine now
export const serialPorts = () => parsed(xcall("getSerialPorts"), []);
// The version of the application ("1.2.3"), for the About window
export const appVersion = () => message(xcall("getAppVersion"));
// Removes a file from the recent files, with its saved filters and searches:
// whether it was removed (an open file isn't)
export const removeRecentFile = path => xcall("removeRecentFile", path) === true;
// The recent folders (those files were opened from, a list apart from the files), the latest first:
// [{ path, name, dir (the folder it is in, "" of a root), exists (as this was asked) }]
export const recentFolders = () => parsed(xcall("getRecentFolders"), []);
// Removes a folder from the recent folders; the recent files of it stay
export const removeRecentFolder = path => { xcall("removeRecentFolder", path); };
// Whether `path` is a folder on the disk now. A network share that doesn't answer holds the window meanwhile
export const isFolder = path => xcall("isFolder", path) === true;
// Shows the file (or folder) in the file manager of the system: why it can't, "" if shown
export const showInFolder = path => message(xcall("showInFolder", path));
// Whether `path` (a file URL too) is a file on the disk now, not a folder; false too if the disk can't tell
export const isFile = path => xcall("isFile", path) === true;
// Opens a file in a new tab, as it was last time or detected: { docId } of its document, or
// { failure: { path (spelled as in the recent files; a copy of a file sent in a log isn't among
// them), name (as they name it), error, kind ("system", "unrecognized", "unreadable"), format (the name of the one picked, when there was one) } } if it can't be opened,
// or { listing: true, archive } for an archive: listed in the background by the path `archive` (a
// file URL given: its path), archiveListing tells how far, onArchiveListed(0, { archive, and files:
// the paths of its logs to open, or cancelled: true, or failure: as above }) its end
export const openFile = path => opened(path, xcall("openFile", path));
// The same in the format `formatId` the user picked (formats()), detected again if "" (not as it
// was last time)
export const openFileAs = (path, formatId) => opened(path, xcall("openFileAs", path, formatId));
function opened(path, result) {
    if (typeof result !== "string") return { docId: result };
    try {
        const told = JSON.parse(result);
        return told.listing ? { listing: true, archive: told.archive ?? path } : { failure: told };
    } catch (e) {
        return { failure: { path, error: result } };
    }
}
// How far the listing of the archive at `path` has got: { done: 0..1 }, or { ended: true } once it
// ended (onArchiveListed tells how, after a modal dialog that holds the loop of the window)
export const archiveListing = path => parsed(xcall("archiveListing", path), { ended: true });
// Stops listing the archive at `path` (openFile told listing): onArchiveListed tells it cancelled
export const cancelArchive = path => { xcall("cancelArchive", path); };
// Reopens a lost file in the same tab: why it can't be, "" if it was reopened
export const retryDocument = docId => message(xcall("retryDocument", docId));
// Opens the file of a document anew in its tab in the format `formatId` (formats()), detected
// again if "": { docId } the tab shows then (another one if the records are others: the panel moves
// to it, DocumentPane.retarget; the tab is reset either way: DocumentPane.reopened), or { error }:
// why it can't be
export const reopenAs = (docId, formatId) => {
    const result = xcall("reopenAs", docId, formatId);
    return typeof result === "number" ? { docId: result } : { error: message(result) };
};
// The formats a log can be opened as by hand: [{ id, name, shortName }]
export const formats = () => parsed(xcall("getFormats"), []);
// Takes the documents on while a modal dialog holds the loop of the window (modal-processing.js):
// their sources polled, their events delivered; what the script is told goes after the dialog
export const processDocuments = () => xcall("processDocuments");
// The open documents in the order of the tabs: [{ id, name, path, active,
// mainView, searchView }], null if the backend gives none
export const workspaceInfo = () => parsed(xcall("getWorkspaceInfo"), null);
export const switchTab = docId => xcall("switchTab", docId);
export const closeTab = docId => xcall("closeTab", docId);
export const reorderTab = (docId, index) => xcall("reorderTab", docId, index);

// The log table, drawn by D (log-table-view.js, ui/log_table_behavior.d): a call to the table of the number its element carries
// (the attribute `table`), null if there is none (not attached yet, or no more)
export const logTableCall = (tableId, method, ...args) => Window.this.xcall("logTableCall", tableId, method, ...args);
// What is the application's, not a table's: the look of every table, and whether the rows of all of them are one line high
export const logTableSetLook = json => Window.this.xcall("logTableSetLook", json);
export const logTableMinWidthNames = () => parsed(Window.this.xcall("logTableMinWidthNames"), []);
export const logTableSingleLine = on => Window.this.xcall("logTableSingleLine", on);
// Whether the numbers, strings, keys... of the payload of the log tables are told apart by color
export const logTablePayloadSyntax = on => Window.this.xcall("logTablePayloadSyntax", on);
// The order of the dates of the log tables, as the setting names it ("system", "ymd", "dmy", "mdy")
export const logTableDateOrder = setting => Window.this.xcall("logTableDateOrder", setting);
// The order the system writes dates in: "ymd", "dmy" or "mdy"
export const systemDateOrder = () => parsed(xcall("systemDateOrder"), "ymd");

// ── The views ────────────────────────────────────────────────────────────────

// All the columns of the document (the rules may test any of them)
export const columns = docId => parsed(xcall("getColumns", docId), []);
// Sets or clears the anchor of a message: { refused, stream, max, full, pending },
// refused: "limit" | "unavailable" | "gone" (nothing changed then), null if done; max: the
// anchor limit; full: no room for another anchor (the text: anchorRefusalText in
// pane-commands.js); pending: taken while a pass runs, the views
// list it later. The tables are told by D; onRowMoved comes whenever a row came or went, now or later
export const setAnchor = (docId, messageIndex, value) =>
    parsed(xcall("setAnchor", docId, messageIndex, value), { refused: null, stream: false, max: 0, full: false, pending: false });
export const cancelMainView = docId => xcall("cancelMainView", docId);
// Cancel of the search view. A search that waited for the sort dropped: the chips of the search kept, whose results
// the view shows, each with its color ([] for none), for the bar to take back; null if nothing was dropped
// (source/ui/app_session.d cancelSearchView)
export const cancelSearchView = docId => {
    const kept = xcall("cancelSearchView", docId);
    return kept ? JSON.parse(kept) : null;
};

// ── Search ───────────────────────────────────────────────────────────────────

// Searches the chips [{ text, kind, matchCase, color, withPrevious }]; none clear the search.
// withPrevious (only when true): the chip is joined with the one before it (AND).
// Returns: the error, "" if the search started
export const startChipSearch = (docId, chips) => message(xcall("startChipSearch", docId, JSON.stringify(chips)));
// The queries to search by again, {pinned, searched: [[chips]], canPin, pinnedMax}: those pinned for the logs of the kind of the
// document, and the others searched in the file, the latest first; canPin: a query can be pinned or
// unpinned (its format and columns are told for good); pinnedMax: with so many pinned no other one can be
export const searchHistory = docId => parsed(xcall("getSearchHistory", docId), { pinned: [], searched: [], canPin: false, pinnedMax: 0 });
// Pins a query [chips] for the logs of the kind, or unpins it (it is in the history then): whether it is so now (not if
// it can't be: canPin, pinnedMax)
export const setSearchPinned = (docId, chips, pinned) => xcall("setSearchPinned", docId, JSON.stringify(chips), pinned) === true;
// Removes a query [chips] from the history of the file: whether it is not there now
export const removeSearch = (docId, chips) => xcall("removeSearch", docId, JSON.stringify(chips)) === true;
// {name, path, stream, format, formatId, detectedId, unfit, bytes, records, firstRecord, openedTrimmed, damaged, descriptions} of the document for
// its File Info page (bytes and records of the live part, firstRecord the index of the first message left,
// openedTrimmed: opened anew over a capture whose head had gone, its records counting from 0),
// null if it isn't open. stream: an address, not a file. unfit: the ids of the formats that can't open the log. descriptions: null for a log that takes none (no FIBEX row), else
// {taken, folder, leftOut, choice, read, reading, problem} (source/ui/app_session.d, documentInfoJson)
export const documentInfo = docId => parsed(xcall("getDocumentInfo", docId), null);
// The views of the document show its records by time, once sorted; the end comes as onOrderChangeEnded(docId, end),
// end "shown" | "cancelled" | "noTimes" | "inOrder" (source/ui/order_json.d). A log that can't be sorted
// (orderState.unavailable) ends at once "inOrder" (alreadyByTime) or "noTimes" (noTimeRead), else nothing comes;
// nothing comes either if the change is dropped while it waits (cancelOrderChange)
export const startTimeSort = docId => xcall("startTimeSort", docId);
// The views of the document show its records in the order of the file again, as startTimeSort
export const showFileOrder = docId => xcall("showFileOrder", docId);
// The change of the order under way is given up: a sort, and the way back to the order of the file too. One that
// waits is dropped and nothing is told; one that runs ends as onOrderChangeEnded(docId, "cancelled"), or "shown"
// if it was about to be shown (its views built already)
export const cancelOrderChange = docId => xcall("cancelOrderChange", docId);
// The order of the document's views and the change of it under way: { shown, asked ("file" | "byTime"), phase
// ("none" | "waitsForPass" | "runs"), waitsFor ("filter" | "search" | "otherPass", while it waits), done (0..1, while
// a sort runs), unavailable ("none" | "loading" | "stream" | "noTimeColumn" | "noTimeRead" | "alreadyByTime" |
// "lost") }; null if it isn't open (source/ui/order_json.d)
export const orderState = docId => parsed(xcall("getOrderState", docId), null);
// The time range of the log of the document for its File Info page: {from, to, ms, inOrder?}, from and to the
// earliest and the latest time to the second as its tables write them, ms the milliseconds between
// them, and `inOrder` while the time summary tells whether the times of the log never go back (absent while it
// doesn't); null if it isn't known or the document isn't open. Asks for nothing: the passes of a file build its
// time summary as they load it, and onFileInfoChanged tells when it grew (source/ui/app_session.d, timeRangeJson)
export const timeRange = docId => parsed(xcall("getTimeRange", docId), null);
// The records of the document summed up, by level and by the values of some columns, for its File Info page (source/ui/log_statistics_json.d):
// {state: "counting" (never all of them yet) | "catchingUp" (they were, more came since) | "complete" | "stopped" (no more will be
// counted),
// counts: {a level by its name, "none" for no level: its records},
// columns: the same records by the values of each column summed up, [{id, title, values: [{value, count}] the few most frequent
// first, then those of its filter however rare (count null: not known), noValue: the records with no value,
// others: those of the values not in `values`, and of those in it whose count is null}],
// quick: the quick filters asked last, as in `filters`; the view may still be filtering by them,
// loadProgress: the share loaded, 0..1, while the log is loaded for the first time, else null};
// null for a log with no level and while they aren't wanted (wantStatistics). onFileInfoChanged tells when more are counted and as the
// load goes on and ends; onFiltersChanged, when the quick filters change
export const statistics = docId => parsed(xcall("getStatistics", docId), null);
// The records of the document are to be counted for `statistics` (it costs a read of the log: only while they are shown), or no more
export const wantStatistics = (docId, wanted) => { xcall("wantStatistics", docId, wanted); };

// The numbers the tables say in their headers: {total, filtered, shown, searched, found}, null if the document isn't open
export const viewCounts = docId => parsed(xcall("getViewCounts", docId), null);
// Reads the FIBEX file or folder at `path` for the document in the background; how the read
// goes is told by onFileInfoChanged. Returns: why it can't be, "" if it was asked
export const loadDescriptions = (docId, path) => message(xcall("loadDescriptions", docId, path));
// Drops the FIBEX of the document. Returns: why it can't be, "" if it was dropped
export const unloadDescriptions = docId => message(xcall("unloadDescriptions", docId));
// What is wrong with a regular expression, "" if nothing
export const checkRegex = (pattern, matchCase) => message(xcall("checkRegex", pattern, matchCase));
// The places [{ from, to }] in the text of a like chip of its values (numbers, hex), which may be others in a message like it
export const likeValues = text => parsed(xcall("getLikeValues", text), []);
// The text of the message `index` for a like chip that finds the ones like it, "" for one of no text or one that is gone
export const likeText = (docId, index) => message(xcall("getLikeText", docId, index));

// ── Files sent in the log ────────────────────────────────────────────────────

// The files sent in the log of the document so far (onAttachmentsChanged tells a
// change): [{ id, name, date, size, packets, received, inTurn, state ("sending",
// "complete", "incomplete", "failed"), record (the message that opened it),
// lastRecord (the last message it took), serial (null if unknown), error, osError, type (its id:
// "png", "tar.lz4", "text", "binary"...), kind ("image", "text", "audio", "video", "archive",
// "document", "binary"), ext (of its name, a compound one whole), preview (the address of its
// picture, "" for none) }]
export const attachments = docId => parsed(xcall("getAttachments", docId), []);
// Starts reading the text of the file `id` in the background, as the File Info page shows it and as it is
// copied: onAttachmentText(docId, {read}, text) tells it (the whole file, safe for the DOM), or
// onAttachmentText(docId, {read, error}) for the user. One read a document: this one gives the one before
// up, which is never told; so do the tab closing and the log opened anew.
// Returns: { read }, the number its end carries, or { error }: why it can't start
export const startAttachmentText = (docId, id) => parsed(xcall("startAttachmentText", docId, id), { error: "" });
// Starts saving the file `id` to `path` in the background: its bytes from its first packet in
// turn. onAttachmentSaveProgress(docId, {id, written, packets}) tells how far it got,
// onAttachmentSaved(docId, {id, path, error, cancelled, missingBytes}) its end; missingBytes: how much
// shorter the file written is than its size in the log, though all its packets came; else 0 (also of a file with packets
// missing or to come, failed, cancelled). One save at a time.
// Returns: why it can't start, "" if it did
export const startSaveAttachment = (docId, id, path) => message(xcall("startSaveAttachment", docId, id, path));
// Stops the save running: onAttachmentSaved tells it was cancelled
export const cancelAttachmentSave = () => { xcall("cancelAttachmentSave"); };

// ── Filters ──────────────────────────────────────────────────────────────────
// The commands return a message for the user (an error, what was lost), "" if none; onFiltersChanged tells of any change

// The filters of the document: { canFilter, canDlf, active, quick: as setQuickFilters takes them,
// quickColumns: {the id of each column in them: its title}, sets: [...] }, null if none
export const filters = docId => parsed(xcall("getFilters", docId), null);
// The fields of a rule of a set (rule -1: a new one), null if there is no such rule
export const filterRule = (docId, set, rule) => parsed(xcall("getFilterRule", docId, set, rule), null);
// What is wrong with a rule being edited: { error, conditions: [...] } as JSON
// text, parsed by the window of the rule editor
export const checkFilterRuleJson = (docId, rule) => xcall("checkFilterRule", docId, JSON.stringify(rule));
// The filters of the File Info page in place of those of now, next to the sets (`quick` of filters): {hiddenLevels: [names, "none" for
// no level], values: {a column by its id: {hidden: [values]} or {only: [values]}, "" for no value}}. What is left out hides nothing, nor
// does a column with {}
export const setQuickFilters = (docId, quick) => message(xcall("setQuickFilters", docId, JSON.stringify(quick)));
export const loadFilterFile = (docId, path) => message(xcall("loadFilterFile", docId, path));
export const newFilterSet = docId => message(xcall("newFilterSet", docId));
export const exportFilterSet = (docId, set, path) => message(xcall("exportFilterSet", docId, set, path));
export const removeFilterSet = (docId, set) => message(xcall("removeFilterSet", docId, set));
export const enableFilterSet = (docId, set, enabled) => message(xcall("enableFilterSet", docId, set, enabled));
export const renameFilterSet = (docId, set, name) => message(xcall("renameFilterSet", docId, set, name));
export const addFilterRule = (docId, set, rule) => message(xcall("addFilterRule", docId, set, JSON.stringify(rule)));
export const updateFilterRule = (docId, set, index, rule) =>
    message(xcall("updateFilterRule", docId, set, index, JSON.stringify(rule)));
export const enableFilterRule = (docId, set, index, enabled) =>
    message(xcall("enableFilterRule", docId, set, index, enabled));
export const removeFilterRule = (docId, set, index) => message(xcall("removeFilterRule", docId, set, index));
