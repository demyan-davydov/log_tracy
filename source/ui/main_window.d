//! The main window: the bridge between the script (xcall and the global
//! functions it calls back) and the AppSession, the values of Sciter converted
//! here. The log tables draw themselves (ui/log_table).
module ui.main_window;

import utils.date_order : dateOrderOf, systemDateOrder;
import sciter.event_handler : SciterEventHandler;
import sciter.window;
import sciter.value;
import sciter.types : HELEMENT, RECT, SCITER_CREATE_WINDOW_FLAGS, SCITER_RT_OPTIONS, SCRIPTING_METHOD_PARAMS;

import domain.document_id : DocumentId;
import ui.app_menu : MenuItem, MenuPlatform;
import ui.main_menu_loader : refreshAppMenu;
import ui.row_cells : tableZone;
import utils.file_url : pathOfFileUrl;
import utils.tr_text : TrText;
import ui.app_resources : appResourceOfUrl, appResourceUrl, builtInCatalogs;
import ui.attachment_url : attachmentUrlScheme;
import ui.app_session : AppSession;
import ui.app_settings : toJSON;
import ui.filter_commands : DocumentFilters;
import ui.quick_filters : quickFiltersOf;
import ui.log_table.log_tables : LogTables, TableAttributes, hearsOf, tableAttributesOf;
import sciter.element : attributeOf;
import ui.log_table.log_table : TableSource;
import ui.script_queue : ScriptQueue;
import ui.log_table_behavior : LogTableBehavior, logTableBehavior, runScript, TableHooks;
import ui.table_script : TableControl;
import ui.columns_json : columnsJson;

import std.algorithm : startsWith;
import std.array : empty;
import std.conv : to;
import std.stdio : writeln;
import std.string : fromStringz;
import std.utf : toUTF8, toUTF16;

/// How many times one idle round tells the script what was queued, the script's answers queuing more
private enum maxScriptRounds = 4;

/// The window: the bridge between the script and the session. A call of the
/// script (xcall) is read from its Sciter values, done by the AppSession and
/// answered; what the script is to be told, by the session or by a log table,
/// goes from onIdle(), never from inside a call (see AppSession, ui/script_queue).
class MainWindow : SciterWindow
{
    private AppSession _session;
    private LogTables _tables; // the log tables: what the script asks of them is done there, the window converts the values
    private ScriptQueue _tableCalls; // what the tables tell the script, sent by onIdle()

    /// The files of the interface are built in (`this://app/...`), for the dialogs too; the pictures
    /// sent in a log (`this://attachment/...`) are the session's to read
    override protected immutable(ubyte)[] onLoadData(string uri)
    {
        if (uri.startsWith(attachmentUrlScheme))
            return _session.attachmentBytesOfUrl(uri);
        auto data = appResourceOfUrl(uri);
        if (data is null && uri.startsWith(appResourceUrl))
            writeln("No file of the interface is built in at ", uri);
        return data;
    }

    // The native behaviors of CSS `behavior: ...`: the log table (ui/log_table_behavior)
    override protected SciterEventHandler createBehavior(string name, HELEMENT he)
    {
        if (name != logTableBehavior)
            return null;
        // the element says what it shows: the script wrote it on it (resources/log-table-view.js)
        TableAttributes shown;
        if (!tableAttributesOf(attributeOf(he, "doc"), attributeOf(he, "search"), attributeOf(he, "table"), shown))
        {
            writeln("A log table without its document, view or number: not drawn");
            return null;
        }
        const id = shown.id;
        const hears = hearsOf(attributeOf(he, "hears"));
        auto source = TableSource(_session, _session.findDocument(shown.doc), shown.search, _tables.hostOf(shown.doc), _tables.settings);
        return new LogTableBehavior(source, _tables.look,
            TableHooks(id, (TableControl control) { _tables.attached(id, control, hears, shown.doc); }, &_tables.detached, &_tableCalls.put,
            () { _tables.chosen(id); }));
    }

    /// The menu of the window on `platform`, in the language of the interface
    MenuItem[] menuBar(MenuPlatform platform)
    {
        return _session.menuBar(platform);
    }

    /// @param session - the application behind the window, made by main()
    /// @param sciterDebugMode - the debug mode of Sciter, for its inspector (SCITER_DEBUG_MODE):
    ///   Ctrl+Shift+I connects the window to inspector.app of the SDK, started first,
    ///   Ctrl+Shift+click shows the element clicked
    this(AppSession session, bool sciterDebugMode = false)
    {
        _session = session;
        _tableCalls = new ScriptQueue;
        _tables = new LogTables;
        _session.subscribeDocumentClosed((DocumentId docId) { _tables.documentClosed(cast(int) docId.toInt()); });
        _session.useTranslations(builtInCatalogs());
        _session.setRowsSelected(&_tables.pickedIn);

        enum uint creationFlags =
            SCITER_CREATE_WINDOW_FLAGS.SW_MAIN
            | SCITER_CREATE_WINDOW_FLAGS.SW_TITLEBAR
            | SCITER_CREATE_WINDOW_FLAGS.SW_RESIZEABLE
            | SCITER_CREATE_WINDOW_FLAGS.SW_CONTROLS;

        // Only until the document loads: Sciter sizes the window by the markup of main.htm
        // (window-width, window-height), the script moves it to the saved frame
        // (restoreWindowFrame), in the pixels it saves it in
        RECT frame = RECT(100, 100, 1100, 900);

        super(creationFlags, frame);

        // Disable extended touchpad support on Mac to prevent gesture-related crashes
        setOption(SCITER_RT_OPTIONS.SCITER_EXTENDED_TOUCHPAD_SUPPORT, 0);

        if (sciterDebugMode)
        {
            import std.stdio : writeln;

            const on = setOption(SCITER_RT_OPTIONS.SCITER_SET_DEBUG_MODE, 1);
            writeln(on ? "Sciter debug mode on: Ctrl+Shift+I connects to the inspector"
                : "Can't turn the debug mode of Sciter on");
        }
    }

    override void handleAttached(HELEMENT he)
    {
        writeln("handleAttached");
    }

    override void handleDetached(HELEMENT he)
    {
        // NOTE: do NOT call scripts here. BEHAVIOR_DETACH arrives while Sciter is
        // tearing the view down (view::stop -> detach_all_behaviors); a SciterCall
        // at this point touches already-detached handlers and crashes.
        // Settings are saved from JS on "closerequest" via xcall("saveAppState").
        writeln("handleDetached");
    }

    override bool handleEvent(HELEMENT he, SCRIPTING_METHOD_PARAMS* params)
    {
        const(char)[] method = fromStringz(params.name);
        auto resultView = SciterValueView(&params.result);

        // The parameter `index` of the call as a T: `defaultValue` if there
        // is no such parameter or it isn't a T
        T param(T)(int index, T defaultValue = T.init)
        {
            static if (is(T == string))
                const(wchar)[] result = defaultValue.toUTF16();
            else
                T result = defaultValue;
            if (index < params.argc)
            {
                SciterValueConstView valueView = SciterValueConstView(&params.argv[index]);
                valueView.tryGet(result);
            }
            static if (is(T == string))
                return result.toUTF8().idup;
            else
                return result;
        }
        // The document a call is about: its id is the first parameter of every
        // call of a document (the views, filters and search of a tab); an id
        // of no open document gives the null document, with no rows
        auto docParam = () => _session.findDocument(param!int(0));
        void answer(string text)
        {
            resultView = text.toUTF16();
        }

        switch (method)
        {
        // ── Settings and the window ─────────────────────────────────────────
        case "getSettings":
            answer(toJSON(_session.settings).toString());
            return true;
        case "saveAppState":
            // saveAppState(appStateJson): the window closes
            _session.saveOnClose(param!string(0));
            return true;
        case "settingsChanged":
            // settingsChanged(): what the script keeps of the settings changed (the window moved, a size zoomed)
            _session.settingsChanged();
            return true;
        case "getMenu":
            answer(_session.menuJson());
            return true;
        case "setBottomPanelShown":
            // setBottomPanelShown(shown): the bottom panel of the documents is shown or
            // collapsed; the native menu retitles its item (the script redraws its menu)
            _session.setBottomPanelShown(param!bool(0));
            refreshAppMenu(this);
            return true;
        case "setDocumentShown":
            // setDocumentShown(shown): a document is on the screen; the commands of a document
            // are enabled by it (the script redraws its menu)
            _session.setDocumentShown(param!bool(0));
            refreshAppMenu(this);
            return true;
        case "getLanguages":
            answer(_session.languagesJson());
            return true;
        case "getStartFiles":
            answer(_session.startFilesJson());
            return true;
        case "useLanguage":
            // useLanguage(locale): the texts of the backend in that language from now on (the
            // native menu retitled); answers the catalog it takes, null: none
            if (const text = _session.useLanguage(param!string(0)))
                answer(text);
            refreshAppMenu(this);
            return true;
        case "getColumnSettings":
            answer(_session.columnSettingsJson());
            return true;
        case "setColumnLayouts":
            _session.setColumnLayouts(param!string(0));
            return true;

        // ── The MCP server (the MCP section of Settings) ─────────────────────
        case "getMcpSettings":
            answer(_session.mcpSettingsJson());
            return true;
        case "getMcpConnect":
            // getMcpConnect(port, token) -> the commands by client (ui/mcp_json connectJson)
            answer(_session.mcpConnectJson(param!int(0), param!string(1)));
            return true;
        case "checkMcpPort":
            // checkMcpPort(port) -> why the server can't listen on it, "" if it can
            answer(_session.checkMcpPort(param!int(0)));
            return true;
        case "newMcpToken":
            answer(_session.newMcpToken());
            return true;
        case "setMcpSettings":
            _session.setMcpSettings(param!string(0));
            return true;
        case "getMcpState":
            answer(_session.mcpStateJson());
            return true;
        case "setMcpSharing":
            _session.setMcpSharing(param!bool(0));
            return true;
        case "getMcpFindings":
            answer(_session.mcpFindingsJson());
            return true;
        case "getMcpResults":
            answer(_session.mcpResultsJson());
            return true;
        case "getMcpJournal":
            answer(_session.mcpJournalJson());
            return true;
        case "closeMcpInvestigation":
            resultView = _session.closeMcpInvestigation(param!string(0));
            return true;
        case "goToMcpFinding":
            answer(_session.goToMcpFinding(param!int(0)));
            return true;

        // ── Files and tabs ──────────────────────────────────────────────────
        case "getRecentFiles":
            answer(_session.recentFilesJson());
            return true;
        case "getSerialPorts":
            answer(_session.serialPortsJson());
            return true;
        case "getAppVersion":
            answer(AppSession.appVersion);
            return true;
        case "removeRecentFile":
            // removeRecentFile(path) -> whether it was removed (not an open file)
            resultView = _session.removeRecentFile(param!string(0));
            return true;
        case "getRecentFolders":
            answer(_session.recentFoldersJson());
            return true;
        case "isFolder":
            // isFolder(path) -> whether it is a folder on the disk now
            resultView = AppSession.isFolder(param!string(0));
            return true;
        case "removeRecentFolder":
            _session.removeRecentFolder(param!string(0));
            return true;
        case "showInFolder":
            // showInFolder(path) -> "" or why the file manager can't be started
            answer(_session.showInFolder(param!string(0)));
            return true;
        case "isFile":
            // isFile(path) -> whether it is a file on the disk, not a folder
            resultView = AppSession.isFile(pathOfFileUrl(param!string(0)));
            return true;
        case "openFile":
        case "openFileAs":
            // openFile(path) -> the id of the new document, or why the file can't be opened:
            // {"path", "name", "error", "kind", "format"} (OpenResult.failureJson). openFileAs(path,
            // formatId): in the format the user picked, detected again if it is ""
            const path = param!string(0);
            if (path.empty)
                return true;
            const opened = method == "openFileAs" ? _session.openFileAs(pathOfFileUrl(path), param!string(1))
                : _session.openFile(pathOfFileUrl(path));
            if (opened.docId.isValid)
                resultView = cast(int) opened.docId.toInt();
            else if (opened.listing)
            {
                // An archive: its files are told later (onArchiveListed), by the path it is listed by
                // (its first volume, whichever was opened)
                import std.json : JSONValue;

                answer(JSONValue(["listing": JSONValue(true), "archive": JSONValue(opened.archive)]).toString());
            }
            else
                answer(opened.failureJson);
            return true;
        case "archiveListing":
            // archiveListing(path) -> {"done": 0..1} while the archive is listed, {"ended": true} after
            answer(_session.archiveListingJson(pathOfFileUrl(param!string(0))));
            return true;
        case "cancelArchive":
            // cancelArchive(path): stops listing the archive (openFile told listing): told cancelled
            _session.cancelArchive(pathOfFileUrl(param!string(0)));
            return true;
        case "reopenAs":
            // reopenAs(docId, formatId) -> the id of the document the tab shows now (another one for
            // other records), or why it can't be (a string)
            const reopened = _session.reopenAs(param!int(0), param!string(1));
            if (reopened.docId.isValid)
                resultView = cast(int) reopened.docId.toInt();
            else
                answer(reopened.error);
            return true;
        case "getFormats":
            answer(_session.formatsJson());
            return true;
        case "retryDocument":
            // retryDocument(docId) -> error message, "" if the file was reopened
            answer(_session.retryDocument(param!int(0)));
            return true;
        case "getWorkspaceInfo":
            answer(_session.workspaceInfoJson());
            return true;
        case "switchTab":
            _session.switchTab(param!int(0));
            return true;
        case "closeTab":
            _session.closeTab(param!int(0));
            return true;
        case "reorderTab":
            _session.reorderTab(param!int(0), param!int(1));
            return true;

        case "logTableCall":
            // logTableCall(tableId, method, args...): a call to the table drawn by D (ui/log_table_behavior) of that number (the attribute `table` of its element); null if
            // there is none (not attached yet, or no more)
            {
                auto table = params.argc >= 2 ? _tables.table(param!int(0)) : null;
                if (table is null)
                    resultView.set(SciterValue.makeNull());
                else
                    runScript(table, param!string(1), params.argv + 2, params.argc - 2, &params.result);
            }
            return true;
        case "logTableSetLook":
            // logTableSetLook(json): the look of the application: every log table has it, one that is not attached yet too
            if (params.argc >= 1)
                _tables.setLook(param!string(0));
            return true;
        case "logTableMinWidthNames":
            // logTableMinWidthNames() -> the names of the CSS variables of the least widths of the columns, as a JSON array (ui/log_table/column_widths)
            answer(_tables.minWidthNames());
            return true;
        case "logTableSingleLine":
            // logTableSingleLine(on): the rows of the painted tables are one line high (the setting of the application): every table now, the next ones from the start
            _tables.changeSettings((ref s) { s.wrapPayload = !param!bool(0); }); // from here on the setting is whether the Payload wraps
            return true;

        case "logTablePayloadSyntax":
            // logTablePayloadSyntax(on): the numbers, strings, keys... of the payload of the painted tables are told apart by color (the setting of the application): every table now, the next ones from the start
            _tables.changeSettings((ref s) { s.payloadSyntax = param!bool(0); });
            return true;

        case "logTableDateOrder":
            // logTableDateOrder(setting): the order of the dates of the painted tables ("system" or a name of an order): every table now, the next ones from the start
            _tables.changeSettings((ref s) { s.dateOrder = dateOrderOf(param!string(0), systemDateOrder()); });
            return true;
        case "systemDateOrder":
            // systemDateOrder() -> "ymd" / "dmy" / "mdy": the order the system writes dates in, for the Settings window
            answer(`"` ~ systemDateOrder().to!string ~ `"`);
            return true;

        // ── The views ───────────────────────────────────────────────────────
        case "processDocuments":
            // processDocuments(): from a timer while a modal dialog holds the loop of the window, so
            // that onIdle() isn't called. The script is told by onIdle(), never from inside this call
            if (!_session.closing)
                _session.dispatchEvents();
            return true;
        case "getColumns":
            // getColumns(docId): all the columns of the document (the rules may
            // test any of them), [] if there is none
            auto document = _session.doc(docParam());
            answer(columnsJson(document.columns, document.formatInfo.id));
            return true;
        case "setAnchor":
            // setAnchor(docId, messageIndex, value) -> {"refused", "stream", "max", "full", "pending"}: AppSession.setAnchor
            // The index as a double: an int ends at 2^31, a stream numbers past it. One that is no
            // number, or none (-1), is refused
            answer(_session.setAnchor(docParam(), param!double(1, -1), param!bool(2)));
            return true;
        case "cancelMainView":
            _session.cancelMainView(docParam());
            return true;
        case "cancelSearchView":
            // cancelSearchView(docId) -> the chips of the search kept (JSON) if one that waited for the sort was dropped, "" if not
            answer(_session.cancelSearchView(docParam()));
            return true;

        // ── Search ──────────────────────────────────────────────────────────
        case "startChipSearch":
            // startChipSearch(docId, chipsJson) -> error message, "" on success
            answer(_session.startChipSearch(docParam(), param!string(1)));
            return true;
        case "getViewCounts":
            // getViewCounts(docId) -> {total, filtered, shown, searched, found, unshown}, null if not open
            answer(_session.viewCountsJson(docParam()));
            return true;
        case "getDocumentInfo":
            // getDocumentInfo(docId) -> {name, path, format, bytes, records, descriptions}, null if not open
            answer(_session.documentInfoJson(docParam()));
            return true;
        case "startTimeSort":
            // startTimeSort(docId): its views show the records by time, once sorted (onOrderChangeEnded)
            _session.startTimeSort(docParam());
            return true;
        case "showFileOrder":
            // showFileOrder(docId): its views show the records in the order of the file again
            _session.showFileOrder(docParam());
            return true;
        case "cancelOrderChange":
            // cancelOrderChange(docId): the change of the order under way is given up (a sort, or the way back)
            _session.cancelOrderChange(docParam());
            return true;
        case "getOrderState":
            // getOrderState(docId) -> {shown, asked, phase, waitsFor?, done?, unavailable}, null if not open
            answer(_session.orderStateJson(docParam()));
            return true;
        case "getTimeRange":
            // getTimeRange(docId) -> {from, to, ms, inOrder?}, null if not known or not open
            answer(_session.timeRangeJson(docParam(), _tables.settings.dateOrder, tableZone()));
            return true;
        case "getStatistics":
            // getStatistics(docId) -> {state, counts, columns, quick, loadProgress}, null with nothing to count, see ui/log_statistics_json
            answer(_session.logStatisticsJson(docParam()));
            return true;
        case "wantStatistics":
            // wantStatistics(docId, wanted): the records are to be counted for the statistics, or no more
            _session.wantStatistics(docParam(), param!bool(1));
            return true;
        case "loadDescriptions":
            // loadDescriptions(docId, path) -> error message, "" if asked (read in the background)
            answer(_session.loadDescriptions(docParam(), pathOfFileUrl(param!string(1))));
            return true;
        case "unloadDescriptions":
            // unloadDescriptions(docId) -> error message, "" if dropped
            answer(_session.unloadDescriptions(docParam()));
            return true;
        case "getAttachments":
            // getAttachments(docId) -> [{id, name, ...}], see AppSession.attachmentsJson
            answer(_session.attachmentsJson(docParam()));
            return true;
        case "startAttachmentText":
            // startAttachmentText(docId, id) -> {read} or {error}: onAttachmentText tells its text, see
            // AppSession.startAttachmentText
            answer(_session.startAttachmentText(docParam(), param!int(1)));
            return true;
        case "startSaveAttachment":
            // startSaveAttachment(docId, id, path) -> why it can't start, "" if it did: onAttachmentSaved tells its end
            answer(_session.startSaveAttachment(docParam(), param!int(1), pathOfFileUrl(param!string(2))));
            return true;
        case "cancelAttachmentSave":
            // cancelAttachmentSave(): the save running stops, onAttachmentSaved tells it was cancelled
            _session.cancelAttachmentSave();
            return true;
        case "getSearchHistory":
            // getSearchHistory(docId) -> {pinned, searched, canPin, pinnedMax}: the queries pinned for the logs of its kind, those of its file
            answer(_session.searchHistoryJson(docParam()));
            return true;
        case "setSearchPinned":
            // setSearchPinned(docId, chipsJson, pinned) -> whether the query is pinned, or unpinned, as asked
            resultView = _session.setSearchPinned(docParam(), param!string(1), param!bool(2));
            return true;
        case "removeSearch":
            // removeSearch(docId, chipsJson) -> whether the query is not in the history of the file now
            resultView = _session.removeSearch(docParam(), param!string(1));
            return true;
        case "checkRegex":
            // checkRegex(pattern, matchCase) -> error message, "" for a valid regex
            answer(_session.checkRegex(param!string(0), param!bool(1)));
            return true;
        case "getLikeValues":
            // getLikeValues(text) -> [{"from", "to"}] of the values in the text of a like chip
            answer(_session.likeValuesJson(param!string(0)));
            return true;
        case "getLikeText":
            // getLikeText(docId, messageIndex) -> the text of the message for a like chip, "" if none.
            // The index as a double, as of setAnchor
            answer(_session.likeTextOf(docParam(), param!double(1, -1)));
            return true;

        // ── Filters: the commands return a message for the user (an error, or
        // what was lost), "" if none ─────────────────────────────────────────
        case "getFilters":
            // getFilters(docId) -> {canFilter, canDlf, active, quick, sets: [...]}, see DocumentFilters.toJson
            auto filters = _session.filters(docParam());
            answer(filters is null ? `{"canFilter":false,"canDlf":false,"quick":{},"sets":[]}` : filters.toJson(&_session.textForUser).toString());
            return true;
        case "getFilterRule":
            // getFilterRule(docId, set, rule) -> the fields of the rule, null
            // if there is no such rule; rule -1: a new one
            auto filters = _session.filters(docParam());
            const rule = param!int(2);
            answer(filters is null ? "null" : rule < 0 ? filters.newRuleJson(&_session.textForUser).toString()
                    : filters.ruleJson(param!int(1), rule).toString());
            return true;
        case "checkFilterRule":
            // checkFilterRule(docId, rule json) -> {error, conditions: [...]}
            auto filters = _session.filters(docParam());
            answer(filters is null ? `{"error":"","conditions":[]}` : filters.checkRule(param!string(1), &_session.textForUser).toString());
            return true;
        case "setQuickFilters":
            import std.json : parseJSON;

            // setQuickFilters(docId, json): the quick filters in place of those of now (quickFiltersToJson)
            answer(filterCommand(docParam(), f => f.setQuick(quickFiltersOf(parseJSON(param!string(1))))));
            return true;
        case "loadFilterFile":
            answer(filterCommand(docParam(), f => f.loadFile(pathOfFileUrl(param!string(1)))));
            return true;
        case "newFilterSet":
            answer(filterCommand(docParam(), f => f.newSet(&_session.textForUser)));
            return true;
        case "exportFilterSet":
            answer(filterCommand(docParam(), f => f.exportSet(param!int(1), pathOfFileUrl(param!string(2)))));
            return true;
        case "removeFilterSet":
            answer(filterCommand(docParam(), f => f.remove(param!int(1))));
            return true;
        case "enableFilterSet":
            answer(filterCommand(docParam(), f => f.enableSet(param!int(1), param!bool(2))));
            return true;
        case "renameFilterSet":
            answer(filterCommand(docParam(), f => f.renameSet(param!int(1), param!string(2))));
            return true;
        case "addFilterRule":
            answer(filterCommand(docParam(), f => f.addRule(param!int(1), param!string(2))));
            return true;
        case "updateFilterRule":
            answer(filterCommand(docParam(), f => f.updateRule(param!int(1), param!int(2), param!string(3))));
            return true;
        case "enableFilterRule":
            answer(filterCommand(docParam(), f => f.enableRule(param!int(1), param!int(2), param!bool(3))));
            return true;
        case "removeFilterRule":
            answer(filterCommand(docParam(), f => f.removeRule(param!int(1), param!int(2))));
            return true;

        default:
            return false;
        }
    }

    /// A command on the filter sets of a document, its message logged
    private string filterCommand(DocumentId docId, scope TrText delegate(DocumentFilters) command)
    {
        const error = _session.filterCommand(docId, command);
        if (error.length)
            writeln("filter command: ", error);
        return error;
    }

    /// Writes what is left of the settings and closes all tabs: their documents no one
    /// else holds stop their background operations. Call after the event loop has stopped.
    void closeAllDocuments()
    {
        _session.finish();
    }

    /// The application terminates and the event loop won't return (macOS: Quit, the Dock,
    /// logging out): writes the settings with the state of the script, unless the window
    /// already closed, and closes all documents, those held by others too
    void terminate()
    {
        _session.terminate(appStateOfScript());
    }

    /// Called from main() after each iteration of the event loop: delivers the
    /// events of the documents, tells the script what changed and writes the
    /// settings when they are due. Never inside a call of the script.
    void onIdle()
    {
        //fixMacTitlebarBackground();
        // What the script does when told may queue more (a click on an anchor sets it, the document tells the anchor
        // applied): the rounds go on till nothing is left, a few at most, so that it comes now and not with the next
        // event of the loop. What is left after them goes with the next idle round.
        foreach (round; 0 .. maxScriptRounds)
        {
            const tableCalls = _tableCalls.take();
            _session.dispatchEvents();
            const calls = _session.takeScriptCalls();
            if (_session.closing)
                return; // the view is being torn down: calling the script would crash
            if (tableCalls.empty && calls.empty)
                break;
            foreach (call; tableCalls)
                callScript(call.name, call.text);
            foreach (call; calls)
            {
                if (call.json is null)
                    callScript(call.name, call.docId);
                else if (call.hasText) // a big text, made in UTF-16 off this thread: handed on as it is
                    callScript(call.name, call.docId, call.json.toUTF16(), call.text);
                else
                    callScript(call.name, call.docId, call.json.toUTF16());
            }
        }
        keepKeysInDocument();
        if (_session.settingsDue)
            _session.saveSettings(appStateOfScript());
    }

    /// The state of the script: its getAppState(), "{}" if it can't be had
    private string appStateOfScript()
    {
        try
            return callScript("getAppState").to!(const(wchar)[])().toUTF8();
        catch (Exception e)
        {
            writeln("Failed to call getAppState() ", e.msg);
            return "{}";
        }
    }
}
