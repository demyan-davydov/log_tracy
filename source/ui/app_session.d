//! The application behind the window, free of Sciter: the tabs of the documents and
//! their UI side, the settings, and what each call of the script does. The documents
//! are in a DocumentStore given by main(), each held by its tab.
//!
//! The session never calls the script: what the script is to be told
//! (a document opened or closed, a view changed) is queued and taken by the
//! window from its idle loop (takeScriptCalls), so no script runs inside a
//! call of the script. Likewise the settings are only marked changed; the
//! window writes them from its next idle round (settingsDue()), with the
//! state of the script (its getAppState()) merged in: the changes of one
//! round make one write. Once the window closes (saveOnClose) the script is
//! not called any more; what changes after that is written by finish().
module ui.app_session;

import core.time : Duration, MonoTime;
import domain.attachments : Attachment, AttachmentBytes, AttachmentState;
import domain.document;
import domain.document_id;
import domain.document_item : DocumentItem;
import domain.document_store;
import domain.format_request : FormatRequest;
import log_core.stream_address : isStreamAddress, sourceDisplayName, sourceStamp;
import formats.registry : DetectedFormat, formatInfo, inVariantOf;
import ui.detected_formats : DetectedFormats;
import log_core.log_format : ChoiceOrigin, ColumnInfo, FormatChange, FormatChoice, formatChangeOf, FormatException, LogFormat;
import log_core.rule_filter : FilterSet, RuleId;
import log_core.search_filter : MatchBuffer, MatchRange, SearchChip, SearchFilter;
import ui.app_menu : hostMenuPlatform, MenuItem, MenuPlatform, MenuState, WindowMenu, windowMenu;
import ui.app_settings;
import ui.document_tabs : DocumentTabs;
import ui.document_ui : DocumentUi;
import ui.filter_commands : DocumentFilters;
import ui.finding_jump : FindingJump;
import ui.mcp_control : McpControl, McpFinding, McpSelection, McpTab, McpTabs;
import ui.mcp_json : ServerShown;
import utils.file_stamp : FileStamp;
import ui.table_columns : TableColumns;
import ui.table_script : PickedRecords;
import ui.view_listeners : OrderShown, versionOf, ViewListener, ViewListeners, ViewVersion;
import ui.translations : Catalog, CatalogFile, parseCatalog, Translation, findTranslations,
    catalogLanguagesJson = languagesJson, catalogTranslationJson = translationJson;
import ui.main_view_fsm : toJson;
import ui.search_view_fsm : toJson;

import std.json : JSONValue;
import utils.tr_text : english, trText, trTextOf, TrText, TrTextException;
import ui.archive_listings : ArchiveListings, ListingEnd;
import ui.attachment_saves : AttachmentSaves;
import ui.attachment_text_reads : AttachmentTextReads;
import ui.dom_text : safeForDom;
import ui.attachment_url : attachmentUrl;
import utils.file_type : FileKind;
import utils.interval_set : addJoined, Interval;
import std.datetime.timezone : TimeZone;
import utils.date_order : DateOrder;
static import ui.recent_folders;
static import utils.file_manager;
version (unittest) import utils.test_wait : waitUntil;


/// A call of a global function of the script: name(docId), name(docId, json) or name(docId, json, text)
struct ScriptCall
{
    string name;
    int docId;
    string json; // the second argument; null: there is none
    wstring text; // the third argument if hasText: a big text made in UTF-16 off the UI thread, handed on as it is
    bool hasText;
}

/// A document to be opened anew (ReopenWanted), in the format `told` if its first bytes told one
private struct Reopening
{
    DocumentId docId;
    FormatChoice told;
}

/// A document whose format, told by a few lines or chosen before there were any, more of them tell better (BetterFormatFound)
private struct BetterFormat
{
    DocumentId docId;
    FormatChoice choice;
}

/// The result of opening a file: the id of its document, or why it can't be opened
struct OpenResult
{
    DocumentId docId; // invalid on failure
    string failureJson; // {"path" (as its entry spells it: failedToOpen), "name" (sourceDisplayName), "error", "kind": "system" | "unrecognized" | "unreadable",
                        // "format": the name of the one picked by the user, when there was one}
    bool listing; // an archive: listed in the background, its files told later (onArchiveListed)
    string archive; // the path it is listed by (its first volume, whichever was opened), when listing
}

/// The result of opening the file of a tab anew in another format (AppSession.reopenAs): the
/// document the tab shows then, or why it can't be
struct ReopenResult
{
    DocumentId docId; // invalid on failure
    string error; // for the user; "" on success
}

/// What the script is told of why a file could not be opened: "system" (no file, no right, ...: no
/// format to choose), "unrecognized" (no format knows the data) or "unreadable" (the format asked
/// for does not read it): told by the exception, the registry throws "unrecognized" for detection and
/// "unreadable" for a format asked for
private string failureKindOf(const Throwable e)
{
    if (const format = cast(const FormatException) e)
        return format.kind == FormatException.Kind.unrecognized ? "unrecognized" : "unreadable";
    return "system";
}

/// Opens the file of a document in a format (unset: detected). Throws if it can't.
/// `origin`: where `choice` comes from; one the user picked names its id (the variant and the
/// encoding are the file's): no other is tried if it can't read the file
alias DocumentFactory = Document delegate(string path, FormatChoice choice, ChoiceOrigin origin);

/// Writes the settings (to their file)
alias SettingsWriter = void delegate(in AppSettings settings);

/// Shows a file in the file manager of the system. Throws if it can't.
alias FileShower = void delegate(string path);

/// @brief The records picked in the tables of a tab (`picked`, of each table, from one record on; one table once the user
/// chose a row, LogTables.pickedIn) as one part: a record picked in both counts once, `max` intervals at most. A table
/// whose rows were not all walked knows its records up to its last interval only: the part ends there, and the count
/// is then that of the table with the most (its rows not walked each one record): picks the tables share are not
/// counted twice
McpSelection selectedRecords(const(PickedRecords)[] picked, size_t max)
{
    import std.algorithm.comparison : min;
    import std.algorithm.sorting : sort;

    McpSelection part;
    Interval[] each;
    size_t known = size_t.max; // the records before it are all known
    size_t most; // of the records of one table cut, with its rows not walked
    foreach (ref table; picked)
    {
        each ~= table.records;
        if (table.unread)
        {
            size_t own = table.unread;
            foreach (interval; table.records)
                own += interval.length;
            most = own > most ? own : most;
        }
        if (table.hasCurrent && !part.hasCurrent) // of the table chosen last, if one is (pickedIn)
        {
            part.hasCurrent = true;
            part.current = table.current;
        }
        if (table.unread)
            known = min(known, table.records.length ? table.records[$ - 1].last + 1 : 0);
    }
    each.sort!((a, b) => a.first < b.first);
    Interval[] all; // the intervals of both, overlapping and adjacent ones joined
    foreach (interval; each)
        all.addJoined(interval);
    Interval[] taken;
    foreach (interval; all)
    {
        part.count += interval.length;
        if (interval.first >= known)
            continue;
        if (taken.length < max)
            taken ~= Interval(interval.first, min(interval.last, known - 1));
        else
            part.hasMore = true;
    }
    part.intervals = taken;
    part.hasMore = part.hasMore || known != size_t.max;
    if (most > part.count)
        part.count = most;
    return part;
}

final class AppSession
{
    private AppSettings _settings;
    private DocumentStore _documents; // given: others may hold its documents too
    private DocumentTabs _tabs; // the documents of the window, each held by its tab
    private DocumentHold[DocumentId] _tabHolds; // the hold of each tab
    private DocumentUi[DocumentId] _documentUis;
    private TableColumns _tableColumns; // the columns the tables show for each format
    private DocumentFactory _open;
    private DetectedFormats _detected; // what detection picks for a file, kept while it is the same (made by the
                                       // constructor: an initializer here would make one object for every session)
    private SettingsWriter _write;
    private FileShower _showInFolder;
    private ScriptCall[] _scriptCalls; // queued for the idle loop
    private AttachmentSaves _saves; // of the files sent in the logs, one at a time (made by the constructor: an
                                    // initializer here would make one object for every session)
    private AttachmentTextReads _textReads; // the text of a file sent in a log, one read a document (made by the
                                            // constructor, as _saves)
    private ArchiveListings _archives; // of the archives opened, one at a time (made by the constructor, as _saves)
    private void delegate(DocumentId)[] _documentClosed; // told when the tab of a document goes
    private ViewListeners _viewListeners; // the painted tables, each hearing the views of its document
    private Reopening[] _reopen; // to be opened anew after the dispatch (ReopenWanted)
    private BetterFormat[] _better; // to be shown in another format after the dispatch, if nothing keeps them (BetterFormatFound)
    // When each document began to open, until its load completes: the console tells
    // how long the whole load took (a load that never completes tells nothing)
    private MonoTime[DocumentId] _loadStarted;
    private bool _settingsChanged; // since they were last written
    private bool _closing; // the window closes: no more calls of the script
    private void delegate() _beforeExit; // setBeforeExit
    private bool _exiting; // runBeforeExit ran
    private WindowMenu _menu = windowMenu(hostMenuPlatform(), ""); // the menu of the window
    private MenuState _menuState; // what of the window the labels of the menu follow
    private Translation[] _translations; // of the interface, by locale
    private Catalog _catalog; // of the language of the interface: the texts of the session
    private bool _offerPseudo; // the pseudo locale among the languages (PSEUDO_LOCALE=1)
    private string[] _startFiles; // to open once the window is up (OPEN_AT_START)
    private McpControl _mcp; // the MCP server of the window; null: none (tests)
    // What is remembered of the copies of files sent in logs (rememberedIn), as the recent files keep it of a file: till the
    // exit, neither shown in the recent list nor saved, for the copies go then
    private RecentFile[] _copies;
    private bool _mcpDebugBuild; // of the default of McpEnabled.byBuild
    private PickedRecords[] delegate(int docId, size_t max) _rowsSelected; // of the tables of a tab; null: none

    /// @param documents - where the documents of the tabs are kept
    /// @param open - opens a document (a LogDocument in the app)
    /// @param write - writes the settings, to their file if not given
    /// @param showInFolder - shows a file in the file manager, of the system if not given
    this(AppSettings settings, DocumentStore documents, DocumentFactory open, SettingsWriter write = null,
        FileShower showInFolder = null)
    {
        _detected = new DetectedFormats;
        _saves = new AttachmentSaves;
        _textReads = new AttachmentTextReads;
        _archives = new ArchiveListings;
        subscribeDocumentClosed(&_textReads.giveUp); // the page that waited for it is gone
        assert(documents !is null && open !is null);
        _settings = settings;
        _documents = documents;
        _tableColumns = new TableColumns();
        _open = open;
        _write = write !is null ? write : (in AppSettings s) { ui.app_settings.saveSettings(s); };
        _showInFolder = showInFolder !is null ? showInFolder : (string path) { utils.file_manager.showInFolder(path); };
        subscribeToDocumentEvents();
    }

    // ── Script calls and settings, for the idle loop of the window ──────────

    /// Delivers the events of the documents to their views and queues the
    /// views that changed
    void dispatchEvents()
    {
        import std.stdio : writeln;

        try
            _documents.dispatchEvents();
        catch (Exception e)
        {
            for (Throwable t = e; t !is null; t = t.next)
                writeln("Document event handler failed: ", t.msg);
        }
        foreach (ui; _documentUis)
            ui.eventsProcessed();
        // Opened anew apart from the dispatch: the documents are replaced
        auto reopened = _reopen;
        _reopen = null;
        foreach (wanted; reopened)
            reopenWanted(wanted.docId, wanted.told);
        auto better = _better;
        _better = null;
        foreach (found; better)
            takeBetterFormat(found.docId, found.choice);
    }

    /// The log of a tab is opened anew in the format `choice`, told by more lines than the one it is shown in: the same
    /// log read another way, its filters and search kept. Not if anything holds the numbers of its records: an anchor,
    /// or another holder (an investigation of an agent); nor if it is sorted by time or being sorted: opened anew, it
    /// would be in the order of the file. It stays as it is then, for good (Reopen as detects it), as it
    /// does if it can't be opened anew or its path has another file by now. One opened that fails in its place
    /// (Replaced.taken) is given up: lost, with Retry
    private void takeBetterFormat(DocumentId docId, FormatChoice choice)
    {
        import std.stdio : writeln;

        if (!_documents.isOpen(docId) || !_tabs.has(docId) || _documents.holders(docId) > 1)
            return;
        auto current = _documents.doc(docId);
        if (current.sourceLost || current.exportAnchors.length)
            return;
        const order = current.orderState;
        if (order.shown == ViewOrder.byTime || order.asked == ViewOrder.byTime)
            return;
        const openStart = MonoTime.currTime;
        Document fresh;
        try
            fresh = openAnew(docId, current.knownFormat.choiceAnew(choice), current.knownFormat.originAnew, Capture.kept);
        catch (Exception e)
        {
            writeln("Not shown by its columns: ", e.msg);
            return;
        }
        if (!current.isSameLog(fresh))
        {
            fresh.destroy();
            writeln("Not shown by its columns, another file by now: ", sourcePathOf(docId));
            return;
        }
        const replaced = replaceDocument(docId, fresh, openStart, AnchorsOnReopen.dropped);
        if (replaced.error.length == 0)
            tellReread(docId);
        else if (replaced.taken)
            fresh.giveUp(); // it shows nothing of what it follows
    }

    /// The document was opened anew over the same log read another way: its tables follow on as they did, the script
    /// runs its search again
    private void tellReread(DocumentId docId)
    {
        _viewListeners.reread(docId);
        _scriptCalls ~= ScriptCall("onDocumentReopened", idOf(docId), "true");
    }

    /// The file of a document is to be opened anew (ReopenWanted: truncated by a rotation or written anew,
    /// or of a format its first bytes tell): it is, in its tab, by the format told (`told`), else
    /// the format of the document, detected again if it was a guess (KnownFormat.sure), without its anchors, and the
    /// script resets the tab
    private void reopenWanted(DocumentId docId, FormatChoice told)
    {
        import std.stdio : writeln;

        if (!_documents.isOpen(docId))
            return; // closed meanwhile
        // The same bytes read another way (a stream keeps its capture; a file has nothing to keep). A
        // format detected stays so, told by them or not; the variant they tell of one chosen is chosen
        const known = _documents.doc(docId).knownFormat;
        const choice = told.isSet ? known.choiceAnew(told) : known.sure;
        const error = reopen(docId, choice, known.originAnew, Capture.kept, AnchorsOnReopen.dropped);
        if (error.length == 0)
        {
            if (told.isSet)
                tellReread(docId);
            else
                _scriptCalls ~= ScriptCall("onDocumentReopened", idOf(docId));
            return;
        }
        // Its rows are gone: shown lost, with Retry, rather than frozen on them; a stream takes
        // nothing more meanwhile, nobody follows it
        writeln("Reopening the file failed: ", error);
        // The one in the tab now gives up and says so itself: the old one, or the new one when the
        // reopen failed after it took the place, which would show nothing of what it follows
        _documents.doc(docId).giveUp();
    }

    /// The calls of the script queued since the last time, in order: the news
    /// of the save of a file (onAttachmentSaved), the ends of the reads of the
    /// text of a file (onAttachmentText), then the documents opened and
    /// the rows an anchor or a text grown moved (onRowMoved), as they came, then the views that
    /// changed, each followed by the order its views show (to the tables drawn by D, ViewListener.orderChanged: a
    /// reorder after the rows reordered). The tables hear of an anchor, and of a text grown, before all of them, as the document
    /// tells it (ViewListener.anchorChanged, textGrown): the row of the anchor is edited in place before the rows its view grew by are
    /// counted, which take that row in already
    ScriptCall[] takeScriptCalls()
    {
        takeArchiveNews();
        foreach (news; _saves.take((TrText t) => _catalog.translate(t)))
            _scriptCalls ~= ScriptCall(news.name, idOf(news.docId), news.json);
        foreach (news; _textReads.take((TrText t) => _catalog.translate(t)))
            _scriptCalls ~= ScriptCall("onAttachmentText", idOf(news.docId), news.json, news.text, news.hasText);

        foreach (docId, ui; _documentUis)
        {
            if (ui.mainViewUntold.changed)
            {
                tellViewShown(docId, false, ui.mainViewUntold.take());
                _scriptCalls ~= ScriptCall("onMainViewChanged", idOf(docId),
                    toJson(ui.mainViewShown, &textForUser).toString());
            }
            if (ui.searchViewUntold.changed)
            {
                tellViewShown(docId, true, ui.searchViewUntold.take());
                _scriptCalls ~= ScriptCall("onSearchViewChanged", idOf(docId),
                    toJson(ui.searchViewShown, &textForUser).toString());
            }
            if (ui.orderChanged)
                tellOrder(docId, ui);
            if (ui.attachmentsChanged)
            {
                ui.attachmentsChanged = false;
                _scriptCalls ~= ScriptCall("onAttachmentsChanged", idOf(docId));
            }
            if (ui.fileInfoChanged)
            {
                ui.fileInfoChanged = false;
                _scriptCalls ~= ScriptCall("onFileInfoChanged", idOf(docId));
            }
            if (ui.streamMark.changed)
            {
                ui.streamMark.changed = false;
                _scriptCalls ~= ScriptCall("onStreamStatusChanged", idOf(docId), ui.streamMark.toJson().toString());
            }
        }
        if (_mcp !is null && _mcp.takeChanged())
            _scriptCalls ~= ScriptCall("onMcpChanged", 0);
        auto calls = _scriptCalls;
        _scriptCalls = null;
        return calls;
    }

    /// The tables drawn by D hear the views of `docId` at the moment the script is told of them (and not
    /// through the script), the order its views show after them (once for a document opened in its tab, then as the document
    /// tells it changed: OrderStateChanged), the head of its log gone at the dispatch of the trim (before the views of the round), and a
    /// change of the columns of any document. Returns the handle for `unsubscribeViews`.
    size_t subscribeViews(DocumentId docId, ViewListener listener)
    {
        return _viewListeners.subscribe(docId, listener);
    }

    /// ditto
    void unsubscribeViews(size_t handle)
    {
        _viewListeners.unsubscribe(handle);
    }

    /// The version of the content a view of `docId` shows now, for a table made on it; of no content if it has no tab
    ViewVersion viewVersion(DocumentId docId, bool search)
    {
        const ui = _documentUis.get(docId, null);
        return ui is null ? ViewVersion.init : search ? versionOf(ui.searchViewShown) : versionOf(ui.mainViewShown);
    }

    private void tellViewShown(DocumentId docId, bool search, ViewVersion shown)
    {
        _viewListeners.viewShown(docId, search, shown);
    }

    // The order the views of the document show is another one (DocumentUi.orderChanged): read once, told to its tables, and
    // to the File Info if the records go by time now, or no more (timeRangeJson)
    private void tellOrder(DocumentId docId, DocumentUi ui)
    {
        ui.orderChanged = false;
        auto document = _documents.doc(docId);
        if (document is null)
            return;
        const before = ui.lastOrderShown.unavailable;
        ui.lastOrderShown = OrderShown.of(document.orderState);
        const now = ui.lastOrderShown.unavailable;
        if ((before == OrderUnavailable.alreadyByTime) != (now == OrderUnavailable.alreadyByTime))
            ui.fileInfoChanged = true;
        _viewListeners.orderChanged(docId, ui.lastOrderShown);
    }

    /// The order the views of the document showed when its tables were told last (ViewListener.orderChanged): what a
    /// table made later starts with; the order of the file before the first tell, or if it isn't open
    OrderShown lastOrderShown(DocumentId docId)
    {
        auto ui = _documentUis.get(docId, null);
        return ui is null ? OrderShown.init : ui.lastOrderShown;
    }

    private void tellColumnsChanged()
    {
        _viewListeners.columnsChanged();
    }

    /// Returns: true if the settings changed and are to be written now
    bool settingsDue() const
    {
        return _settingsChanged && !_closing;
    }

    /// True once the window closes (saveOnClose): the script is not to be
    /// called any more, its view is being torn down
    bool closing() const
    {
        return _closing;
    }

    /// The event loop stopped: writes what changed since the settings were
    /// last written (without the state of the script, it can't be asked any
    /// more) and closes all tabs (closeAll)
    void finish()
    {
        if (_settingsChanged)
            saveSettings("{}");
        _saves.stop(); // no file half written is left behind
        _textReads.stop();
        _archives.stop();
        closeAll();
    }

    /// The settings changed, those the session keeps or those of the script (the window moved or resized, the size
    /// of the text zoomed): they are written by the next idle round, with the state of the script (getAppState())
    void settingsChanged()
    {
        _settingsChanged = true;
    }

    /// Sets what runs before the application closes its documents, whichever way it exits
    /// (the end of the event loop, terminate): main() stops there what works over the
    /// documents of the window apart from it (the MCP server)
    void setBeforeExit(void delegate() hook)
    {
        _beforeExit = hook;
    }

    /// Runs what setBeforeExit set, once: terminate() calls it, main() after the event loop
    void runBeforeExit()
    {
        if (_exiting)
            return;
        _exiting = true;
        if (_beforeExit !is null)
            _beforeExit();
    }

    /// The application terminates (macOS: Quit, the Dock, logging out), the event
    /// loop won't return: writes the settings with `appStateJson` unless the
    /// window already did (then the script isn't asked for it), and closes every
    /// document, those held by others too: main() doesn't get to close the store
    void terminate(lazy const(char)[] appStateJson)
    {
        if (!_closing)
            saveOnClose(appStateJson);
        runBeforeExit(); // the event loop won't return to main() to run it
        finish();
        _documents.closeAll();
    }

    /// Writes the settings with `appStateJson` (the script's getAppState())
    /// merged in. The open files are marked used now, in place: the time
    /// survives a crash, the order of the list stays that of the files opened
    /// and closed.
    void saveSettings(const(char)[] appStateJson)
    {
        import std.stdio : writeln;

        _settings.recentFiles = withFilesStamped(_settings.recentFiles, openPaths(), nowMs());
        // Kept, not only written: a later write without the script ("{}") keeps it
        _settings = mergeAppStateFromScript(_settings, appStateJson);
        _settingsChanged = false;
        try
            _write(_settings);
        catch (Exception e)
            writeln("Failed to save settings: ", e.msg);
    }

    /// The window closes: the settings are written at once, the open files on
    /// top of the files closed before (they were being worked with until now)
    void saveOnClose(const(char)[] appStateJson)
    {
        import std.algorithm : filter;
        import std.array : array;

        // Without the copies: a path not in the list is added
        const used = openPaths().filter!(p => !removedAtExit(p)).array;
        _settings.recentFiles = withFilesUsed(_settings.recentFiles, used, nowMs(), openPaths());
        saveSettings(appStateJson);
        _closing = true;
    }

    /// Closes all tabs: a document no one else holds is closed, its background
    /// operations stopped
    void closeAll()
    {
        _documentUis = null;
        _tableColumns.reset();
        foreach (docId; _tabs.ids.dup)
        {
            _tabs.remove(docId);
            releaseTabHold(docId);
            tellDocumentClosed(docId);
        }
    }

    /// `listener` is told when the tab of a document goes (what was kept for it, such as its tables' columns, is no longer wanted)
    void subscribeDocumentClosed(void delegate(DocumentId) listener)
    {
        _documentClosed ~= listener;
    }

    private void tellDocumentClosed(DocumentId docId)
    {
        foreach (listener; _documentClosed)
            listener(docId);
    }

    // ── The documents ────────────────────────────────────────────────────────

    /// The settings as they are now
    ref const(AppSettings) settings() const return
    {
        return _settings;
    }

    /// Returns: the id of the document of the tab `id`, invalid if there is none
    DocumentId findDocument(int id)
    {
        foreach (docId; _tabs.ids)
            if (docId.toInt() == id)
                return docId;
        return DocumentId.init;
    }

    /// The document `docId`, the null document (no rows) if it isn't open
    Document doc(DocumentId docId)
    {
        return _documents.doc(docId);
    }

    /// Opens `path` as the user picked for a file not open yet: in the format `formatId`, detected
    /// again if it is empty (not the one it had last time: that is `openFile`). The descriptions (FIBEX) it is remembered
    /// with stay, unless another format is picked (FormatRequest.pick)
    OpenResult openFileAs(string path, string formatId)
    {
        return open(path, FormatRequest.pick(formatId, rememberedFormat(path)));
    }

    /// Opens `path` in a new tab, or shows its tab if it is open already
    /// Params: choice = the format to read it in; unset: as it was opened last time, else detected
    OpenResult openFile(string path, FormatChoice choice = FormatChoice.init)
    {
        return open(path, choice.isSet ? FormatRequest.exact(choice) : FormatRequest.remembered(rememberedFormat(path)));
    }

    // The choice the file `path` is remembered with (an archive of volumes by its first one), unset if none is
    private FormatChoice rememberedFormat(string path)
    {
        import utils.archive.volumes : mainPathOf;

        return savedFormat(rememberedIn(path), mainPathOf(path));
    }

    // Shows the tab of `docId`, the script told
    private void showTab(DocumentId docId)
    {
        _tabs.activate(docId);
        _scriptCalls ~= ScriptCall("onDocumentOpened", idOf(docId));
    }

    private OpenResult open(string path, FormatRequest request)
    {
        import std.stdio : writeln;
        import utils.archive.volumes : mainPathOf;

        path = mainPathOf(path); // an archive of volumes, whichever of them: by its first one

        writeln("Opening file: ", path);
        // An archive of files: listed in the background, the script opens the files of it it is told
        // (a gz is its one file: opened as a log is)
        if (isArchiveOfFiles(path))
        {
            _archives.start(path);
            return OpenResult(DocumentId.init, null, true, path);
        }
        const existing = _documents.findBySourcePath(path, (DocumentId id) => _tabs.has(id));
        if (existing.isValid)
        {
            rememberOpened(path, existing);
            showTab(existing);
            return OpenResult(existing);
        }
        // A document another holder (an AI session) holds without a tab: the tab is given to it,
        // if it reads the records asked for and may be taken (not done for, not lost); a stream is
        // not connected again then
        const held = heldToJoin(path, request);
        if (held.isValid)
        {
            joinTab(held, path);
            rememberOpened(path, held);
            showTab(held);
            return OpenResult(held);
        }

        try
        {
            // Opened the way it was last time: the format may have been chosen by hand
            const openStart = MonoTime.currTime;
            const origin = request.origin;
            const choice = request.chosen;
            // Read beside a log another holder holds without a tab in another format, over its bytes
            // where they can't be had again (a stream: not connected again); that one stays as it is
            auto document = readBeside(path, choice, origin);
            if (document is null)
                document = _open(path, choice, origin);
            const hold = _documents.add(document, path); // held by its tab
            const docId = hold.docId;
            _loadStarted[docId] = openStart; // the load goes on (BuildOffsetIndex)
            addTab(hold, path);
            rememberOpened(path, docId);
            showTab(docId);
            return OpenResult(docId);
        }
        catch (Exception e)
        {
            import std.json : JSONValue;

            writeln("Error opening file ", path, ": ", e.msg);
            JSONValue failure = failedToOpen(path, e);
            if (request.kind == FormatRequest.Kind.picked)
                failure["format"] = formatInfo(request.id).name; // the one that did not read it
            return OpenResult(DocumentId.init, failure.toString());
        }
    }

    /// The file at `path` failed to open by `reason`: kept in the list it is remembered in, to be tried again (where it was,
    /// or on top if new to it). Returns: what the script is told of it (OpenResult.failureJson)
    private JSONValue failedToOpen(string path, in Exception reason)
    {
        import log_core.stream_address : sourceDisplayName;

        rememberedIn(path) = withFailedFile(rememberedIn(path), path, openPaths(), mostRemembered(path));
        settingsChanged();
        return JSONValue(["path": listedPath(rememberedIn(path), path), "name": sourceDisplayName(path),
            "error": _catalog.translate(trTextOf(reason)), "kind": failureKindOf(reason)]);
    }

    /// How far the listing of the archive at `archive` has got: {"done": 0..1}, or {"ended": true} once
    /// it ended (its end is told by onArchiveListed) or if it isn't listed. Asked by the dialog that
    /// shows it while the news wait
    string archiveListingJson(string archive)
    {
        import std.json : JSONValue;
        import std.math : isNaN;

        const done = _archives.progressOf(archive);
        return isNaN(done) ? `{"ended":true}` : JSONValue(["done": JSONValue(done)]).toString();
    }

    /// Stops listing the archive at `archive` (OpenResult.listing): told cancelled (onArchiveListed)
    void cancelArchive(string archive)
    {
        _archives.cancel(archive);
    }

    /// Whether `path` is an archive of files (zip, tar, tar.gz), not a log nor a gz of one
    private static bool isArchiveOfFiles(string path)
    {
        import utils.archive.archive : archiveKindAt, holdsFiles;

        return holdsFiles(archiveKindAt(path));
    }

    /// What the script is told of the listings of archives: the end of each (onArchiveListed, {archive,
    /// and files: their paths to open, or cancelled: true, or failure: as that of a file that can't be
    /// opened: failedToOpen}). How far one
    /// got is asked (archiveListingJson)
    private void takeArchiveNews()
    {
        import std.json : JSONValue;

        _archives.take((in ListingEnd e) {
            JSONValue told = ["archive": e.archive];
            if (e.failure !is null)
                told["failure"] = failedToOpen(e.archive, e.failure);
            else if (e.cancelled)
                told["cancelled"] = true;
            else
                told["files"] = JSONValue(e.files.dup);
            _scriptCalls ~= ScriptCall("onArchiveListed", 0, told.toString());
        });
    }

    /// Reopens the file of a document whose source was lost, in the same tab.
    /// Returns: an error message for the UI (e.g. the disk is still missing),
    /// "" if the document was replaced by a freshly opened one
    string retryDocument(int id)
    {
        const docId = findDocument(id);
        if (!docId.isValid)
            return _catalog.translate(trText("the document is not open"));
        return reopen(docId);
    }

    /// The one rule of the format to keep of the log at `path`, shown by `document`: what it is remembered by (rememberFormat)
    /// and what Retry opens it in (reopen). Without what is a guess (KnownFormat.sure), but the one it has while anchors are kept with the file: they are numbers of its records
    private FormatChoice choiceToKeep(string path, Document document)
    {
        const known = document.knownFormat;
        return hasKeptAnchors(path) ? known.choice : known.sure;
    }

    /// Whether anchors are remembered of the file (rememberedIn); never a stream (saveAnchors)
    private bool hasKeptAnchors(string path)
    {
        return savedAnchors(rememberedIn(path), path).length != 0;
    }

    /// Brings the format remembered of the file (rememberedIn) to what the document `docId` tells by now (choiceToKeep): the
    /// one it had is replaced, or forgotten for a guess. After the anchors kept with the file: they decide of a guess.
    /// Only by a tab: what an agent reads the file in is not what the user opens it in.
    /// Returns: whether it changed
    private bool rememberFormat(DocumentId docId)
    {
        const path = sourcePathOf(docId);
        if (!path.length || !_tabs.has(docId))
            return false;
        const choice = choiceToKeep(path, _documents.doc(docId));
        if (savedFormat(rememberedIn(path), path) == choice)
            return false;
        rememberedIn(path) = withFormat(rememberedIn(path), path, choice);
        return true;
    }

    /// Opens the file of the tab `id` anew, in the format picked by hand (its id; the variant and
    /// the encoding are those the file has for it), or detected again if `formatId` is empty; its
    /// descriptions kept unless another format is picked, its anchors dropped, its filters kept.
    /// The same records (FormatChange.decoding) are read anew into the same document, as Retry. Other records are another document, under another id,
    /// in the place of the tab: one another holder holds already (an AI session) if it reads them
    /// (heldToJoin), else one opened now (over the capture of a stream or of a file being
    /// unpacked). The document the tab had is let go as by closing it (closeDocument): another
    /// holder keeps it as it is, its id, its records and their numbers.
    /// Returns: the document of the tab then (the script moves its panel to it if it is another
    /// one, and resets it), or why it can't be (the tab as it was)
    ReopenResult reopenAs(int id, string formatId)
    {
        import std.stdio : writeln;

        const docId = findDocument(id);
        if (!docId.isValid)
            return ReopenResult(DocumentId.init, _catalog.translate(trText("the document is not open")));
        const path = sourcePathOf(docId);
        auto current = _documents.doc(docId);
        const had = current.formatChoice;
        const request = FormatRequest.pick(formatId, had);

        // A document of the records asked another holds without a tab: the tab moves to it, nothing
        // is read anew. Not for the format the tab has picked again: that asks to read the file anew
        // (readBy goes by the id of a format picked: it would take a document opened before the file changed)
        const held = formatId == had.id ? DocumentId.init : heldToJoin(path, request);
        if (held.isValid)
        {
            const left = filters(docId);
            replaceTab(docId, _documents.hold(held), DocumentUi.joined(_documents, held));
            filterJoined(held, left is null ? KeptFilters.init : left.carried, null);
            if (left !is null)
                filters(held).inherit(left);
            formatChanged(path, held);
            writeln("Reopened document ", idOf(docId), " as document ", idOf(held), " held already: ", path);
            return ReopenResult(held);
        }

        const openStart = MonoTime.currTime;
        Document fresh;
        try
            fresh = openAnew(docId, request.chosen, request.origin, Capture.kept);
        catch (Exception e)
        {
            writeln("Reopening failed for ", path, ": ", e.msg);
            return ReopenResult(DocumentId.init, _catalog.translate(trTextOf(e)));
        }
        if (formatChangeOf(had, fresh.formatChoice) != FormatChange.records)
        {
            const error = replaceDocument(docId, fresh, openStart, AnchorsOnReopen.dropped).error;
            return error.length ? ReopenResult(DocumentId.init, error) : ReopenResult(docId);
        }

        // Other records: another document in the place of the tab
        const left = filters(docId);
        const hold = _documents.add(fresh, path);
        _loadStarted[hold.docId] = openStart; // its load goes on (BuildOffsetIndex)
        replaceTab(docId, hold, new DocumentUi(_documents, hold.docId));
        restoreCarried(hold.docId, left);
        formatChanged(path, hold.docId);
        writeln("Reopened document ", idOf(docId), " as document ", idOf(hold.docId), ": ", path, " (open: ",
            MonoTime.currTime - openStart, ")");
        return ReopenResult(hold.docId);
    }

    /// Gives the document `docId`, opened anew in a tab, the filters `left` had there (null: none): the view is
    /// filtered as the one before it was
    private void restoreCarried(DocumentId docId, const DocumentFilters left)
    {
        auto filters = _documentUis[docId].filters;
        filters.restore(left is null ? KeptFilters.init : left.carried);
        if (left !is null)
            filters.inherit(left);
    }

    /// The file at `path` is shown in another format, by the document `docId`: the anchors of the file
    /// go (they name records of the format before), the format is remembered for the file
    private void formatChanged(string path, DocumentId docId)
    {
        const dropped = forgetAnchors(path);
        if (rememberFormat(docId) || dropped)
            settingsChanged();
    }

    /// The tab of `old` shows the document held by `hold` from now on, with the UI side `ui`: in
    /// its place, active if it was; a save of a file sent in the log goes on for it. The document
    /// before is let go as by closing its tab (letTabGo)
    private void replaceTab(DocumentId old, DocumentHold hold, DocumentUi ui)
    {
        const replaced = _tabs.replace(old, hold.docId);
        assert(replaced, "a tab of `old`, none of the new one");
        _tabHolds[hold.docId] = hold;
        _documentUis[hold.docId] = ui; // its machines start showing at once: their first views are queued
        _saves.moved(old, hold.docId);
        letTabGo(old);
    }

    /// Whether a document opened anew gets the anchors its file had
    private enum AnchorsOnReopen : bool
    {
        dropped, //< opened anew but by Retry: its records may be other messages now
        kept, //< Retry: the same file, unless its format reads other records
    }

    /// What a document opened anew reads where the bytes can't be had again (a stream)
    private enum Capture : bool
    {
        anew, //< Retry: its source connected again, a new capture
        kept, //< the bytes taken (Document.reopenedOver), unless they are lost
    }

    /// Retry: the file of the document opened anew in its place, in the format it had (a guess is
    /// detected again, its descriptions kept, unless anchors name its records), its anchors kept; a stream has its
    /// source anew. Returns: an error message for the UI, "" if it was replaced
    private string reopen(DocumentId docId)
    {
        auto current = _documents.doc(docId);
        return reopen(docId, choiceToKeep(sourcePathOf(docId), current), current.knownFormat.originAnew, Capture.anew,
            AnchorsOnReopen.kept);
    }

    /// Opens the file of the document anew in its place, in the format `choice` (`origin`:
    /// where it comes from; picked by the user, none other is tried), its filters restored, its anchors as `anchors`
    /// tells. A guess to be detected anew (`choice` unset) is kept if no format is detected: zeros at the start of a text
    /// written anew are no log to detection. A document that can't be opened stays as it was.
    /// Returns: an error message for the UI, "" if it was replaced
    private string reopen(DocumentId docId, FormatChoice choice, ChoiceOrigin origin, Capture capture, AnchorsOnReopen anchors)
    {
        import std.stdio : writeln;

        const openStart = MonoTime.currTime;
        Document fresh;
        try
        {
            const had = _documents.doc(docId).formatChoice;
            try
                fresh = openAnew(docId, choice, origin, capture);
            catch (FormatException e)
            {
                if (choice.isSet || !had.isSet)
                    throw e;
                fresh = openAnew(docId, had, origin, capture);
            }
        }
        catch (Exception e)
        {
            writeln("Reopening failed for ", sourcePathOf(docId), ": ", e.msg);
            return _catalog.translate(trTextOf(e));
        }
        return replaceDocument(docId, fresh, openStart, anchors).error;
    }

    /// The file of the document `docId` opened anew in the format `choice` (`origin`: where it
    /// comes from), not yet in the store
    /// @throws Exception if it can't be
    private Document openAnew(DocumentId docId, FormatChoice choice, ChoiceOrigin origin, Capture capture)
    {
        // Runs on the UI thread and may block on a disk that has just been reconnected or removed
        auto current = _documents.doc(docId);
        auto fresh = capture == Capture.kept && !current.sourceLost ? current.reopenedOver(choice, origin) : null;
        return fresh !is null ? fresh : _open(sourcePathOf(docId), choice, origin);
    }

    /// How replaceDocument went
    private struct Replaced
    {
        string error; // a message for the UI; "": all done
        bool taken; // the new document has the place, even after an error: that came later, its tab may show nothing
    }

    /// Puts `fresh`, the file of the document `docId` opened anew at `openStart`, in its place under
    /// the same id (DocumentStore.replace), its filters restored, its anchors as `anchors` tells.
    /// `fresh` is the store's then, or destroyed if it was not taken
    private Replaced replaceDocument(DocumentId docId, Document fresh, MonoTime openStart, AnchorsOnReopen anchors)
    {
        import std.stdio : writeln;

        const id = idOf(docId);
        const path = sourcePathOf(docId);
        const had = _documents.doc(docId).formatChoice;
        bool taken; // fresh is the store's: it closes it
        try
        {
            const openTime = MonoTime.currTime - openStart;
            _loadStarted[docId] = openStart; // its load starts anew

            const destroyStart = MonoTime.currTime;
            // The filters the old document had, for the new one
            auto oldUi = _documentUis.get(docId, null);
            const left = oldUi is null ? null : oldUi.filters;
            auto old = _documents.replace(docId, fresh);
            taken = true;
            // The files of the new log are numbered anew: a read of a text of the old one is no one's, and
            // would hold the old log till its end
            _textReads.giveUp(docId);
            _viewListeners.replaced(docId);
            // Whatever fails below, the old one lets its source go (it may share it with the new one)
            bool oldGone;
            scope (exit)
                if (!oldGone && old !is null)
                    old.destroy();
            // The new document starts with new machines; one another holder holds without a tab
            // (opened anew as it asked, ReopenWanted) has none: a tab that joins it later makes them
            const tab = _tabs.has(docId);
            if (tab)
                addDocumentUi(docId);
            const otherRecords = formatChangeOf(had, fresh.formatChoice) == FormatChange.records;
            if (otherRecords)
                // The columns of the tables of this document (and the layout of their host) are those of
                // the old format: the rows of another set of columns would be painted by them
                _viewListeners.columnsChanged(docId);
            // The one rule of the anchors on a reopen: a record number after it may name another
            // message (a file truncated, read by another format), so only Retry keeps them
            const keepAnchors = anchors == AnchorsOnReopen.kept && !otherRecords;
            bool toSave = false; // what is remembered of the file changed
            if (keepAnchors)
                restoreAnchors(docId, path); // before the filters: their pass lists them
            else
                toSave = forgetAnchors(path);
            if (tab)
                restoreCarried(docId, left);
            toSave = rememberFormat(docId) || toSave;
            if (toSave)
                settingsChanged();
            if (old !is null)
                old.destroy();
            oldGone = true;
            const destroyTime = MonoTime.currTime - destroyStart;

            writeln("Reopened document ", id, ": ", path, " (open: ", openTime,
                ", destroy old: ", destroyTime, ")");
            return Replaced("", true);
        }
        catch (Exception e)
        {
            writeln("Reopening failed for ", path, ": ", e.msg);
            if (!taken)
                fresh.destroy(); // nobody else would close it, nor join its indexing
            return Replaced(_catalog.translate(trTextOf(e)), taken);
        }
    }

    /// Closes the tab of the document; its file is marked used now
    void closeTab(int id)
    {
        const docId = findDocument(id);
        if (docId.isValid)
            closeDocument(docId);
    }

    void switchTab(int id)
    {
        const docId = findDocument(id);
        if (docId.isValid)
            _tabs.activate(docId);
    }

    void reorderTab(int id, int targetIndex)
    {
        const docId = findDocument(id);
        if (docId.isValid)
            _tabs.move(docId, targetIndex);
    }

    /// The open documents for the tabs: id, name, path, active, the views shown
    string workspaceInfoJson()
    {
        JSONValue[] docs;
        foreach (docId; _tabs.ids)
        {
            auto ui = _documentUis.get(docId, null);
            const path = _documents.sourcePath(docId);
            docs ~= JSONValue([
                "id": JSONValue(docId.toInt()),
                "name": JSONValue(sourceDisplayName(path)),
                "path": JSONValue(path),
                "active": JSONValue(docId == _tabs.active),
                "mainView": ui is null ? JSONValue(null) : toJson(ui.mainViewShown, &textForUser),
                "searchView": ui is null ? JSONValue(null) : toJson(ui.searchViewShown, &textForUser),
                "stream": ui is null ? JSONValue(null) : ui.streamMark.toJson()
            ]);
        }
        return JSONValue(docs).toString();
    }

    /// Removes a file from the recent list, with what was kept for it (its
    /// filters, its searches). An open file stays: it would be listed again
    /// as soon as it is stamped used. Returns: whether it was removed
    bool removeRecentFile(string path)
    {
        import std.algorithm : canFind;

        if (openPaths().canFind!(p => sameRecentFile(p, path)))
            return false;
        const before = _settings.recentFiles.length;
        _settings.recentFiles = withoutRecentFile(_settings.recentFiles, path);
        if (_settings.recentFiles.length == before)
            return false;
        settingsChanged();
        return true;
    }

    /// Removes a folder from the recent folders; the files of it stay in theirs
    void removeRecentFolder(string folder)
    {
        _settings.recentFolders = ui.recent_folders.withoutRecentFolder(_settings.recentFolders, folder);
        settingsChanged();
    }

    /// The recent folders for the start screen (ui.recent_folders.recentFoldersJson)
    string recentFoldersJson()
    {
        return ui.recent_folders.recentFoldersJson(_settings.recentFolders);
    }

    /// Whether a folder is at `path` on the disk now (a recent folder listed as not found may have come back)
    static bool isFolder(string path)
    {
        return ui.recent_folders.isFolder(path);
    }

    /// Shows a file or a folder in the file manager (utils.file_manager). Returns: "" or why it can't be
    /// (the message of the system, untranslated)
    string showInFolder(string path)
    {
        if (isStreamAddress(path))
            return _catalog.translate(trText("a stream has no folder to show"));
        import utils.archive.archive_path : diskFileOf;

        try
            _showInFolder(diskFileOf(path)); // a file of an archive: the archive
        catch (Exception e)
            return e.msg;
        return "";
    }

    /// Whether `path` is a file on the disk now, not a folder nor a pipe; false too if the disk can't tell. Decides whether
    /// what is dragged over the window is taken
    static bool isFile(string path)
    {
        import utils.archive.archive_path : isFileAt;

        return isFileAt(path);
    }

    /// The recent files for the placeholder, the open ones marked
    string recentFilesJson()
    {
        return ui.app_settings.recentFilesJson(_settings.recentFiles, openPaths(), &_detected.of);
    }

    /// The version of the application, for the About window
    static string appVersion()
    {
        import ui.app_version : built = appVersion;

        return built;
    }

    /// The serial ports of the machine now, for the window that opens a stream: their paths
    string serialPortsJson()
    {
        import utils.serial_port_list : serialPorts;

        return JSONValue(serialPorts()).toString;
    }

    // ── The views ────────────────────────────────────────────────────────────

    /// The columns the tables of `document` show: those of its format as the
    /// layout of the user arranges them (column_layout.layoutKey)
    const(ColumnInfo)[] tableColumns(Document document)
    {
        return _tableColumns.of(document.columns, document.formatInfo, _settings.columnLayouts);
    }

    /// The first filter rule with a color a row of the document matches
    RuleId ruleOf(DocumentId docId, ref const(DocumentItem) item)
    {
        auto ui = _documentUis.get(docId, null);
        return ui is null ? RuleId.init : ui.ruleOf(item.message);
    }

    /// The color "#rrggbb" of the filter rule `rule` of the document, empty if it has none
    string ruleColor(DocumentId docId, RuleId rule)
    {
        auto ui = _documentUis.get(docId, null);
        return ui is null ? "" : ui.ruleColorOf(rule);
    }

    /// What the chips of the search found in the payload of a row of either
    /// view; nothing for a row the search didn't find (DocumentItem.found), so
    /// the rows of the main view it didn't find cost nothing.
    ///
    /// The chips are those of the search the document found the rows by, not of
    /// a search asked for that hasn't started yet. The same filter the indexing
    /// thread searches with: its rules are only read, and a regex keeps the
    /// state of a search out of the filter (utils/text_regex).
    /// @param buffer - where they are written, its length the most of them (a
    /// MatchBuffer for a table row, see maxMatchRanges)
    /// @return the start of `buffer`
    const(MatchRange)[] matchesOf(DocumentId docId, ref const(DocumentItem) item, return scope MatchRange[] buffer)
    {
        if (!item.found)
            return null;
        // null for another filter (none of the chips' searches)
        auto search = cast(const(SearchFilter)) _documents.doc(docId).searchFilter;
        return search is null ? null : search.matchRanges(item.message(), buffer);
    }

    /// The match colors of the chips of the search the document runs (the one `matchesOf` gives the matches of, not a query that
    /// hasn't started yet), by the place of a chip (`MatchRange.chip`): its own color, as the search editor shows it (null: none
    /// told, a chip is colored by its place)
    const(uint)[] searchColors(DocumentId docId)
    {
        auto ui = _documentUis.get(docId, null);
        return ui is null ? null : ui.searchColors.of(_documents.doc(docId).searchFilter);
    }

    /// Sets or clears the anchor of a message. The tables of the document are told here (ViewListener.anchorChanged): the
    /// row of the message looks another way, and may have come into a view or left it; of an anchor the views take later,
    /// they are told that once it is applied. The script hears `onRowMoved` whenever a row came or went, now or then.
    /// Returns: JSON `{"refused": null | "limit" | "unavailable" | "gone" (the
    /// message went with the earlier records of a stream), "stream": <of a
    /// stream>, "max": <the anchor limit>, "full": <no room for another anchor now>, "pending": <the
    /// views take it later>}`; nothing
    /// changes when refused: at the anchor limit, or when the document can't
    /// change (its file is lost). The script writes the text (plural forms of
    /// the limit: trn). The anchors are remembered of the file, as its
    /// filters are (rememberedIn).
    string setAnchor(DocumentId docId, double messageIndex, bool value)
    {
        import domain.anchors : Anchors;

        auto doc = _documents.doc(docId);
        // A number of the script: whole, of a message there can be (a NaN is none of these)
        const whole = messageIndex >= 0 && messageIndex <= uint.max && messageIndex == cast(size_t) messageIndex;
        const change = whole ? doc.setAnchor(cast(size_t) messageIndex, value)
            : AnchorChange(AnchorRefusal.unavailable);
        if (change)
        {
            saveAnchors(docId);
            // Pending: no row came or went yet, but the mark is there already
            tellAnchor(docId, RecordRows(cast(size_t) messageIndex, change.rows.main, change.rows.search));
        }
        JSONValue json = ["full": doc.anchorsFull];
        json["max"] = Anchors.MaxAnchors;
        json["pending"] = change.pending;
        json["stream"] = isStreamAddress(sourcePathOf(docId)); // its refusal is worded so
        final switch (change.refusal)
        {
        case AnchorRefusal.none: json["refused"] = null; break;
        case AnchorRefusal.unavailable: json["refused"] = "unavailable"; break;
        case AnchorRefusal.gone: json["refused"] = "gone"; break;
        case AnchorRefusal.limit: json["refused"] = "limit"; break;
        }
        return json.toString;
    }

    /// The anchors of the document remembered of its file (rememberedIn), if they changed, and its format with them: a guess
    /// is remembered from the first of them to the last (choiceToKeep)
    private void saveAnchors(DocumentId docId)
    {
        const path = sourcePathOf(docId);
        // A capture begins anew at every open of its address: the numbers of its records mean
        // other messages (a document opened anew over the same capture drops them too)
        if (path.length == 0 || isStreamAddress(path))
            return;
        auto anchors = withAnchors(rememberedIn(path), path, _documents.doc(docId).exportAnchors);
        if (anchors == rememberedIn(path))
            return;
        rememberedIn(path) = anchors;
        rememberFormat(docId);
        settingsChanged();
    }

    /// The anchors remembered of the file at `path` are dropped; rememberFormat follows, for a guess was
    /// remembered for them. Returns: whether it had any
    private bool forgetAnchors(string path)
    {
        if (!hasKeptAnchors(path))
            return false;
        rememberedIn(path) = withAnchors(rememberedIn(path), path, null);
        return true;
    }

    /// The document just opened from `path` gets the anchors the file had last time
    private void restoreAnchors(DocumentId docId, string path)
    {
        import std.stdio : writeln;

        if (isStreamAddress(path))
            return; // see saveAnchors
        try
            _documents.doc(docId).importAnchors(savedAnchors(rememberedIn(path), path));
        catch (Exception e)
            writeln("Anchors of ", path, " not restored: ", e.msg);
    }

    /// Cancel pressed in the main view of the document: its machine decides
    /// what it means
    void cancelMainView(DocumentId docId)
    {
        if (auto ui = _documentUis.get(docId, null))
        {
            // The cancelled filter isn't applied: the boxes go back to what the view shows; one that waited for the sort
            // never touched the view, one stopped left it incomplete, built anew, and stopped the search over it: the user
            // cancelled the filter, so the search is asked again
            auto doc = _documents.doc(docId);
            auto search = cast() doc.searchAsked; // the document's own, given back to it
            final switch (ui.pressMainCancel())
            {
            case Document.CancelOutcome.none:
                break;
            case Document.CancelOutcome.dropped:
                filterCommand(docId, (DocumentFilters filters) { filters.restoreShown(); return TrText.init; });
                break;
            case Document.CancelOutcome.stopped:
                filterCommand(docId, (DocumentFilters filters) => filters.restoreShownAndFilter());
                if (search !is null)
                    doc.applySearchFilter(search);
                break;
            }
        }
    }

    // The search whose query the bar shows for the view: the one its results are of, or one stopped (Document.stoppedSearch)
    private static auto searchInBar(Document document)
    {
        const search = document.searchFilter;
        return search is null ? document.stoppedSearch : search;
    }

    /// Cancel pressed in the search view of the document: its machine decides what it means.
    /// Returns: a search that waited for the sort dropped, the query of the search kept, whose results the view shows:
    /// its chips with their colors as the script sends them (`[]` for none), for the bar to take back; "" if nothing
    /// was dropped (a search stopped keeps the query it ran by). The search kept may be one stopped before, whose view
    /// offers to run it again
    string cancelSearchView(DocumentId docId)
    {
        import log_core.search_filter : SearchFilter;
        import ui.search_chips : chipsToJson;

        auto ui = _documentUis.get(docId, null);
        if (ui is null || ui.pressSearchCancel() != Document.CancelOutcome.dropped)
            return "";
        const kept = searchInBar(_documents.doc(docId));
        auto search = cast(const(SearchFilter)) kept;
        auto chips = chipsToJson(search is null ? null : search.chips);
        const colors = ui.searchColors.of(kept);
        foreach (i, ref chip; chips.array)
            chip["color"] = i < colors.length ? colors[i] : cast(uint) i; // a chip not told takes its place
        return chips.toString();
    }

    // ── Search ───────────────────────────────────────────────────────────────

    /// Starts the search for the chips in the document; no chips clear it.
    /// Returns: an error message for the UI, "" if the search was started
    string startChipSearch(DocumentId docId, string chipsJson)
    {
        import log_core.search_filter : SearchFilter;
        import std.stdio : writeln;
        import ui.pinned_searches : pinnedFor;
        import ui.search_chips : queryFromJson;

        writeln("startChipSearch request: ", chipsJson);
        try
        {
            // An invalid regex throws here, before any background work starts
            auto query = queryFromJson(chipsJson);
            const chips = query.chips;
            auto filter = SearchFilter.fromChips(chips);
            if (!docId.isValid)
                return _catalog.translate(trText("the document is not open"));
            auto doc = _documents.doc(docId);
            doc.applySearchFilter(filter); // null clears the search
            if (auto ui = _documentUis.get(docId, null))
                ui.searchColors.told(filter, query.colors, searchInBar(doc)); // the search that runs keeps its own till the new starts
            // the history of the file, remembered as its filters are (the
            // latest query again changes nothing)
            if (filter !is null)
                if (auto path = sourcePathOf(docId))
                {
                    const searches = savedSearches(rememberedIn(path), path);
                    if (searches.length == 0 || searches[0] != chips)
                    {
                        rememberedIn(path) = withSearch(rememberedIn(path), path, chips,
                            _settings.pinnedSearches.pinnedFor(kindOf(doc)));
                        settingsChanged();
                    }
                }
            return "";
        }
        catch (Exception e)
        {
            writeln("Error starting search: ", e.msg);
            return _catalog.translate(trTextOf(e)); // a regex error of the library as it is
        }
    }

    /// What is wrong with the regular expression of a chip, for the engine the search uses.
    /// Returns: the error message (of the engine, as startChipSearch gives it), "" for a valid one
    string checkRegex(string pattern, bool matchCase)
    {
        static import log_core.search_filter;

        return log_core.search_filter.checkRegex(pattern, !matchCase);
    }

    /// The places in the text of a like chip of the values that may be others in a message like it, as JSON (`likeValuesToJson`)
    string likeValuesJson(string text)
    {
        import ui.search_chips : likeValuesToJson;

        return likeValuesToJson(text).toString;
    }

    /// The text of a message for a like chip that finds the ones like it: its payload in one line. Empty for a payload of nothing
    /// but white space, and for a message no view of the document shows (gone with the head of a stream's log)
    string likeTextOf(DocumentId docId, double messageIndex)
    {
        import utils.like_text : lineOf;
        import utils.utf : utf8Of;

        // A number of the script: whole, of a message there can be (a NaN is none of these)
        if (!(messageIndex >= 0 && messageIndex <= uint.max && messageIndex == cast(size_t) messageIndex))
            return null;
        auto doc = _documents.doc(docId);
        // The results may list a message the filter hides: by its anchor
        foreach (view; [doc.mainView, doc.searchView])
        {
            size_t position;
            DocumentItem item;
            if (view.positionOf(cast(size_t) messageIndex, position) && view.fetchItem(position, item)
                && item.realIndex == cast(size_t) messageIndex)
                return utf8Of(lineOf(item.message().payloadText));
        }
        return null;
    }

    /// The formats a log can be opened as by hand, in the order of detection: [{id, name,
    /// shortName}] (the names are the formats' own, not translated)
    string formatsJson() const
    {
        import formats.registry : formatInfos;

        JSONValue[] all;
        foreach (info; formatInfos())
            all ~= JSONValue(["id": info.id, "name": info.name, "shortName": info.shortName]);
        return JSONValue(all).toString();
    }

    /// The numbers the tables say in their headers: {total, filtered, shown, searched, found}, null if the document isn't open:
    /// the messages kept, whether a filter holds some of them back, the rows of the main view, whether there is a search and the rows
    /// of the search view (the anchored messages listed there are counted)
    string viewCountsJson(DocumentId docId)
    {
        if (!sourcePathOf(docId).length)
            return "null";
        auto document = _documents.doc(docId);
        const counts = document.viewCounts;
        return JSONValue([
            "total": JSONValue(counts.total),
            "filtered": JSONValue(counts.filtered),
            "shown": JSONValue(counts.shown),
            "searched": JSONValue(document.searchFilter !is null),
            "found": JSONValue(counts.found),
            "unshown": JSONValue(counts.unshown)
        ]).toString();
    }

    /// What the File Info page shows of the document: {name, path, format, formatId, detectedId, unfit,
    /// bytes, records, firstRecord, openedTrimmed, damaged, descriptions}, null if it isn't open: bytes and records of the
    /// live part, firstRecord the index of the first message left (0 unless the head of a stream's log went),
    /// openedTrimmed: opened anew over a capture whose head had gone (its records count from 0). descriptions: null for a log that
    /// takes none, else {taken, folder, leftOut, choice, read, reading, problem} (Document.descriptions;
    /// choice: those formatChoice names; leftOut and problem translated), "" for none
    string documentInfoJson(DocumentId docId)
    {
        import formats.registry : takesDescriptions;

        const path = sourcePathOf(docId);
        if (!path.length)
            return "null";
        auto document = _documents.doc(docId);
        const format = document.format;
        const live = document.state;
        JSONValue descriptions = null;
        if (takesDescriptions(format))
        {
            const d = document.descriptions;
            descriptions = JSONValue([
                "taken": JSONValue(d.taken),
                "folder": JSONValue(d.folder),
                "leftOut": JSONValue(d.leftOut.empty ? "" : _catalog.translate(d.leftOut)),
                "choice": JSONValue(document.formatChoice.descriptions),
                "read": JSONValue(d.read),
                "reading": JSONValue(d.reading),
                "problem": JSONValue(d.problem.empty ? "" : _catalog.translate(d.problem))
            ]);
        }
        const detected = isStreamAddress(path) ? document.detectedStreamFormat : _detected.of(path);
        return JSONValue([
            "name": JSONValue(sourceDisplayName(path)),
            "path": JSONValue(path),
            "stream": JSONValue(isStreamAddress(path)), // a stream has an address, not a file
            "format": JSONValue(format is null ? "" : format.info.name),
            "formatId": JSONValue(document.formatChoice.id),
            "detectedId": JSONValue(detected.id),
            "unfit": JSONValue(detected.unfit),
            // The live part: the ring of a stream let the head go
            "records": JSONValue(live.records - live.firstRecord),
            "firstRecord": JSONValue(live.firstRecord), // the index of the first message left: Go to Message starts there
            "bytes": JSONValue(live.totalBytes - live.head),
            // A log opened anew over a capture whose head went counts its records from 0
            "openedTrimmed": JSONValue(live.openedTrimmed),
            "damaged": JSONValue(live.damaged), // read whole, its bytes not those archived
            "descriptions": descriptions
        ]).toString();
    }

    /// The views of the document are to show its records by time (Document.startTimeSort); nothing if it isn't open
    /// or the session is closing
    void startTimeSort(DocumentId docId)
    {
        if (auto document = orderedDocument(docId))
            document.startTimeSort();
    }

    /// The views of the document are to show its records in the order of the file (Document.showFileOrder)
    void showFileOrder(DocumentId docId)
    {
        if (auto document = orderedDocument(docId))
            document.showFileOrder();
    }

    /// The change of the order of the document's views asked for is given up (Document.cancelOrderChange): also the
    /// one back to the order of the file
    void cancelOrderChange(DocumentId docId)
    {
        if (auto document = orderedDocument(docId))
            document.cancelOrderChange();
    }

    /// A table of the document's views holds a press (Document.holdMerges): the tables drawn by D tell it as they
    /// capture the mouse (ui/log_table PressHold). Also while the window closes, so that the holds and the lets go pair.
    /// Returns: the document held, for tableLetsGo (the null document if none is open: it holds nothing)
    Document tableHolds(DocumentId docId)
    {
        auto document = _documents.doc(docId);
        if (document !is null)
            document.holdMerges();
        return document;
    }

    /// The press of tableHolds on the document `docId` is let go (Document.releaseMerges). `held` is what tableHolds gave
    /// (null: none), maybe destroyed by now (its tab closed, or another opened anew in its place, which held nothing): it is
    /// only compared with the document `docId` is now, and asked nothing unless it is that one
    void tableLetsGo(DocumentId docId, Document held)
    {
        if (held !is null && held is _documents.doc(docId))
            held.releaseMerges();
    }

    /// The order of the document's views and the change of it under way (ui.order_json.stateJson), null if
    /// it isn't open or the window closes. Its end comes as onOrderChangeEnded
    string orderStateJson(DocumentId docId)
    {
        import ui.order_json : stateJson;

        auto doc = orderedDocument(docId);
        return doc is null ? "null" : stateJson(doc.orderState); // closing too: the strip of a change stops
    }

    // The document `docId` whose order is asked: null if it isn't open, or the session closes (a poll of the strip of a
    // change, time-sort.js OrderWatch, may come while the window closes)
    private Document orderedDocument(DocumentId docId)
    {
        return _closing || !sourcePathOf(docId).length ? null : _documents.doc(docId);
    }

    /// The time range of the log of the document as File Info shows it: {from, to, ms} of
    /// row_cells.timeRangeTexts, null if it isn't open or the range isn't known (domain.time_search.timeFactsOf),
    /// and `inOrder` after them while the summary tells it, or a sort found the records in order (the one fact of
    /// OrderUnavailable.alreadyByTime): whether the times of the log never go back
    /// (absent while not told: the log loads and no record that goes back is found yet, or the summary is far
    /// behind it). The passes of a file build its time summary as they load it; onFileInfoChanged tells each one
    /// that changed it (TimeSummaryChanged), and an order found by a sort (tellOrder). While the log
    /// loads, or once its source is lost, by the blocks of the summary alone. `order` and `zone`: of the dates,
    /// as the log tables write them
    string timeRangeJson(DocumentId docId, DateOrder order, immutable TimeZone zone)
    {
        import domain.document : OrderUnavailable;
        import domain.time_search : FactsBy, TimeFacts, timeFactsOf, TimeOrder;
        import ui.row_cells : timeRangeTexts;

        if (!sourcePathOf(docId).length)
            return "null";
        auto document = _documents.doc(docId);
        TimeFacts facts;
        {
            auto lease = document.leaseRecords();
            // By the blocks alone while the log loads: each step of the load asks again (updateFileInfo)
            const lost = document.sourceLost;
            const by = lost ? FactsBy.allBlocks : document.state.loaded ? FactsBy.records : FactsBy.blocksSoFar;
            if (!timeFactsOf(lease.records, by, facts))
                return "null";
        }
        const texts = timeRangeTexts(facts.range, zone, order);
        auto answer = JSONValue(["from": JSONValue(texts.from), "to": JSONValue(texts.to), "ms": JSONValue(texts.ms)]);
        // the one fact the menu and the sort marks read too, a sort may have found it (OrderUnavailable.alreadyByTime)
        const timesOrder = facts.order == TimeOrder.notInOrder ? facts.order
            : facts.orderKnown(document.orderState.unavailable == OrderUnavailable.alreadyByTime);
        if (timesOrder == TimeOrder.inOrder || timesOrder == TimeOrder.notInOrder)
            answer["inOrder"] = JSONValue(timesOrder == TimeOrder.inOrder);
        return answer.toString();
    }

    /// Reads the descriptions at `path` (a FIBEX file or folder) for the document, in the
    /// background (Document.loadDescriptions): the File Info is told how the read goes.
    /// Returns: "" or why it can't be (not open, a log that takes none)
    string loadDescriptions(DocumentId docId, string path)
    {
        import formats.registry : takesDescriptions;

        if (!sourcePathOf(docId).length)
            return _catalog.translate(trText("the document is not open"));
        auto document = _documents.doc(docId);
        if (!takesDescriptions(document.format))
            return _catalog.translate(trText("this log can't be decoded by a FIBEX"));
        document.loadDescriptions(path);
        return "";
    }

    /// Drops the descriptions of the document. Returns: "" or why it can't be
    string unloadDescriptions(DocumentId docId)
    {
        return loadDescriptions(docId, "");
    }

    /// The files sent in the log of the document (Document.attachments): [{id, name, date,
    /// size, packets, received, inTurn, state, record, lastRecord, serial, error, osError, type, kind
    /// (utils/file_type: "image", "text", ...), ext (of its name, a compound one whole), preview (the
    /// address of a picture, ui/attachment_url; "" for none)}],
    /// [] if it isn't open. state: "sending", "complete", "incomplete", "failed"; serial null
    /// if unknown; record: the index of the message that opened the transfer, lastRecord: of
    /// the last message it took, as a table's rowOf takes them (not rows of the main view: a
    /// filter hides rows)
    string attachmentsJson(DocumentId docId)
    {
        import std.conv : to;

        if (!sourcePathOf(docId).length)
            return "[]";
        JSONValue[] list;
        foreach (a; _documents.doc(docId).attachments)
            list ~= JSONValue([
                "id": JSONValue(a.id),
                // Texts of the log, shown in the DOM: safe there (ui/dom_text)
                "name": JSONValue(safeForDom(a.name)),
                "date": JSONValue(safeForDom(a.date)),
                "size": JSONValue(a.size),
                "packets": JSONValue(a.packets),
                "received": JSONValue(a.received),
                "inTurn": JSONValue(a.inTurn),
                "state": JSONValue(a.state.to!string),
                "record": JSONValue(a.record),
                "lastRecord": JSONValue(a.lastRecord),
                "serial": a.hasSerial ? JSONValue(a.serial) : JSONValue(null),
                "error": JSONValue(a.error),
                "osError": JSONValue(a.osError),
                "type": JSONValue(a.type.id),
                "kind": JSONValue(a.type.kind.to!string),
                "ext": JSONValue(a.type.extension),
                // A picture of which something came: the address it is loaded by, anew when its state changes
                "preview": JSONValue(a.type.kind == FileKind.image && a.inTurn > 0
                    ? attachmentUrl(idOf(docId), _documents.generation(docId), a.id, a.state.to!string) : ""),
            ]);
        return JSONValue(list).toString();
    }

    /// The bytes of the picture at `url` (ui/attachment_url: the list gives it, MainWindow.onLoadData
    /// asks): the whole file, read now on the calling thread. Null if the address names no file: of
    /// no document open, of a log opened anew since (its files are numbered anew), a file that can't
    /// be opened or read (told by nothing: the picture is not shown)
    immutable(ubyte)[] attachmentBytesOfUrl(string url)
    {
        import domain.attachments : readAttachment;
        import ui.attachment_url : AttachmentUrl, parseAttachmentUrl;

        AttachmentUrl named;
        if (!parseAttachmentUrl(url, named))
            return null;
        const docId = findDocument(named.docId);
        if (!sourcePathOf(docId).length || _documents.generation(docId) != named.generation)
            return null;
        try
            return cast(immutable) readAttachment(_documents.doc(docId).openAttachment(named.id), size_t.max);
        catch (TrTextException)
            return null;
    }

    /// Starts reading the text of the attachment `id` of the document in the background, as the File
    /// Info page shows it and copies it (ui/attachment_text: the whole file, no limit, safe for the
    /// DOM). onAttachmentText tells its end: {read} and the text apart, or {read, error} for the user.
    /// One read a document (ui/attachment_text_reads): this one gives the one before up, which is never
    /// told; so do the tab of the document closing and its log opened anew.
    /// Returns: {read}, the number its end carries, or {error}: why it can't start
    string startAttachmentText(DocumentId docId, size_t id)
    {
        string refused(TrText reason)
        {
            return JSONValue(["error": _catalog.translate(reason)]).toString();
        }

        if (!sourcePathOf(docId).length)
            return refused(trText("the document is not open"));
        _textReads.giveUp(docId); // even if this one can't start: the script waits for this one now
        try
            return JSONValue(["read": _textReads.start(docId, _documents.doc(docId).openAttachment(id))]).toString();
        catch (TrTextException e)
            return refused(trTextOf(e));
        catch (Exception e) // its thread didn't start, a bug: said, never thrown at the script
        {
            import std.stdio : writeln;

            writeln("Reading the text of a file failed to start: ", e.msg);
            return refused(trText("an internal error"));
        }
    }

    /// Starts saving the attachment `id` of the document to the file `path` in the background
    /// (ui/attachment_saves): the script is told its progress (onAttachmentSaveProgress, {id,
    /// written, packets}) and its end (onAttachmentSaved, {id, path, error, cancelled, missingBytes}). The file
    /// is opened now (Document.openAttachment): the save goes on after its document is closed or
    /// opened anew. One save at a time in the application.
    /// Returns: why it can't start, "" if it did
    string startSaveAttachment(DocumentId docId, size_t id, string path)
    {
        TrText refused(TrText reason)
        {
            return trText("Can't save the file: {reason}", "reason", reason);
        }

        if (!sourcePathOf(docId).length)
            return _catalog.translate(refused(trText("the document is not open")));
        if (_saves.busy)
            return _catalog.translate(refused(trText("another file is being saved")));
        try
            _saves.start(docId, id, path, _documents.doc(docId).openAttachment(id));
        catch (TrTextException e)
            return _catalog.translate(refused(trTextOf(e)));
        catch (Exception e) // its thread didn't start, a bug: said, never thrown at the script
        {
            import std.stdio : writeln;

            writeln("Saving a file failed to start: ", e.msg);
            return _catalog.translate(refused(trText("an internal error")));
        }
        return "";
    }

    /// Stops the save running at its next packet: what it wrote is removed, the script is told
    /// it was cancelled
    void cancelAttachmentSave()
    {
        _saves.cancel();
    }

    /// The queries of the document to search by again: {"pinned": [[chips]], "searched": [[chips]], "canPin", "pinnedMax"}. The pinned
    /// ones are of the logs of its kind (ui.pinned_searches), in the order pinned; those searched are of its file (its history), the latest
    /// first, without those pinned. canPin: a query can be pinned and unpinned, its kind is known for good (KnownFormat.forGood).
    /// pinnedMax: with so many pinned no other one can be
    string searchHistoryJson(DocumentId docId)
    {
        import std.algorithm : canFind, filter;
        import std.array : array;
        import ui.pinned_searches : pinnedFor, pinnedSearchesMax;
        import ui.search_chips : queriesToJson;

        const(SearchChip[])[] pinned, searched;
        auto document = _documents.doc(docId);
        const open = (docId in _documentUis) !is null; // the store gives an empty document for one that isn't
        if (open)
            pinned = _settings.pinnedSearches.pinnedFor(kindOf(document));
        if (auto path = sourcePathOf(docId))
            searched = savedSearches(rememberedIn(path), path).filter!(q => !pinned.canFind(q)).array;
        return JSONValue(["pinned": queriesToJson(pinned), "searched": queriesToJson(searched),
            "canPin": JSONValue(open && document.knownFormat.forGood), "pinnedMax": JSONValue(pinnedSearchesMax)]).toString();
    }

    /// Pins a query (its chips as JSON) for the logs of the kind of the document, or unpins it: then it is in the history of
    /// the file, on top if it was not searched there (the oldest one of a full history goes then). Neither while the kind is not known for good:
    /// a query pinned would be lost from the log once more lines tell another, one unpinned couldn't be pinned back.
    /// Nor is one pinned over pinnedSearchesMax. Returns: whether the query is pinned, or unpinned, as asked
    bool setSearchPinned(DocumentId docId, string chipsJson, bool pinned)
    {
        import std.algorithm : canFind;
        import ui.pinned_searches : pinnedFor, pinnedSearchesMax, withoutPinned, withPinned;
        import ui.search_chips : queryOrNone;

        const query = queryOrNone(chipsJson);
        if (docId !in _documentUis || query is null)
            return false;
        auto document = _documents.doc(docId);
        const key = kindOf(document);
        const there = _settings.pinnedSearches.pinnedFor(key);
        if (pinned == there.canFind(query))
            return true;
        if (!document.knownFormat.forGood || (pinned && there.length >= pinnedSearchesMax))
            return false;
        if (pinned)
            _settings.pinnedSearches = withPinned(_settings.pinnedSearches, key, query);
        else
        {
            _settings.pinnedSearches = withoutPinned(_settings.pinnedSearches, key, query);
            if (auto path = sourcePathOf(docId))
                if (!savedSearches(rememberedIn(path), path).canFind(query))
                    rememberedIn(path) = withSearch(rememberedIn(path), path, query, _settings.pinnedSearches.pinnedFor(key));
        }
        settingsChanged();
        return true;
    }

    /// What the queries pinned for the logs of the kind of `document` are kept by: as the layout of its columns
    private static string kindOf(Document document)
    {
        import log_core.column_layout : layoutKey;

        return layoutKey(document.formatInfo, document.columns);
    }

    /// Removes a query (its chips as JSON) from the search history of the file
    /// of the document. Returns: whether it is not there now: one gone before (a full
    /// history lets the oldest go) is as removed
    bool removeSearch(DocumentId docId, string chipsJson)
    {
        import std.algorithm : canFind;
        import ui.search_chips : queryOrNone;

        auto path = sourcePathOf(docId);
        const query = queryOrNone(chipsJson);
        if (!path || query is null)
            return false;
        if (!savedSearches(rememberedIn(path), path).canFind(query))
            return true;
        rememberedIn(path) = withoutSearch(rememberedIn(path), path, query);
        settingsChanged();
        return true;
    }

    // ── Filters ──────────────────────────────────────────────────────────────

    /// The filter sets of the document, null if it isn't open
    DocumentFilters filters(DocumentId docId)
    {
        auto ui = _documentUis.get(docId, null);
        return ui is null ? null : ui.filters;
    }

    /// The records of the document summed up, for its File Info page, as ui/log_statistics_json writes them, "null" if it isn't open or
    /// has nothing to tell. LogStatisticsChanged, the progress and the end of the load are told as a change of the file info
    string logStatisticsJson(DocumentId docId)
    {
        import ui.log_statistics_json : logStatisticsJson;

        auto filters = filters(docId);
        if (filters is null)
            return "null";
        auto document = _documents.doc(docId);
        return logStatisticsJson(document.statistics, document.state, filters.columns, filters.quick);
    }

    /// The File Info page of the document is shown, its records are to be counted for the statistics (Document.wantStatistics), or no more
    void wantStatistics(DocumentId docId, bool wanted)
    {
        if (docId in _documentUis)
            _documents.doc(docId).wantStatistics(wanted);
    }

    /// Runs a command on the filters of the document; the sets and the quick filters are remembered
    /// of its file (rememberedIn) when it changed them (they are copies, see
    /// DocumentFilters), also with a note (what a loaded .dlf lost), and the script is told (onFiltersChanged).
    /// Returns: its message for the user (an error, a note) in the language of the interface, ""
    /// if none
    string filterCommand(DocumentId docId, scope TrText delegate(DocumentFilters) command)
    {
        auto filters = filters(docId);
        if (filters is null)
            return "";
        const before = filters.saved();
        const quickBefore = filters.quick; // a cancel may take the levels off the view and leave them saved
        const message = textForUser(command(filters));
        if (filters.saved() != before || filters.quick != quickBefore)
        {
            if (auto path = sourcePathOf(docId))
                rememberedIn(path) = withFilters(rememberedIn(path), path, filters.saved());
            settingsChanged();
            _scriptCalls ~= ScriptCall("onFiltersChanged", idOf(docId)); // each place that shows them, whichever changed them
            _viewListeners.rulesChanged(docId); // a row may match another rule now, of another color, though the view is not filtered again
        }
        return message;
    }

    // ── Menu ─────────────────────────────────────────────────────────────────

    /// The window has `menu` (that of the host platform until told)
    void showMenu(WindowMenu menu)
    {
        _menu = menu;
    }

    /// The bottom panel of the documents is shown (`shown`) or collapsed: the menu labels its
    /// command by it (the script tells it, as it keeps the panel)
    void setBottomPanelShown(bool shown)
    {
        _menuState.bottomPanelShown = shown;
    }

    /// A document is on the screen (`shown`), or the start screen or the New Tab: the menu lets choose its
    /// commands of a document by it (the script tells it, as it keeps what is shown)
    void setDocumentShown(bool shown)
    {
        _menuState.documentShown = shown;
    }

    /// The menu of the window for the script (ui.app_menu.windowMenuJson)
    string menuJson()
    {
        import ui.app_menu : windowMenuJson;

        return windowMenuJson(_menu, &_catalog.translate, _menuState);
    }

    // ── Translations ─────────────────────────────────────────────────────────

    /// The translations of the interface are the catalogs of `files`
    /// (resources/i18n/translations)
    void useTranslations(const CatalogFile[] files)
    {
        _translations = findTranslations(files);
    }

    /// Whether the languages offered end with the pseudo locale: to look for texts not translated
    void offerPseudoLocale(bool offer)
    {
        _offerPseudo = offer;
    }

    /// The files to open once the window is up (OPEN_AT_START): `paths` one per line. Not the
    /// path separator of PATH: a ':' is common in the names of logs (a time), and a single file
    /// needs no separator at all.
    void openAtStart(string paths)
    {
        import std.algorithm : filter;
        import std.array : array;
        import std.string : lineSplitter;

        _startFiles = paths.lineSplitter.filter!(path => path.length > 0).array;
    }

    /// The files to open at start, as `openAtStart` was told: a JSON array of paths
    string startFilesJson()
    {
        import std.json : JSONValue;

        return JSONValue(_startFiles).toString();
    }

    /// The languages there are translations to: [{"locale", "name"}], the pseudo locale last if
    /// offered
    string languagesJson()
    {
        import ui.translations : pseudoLocale;

        auto languages = _translations.dup;
        if (_offerPseudo)
            languages ~= Translation(pseudoLocale, "Pseudo (for testing)");
        return catalogLanguagesJson(languages);
    }

    /// The texts of the session (the menu, the errors) are in the language `requested` (a BCP 47
    /// tag) from now on: in the catalog it takes, english if none (the pseudo locale too: only
    /// the script pseudoizes, its own texts).
    /// Returns: the text of that catalog for the script, null if none
    string useLanguage(string requested)
    {
        const text = catalogTranslationJson(_translations, requested);
        _catalog = parseCatalog(text);
        return text;
    }

    /// `t` in the language of the interface: a text for the user the session answers with
    string textForUser(const TrText t) @safe
    {
        return _catalog.translate(t);
    }

    /// The menu of the window on `platform`, in the language of the interface
    MenuItem[] menuBar(MenuPlatform platform)
    {
        import ui.app_menu : appMenu;

        return appMenu(platform, &_catalog.translate, _menuState);
    }

    // ── The MCP server ───────────────────────────────────────────────────────

    /// The MCP server of the window, run as the settings say (the MCP section of Settings)
    /// @param debugBuild - the server is on in a debug build unless the settings say
    void setMcpControl(McpControl mcp, bool debugBuild)
    {
        _mcp = mcp;
        _mcpDebugBuild = debugBuild;
        if (mcp !is null)
            mcp.shareFrom(new SharedTabs(this));
    }

    /// Where the records selected in a tab come from: its log tables, asked as the AI clients
    /// read the tabs shared, for `max` intervals of records of each at most
    void setRowsSelected(PickedRecords[] delegate(int docId, size_t max) rowsSelected)
    {
        _rowsSelected = rowsSelected;
    }

    /// The state of the app is shared with the AI clients while `on`: on from the start, never
    /// saved; the MCP Server page has no switch any more (docs/backlog.md)
    void setMcpSharing(bool on)
    {
        if (_mcp !is null)
            _mcp.share(on);
    }

    /// The tabs as the user shares them with the AI clients: in their order, their filters,
    /// search and the first `selected` intervals of the records selected (the tables asked for each tab; 0: none)
    McpTab[] sharedTabs(size_t selected)
    {
        import log_core.search_filter : SearchFilter;

        McpTab[] all;
        foreach (docId; _tabs.ids)
        {
            auto doc = _documents.doc(docId);
            auto tab = McpTab(cast(uint) docId.toInt, sourcePathOf(docId), docId == _tabs.active);
            if (auto ui = _documentUis.get(docId, null))
                tab.filters = ui.filters.filteringSets; // copies, read on another thread: the rules change here
            if (auto search = cast(const(SearchFilter)) doc.searchFilter)
                tab.search = search.chips;
            if (selected)
                tab.selection = selectedOf(docId, selected);
            all ~= tab;
        }
        return all;
    }

    /// @brief The records selected in the tab of the document `id`, `max` intervals at most: its tables walk the rows
    ///   of those only
    /// @returns false if there is no such tab
    bool sharedSelection(uint id, size_t max, out McpSelection part)
    {
        foreach (docId; _tabs.ids)
            if (docId.toInt == id)
            {
                part = selectedOf(docId, max);
                return true;
            }
        return false;
    }

    private McpSelection selectedOf(DocumentId docId, size_t max)
    {
        return selectedRecords(_rowsSelected is null ? null : _rowsSelected(idOf(docId), max), max);
    }

    // The tabs of the session as McpTabs
    private static final class SharedTabs : McpTabs
    {
        private AppSession _session;

        this(AppSession session)
        {
            _session = session;
        }

        McpTab[] tabs(size_t selected)
        {
            return _session.sharedTabs(selected);
        }

        bool selection(uint id, size_t max, out McpSelection part)
        {
            return _session.sharedSelection(id, max, part);
        }
    }

    /// The MCP section of the Settings dialog (ui/mcp_json settingsJson); before the server is given its state is off
    string mcpSettingsJson()
    {
        import ui.mcp_json : settingsJson;

        return settingsJson(mcpServerShown());
    }

    /// The MCP page but its findings, results and journal (ui/mcp_json pageJson). Before the server is given
    /// (setMcpControl; the page is loaded earlier) it is off, with nothing
    string mcpStateJson()
    {
        import ui.mcp_json : pageJson, PageShown;

        auto page = PageShown(mcpServerShown());
        if (_mcp !is null)
        {
            page.logs = _mcp.heldLogs();
            page.investigations = _mcp.investigations();
            page.journalRevision = _mcp.journalRevision();
            page.resultsRevision = _mcp.resultsRevision();
        }
        return pageJson(page);
    }

    // The server with its settings, as Settings and the page show it; its state off before it is given
    private ServerShown mcpServerShown()
    {
        import std.parallelism : totalCPUs;

        auto shown = ServerShown(_settings.mcp, mcpEnabled(_settings.mcp, _mcpDebugBuild), totalCPUs);
        if (_mcp !is null)
        {
            shown.state = _mcp.state();
            shown.error = shown.state.failure.empty ? "" : _catalog.translate(shown.state.failure);
        }
        return shown;
    }

    /// The journal of the calls of the MCP server, of every client (ui/mcp_json journalJson), for its page. Apart from
    /// mcpStateJson: with the code of its calls it is up to megabytes, so the page asks only while it is shown and
    /// only once its revision (mcpStateJson "journal") changed
    string mcpJournalJson()
    {
        import ui.mcp_json : journalJson;

        return journalJson(_mcp !is null ? _mcp.journal() : null);
    }

    /// The results of the investigations of the MCP server for its page (ui/mcp_json resultsJson), asked only once their
    /// revision (mcpStateJson "results") changed
    string mcpResultsJson()
    {
        import ui.mcp_json : resultsJson;

        return resultsJson(_mcp !is null ? _mcp.results() : null);
    }

    /// Closes the MCP investigation `name` as the user asks (McpControl.closeInvestigation): onMcpChanged tells once
    /// it is. Returns: false while no server runs
    bool closeMcpInvestigation(string name)
    {
        return _mcp !is null && _mcp.closeInvestigation(name);
    }

    /// The findings of the MCP server, of every session, for its page, each with where it leads now (ui/mcp_json
    /// findingsJson). Apart from mcpStateJson, asked on each change of the server: the file of each
    /// finding is looked at, so the page asks only while it is shown
    string mcpFindingsJson()
    {
        import ui.mcp_json : findingsJson, FindingShown;
        import utils.file_stamp : FileStamp;

        FindingShown[] shown;
        FileStamp[string] stamps; // each file looked at once
        foreach (f; _mcp !is null ? _mcp.findings() : null)
        {
            auto now = f.path in stamps;
            if (now is null)
            {
                stamps[f.path] = sourceStamp(f.path);
                now = f.path in stamps;
            }
            const jump = findingJumpOf(f, *now);
            shown ~= FindingShown(f, jump, firstRecordOf(f, jump));
        }
        return findingsJson(shown);
    }

    /// Goes to the finding `id` of the MCP server: shows the tab of its log, or opens
    /// its file in the finding's format (a stream is never opened by it). Returns: {"docId"}, the document that
    /// has it (which of its records to go to the script knows: the range pressed),
    /// {"refused": FindingJump, or "gone": no such finding} if it leads nowhere, {"failure":
    /// {"path", "error"}} if its file can't be opened
    string goToMcpFinding(int id)
    {
        import std.conv : to;
        import std.json : parseJSON;

        if (_mcp is null)
            return `{"refused": "gone"}`;
        foreach (f; _mcp.findings())
        {
            if (f.id != id)
                continue;
            const jump = findingJumpOf(f, sourceStamp(f.path));
            if (jump != FindingJump.tab && jump != FindingJump.open)
                return JSONValue(["refused": jump.to!string]).toString;
            DocumentId docId;
            // The tab of its document: of a stream never another connection, of a file though it grew since
            if (isStreamAddress(f.path) || showsReadingOf(f))
            {
                docId = DocumentId(f.log);
                showTab(docId);
            }
            else
            {
                const opened = openFile(f.path, f.choice); // the tab of the same reading, if there is one
                if (!opened.docId.isValid)
                    return JSONValue(["failure": parseJSON(opened.failureJson)]).toString;
                docId = opened.docId;
            }
            return JSONValue(["docId": idOf(docId)]).toString;
        }
        return `{"refused": "gone"}`;
    }

    // The first record left of the stream the finding `f` leads to (`jump`); 0 of a file: it has each
    private size_t firstRecordOf(in McpFinding f, FindingJump jump)
    {
        return jump == FindingJump.tab && isStreamAddress(f.path) ? _documents.doc(DocumentId(f.log)).state.firstRecord : 0;
    }

    // Where the finding `f` leads, its file being `now`
    private auto findingJumpOf(in McpFinding f, in FileStamp now)
    {
        import ui.finding_jump : findingJump, streamJump;

        if (isStreamAddress(f.path))
        {
            const id = DocumentId(f.log);
            const shown = _tabs.has(id);
            return streamJump(f.generation, shown ? _documents.generation(id) : 0, f.records[$ - 1].last,
                shown ? _documents.doc(id).state.firstRecord : 0);
        }
        const sameReading = showsReadingOf(f);
        const tab = sameReading ? DocumentId(f.log)
            : _documents.findBySourcePath(f.path, (DocumentId id) => _tabs.has(id));
        const choice = tab.isValid ? _documents.doc(tab).formatChoice : FormatChoice.init;
        // The file may be opened since by the variant its lines have now: the same numbers
        return findingJump(f.stamp, now, inVariantOf(f.choice, choice), tab.isValid ? &choice : null, sameReading);
    }

    // Whether a tab shows the document of the finding `f` as it was read when the finding was added
    private bool showsReadingOf(in McpFinding f)
    {
        const id = DocumentId(f.log);
        return _tabs.has(id) && _documents.generation(id) == f.generation;
    }

    /// The commands that connect a client to the server on `port` with `token`, saved or not (ui/mcp_json connectJson);
    /// "{}" for a number that is no port, and before the server is given
    string mcpConnectJson(int port, string token)
    {
        import ui.mcp_json : connectJson;

        return _mcp !is null && port >= 1 && port <= ushort.max
            ? connectJson(_mcp.commandsFor(cast(ushort) port, token)) : "{}";
    }

    /// Why the server can't listen on `port`: translated, "" if it can
    string checkMcpPort(int port)
    {
        if (port < 1 || port > ushort.max)
            return _catalog.translate(trText("Use a port from 1024 to 65535"));
        const why = _mcp !is null ? _mcp.checkPort(cast(ushort) port) : TrText.init;
        return why.text.length ? _catalog.translate(why) : "";
    }

    /// A new token of the server, for the Settings dialog: kept only once saved. Unused for
    /// now: Settings shows no token (HTTP clients aren't offered)
    string newMcpToken()
    {
        import utils.secure_random : secureRandomId;

        return secureRandomId();
    }

    /// Saved by the Settings dialog: the MCP section (as mcpSettingsJson gives it, "enabled" a
    /// bool). Applied to the server (restarted only if needed) and written; whether it is on
    /// stays "as the build says" while that is what was chosen. Turned on without a token, it
    /// gets one
    void setMcpSettings(string json)
    {
        import std.json : JSONException, parseJSON;

        McpSettings chosen;
        try
            chosen = mcpFromJson(parseJSON(json));
        catch (JSONException)
            return;
        auto byBuild = chosen;
        byBuild.enabled = McpEnabled.byBuild;
        if (_settings.mcp.enabled == McpEnabled.byBuild && mcpEnabled(byBuild, _mcpDebugBuild) == mcpEnabled(chosen, _mcpDebugBuild))
            chosen.enabled = McpEnabled.byBuild;
        _settings.mcp = chosen;
        ensureMcpToken(_settings, _mcpDebugBuild);
        settingsChanged();
        if (_mcp !is null)
            _mcp.apply(_settings.mcp);
    }

    // ── Columns ──────────────────────────────────────────────────────────────

    /// The Columns section of the Settings dialog, the format of the active document first
    string columnSettingsJson()
    {
        return ui.app_settings.columnSettingsJson(_settings.columnLayouts, currentFormat);
    }

    private CurrentFormat currentFormat()
    {
        import ui.column_samples : columnSamples;

        auto document = _documents.doc(_tabs.active);
        auto current = CurrentFormat(document.formatInfo, document.columns);
        if (current.info.columnsByLog && !document.sourceLost)
        {
            auto lease = document.leaseRecords();
            current.samples = columnSamples(lease.records, current.columns);
        }
        return current;
    }

    /// Saved by the Settings dialog: as withColumnLayouts reads it
    void setColumnLayouts(string json)
    {
        _settings.columnLayouts = withColumnLayouts(_settings.columnLayouts, json);
        _tableColumns.reset(); // arranged again
        tellColumnsChanged();
        settingsChanged();
    }

    // ── Inside ───────────────────────────────────────────────────────────────

    /// Feeds document events to the machines of the documents
    private void subscribeToDocumentEvents()
    {
        import std.stdio : writeln;

        auto events = _documents.events;
        events.subscribe((const DocumentEvent!OperationStarted e) {
            writeln("Operation ", e.event.operation, " started, doc ", e.docId.toInt());
            processDocumentEvent(e.docId, e.event);
        });
        events.subscribe((const DocumentEvent!OperationWaits e) {
            processDocumentEvent(e.docId, e.event);
        });
        events.subscribe((const DocumentEvent!OperationProgress e) {
            processDocumentEvent(e.docId, e.event);
            // File Info shows the wait for the load: also while the main view says nothing of it (its filter failed)
            if (e.event.has(Document.Operation.BuildOffsetIndex))
                if (auto ui = _documentUis.get(e.docId, null))
                    ui.fileInfoChanged = true;
        });
        events.subscribe((const DocumentEvent!ContentGrown e) {
            processDocumentEvent(e.docId, e.event);
        });
        // The records shown in another order (a sort by time, or records merged into it): both views are new content
        events.subscribe((const DocumentEvent!OrderReplaced e) {
            processDocumentEvent(e.docId, e.event);
        });
        // The order shown, asked or offered: told to the tables after the views of the round
        events.subscribe((const DocumentEvent!OrderStateChanged e) {
            if (auto ui = _documentUis.get(e.docId, null))
                ui.orderChanged = true;
        });
        events.subscribe((const DocumentEvent!ReopenWanted e) {
            _reopen ~= Reopening(e.docId, e.event.told);
            // Another log now (truncated by a rotation, or told by its first bytes): the messages
            // anchored are gone, also for Retry if it can't be opened anew
            if (auto path = sourcePathOf(e.docId))
                if (forgetAnchors(path))
                {
                    rememberFormat(e.docId);
                    settingsChanged();
                }
        });
        events.subscribe((const DocumentEvent!BetterFormatFound e) {
            _better ~= BetterFormat(e.docId, e.event.choice);
        });
        // A change of the order ended: the script is told, onOrderChangeEnded(docId, end) (ui.order_json.orderChangeEndJson)
        events.subscribe((const DocumentEvent!OrderChangeEnded e) {
            import ui.order_json : orderChangeEndJson;

            _scriptCalls ~= ScriptCall("onOrderChangeEnded", idOf(e.docId), orderChangeEndJson(e.event.end));
        });
        // An anchor taken while a pass ran: the tables follow the rows it changed at once, before the views of the round
        events.subscribe((const DocumentEvent!AnchorApplied e) {
            tellAnchor(e.docId, e.event.rows);
        });
        // The text of the last message grew: likewise, before the views of the round
        events.subscribe((const DocumentEvent!TextGrown e) {
            _viewListeners.textGrown(e.docId, e.event);
            if (e.event.moved)
                _scriptCalls ~= ScriptCall("onRowMoved", idOf(e.docId));
        });
        // Why a stream shows no record: a state of its main view, said over the empty table
        events.subscribe((const DocumentEvent!StreamWaitChanged e) {
            processDocumentEvent(e.docId, e.event);
        });
        // The mark of a stream's tab
        events.subscribe((const DocumentEvent!StreamStatusChanged e) {
            processDocumentEvent(e.docId, e.event);
        });
        events.subscribe((const DocumentEvent!AttachmentsChanged e) {
            if (auto ui = _documentUis.get(e.docId, null))
                ui.attachmentsChanged = true;
        });
        // The choice to open the file with again: remembered of the file (rememberedIn), in place
        events.subscribe((const DocumentEvent!FormatReplaced e) {
            // The same choice taken again (a FIBEX read at the open, read anew): nothing to write
            if (rememberFormat(e.docId))
                settingsChanged();
            if (auto ui = _documentUis.get(e.docId, null))
                ui.fileInfoChanged = true;
        });
        events.subscribe((const DocumentEvent!DescriptionsChanged e) {
            if (auto ui = _documentUis.get(e.docId, null))
                ui.fileInfoChanged = true;
        });
        // Its time range (timeRangeJson) may be wider or known now, or known by the records alone (a summary of no use)
        events.subscribe((const DocumentEvent!TimeSummaryChanged e) {
            if (auto ui = _documentUis.get(e.docId, null))
                ui.fileInfoChanged = true;
        });
        events.subscribe((const DocumentEvent!LogStatisticsChanged e) {
            if (auto ui = _documentUis.get(e.docId, null))
                ui.fileInfoChanged = true;
        });
        // The ring let the head of a stream's log go: its tables hear it at once, before the views shown of the round (each view
        // begins at its first now), and File Info shows the live part
        events.subscribe((const DocumentEvent!HeadTrimmed e) {
            _viewListeners.headTrimmed(e.docId);
            if (auto ui = _documentUis.get(e.docId, null))
                ui.fileInfoChanged = true;
        });
        events.subscribe((const DocumentEvent!SourceLost e) {
            writeln("Source lost, doc ", e.docId.toInt(), ": ", _documents.sourcePath(e.docId));
            processDocumentEvent(e.docId, e.event);
        });
        events.subscribe((const DocumentEvent!OperationFinished e) {
            writeln("Operation ", e.event.operation, " ", e.event.result, ", doc ", e.docId.toInt(),
                " in ", msText(e.event.elapsed),
                e.event.error.empty ? "" : ": " ~ english(e.event.error));
            // The first load ended: how long it took from the opening, once (a file that
            // grows builds on, a stream never completes)
            if (e.event.operation == Document.Operation.BuildOffsetIndex)
                if (auto started = e.docId in _loadStarted)
                {
                    if (e.event.result == OperationFinished.Result.Completed)
                        writeln("Loaded file in ", msText(MonoTime.currTime - *started), ": ",
                            _documents.sourcePath(e.docId));
                    _loadStarted.remove(e.docId);
                }
            processDocumentEvent(e.docId, e.event);
            if (e.event.operation == Document.Operation.BuildOffsetIndex)
                if (auto ui = _documentUis.get(e.docId, null))
                    ui.fileInfoChanged = true;
        });
    }

    /// A time for the console, as profiling reads it: "12.3 ms"
    private static string msText(Duration time)
    {
        import std.format : format;

        return format("%.1f ms", time.total!"usecs" / 1000.0);
    }

    // An anchor of the document was set or cleared, or its row came into the views later: the tables hear it at once, the script when a row
    // came or went (the numbers of the records are others)
    private void tellAnchor(DocumentId docId, in RecordRows rows)
    {
        _viewListeners.anchorChanged(docId, rows);
        if (rows.moved)
            _scriptCalls ~= ScriptCall("onRowMoved", idOf(docId));
    }

    private void processDocumentEvent(E)(DocumentId docId, in E e)
    {
        if (auto ui = _documentUis.get(docId, null))
            ui.process(e);
    }

    private void addDocumentUi(DocumentId docId)
    {
        _documentUis[docId] = new DocumentUi(_documents, docId);
        // its machines start showing at once: their first views are queued
    }

    /// The tab of the document held by the tab by `hold`, after the others, with its UI side `ui`
    private void putTab(DocumentHold hold, DocumentUi ui)
    {
        _tabs.add(hold.docId);
        _tabHolds[hold.docId] = hold;
        _documentUis[hold.docId] = ui; // its machines start showing at once: their first views are queued
    }

    /// A tab for the document just opened from the file `path`, held by the tab by `hold`, with its
    /// UI side, the anchors and the filters the file had last time (before rememberOpened moves its entry)
    private void addTab(DocumentHold hold, string path)
    {
        const docId = hold.docId;
        putTab(hold, new DocumentUi(_documents, docId));
        restoreAnchors(docId, path); // before the filters: their pass lists them
        _documentUis[docId].filters.restore(savedFilters(rememberedIn(path), path));
    }

    /// A tab for the document `docId` another holder holds without one (heldToJoin), opened from
    /// `path`: its views start from where it is (DocumentUi.joined), not from a load. It shows the
    /// log as one just opened, in one request (Document.filterAnew): the filters and the anchors of
    /// the file, no search (its queries stay in the history of the file); what a tab before
    /// filtered and searched goes
    private void joinTab(DocumentId docId, string path)
    {
        putTab(_documents.hold(docId), DocumentUi.joined(_documents, docId));
        // The anchors of a stream are its document's (saveAnchors)
        filterJoined(docId, savedFilters(rememberedIn(path), path),
            isStreamAddress(path) ? null : savedAnchors(rememberedIn(path), path));
    }

    /// The views of the document `docId` a tab has just joined, as of a log just opened, in one
    /// request (Document.filterAnew): filtered by `saved`, `anchors` added to those it has, no search
    private void filterJoined(DocumentId docId, in KeptFilters saved, const(size_t)[] anchors)
    {
        import std.stdio : writeln;

        auto filters = _documentUis[docId].filters;
        filters.take(saved);
        auto doc = _documents.doc(docId);
        bool rebuilt;
        try
            rebuilt = doc.filterAnew(filters.viewFilter, anchors);
        catch (Exception e)
        {
            writeln("Anchors of ", sourcePathOf(docId), " not restored: ", e.msg);
            rebuilt = doc.filterAnew(filters.viewFilter, null);
        }
        // What a filter cancelled goes back to. Built anew, the view had no filter till then (letTabGo): one that
        // waits for the sort may be dropped. Else it is complete as it is: the boxes are what it shows
        if (rebuilt)
            filters.markUnfiltered();
        else
            filters.markShown();
    }

    /// A document of the log at `path` another holder holds without a tab, which a tab may be
    /// given to for an open that asks `request` (documentReading): it may be taken
    /// (DocumentState.mayBeTaken: one done for could only be closed, one whose source is lost
    /// would show the file lost although it may be readable again; a new one reads it, the holder
    /// keeps its own) and reads the log as asked (FormatRequest.readBy). Invalid if none
    private DocumentId heldToJoin(string path, FormatRequest request)
    {
        return documentReading(path, request, Tabbed.not);
    }

    /// Whether a document with a tab is taken by documentReading
    private enum Tabbed : bool
    {
        not,
        too,
    }

    /// The one rule of which open document of a file reads it as asked: a document of the log at
    /// `path`, with no tab unless `tabbed` says, that may be taken (DocumentState.mayBeTaken) and
    /// reads it as `request` asks (FormatRequest.readBy); invalid if none
    private DocumentId documentReading(string path, FormatRequest request, Tabbed tabbed)
    {
        return _documents.findBySourcePath(path, (DocumentId id) {
            auto doc = _documents.doc(id);
            if ((tabbed == Tabbed.not && _tabs.has(id)) || !doc.state.mayBeTaken)
                return false;
            return request.readBy(doc.knownFormat);
        });
    }

    /// A new document of the log at `path` in the format `choice` over the bytes of one another
    /// holder holds without a tab (Document.reopenedOver), read beside it; null if none holds
    /// bytes that can't be had again (a file: it is opened by its path)
    /// @throws Exception if the format can't read them
    private Document readBeside(string path, FormatChoice choice, ChoiceOrigin origin)
    {
        // One done for or lost is no source of bytes to read: a stream whose bytes can't be kept
        // took no more of them
        const held = _documents.findBySourcePath(path, (DocumentId id) {
            const state = _documents.doc(id).state;
            return !_tabs.has(id) && !state.doneFor && !state.sourceLost;
        });
        return held.isValid ? _documents.doc(held).reopenedOver(choice, origin) : null;
    }

    /// Closes the tab of the document, which lets it go: closed unless another holds
    /// it. Its file is marked used now where it is remembered (rememberedIn).
    private void closeDocument(DocumentId docId)
    {
        const path = sourcePathOf(docId);
        _tabs.remove(docId);
        letTabGo(docId);
        if (path.length)
        {
            rememberedIn(path) = withFilesUsed(rememberedIn(path), [path], nowMs(), openPaths(), mostRemembered(path));
            settingsChanged();
        }
    }

    /// What the tab of the document `docId`, gone (closed, or showing another document), had of it
    /// goes: its UI side, its hold (the last holder closes the document), its tables (the window
    /// told). On a document that lives on (another holder holds it) what the tab filtered and
    /// searched goes, with its indexes, and its order by time: nobody watches it. Not cancelled (Document.requestCancel
    /// leaves a filter that runs with the load), but asked for no filter and no search. A document
    /// whose source is lost or whose load failed ignores it: its indexes stay till it is let go
    private void letTabGo(DocumentId docId)
    {
        import std.algorithm : canFind;

        _documentUis.remove(docId);
        _loadStarted.remove(docId);
        releaseTabHold(docId);
        if (_documents.isOpen(docId))
        {
            _documents.doc(docId).filterAnew(null, null);
            _documents.doc(docId).showFileOrder(); // a sort that runs is cancelled so
            _documents.doc(docId).wantStatistics(false);
        }
        _tableColumns.keepOnly(columns => _documentUis.byKey.canFind!(id => _documents.doc(id).columns is columns));
        tellDocumentClosed(docId);
    }

    /// The tab of the document `docId` lets it go
    private void releaseTabHold(DocumentId docId)
    {
        if (auto hold = docId in _tabHolds)
        {
            _documents.release(*hold);
            _tabHolds.remove(docId);
        }
    }

    /// The list that keeps what is remembered of the file `path` (its format, filters, searches, anchors), by ref: assigned
    /// to change it, settingsChanged after (of a copy too, whose list isn't written: a write of nothing new). The recent files of the settings, or `_copies` for a copy of a file sent in a
    /// log. What is of the list shown and saved itself, not of one path, takes `_settings.recentFiles`
    private ref RecentFile[] rememberedIn(string path)
    {
        return removedAtExit(path) ? _copies : _settings.recentFiles;
    }

    /// The most entries rememberedIn(path) keeps, the files open aside: those the recent list shows; of the copies, which no
    /// list shows, all
    private size_t mostRemembered(string path)
    {
        return removedAtExit(path) ? size_t.max : recentFilesMax;
    }

    // Whether the file is a copy of a file sent in a log (McpControl.removedAtExit)
    private bool removedAtExit(string path)
    {
        return _mcp !is null && _mcp.removedAtExit(path);
    }

    /// The file at `path`, just opened or shown by the tab `docId`, on top of the list it is remembered in, with its format;
    /// its folder on top of the recent folders, unless it is a copy Log Tracy removes itself
    private void rememberOpened(string path, DocumentId docId)
    {
        const saved = savedFormat(rememberedIn(path), path);
        const choice = choiceToKeep(path, _documents.doc(docId));
        if (!removedAtExit(path))
            _settings.recentFolders = ui.recent_folders.withRecentFolder(_settings.recentFolders, ui.recent_folders.folderOf(path));
        rememberOnTop(RecentFile(path, choice, nowMs()));
        // With no format the list keeps the one it has (withRecentFile): not for a guess
        if (saved.isSet && !choice.isSet && rememberFormat(docId))
            settingsChanged();
    }

    /// Puts the file opened (or tried) on top of the list it is remembered in (rememberedIn)
    private void rememberOnTop(RecentFile file)
    {
        rememberedIn(file.path) = withRecentFile(rememberedIn(file.path), file, openPaths(), mostRemembered(file.path));
        settingsChanged();
    }

    /// Files of the documents of the tabs, in their order
    private const(string)[] openPaths()
    {
        string[] paths;
        foreach (docId; _tabs.ids)
            paths ~= _documents.sourcePath(docId);
        return paths;
    }

    /// Returns: the path of the document, null if it isn't open
    private string sourcePathOf(DocumentId docId)
    {
        return _documents.sourcePath(docId);
    }

    private static int idOf(DocumentId docId)
    {
        return cast(int) docId.toInt();
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

version (unittest)
{
    import ui.attachment_url : attachmentUrl;
    import utils.file_type : FileKind, FileType;
    import log_core.log_filter : LogFilter;
    import log_core.log_format : LogFormat;
    import formats.plain_text : PlainTextFormat;
    import domain.index.record_store : RecordsLease;
    import utils.event_bus.event_bus_async : EventBusAsync;
    import utils.event_bus.event_bus_interface : SignalConsumer;
    import core.time : msecs;
    import std.algorithm : canFind, filter;
    import std.array : array;
    import std.json : parseJSON;

    /// Dispatches the events of `session` until the script is told that the view
    /// `call` (onMainViewChanged, onSearchViewChanged) has one of `statuses`
    /// Returns: the status reached
    private string waitForStatus(AppSession session, string call, string[] statuses...)
    {
        import core.thread : Thread;

        string shown;
        foreach (attempt; 0 .. 500)
        {
            session.dispatchEvents();
            foreach (c; session.takeScriptCalls())
                if (c.name == call)
                    shown = parseJSON(c.json)["status"].str;
            if (statuses.canFind(shown))
                return shown;
            Thread.sleep(10.msecs);
        }
        assert(false, call ~ ": " ~ shown);
    }

    // A view whose positions from `first` to `end` show the messages `position * stride` (none unless a test sets them; a
    // stride over 1: the messages between are hidden, as by a filter)
    private final class FakeView : DocumentView
    {
        size_t first, end, stride = 1;
        size_t itemsCount() nothrow @nogc { return end; }
        bool fetchItem(size_t index, scope ref DocumentItem item) { return false; }
        bool recordAt(size_t index, out size_t record) nothrow
        {
            record = index * stride;
            return index >= first && index < end;
        }
        bool positionOf(size_t realIndex, out size_t position)
        {
            position = realIndex / stride;
            return realIndex % stride == 0 && position >= first && position < end;
        }
        bool nearestPositionOf(size_t realIndex, out size_t position)
        {
            import std.algorithm.comparison : clamp;

            const after = realIndex / stride + (realIndex % stride != 0); // the first shown from it on
            position = end > first ? clamp(after, first, end - 1) : 0;
            return end > first;
        }
        size_t firstPosition() nothrow @nogc { return first; }
        bool recordsRise() nothrow { return true; }
        void positionRunsOf(size_t recordFirst, size_t recordLast,
            scope bool delegate(size_t position, size_t count) nothrow run)
        {
            import std.algorithm.comparison : max, min;

            const from = max((recordFirst + stride - 1) / stride, first);
            const to = min(recordLast / stride + 1, end); // past the last position shown
            if (from < to)
                run(from, to - from);
        }
        void recordRunsOf(size_t positionFirst, size_t positionLast,
            scope bool delegate(size_t record, size_t count) nothrow run)
        {
            import std.algorithm.comparison : max, min;

            const from = max(positionFirst, first), to = min(positionLast + 1, end);
            if (stride == 1)
            {
                if (from < to)
                    run(from, to - from);
                return;
            }
            foreach (position; from .. to)
                if (!run(position * stride, 1))
                    return;
        }
    }

    /// A document whose events the test publishes; it records the searches asked
    private final class FakeDocument : Document
    {
        EventBusAsync bus;
        FakeView view;
        LogFilter!wchar[] searches;
        LogFilter!wchar current; // the search searchFilter() tells
        size_t records; // what messageCount() tells
        ulong bytes; // what byteSize() tells
        PlainTextFormat plainText; // filters need the columns of a format
        this() { bus = new EventBusAsync(); view = new FakeView(); plainText = new PlainTextFormat(); }

        SignalConsumer events() { return bus; }
        void dispatchEvents() { bus.dispatch(); }
        DocumentView mainView() { return view; }
        DocumentView searchView() { return view; }
        LogFormat shown; // what format() tells: a plain text log if null
        const(LogFormat) format() { return shown is null ? plainText : shown; }
        LogFilter!wchar[] viewFilters; // the filters of the main view asked, in order
        void applyViewFilter(LogFilter!wchar filter) { viewFilters ~= filter; }
        bool searchWaits; // a search asked waits for the sort: the one before stays the document's till it starts
        void applySearchFilter(LogFilter!wchar filter)
        {
            searches ~= filter;
            if (searchWaits)
                return;
            current = filter;
            stopped = null;
        }
        LogFilter!wchar[] filteredAnew; // what filterAnew was asked, in order: the search goes with it
        bool rebuildsAnew; // what filterAnew answers: the main view is built anew
        bool filterAnew(LogFilter!wchar filter, const(size_t)[] anchors)
        {
            filteredAnew ~= filter;
            anchored ~= anchors;
            current = null;
            return rebuildsAnew;
        }
        // As LogDocument's: the search asked last (unless it waits), none once it is stopped
        const(LogFilter!wchar) searchFilter() { return current; }
        const(LogFilter!wchar) searchAsked() { return searchWaits && searches.length ? searches[$ - 1] : current; }
        size_t filtersWait; // how many of `viewFilters`, the last ones, wait: the view is of the one before
        const(LogFilter!wchar) viewFilter()
        {
            return viewFilters.length > filtersWait ? viewFilters[$ - 1 - filtersWait] : null;
        }
        LogFilter!wchar stopped; // what stoppedSearch() tells: the one requestCancel stopped
        const(LogFilter!wchar) stoppedSearch() { return stopped; }
        ViewCounts counts; // what viewCounts() tells
        ViewCounts viewCounts() { return counts; }
        // What setAnchor answers and anchorsFull tells after it
        AnchorChange anchorChange;
        bool full;
        size_t[] anchored; // the anchors it has: imported, or set when anchorChange lets them
        AnchorChange setAnchor(size_t index, bool value)
        {
            import std.algorithm : canFind, remove;

            if (anchorChange && anchored.canFind(index) != value)
                anchored = value ? anchored ~ index : anchored.remove!(a => a == index);
            return anchorChange;
        }
        bool anchorsFull() const { return full; }
        size_t[] exportAnchors() const pure { return anchored.dup; }
        size_t imports; // importAnchors was called
        void importAnchors(const(size_t[]) anchors) { anchored ~= anchors; ++imports; }
        CancelOutcome cancelled = CancelOutcome.stopped; // what requestCancel tells
        // As LogDocument's: a search stopped is none, one dropped while it waited leaves the one before
        CancelOutcome requestCancel(Operation operation)
        {
            if (cancelled != CancelOutcome.dropped)
            {
                stopped = current;
                current = null;
            }
            return cancelled;
        }
        bool waitingFilter; // a filter waits for the sort: dropWaitingFilter drops it
        size_t drops; // filters dropWaitingFilter dropped
        bool dropWaitingFilter()
        {
            if (!waitingFilter)
                return false;
            waitingFilter = false;
            ++drops;
            return true;
        }
        bool lost;
        bool sourceLost() { return lost; }
        FormatChoice choice = FormatChoice("plain-text", 0); // of its knownFormat()
        FormatTold told = FormatTold.settled; // how knownFormat tells its format came: an agent opens a log so
        bool outdone; // and whether a better one was told
        KnownFormat knownFormat() const { return KnownFormat(choice, told, outdone); }
        bool sameLog = true; // what isSameLog tells
        bool isSameLog(Document other) { return sameLog; }
        DetectedFormat streamFormat; // what detectedStreamFormat tells
        DetectedFormat detectedStreamFormat() { return streamFormat; }
        bool givenUp; // giveUp was asked: lost from then on, as a LogDocument
        void giveUp()
        {
            givenUp = true;
            lost = true;
            bus.publish(SourceLost());
        }
        Document offered; // what reopenedOver gives
        FormatChoice* asked; // set to what reopenedOver was asked: this document is destroyed after
        ChoiceOrigin* askedOrigin; // likewise, the origin it was asked
        Document reopenedOver(FormatChoice choice, ChoiceOrigin origin)
        {
            if (askedOrigin !is null)
                *askedOrigin = origin;
            if (asked !is null)
                *asked = choice;
            return offered;
        }
        DescriptionsState described; // what descriptions() tells
        string[] loads; // the paths loadDescriptions was asked
        DescriptionsState descriptions() const { return described; }
        void loadDescriptions(string path) { loads ~= path; }
        size_t messageCount() nothrow @nogc { return records; }
        ulong byteSize() nothrow @nogc { return bytes; }
        bool statisticsWanted; // told by wantStatistics
        void wantStatistics(bool wanted) { statisticsWanted = wanted; }
        LogStatistics statisticsNow; // what statistics() tells
        LogStatistics statistics() { return statisticsNow; }
        RecordsLease leaseRecords() { return RecordsLease.init; }
        string[] orderCalls; // the calls of the order, by name
        OrderState sortState; // what orderState tells
        void startTimeSort() { orderCalls ~= "startTimeSort"; }
        void showFileOrder() { orderCalls ~= "showFileOrder"; }
        void cancelOrderChange() { orderCalls ~= "cancelOrderChange"; }
        void holdMerges() { orderCalls ~= "hold"; }
        void releaseMerges() { orderCalls ~= "letGo"; }
        OrderState orderState() { return sortState; }
        ViewOrder shownOrder() { return sortState.shown; }
        DocumentState shownState; // what state() tells, with `records` and `bytes`
        DocumentState state()
        {
            auto state = shownState;
            state.records = records;
            state.totalBytes = bytes;
            return state;
        }
        // The files sent in the log, and how opening one goes: refused (no such file), or a file
        // whose save fails after its first packet (the log lost), or waits at its gate
        Attachment[] files;
        bool refuse, failMidway, gateClosed;
        bool broken; // opening a file throws what is no TrTextException (a bug, a thread that doesn't start)
        immutable(ubyte)[] fileContent; // set: the file opened is these bytes
        import ui.attachment_job : FakeBytes;
        FakeBytes opened; // the file opened last
        Attachment[] attachments() { return files; }
        AttachmentBytes openAttachment(size_t id)
        {
            import core.atomic : atomicStore;
            import utils.tr_text : trText, TrTextException;

            if (refuse)
                throw new TrTextException(trText("no such file in the log"));
            if (broken)
                throw new Exception("broken");
            opened = new FakeBytes;
            atomicStore(opened.failMidway, failMidway);
            atomicStore(opened.gate, !gateClosed);
            opened.content = fileContent;
            return opened;
        }
    }

    /// A session over fake documents: a path with "missing" in it can't be opened
    private struct Fixture
    {
        // What the delegates of the session record: a class, so copies of
        // the fixture share it
        private static final class Records
        {
            FakeDocument[string] opened; // by path
            AppSettings[] written;
            FormatChoice lastChoice; // asked of the factory
            bool lastByHand; // and whether it was picked by the user
            ChoiceOrigin lastOrigin; // where it came from
            string[] shown; // in the file manager
            bool refuseOpen; // every file opened from now on fails
            bool guess; // the format of the next one opened is a guess
            LogFormat format; // of the files opened from now on (FakeDocument.shown)
            bool undetectable; // no format fits the files opened from now on: they open by a choice only
            TrText refusal; // every file opened from now on fails with this text
        }

        AppSession session;
        DocumentStore store; // the session's documents: others may hold them too
        Records records;

        static Fixture make(AppSettings settings = AppSettings.init)
        {
            Fixture f;
            auto records = new Records();
            f.records = records;
            f.store = new DocumentStore();
            f.session = new AppSession(settings, f.store, (string path, FormatChoice choice, ChoiceOrigin origin) {
                const byHand = origin == ChoiceOrigin.picked;
                records.lastOrigin = origin;
                records.lastChoice = choice;
                records.lastByHand = byHand;
                if (path.canFind("missing") || records.refuseOpen)
                    throw new Exception("no such file");
                if (!records.refusal.empty)
                {
                    import utils.tr_text : TrTextException;
                    throw new TrTextException(records.refusal);
                }
                if (path.canFind("unreadable") && byHand)
                {
                    import log_core.log_format : FormatException;
                    import utils.tr_text : trText;
                    throw new FormatException(FormatException.Kind.unreadable, trText("unknown log format"));
                }
                if (path.canFind("refused") || records.undetectable && !choice.isSet)
                {
                    import log_core.log_format : FormatException;
                    import utils.tr_text : trText;
                    throw new FormatException(FormatException.Kind.unrecognized,
                        trText("not a log of {kinds}", "kinds", "DLT or text"));
                }
                auto doc = new FakeDocument();
                doc.shown = records.format;
                if (records.guess)
                    doc.told = FormatTold.byFewLines;
                records.guess = false;
                if (byHand)
                    doc.choice = choice; // the format picked is the one it is open in
                records.opened[path] = doc;
                return cast(Document) doc;
            }, (in AppSettings s) { records.written ~= AppSettings(s); }, (string path) {
                if (path.canFind("missing"))
                    throw new Exception("no such file");
                records.shown ~= path;
            });
            return f;
        }

        FakeDocument docOf(string path) { return records.opened[path]; }
        AppSettings[] writes() { return records.written; }
        FormatChoice lastChoice() { return records.lastChoice; }
    }

    private string[] namesOf(const ScriptCall[] calls)
    {
        string[] names;
        foreach (c; calls)
            names ~= c.name;
        return names;
    }
}

// A smoke check: it lists the ports twice and compares, on a machine with no port two empty
// arrays; the order and the filtering are tested in utils/serial_port_list
@("AppSession.serialPortsJson: smoke, the paths of the ports of the machine as a JSON array")
unittest
{
    import std.algorithm : map;
    import std.array : array;
    import std.json : parseJSON;
    import utils.serial_port_list : serialPorts;

    auto session = new AppSession(AppSettings.init, new DocumentStore(),
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) null, (in AppSettings s) {});
    scope (exit) session.closeAll();
    assert(parseJSON(session.serialPortsJson()).array.map!(p => p.str).array == serialPorts());
}

@("AppSession: the menu of the window, of the host platform until told")
unittest
{
    import std.json : parseJSON;
    import ui.app_menu : appMenu, hostMenuPlatform, menuJson, windowMenu;

    auto f = Fixture.make();
    auto host = parseJSON(f.session.menuJson());
    assert(host["drawn"].boolean == windowMenu(hostMenuPlatform(), "").drawn);
    assert(host["menus"] == parseJSON(menuJson(appMenu(hostMenuPlatform()), hostMenuPlatform())));

    f.session.showMenu(WindowMenu(MenuPlatform.windows, true));
    auto windows = parseJSON(f.session.menuJson());
    assert(windows["drawn"].boolean);
    assert(windows["menus"] == parseJSON(menuJson(appMenu(MenuPlatform.windows), MenuPlatform.windows)));
}

@("AppSession: the label of the bottom panel in the menu follows what the script tells")
unittest
{
    import std.algorithm.searching : startsWith;
    import std.json : parseJSON;
    import ui.app_menu : MenuCommand, MenuItem;

    auto f = Fixture.make();
    f.session.showMenu(WindowMenu(MenuPlatform.windows, true));
    string label()
    {
        foreach (item; parseJSON(f.session.menuJson())["menus"].array) // the flat list of Windows
            if ("command" in item && item["command"].str == MenuCommand.bottomPanel)
                return item["label"].str;
        return null;
    }

    static string labelOf(const MenuItem[] items)
    {
        foreach (item; items)
        {
            if (item.id == MenuCommand.bottomPanel)
                return item.label;
            if (auto found = labelOf(item.items))
                return found;
        }
        return null;
    }

    string native()
    {
        return labelOf(f.session.menuBar(MenuPlatform.mac));
    }

    const shown = label();
    assert(shown.startsWith("Hide") && native() == shown);
    f.session.setBottomPanelShown(false);
    const collapsed = label();
    assert(collapsed.startsWith("Show"));
    assert(native() == collapsed, "the native menu too");
    f.session.setBottomPanelShown(true);
    assert(label() == shown && native() == shown, "shown until told, and shown again once told");
}

@("AppSession.setDocumentShown: the menu of the window and the native one let choose the commands of a document once told")
unittest
{
    import std.algorithm : canFind;
    import ui.app_menu : MenuCommand, MenuItem, MenuPlatform;

    auto f = Fixture.make();
    bool[2] disabled()
    {
        static bool of(const(MenuItem)[] items)
        {
            foreach (ref item; items)
                if (item.id == MenuCommand.zoomIn ? item.disabled : of(item.items))
                    return true;
            return false;
        }

        return [f.session.menuJson().canFind(`"disabled":true`), of(f.session.menuBar(MenuPlatform.mac))];
    }

    assert(disabled() == [true, true], "none until told");
    f.session.setDocumentShown(true);
    assert(disabled() == [false, false]);
    f.session.setDocumentShown(false);
    assert(disabled() == [true, true]);
}

version (unittest)
{
    import utils.anon_file : testFolder;
    import utils.archive.samples : zipOf;

    // The calls of the script till one that `last` tells came
    private ScriptCall[] callsTill(AppSession session, scope bool delegate(in ScriptCall) last)
    {
        import std.algorithm : canFind;

        ScriptCall[] all;
        waitUntil(() {
            all ~= session.takeScriptCalls();
            return all.canFind!(c => last(c));
        }, "the call of the script");
        return all;
    }

    // The same till one named `name`
    private ScriptCall[] callsTill(AppSession session, string name)
    {
        return callsTill(session, (in ScriptCall c) => c.name == name);
    }
}

@("AppSession: an archive opened is listed in the background, the script told its files later")
unittest
{
    import std.algorithm : find, sort;
    import std.file : rmdirRecurse, write;
    import std.json : parseJSON;
    import std.path : buildPath;
    import utils.archive.archive_path : archiveMemberPath;

    const folder = testFolder("app_session_archive_listed");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf(["a.log", "dir/b.log"], [cast(const(ubyte)[]) "one\n", cast(const(ubyte)[]) "two\n"]));
    auto f = Fixture.make();
    const result = f.session.openFile(zip);
    assert(result.listing && !result.docId.isValid && result.failureJson is null, "listed, not opened");
    assert(f.session.settings.recentFiles.length == 0, "the archive is no recent file");
    const listed = callsTill(f.session, "onArchiveListed").find!(c => c.name == "onArchiveListed");
    assert(listed.length, "told its end");
    const told = parseJSON(listed[0].json);
    assert(told["archive"].str == zip);
    string[] files;
    foreach (file; told["files"].array)
        files ~= file.str;
    assert(files.sort.release == [archiveMemberPath(zip, "a.log"), archiveMemberPath(zip, "dir/b.log")]);
}

@("AppSession: a volume of an archive opened lists the archive by its first volume")
unittest
{
    import std.algorithm : find, sort;
    import std.file : rmdirRecurse, write;
    import std.json : parseJSON;
    import std.path : buildPath;
    import utils.archive.archive_path : archiveMemberPath;
    import std.format : format;
    import utils.archive.samples : cutEvery, textOf;

    const folder = testFolder("app_session_archive_volumes");
    scope (exit)
        rmdirRecurse(folder);
    const parts = cutEvery(zipOf(["a.log"], [textOf(20_000)]), 3000);
    foreach (i, part; parts)
        write(buildPath(folder, "a.zip." ~ format("%03d", i + 1)), part);
    const first = buildPath(folder, "a.zip.001");
    auto f = Fixture.make();
    const opened = f.session.openFile(buildPath(folder, "a.zip.002"));
    assert(opened.listing && opened.archive == first, opened.archive);
    const listed = callsTill(f.session, "onArchiveListed").find!(c => c.name == "onArchiveListed");
    assert(listed.length, "told its end");
    const told = parseJSON(listed[0].json);
    assert(told["archive"].str == first, told.toString);
    assert(told["files"].array.length == 1 && told["files"][0].str == archiveMemberPath(first, "a.log"));
}

@("AppSession: an archive that can't be listed fails as a file does: in the recent list with why")
unittest
{
    import std.algorithm : find;
    import std.file : rmdirRecurse, write;
    import std.json : parseJSON;
    import std.path : buildPath;

    const folder = testFolder("app_session_archive_failed");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "pictures.zip");
    write(zip, zipOf(["pic.png"], [cast(const(ubyte)[]) "\x89PNG\r\n\x1A\n\0\0\0\rIHDR"]));
    auto f = Fixture.make();
    assert(f.session.openFile(zip).listing);
    const listed = callsTill(f.session, "onArchiveListed").find!(c => c.name == "onArchiveListed");
    assert(listed.length);
    const failure = parseJSON(listed[0].json)["failure"];
    assert(failure["error"].str.canFind("no log") && failure["kind"].str == "system", failure.toString);
    assert(f.session.settings.recentFiles.pathsOf == [zip], "listed, to be tried again, as a file that fails");
    assert(failure["path"].str == zip);
}

@("AppSession: the listing of an archive cancelled is told cancelled")
unittest
{
    import std.algorithm : find;
    import std.file : rmdirRecurse, write;
    import std.json : parseJSON;
    import std.path : buildPath;

    const folder = testFolder("app_session_archive_cancelled");
    scope (exit)
        rmdirRecurse(folder);
    const first = buildPath(folder, "first.zip"), second = buildPath(folder, "second.zip");
    write(first, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]));
    write(second, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]));
    auto f = Fixture.make();
    f.session.openFile(first);
    f.session.openFile(second); // waits for the first
    f.session.cancelArchive(second);
    // Its end may come with the first's, in one take of the calls
    bool ofSecond(in ScriptCall c) => c.name == "onArchiveListed" && parseJSON(c.json)["archive"].str == second;
    const calls = callsTill(f.session, &ofSecond);
    assert(parseJSON(calls.find!ofSecond[0].json)["cancelled"].boolean);
}

@("AppSession.columnSettingsJson: custom text with the columns of the active tab")
unittest
{
    import formats.registry : createFormat;
    import std.json : parseJSON;

    auto f = Fixture.make();
    f.session.openFile(testPath("/logs/a.log"));
    auto choice = FormatChoice("custom-text");
    choice.lineTemplate = "{time:ymd} [{word}] {rest}";
    f.docOf(testPath("/logs/a.log")).shown = cast(LogFormat) createFormat(choice, null);

    const settings = parseJSON(f.session.columnSettingsJson);
    assert(settings["current"].str == "custom-text {time}[{}");
    bool listed;
    foreach (ref format; settings["formats"].array)
        listed |= format["layoutKey"] == settings["current"] && format["columns"][1]["id"].str == "c2";
    assert(listed);
}

@("AppSession: a file opened gets a document; the script is told later, not during the call")
unittest
{
    auto f = Fixture.make();
    const result = f.session.openFile(testPath("/logs/a.log"));
    assert(result.docId.isValid && result.failureJson is null);
    assert(f.session.doc(result.docId) is f.docOf(testPath("/logs/a.log")));
    assert(f.session.settings.recentFiles.pathsOf == [testPath("/logs/a.log")]);

    const calls = f.session.takeScriptCalls();
    assert(calls.length >= 1 && calls[0] == ScriptCall("onDocumentOpened", cast(int) result.docId.toInt()));
    assert(f.session.takeScriptCalls().length == 0, "taken once");
}

@("AppSession: a file opened puts its folder on top of the recent folders, a list apart from the files")
unittest
{
    auto f = Fixture.make();
    f.session.openFile(testPath("/logs/a.log"));
    f.session.openFile(testPath("/other/b.log"));
    assert(f.session.settings.recentFolders == [testPath("/other"), testPath("/logs")]);

    const a = f.session.openFile(testPath("/logs/a.log")).docId; // its tab shown again
    assert(f.session.settings.recentFolders == [testPath("/logs"), testPath("/other")]);
    f.session.closeTab(cast(int) a.toInt());
    assert(f.session.removeRecentFile(testPath("/logs/a.log")));
    assert(f.session.settings.recentFolders == [testPath("/logs"), testPath("/other")], "the folder of a file removed stays");

    f.session.removeRecentFolder(testPath("/other"));
    assert(f.session.settings.recentFolders == [testPath("/logs")]);
    assert(f.session.settings.recentFiles.pathsOf == [testPath("/other/b.log")], "the file of a folder removed stays");
    assert(parseJSON(f.session.recentFoldersJson()).array[0]["path"].str == testPath("/logs"));
}

@("AppSession: a stream and a file that failed to open have no recent folder")
unittest
{
    auto f = Fixture.make();
    f.session.openFile("tcp://h:3490");
    f.session.openFile(testPath("/logs/missing.log"));
    assert(f.session.settings.recentFolders == []);
}

@("AppSession: the listeners of the views hear the views of their document and the columns, until they unsubscribe")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const other = f.session.openFile(testPath("/logs/b.log")).docId;
    bool[] heard; // search?
    int columns;
    const handle = f.session.subscribeViews(id, ViewListener((bool search, ViewVersion v) { heard ~= search; }, () { ++columns; }));
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    assert(heard.length >= 2 && heard.canFind(false) && heard.canFind(true), "both views of the document");
    const n = heard.length;
    f.session.setColumnLayouts("{}");
    assert(columns == 1);
    f.session.unsubscribeViews(handle);
    f.session.setColumnLayouts("{}");
    assert(columns == 1 && heard.length == n);
}

@("AppSession: the tables are not told the columns changed by a Retry, nor by a format of other records: its tab has another document")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const other = f.session.openFile(testPath("/logs/b.log")).docId;
    int columns, otherColumns;
    f.session.subscribeViews(id, ViewListener((bool search, ViewVersion v) {}, () { ++columns; }));
    f.session.subscribeViews(other, ViewListener((bool search, ViewVersion v) {}, () { ++otherColumns; }));
    f.session.dispatchEvents();

    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(columns == 0, "the same format: the same columns");
    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat");
    assert(moved.error == "" && moved.docId != id, "another document: its tables are made anew");
    assert(columns == 0 && otherColumns == 0, "the tables of the old id are gone, those of another document keep their rows");
}

@("AppSession: a file that can't be opened is listed with the reason, the script is told nothing")
unittest
{
    auto f = Fixture.make();
    const result = f.session.openFile(testPath("/logs/missing.log"));
    assert(!result.docId.isValid);
    const failure = parseJSON(result.failureJson);
    assert(failure["path"].str == testPath("/logs/missing.log"));
    assert(failure["error"].str == "no such file" && failure["name"].str == "missing.log");
    assert(f.session.settings.recentFiles.pathsOf == [testPath("/logs/missing.log")]);
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onDocumentOpened"));
}

@("AppSession: a file that can't be opened is told by the path its entry of the recent list has, a stream by its name there")
unittest
{
    import std.path : filenameCmp;

    AppSettings settings;
    settings.recentFiles = [RecentFile(testPath("/logs/a.log"))];
    auto f = Fixture.make(settings);
    f.records.refuseOpen = true;
    static if (filenameCmp("a", "A") == 0) // where the case of a path doesn't matter
        assert(parseJSON(f.session.openFile(testPath("/logs/A.log")).failureJson)["path"].str == testPath("/logs/a.log"));
    assert(parseJSON(f.session.openFile("tcp://h:3490").failureJson)["name"].str == "TCP h:3490");
}

@("AppSession: a failure of opening tells its kind: of the system, or of the format")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    assert(parseJSON(f.session.openFile(testPath("/logs/missing.log")).failureJson)["kind"].str == "system");
    assert(parseJSON(f.session.openFile(testPath("/logs/refused.log")).failureJson)["kind"].str == "unrecognized");
}

@("AppSession: a file with no document opens in the format picked, and its failure names that format")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const opened = f.session.openFileAs(path, "dlt");
    assert(opened.docId.isValid && f.records.lastChoice.id == "dlt" && f.records.lastByHand);
    assert(savedFormat(f.session.settings.recentFiles, path).id == "dlt");

    const failed = parseJSON(f.session.openFileAs(testPath("/logs/unreadable.log"), "dlt").failureJson);
    assert(failed["kind"].str == "unreadable" && failed["format"].str == "DLT", "the name, not the id");
    assert(f.session.settings.recentFiles.pathsOf.canFind(testPath("/logs/unreadable.log")), "listed to try again");
    assert("format" !in parseJSON(f.session.openFile(testPath("/logs/refused.log")).failureJson).object,
        "no format was asked: none to name");
}

@("AppSession: a Retry in the same format changes no settings, a format picked is written once")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.saveSettings("{}");
    assert(!f.session.settingsDue);

    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(!f.session.settingsDue, "nothing to write");

    assert(f.session.reopenAs(cast(int) id.toInt(), "logcat").error == "");
    assert(f.session.settingsDue, "the format of the file is to be saved");
}

@("AppSession: the info of a document tells the format detection would pick for its file")
unittest
{
    import std.file : remove, tempDir, write;
    import std.json : parseJSON;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "session_detected.log");
    write(path, "11-03 14:22:01.123  1234  1250 I Tag: text\n");
    scope (exit)
        remove(path);
    auto f = Fixture.make();
    const id = f.session.openFile(path).docId;
    assert(parseJSON(f.session.documentInfoJson(id))["detectedId"].str == "logcat", "though it is open as another");
}

@("AppSession: the info of a stream tells the format its document detects by the bytes taken")
unittest
{
    import std.json : parseJSON;

    enum address = "tcp://127.0.0.1:3490";
    auto f = Fixture.make();
    const id = f.session.openFile(address).docId;
    f.docOf(address).streamFormat = DetectedFormat("logcat", ["custom-text"]);
    assert(parseJSON(f.session.documentInfoJson(id))["detectedId"].str == "logcat");
    assert(parseJSON(f.session.documentInfoJson(id))["unfit"][0].str == "custom-text", "the formats that can't open it");
}

@("AppSession: a file not open is detected again when the user asks it, not opened as it was last time")
unittest
{
    auto settings = AppSettings.init;
    settings.recentFiles = [RecentFile(testPath("/logs/a.log"), FormatChoice("logcat", 0), 1)];
    auto f = Fixture.make(settings);
    const path = testPath("/logs/a.log");

    f.session.openFile(path);
    assert(f.records.lastChoice.id == "logcat" && !f.records.lastByHand, "a plain open: as it was");
    f.session.closeTab(cast(int) f.session.openFile(path).docId.toInt());
    assert(f.session.openFileAs(path, "").docId.isValid);
    assert(!f.records.lastChoice.isSet && !f.records.lastByHand, "detected, though logcat is what the list remembers");
    assert(savedFormat(f.session.settings.recentFiles, path).id == "plain-text", "and remembered as what it is now");
}

@("AppSession: the formats to pick from, each once, and the one a document is open in")
unittest
{
    import std.algorithm : all, count, map, sort, uniq;
    import std.array : array;
    import std.json : parseJSON;

    auto f = Fixture.make();
    const formats = parseJSON(f.session.formatsJson()).array;
    assert(formats.count!(x => x["id"].str == "dlt") == 1 && formats.count!(x => x["id"].str == "text") == 1);
    assert(formats.map!(x => x["id"].str).array.sort.uniq.count == formats.length, "each once");
    assert(formats.all!(x => x["name"].str.length > 0), "each by its name");
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    assert(parseJSON(f.session.documentInfoJson(id))["formatId"].str == "plain-text", "what formatChoice tells");
}

@("AppSession: a file open already shows its tab instead of a second document")
unittest
{
    auto f = Fixture.make();
    const first = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.openFile(testPath("/logs/b.log"));
    f.session.takeScriptCalls();

    assert(f.session.openFile(testPath("/logs/a.log")).docId == first);
    assert(parseJSON(f.session.workspaceInfoJson()).array.length == 2);
    assert(f.session.takeScriptCalls()[0] == ScriptCall("onDocumentOpened", cast(int) first.toInt()));
}

@("AppSession: a document whose format its first bytes told is opened anew over the same bytes, Retry by its path")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.dispatchEvents(); // as the window's first idle round
    auto first = f.docOf(path);
    auto over = new FakeDocument; // what the old document gives over its bytes
    first.offered = over;
    first.bus.publish(ReopenWanted(ReopenWanted.Why.formatTold));
    f.session.dispatchEvents();
    assert(f.session.doc(id) is over, "not opened by its path: the bytes are kept");

    const other = testPath("/logs/b.log");
    const second = f.session.openFile(other).docId;
    f.session.dispatchEvents();
    auto retried = f.docOf(other);
    auto never = new FakeDocument;
    retried.offered = never;
    f.session.retryDocument(cast(int) second.toInt());
    assert(f.docOf(other) !is retried, "opened by its path once more");
    assert(f.session.doc(second) !is never && f.session.doc(second) is f.docOf(other), "Retry has the source anew, by its path");
}

@("AppSession: a reopen that fails after the new document took its place gives that one up")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.dispatchEvents();
    f.session.subscribeViews(id, ViewListener((bool search, ViewVersion v) {}, () { throw new Exception("no columns"); }));
    auto first = f.docOf(path);
    auto over = new FakeDocument;
    over.choice = FormatChoice("logcat", 0);
    first.offered = over;
    first.bus.publish(ReopenWanted(ReopenWanted.Why.formatTold, FormatChoice("logcat", 0)));
    f.session.dispatchEvents();
    assert(f.session.doc(id) is over, "the new one is in the tab");
    assert(over.givenUp, "its views and the mark of its tab say the same, and nobody trims it");
}

@("AppSession: the format its first bytes tell is the one it is opened anew by, the tables told of the columns")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.dispatchEvents();
    int columns;
    f.session.subscribeViews(id, ViewListener((bool search, ViewVersion v) {}, () { ++columns; }));
    auto first = f.docOf(path);
    auto over = new FakeDocument;
    over.choice = FormatChoice("logcat", 0);
    first.offered = over;
    FormatChoice asked;
    first.asked = &asked;
    ChoiceOrigin origin;
    first.askedOrigin = &origin;
    first.bus.publish(ReopenWanted(ReopenWanted.Why.formatTold, FormatChoice("logcat", 0)));
    f.session.dispatchEvents();
    assert(f.session.doc(id) is over && columns == 1, "the columns of another format");
    assert(asked == FormatChoice("logcat", 0) && origin == ChoiceOrigin.detected,
        "asked for the format told, a detected one");
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onDocumentReopened", cast(int) id.toInt(), "true")),
        "the same log read another way: its search is run again");
}

@("AppSession: a log opened anew keeps its format detected if it was, by Retry, a truncation or a variant told")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.dispatchEvents();

    f.docOf(path).told = FormatTold.chosen; // remembered: its variant told by the first bytes is no detection
    f.docOf(path).bus.publish(ReopenWanted(ReopenWanted.Why.formatTold, FormatChoice("logcat", 1)));
    f.session.dispatchEvents();
    assert(f.records.lastChoice == FormatChoice("logcat", 1) && f.records.lastOrigin == ChoiceOrigin.given,
        "a chosen format stays chosen");

    f.docOf(path).bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    f.session.dispatchEvents();
    assert(f.records.lastOrigin == ChoiceOrigin.detected, "detected before (a fake opens detected)");

    f.docOf(path).told = FormatTold.chosen;
    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(f.records.lastOrigin == ChoiceOrigin.given, "Retry of a chosen one");
    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(f.records.lastOrigin == ChoiceOrigin.detected, "Retry of a detected one");
}

@("AppSession: Reopen as of a stream keeps its capture, not its anchors; a lost source is had by its path")
unittest
{
    auto f = Fixture.make();
    const address = "tcp://127.0.0.1:3490";
    const id = f.session.openFile(address).docId;
    f.session.dispatchEvents();
    f.session.setAnchor(id, 4, true);
    auto first = f.docOf(address);
    auto over = new FakeDocument;
    first.offered = over;
    assert(f.session.reopenAs(cast(int) id.toInt(), "plain-text").error == "");
    assert(f.session.doc(id) is over && over.anchored.length == 0, "the same capture, numbered anew: no marks");

    over.offered = new FakeDocument;
    over.lost = true;
    assert(f.session.reopenAs(cast(int) id.toInt(), "plain-text").error == "");
    assert(f.session.doc(id) is f.docOf(address), "lost bytes are not read again: a new capture");

    auto beside = new FakeDocument;
    beside.choice = FormatChoice("logcat", 0);
    f.docOf(address).offered = beside;
    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat").docId;
    assert(moved != id && f.session.doc(moved) is beside, "other records over the same capture, under another id");
}

@("AppSession: a format told by few lines makes the file forget the one it had: Detect in the tab or in the list, a truncation")
unittest
{
    const path = testPath("/logs/a.log");
    // A file remembered as plain text, its tab open
    static Fixture remembered(string path, out DocumentId id)
    {
        auto f = Fixture.make();
        id = f.session.openFile(path).docId;
        f.session.dispatchEvents();
        assert(savedFormat(f.session.settings.recentFiles, path).isSet);
        return f;
    }

    static FakeDocument guess()
    {
        auto doc = new FakeDocument;
        doc.told = FormatTold.byFewLines;
        doc.choice = FormatChoice("custom-text", 0);
        return doc;
    }

    DocumentId id;
    auto tab = remembered(path, id);
    tab.docOf(path).offered = guess();
    assert(tab.session.reopenAs(cast(int) id.toInt(), "").error == "");
    assert(!savedFormat(tab.session.settings.recentFiles, path).isSet, "Reopen as: detected at the next open too");

    auto list = remembered(path, id);
    list.session.closeTab(cast(int) id.toInt());
    list.records.guess = true;
    assert(list.session.openFileAs(path, "").docId.isValid);
    assert(!savedFormat(list.session.settings.recentFiles, path).isSet, "Open as");

    auto rotated = remembered(path, id);
    rotated.docOf(path).offered = guess();
    rotated.docOf(path).bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    rotated.session.dispatchEvents();
    assert(!savedFormat(rotated.session.settings.recentFiles, path).isSet, "another log now");
}

@("AppSession: a document with no tab changes nothing of the format its file is remembered by")
unittest
{
    auto settings = AppSettings.init;
    const path = testPath("/logs/a.log");
    const picked = FormatChoice("logcat", 0);
    settings.recentFiles = [RecentFile(path, picked, 1)];
    auto f = Fixture.make(settings);
    auto agents = new FakeDocument; // an AI session's, detected
    const agent = f.store.add(agents, path);
    agents.bus.publish(FormatReplaced(false)); // told for good
    f.session.dispatchEvents();
    assert(savedFormat(f.session.settings.recentFiles, path) == picked);

    agents.told = FormatTold.byFewLines;
    auto anew = new FakeDocument;
    anew.told = FormatTold.byFewLines;
    agents.offered = anew;
    agents.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    f.session.dispatchEvents();
    assert(f.session.doc(agent.docId) is anew);
    assert(savedFormat(f.session.settings.recentFiles, path) == picked);
    f.store.release(agent);
}

@("AppSession: a document held without a tab by a guess is not joined for the same format remembered, nor once a better one was found")
unittest
{
    auto settings = AppSettings.init;
    const a = testPath("/logs/a.log"), b = testPath("/logs/b.log");
    auto guess = new FakeDocument;
    guess.told = FormatTold.byFewLines;
    settings.recentFiles = [RecentFile(a, guess.choice, 1)];
    auto f = Fixture.make(settings);
    const guessHold = f.store.add(guess, a);
    assert(f.session.openFile(a).docId != guessHold.docId, "more lines would change the format remembered");
    assert(savedFormat(f.session.settings.recentFiles, a) == guess.choice);

    auto outdone = new FakeDocument;
    outdone.told = FormatTold.byFewLines;
    const outdoneHold = f.store.add(outdone, b);
    const joined = f.session.openFile(b).docId;
    assert(joined == outdoneHold.docId, "few lines still: the same log");
    f.session.closeTab(cast(int) joined.toInt());
    outdone.outdone = true;
    assert(f.session.openFile(b).docId != outdoneHold.docId, "detected by the lines there are now");
    f.store.release(guessHold);
    f.store.release(outdoneHold);
}

@("AppSession: Retry of a document whose format is a guess detects it again, the descriptions kept")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    f.records.guess = true;
    const id = f.session.openFile(path).docId;
    f.docOf(path).choice = FormatChoice("dlt", 0);
    f.docOf(path).choice.descriptions = testPath("/fibex/ecu.xml");
    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(!f.records.lastChoice.isSet, "not by the guess: told by the bytes");
    assert(f.records.lastChoice.descriptions == testPath("/fibex/ecu.xml"));
}

@("AppSession: the descriptions chosen while the format is a guess are remembered, the guess not")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.dlt");
    f.records.guess = true;
    f.session.openFile(path);
    auto doc = f.docOf(path);
    doc.choice.descriptions = testPath("/fibex/ecu.xml");
    doc.bus.publish(FormatReplaced(false));
    f.session.dispatchEvents();
    const saved = savedFormat(f.session.settings.recentFiles, path);
    assert(!saved.isSet && saved.descriptions == testPath("/fibex/ecu.xml"));

    // Unloaded while still a guess: not to be taken again at the next open
    doc.choice.descriptions = null;
    doc.bus.publish(FormatReplaced(false));
    f.session.dispatchEvents();
    assert(!savedFormat(f.session.settings.recentFiles, path).descriptions.length);
}

@("AppSession: a format that is a guess is not remembered for the log")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    f.records.guess = true;
    f.session.openFile(path);
    assert(!savedFormat(f.session.settings.recentFiles, path).isSet, "told by no byte: detected again next time");
    assert(f.session.settings.recentFiles[0].path == path, "listed all the same");
}

@("AppSession: why a stream shows no record is a state of its main view")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.docOf(path).bus.publish(StreamWaitChanged(StreamWait.connecting));
    f.session.dispatchEvents();
    const workspace = parseJSON(f.session.workspaceInfoJson())[0];
    assert(workspace["mainView"]["status"].str == "streamConnecting", workspace.toString);
    assert(f.session.takeScriptCalls().canFind!(c => c.name == "onMainViewChanged" && c.docId == cast(int) id.toInt()));
}

@("AppSession: a filter and a search that wait for the sort are told the views as waiting")
unittest
{
    import domain.document : OperationWaits;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    f.session.openFile(path);
    f.docOf(path).bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
    f.docOf(path).bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.docOf(path).bus.publish(OperationWaits(Document.Operation.BuildFilterIndex));
    f.docOf(path).bus.publish(OperationWaits(Document.Operation.BuildSearchIndex));
    f.session.dispatchEvents();
    const workspace = parseJSON(f.session.workspaceInfoJson())[0];
    assert(workspace["mainView"]["status"].str == "filtering" && workspace["mainView"]["waiting"].boolean,
        workspace.toString);
    assert(workspace["searchView"]["status"].str == "searching" && workspace["searchView"]["waiting"].boolean,
        workspace.toString);
}

@("AppSession: the mark of a stream's tab is in the snapshot and told when it changes; a file has none")
unittest
{
    import domain.document : StreamStatus, StreamStatusChanged;
    import log_core.byte_source : ByteSource;
    import std.algorithm : filter;
    import std.array : array;

    auto f = Fixture.make();
    const address = "udp://:3490";
    const id = f.session.openFile(address).docId;
    const file = testPath("/logs/a.log");
    f.session.openFile(file);
    // The first mark of a stream is told: a document opened anew in its tab (Retry, Open As)
    // has a tab that shows the mark of the one before
    auto opened = f.session.takeScriptCalls().filter!(c => c.name == "onStreamStatusChanged").array;
    assert(opened.length == 1 && opened[0].docId == cast(int) id.toInt(), "the stream only, at once");
    assert(parseJSON(opened[0].json)["indicator"].str == "retrying");

    auto stream = parseJSON(f.session.workspaceInfoJson())[0];
    assert(stream["stream"]["indicator"].str == "retrying", "not told yet: being connected: " ~ stream.toString);
    assert(stream["stream"]["byPort"].boolean);
    assert(parseJSON(f.session.workspaceInfoJson())[1]["stream"].isNull, "a file has no mark");

    f.docOf(address).bus.publish(StreamStatusChanged(StreamStatus(ByteSource.Link.online, false, false, true)));
    f.docOf(file).bus.publish(StreamStatusChanged(StreamStatus(ByteSource.Link.online, false, false, true)));
    f.session.dispatchEvents();
    auto calls = f.session.takeScriptCalls().filter!(c => c.name == "onStreamStatusChanged").array;
    import std.conv : to;
    assert(calls.length == 1 && calls[0].docId == cast(int) id.toInt(), "the stream only: " ~ calls.to!string);
    assert(parseJSON(calls[0].json)["indicator"].str == "receiving" && parseJSON(calls[0].json)["byPort"].boolean);
    assert(parseJSON(f.session.workspaceInfoJson())[0]["stream"]["indicator"].str == "receiving");

    // Another status with the same mark tells nothing
    f.docOf(address).bus.publish(StreamStatusChanged(StreamStatus(ByteSource.Link.online, false, false, true)));
    f.session.dispatchEvents();
    assert(!f.session.takeScriptCalls().canFind!(c => c.name == "onStreamStatusChanged"));
}

@("AppSession: the address of a stream is not shown in a folder")
unittest
{
    auto f = Fixture.make();
    assert(f.session.showInFolder("tcp://127.0.0.1:3490") != "", "there is no folder to show");
    assert(f.session.showInFolder("serial://COM3") != "");
}

@("AppSession: a stream has its address as its path, is named host:port, is shown again by the same address, and stays in the recent list as an address")
unittest
{
    auto f = Fixture.make();
    const address = "tcp://127.0.0.1:3490";
    const id = f.session.openFile(address).docId;
    assert(id.isValid);
    const tab = parseJSON(f.session.workspaceInfoJson())[0];
    assert(tab["path"].str == address && tab["name"].str == "TCP 127.0.0.1:3490");
    assert(parseJSON(f.session.documentInfoJson(id))["name"].str == "TCP 127.0.0.1:3490");
    assert(parseJSON(f.session.documentInfoJson(id))["stream"].boolean, "its menus say Address");
    assert(f.session.openFile("TCP://127.0.0.1:3490").docId == id, "the same stream: its tab");
    assert(f.session.settings.recentFiles[0].path == address, "kept as an address, not as a path of a file");

    const serial = f.session.openFile("serial:///dev/ttyUSB0?baud=9600").docId;
    assert(parseJSON(f.session.workspaceInfoJson())[1]["name"].str == "UART ttyUSB0 @ 9600");
    assert(parseJSON(f.session.documentInfoJson(serial))["name"].str == "UART ttyUSB0 @ 9600");
}

@("AppSession: a document whose file was truncated is opened anew in its tab, the script told")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    auto old = f.docOf(path);

    old.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    f.session.dispatchEvents();
    assert(f.docOf(path) !is old, "opened anew");
    assert(f.store.doc(id) is f.docOf(path), "in the place of the old one, with its id");
    const calls = f.session.takeScriptCalls();
    assert(calls.length > 0 && calls[0] == ScriptCall("onDocumentReopened", cast(int) id.toInt()));
}

@("AppSession: reopenAs opens the file anew in its tab by the format picked, and the recent list keeps it")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto old = f.docOf(path);

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat");
    assert(moved.error == "" && f.docOf(path) !is old, "opened anew");
    assert(f.store.doc(moved.docId) is f.docOf(path) && moved.docId != id, "other records: another document of the tab");
    assert(f.records.lastChoice.id == "logcat" && f.records.lastByHand);
    assert(savedFormat(f.session.settings.recentFiles, path).id == "logcat", "the next open is in it");
}

@("AppSession: reopenAs with no format detects the format again, not by the one the file had")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;

    assert(f.session.reopenAs(cast(int) id.toInt(), "").error == "");
    assert(!f.records.lastChoice.isSet && !f.records.lastByHand, "detected");
}

@("AppSession: a format that can't open the file leaves the document and the recent list as they were")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto old = f.docOf(path);
    const before = savedFormat(f.session.settings.recentFiles, path);

    f.records.refuseOpen = true;
    assert(f.session.reopenAs(cast(int) id.toInt(), "dlt").error == "no such file");
    assert(f.store.doc(id) is old, "not replaced");
    assert(savedFormat(f.session.settings.recentFiles, path) == before);
    assert(f.session.reopenAs(12345, "dlt").error != "", "a tab that is not open");
}

@("AppSession: the anchors of a file are not carried to other records, the filters are")
unittest
{
    auto settings = AppSettings.init;
    auto file = RecentFile(testPath("/logs/a.log"), FormatChoice("plain-text", 0), 1);
    file.anchors = [3, 5];
    file.filters = KeptFilters([SavedFilter("kept", "", true, null)]);
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    assert(f.docOf(path).anchored == [3, 5], "restored as the file was opened");

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat").docId;
    assert(f.docOf(path).anchored.length == 0, "the messages are others now");
    assert(savedAnchors(f.session.settings.recentFiles, path).length == 0, "and not kept for the next open");
    assert(f.session.filters(moved).saved().sets.length == 1 && f.session.filters(moved).saved().sets[0].name == "kept");
}

@("AppSession: reopenAs drops the anchors of the file even in a format of the same records, the filters stay")
unittest
{
    auto settings = AppSettings.init;
    auto file = RecentFile(testPath("/logs/a.log"), FormatChoice("plain-text", 0), 1);
    file.anchors = [3, 5];
    file.filters = KeptFilters([SavedFilter("kept", "", true, null)]);
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    assert(f.docOf(path).anchored == [3, 5], "restored as the file was opened");

    assert(f.session.reopenAs(cast(int) id.toInt(), "plain-text").error == "");
    assert(f.docOf(path).anchored.length == 0, "the file may hold other messages now");
    assert(savedAnchors(f.session.settings.recentFiles, path).length == 0, "and not kept for the next open");
    assert(f.session.settingsDue);
    assert(f.session.filters(id).saved().sets.length == 1 && f.session.filters(id).saved().sets[0].name == "kept");
}

@("AppSession.reopenAs: other records move the tab to another document in its place, active; the old one closed, the window told")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    const other = f.session.openFile(testPath("/logs/b.log")).docId;
    f.session.switchTab(cast(int) id.toInt());
    DocumentId[] gone;
    f.session.subscribeDocumentClosed((DocumentId docId) { gone ~= docId; });
    f.session.takeScriptCalls();

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat");
    assert(moved.error == "" && moved.docId.isValid && moved.docId != id, "another document");
    const docs = parseJSON(f.session.workspaceInfoJson()).array;
    assert(docs.length == 2 && docs[0]["id"].integer == moved.docId.toInt && docs[1]["id"].integer == other.toInt,
        "in the place of the old tab");
    assert(docs[0]["active"].boolean, "active as it was");
    assert(!f.store.isOpen(id), "nobody else held the old one: closed");
    assert(gone == [id], "the tables of the old id go");
    assert(f.store.doc(moved.docId) is f.docOf(path) && f.session.filters(moved.docId) !is null);
    assert(f.session.filters(id) is null && !f.session.findDocument(cast(int) id.toInt()).isValid);
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onDocumentOpened"), "the script moves its panel itself");
}

@("AppSession.reopenAs: the old document another holds lives on, its id, generation and document as they were, unfiltered and unsearched")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto old = f.docOf(path);
    const agent = f.store.hold(id); // an AI session, say
    scope (exit)
        f.store.release(agent);
    const generation = f.store.generation(id);

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat").docId;
    assert(moved != id && f.store.doc(moved) is f.docOf(path));
    assert(f.store.isOpen(id) && f.store.doc(id) is old && f.store.generation(id) == generation,
        "the agent's as it was");
    assert(f.store.holders(id) == 1, "the tab let it go");
    assert(old.filteredAnew == [null] && old.anchored.length == 0,
        "what the tab filtered and searched goes, its load too: nobody watches it");
}

@("AppSession.closeTab: what the tab filtered and searched goes from a document another holds still")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    const agent = f.store.hold(id); // an AI session, say
    scope (exit)
        f.store.release(agent);

    f.session.closeTab(cast(int) id.toInt());
    assert(f.store.isOpen(id) && f.docOf(path).filteredAnew == [null],
        "unfiltered and unsearched, a load going on too: nobody watches it");
}

@("AppSession.reopenAs: a format whose document another holds already: the tab takes it, none is opened anew")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    auto held = new FakeDocument; // opened by an AI session in logcat
    held.choice = FormatChoice("logcat", 1);
    held.told = FormatTold.chosen;
    held.shownState.loaded = true;
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);
    const id = f.session.openFile(path).docId;
    assert(id != agent.docId, "the file remembered nothing: detected, not the one chosen by the agent");
    auto first = f.docOf(path);

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat").docId;
    assert(moved == agent.docId, "its variant is the file's: the same records");
    assert(f.docOf(path) is first, "nothing opened anew");
    assert(held.filteredAnew.length == 1, "its views as a tab shows them, in one request");
    assert(f.store.holders(agent.docId) == 2 && !f.store.isOpen(id));
    assert(savedFormat(f.session.settings.recentFiles, path).id == "logcat", "the next open is in it");
}

@("AppSession.reopenAs: back to the format before, the tab returns to the document another held all along, no anchors of the file added")
unittest
{
    auto settings = AppSettings.init;
    auto file = RecentFile(testPath("/logs/a.log"), FormatChoice("plain-text", 0), 1);
    file.anchors = [3, 5];
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto first = f.docOf(path);
    first.told = FormatTold.chosen;
    first.shownState.loaded = true;
    assert(first.anchored == [3, 5]);
    const agent = f.store.hold(id);
    scope (exit)
        f.store.release(agent);

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat").docId;
    f.session.setAnchor(moved, 7, true);
    const back = f.session.reopenAs(cast(int) moved.toInt(), "plain-text").docId;
    assert(back == id && f.store.doc(id) is first, "the document of before, not opened anew");
    assert(!f.store.isOpen(moved), "the one in between nobody holds");
    assert(first.filteredAnew.length == 2, "unfiltered once the tab went, filtered as the tab shows it once back");
    assert(first.anchored == [3, 5], "its own anchors, none of the file added");
    assert(savedAnchors(f.session.settings.recentFiles, path).length == 0);
}

@("AppSession.reopenAs: a save of a file sent in the log, begun before, ends told by the new id")
unittest
{
    import core.atomic : atomicStore;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;

    const dir = buildPath(tempDir(), "dlt_session_attachments_moved");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.gateClosed = true;
    assert(f.session.startSaveAttachment(id, 0, buildPath(dir, "a.bin")) == "");
    auto bytes = doc.opened;
    scope (exit)
        atomicStore(bytes.gate, true); // a failed check leaves no thread waiting at it
    bytes.waitAtGate();

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat").docId;
    assert(moved != id);
    atomicStore(bytes.gate, true);
    const calls = saveCalls(f.session);
    assert(calls.length && calls[$ - 1].name == "onAttachmentSaved" && calls[$ - 1].docId == cast(int) moved.toInt(),
        "to the panel of the tab, now of the new id");
}

@("AppSession.reopenAs: the format the tab has picked again reads the file anew, not a document of it another holds")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFileAs(path, "plain-text").docId;
    auto held = new FakeDocument; // an AI session's, of the same format, decoded without the tab's FIBEX
    held.shownState.loaded = true;
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);
    const generation = f.store.generation(id);

    const again = f.session.reopenAs(cast(int) id.toInt(), "plain-text");
    assert(again.error == "" && again.docId == id, "the same tab's document, read anew");
    assert(f.store.generation(id) == generation + 1 && held.filteredAnew.length == 0);
}

@("AppSession.reopenAs: a format that reads the same records keeps the document's id, a new generation")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    const generation = f.store.generation(id);
    const again = f.session.reopenAs(cast(int) id.toInt(), "plain-text");
    assert(again.error == "" && again.docId == id && f.store.generation(id) == generation + 1);
}

@("AppSession: a document that can't be opened anew is shown lost, to be retried")
unittest
{
    import std.algorithm : any;
    import std.json : parseJSON;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    auto old = f.docOf(path);

    f.records.refuseOpen = true; // removed by the rotation meanwhile
    old.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    f.session.dispatchEvents();
    assert(f.docOf(path) is old, "not replaced");
    assert(old.givenUp, "nobody follows it: lost, and a stream takes no more");
    f.session.dispatchEvents(); // its SourceLost
    const calls = f.session.takeScriptCalls();
    assert(calls.any!(c => c.name == "onMainViewChanged" && parseJSON(c.json)["status"].str == "sourceLost"),
        "shown lost: not frozen on rows that are gone");
}

@("AppSession: the views of a new document reach the script after it is told of the document")
unittest
{
    import std.algorithm : countUntil;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.dispatchEvents();
    const calls = f.session.takeScriptCalls();
    const names = namesOf(calls);
    assert(names.length == 3 && names[0] == "onDocumentOpened", "the document first");
    assert(names.canFind("onMainViewChanged") && names.canFind("onSearchViewChanged"), "then both its views");
    const main = calls[names.countUntil("onMainViewChanged")];
    assert(parseJSON(main.json)["status"].str == "loadingFile");
    assert(main.docId == id.toInt());
}

@("AppSession: a tab closed by the user goes away at once, its file marked used")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const other = f.session.openFile(testPath("/logs/b.log")).docId;
    assert(pathsOf(f.session.settings.recentFiles) == [testPath("/logs/b.log"), testPath("/logs/a.log")]);

    f.session.closeTab(cast(int) id.toInt());
    assert(!f.session.findDocument(cast(int) id.toInt()).isValid);
    assert(pathsOf(f.session.settings.recentFiles) == [testPath("/logs/a.log"), testPath("/logs/b.log")], "used now: on top");
    assert(f.session.takeScriptCalls().canFind!(c => c.name == "onMainViewChanged" && c.docId == cast(int) other.toInt()),
        "the views of b are still told");
}

@("AppSession: a document an AI session holds without a tab gets the tab, no other is opened")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    auto agentsOwn = new FakeDocument; // opened by an AI session: no tab
    agentsOwn.shownState.loaded = true;
    const agent = f.store.add(agentsOwn, path);

    const opened = f.session.openFile(path).docId;
    assert(opened == agent.docId, "the same document");
    assert(path !in f.records.opened, "nothing opened anew");
    assert(f.session.findDocument(cast(int) opened.toInt()).isValid && f.store.holders(opened) == 2);
    assert(namesOf(f.session.takeScriptCalls()).canFind("onDocumentOpened"));
    const docs = parseJSON(f.session.workspaceInfoJson()).array;
    assert(docs.length == 1 && docs[0]["mainView"]["status"].str == "ready", "loaded long ago: shown, not loading");
    assert(docs[0]["searchView"]["status"].str == "ready");
    assert(f.session.openFile(path).docId == opened, "then its tab is shown");

    f.session.closeTab(cast(int) opened.toInt());
    assert(f.store.isOpen(opened), "the agent holds it still");
    assert(f.session.openFile(path).docId == opened, "a tab again, on the same document");
    f.store.release(agent);
}

@("AppSession: a document an agent holds goes back to the order of the file once its tab is closed")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    auto held = new FakeDocument;
    held.shownState.loaded = true;
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);
    const id = f.session.openFile(path).docId;
    held.sortState.shown = ViewOrder.byTime;
    held.orderCalls = null;
    f.session.closeDocument(id);
    assert(held.orderCalls == ["showFileOrder"], "nobody watches it sorted");
}

@("AppSession: a document joined by a tab is searched no more, filtered as the file was, its anchors the file's")
unittest
{
    auto settings = AppSettings.init;
    auto file = RecentFile(testPath("/logs/a.log"), FormatChoice.init, 1);
    file.anchors = [3, 5];
    auto made = new DocumentFilters(new PlainTextFormat(), (filter) {}, () => false);
    assert(made.newSet().empty && made.addRule(0,
        `{"name": "kept", "conditions": [{"column": "payload", "check": "contains", "value": "x"}]}`).empty);
    file.filters = made.saved;
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    const path = testPath("/logs/a.log");
    import log_core.search_filter : ChipKind, SearchChip;
    auto held = new FakeDocument;
    held.shownState.loaded = true;
    held.applySearchFilter(SearchFilter.fromChips([SearchChip("x")])); // what the tab closed before searched
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);

    f.session.openFile(path);
    assert(held.filteredAnew.length == 1 && held.filteredAnew[0] !is null, "filtered by the set of the file");
    assert(held.searchFilter is null && held.searches.length == 1, "the search of the tab before goes with it");
    assert(held.viewFilters.length == 0, "in one request");
    assert(held.anchored == [3, 5] && held.imports == 0, "the anchors of the user, in the same request");
}

@("AppSession: a document joined with its views as they are keeps the boxes of the filters of the file after a cancel")
unittest
{
    auto settings = AppSettings.init;
    auto file = RecentFile(testPath("/logs/a.log"), FormatChoice.init, 1);
    file.filters = KeptFilters([SavedFilter("kept", "", true, null)]); // filters nothing: no pass
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    auto held = new FakeDocument;
    held.shownState.loaded = true;
    const agent = f.store.add(held, testPath("/logs/a.log"));
    scope (exit)
        f.store.release(agent);

    const opened = f.session.openFile(testPath("/logs/a.log")).docId;
    auto filters = f.session.filters(opened);
    assert(filters.addRule(0, `{"name": "later", "conditions": [{"column": "payload", "check": "contains", "value": "x"}]}`).empty);
    filters.restoreShownAndFilter(); // as a cancel of that filter does
    assert(filters.sets.length == 1 && filters.sets[0].enabled && filters.sets[0].rules.length == 0, "the view shows them: applied");
}

@("AppSession: the filters of the file waiting for the sort in a document joined, cancelled: their boxes off, as the view shows")
unittest
{
    import domain.document : OperationWaits;

    auto settings = AppSettings.init;
    const path = testPath("/logs/a.log");
    auto file = RecentFile(path, FormatChoice.init, 1);
    auto made = new DocumentFilters(new PlainTextFormat(), (filter) {}, () => false);
    assert(made.newSet().empty && made.addRule(0,
        `{"name": "kept", "conditions": [{"column": "payload", "check": "contains", "value": "x"}]}`).empty);
    file.filters = made.saved;
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    auto held = new FakeDocument;
    held.shownState.loaded = true;
    held.rebuildsAnew = true;
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);

    const id = f.session.openFile(path).docId;
    assert(f.session.filters(id).sets[0].enabled, "asked");
    held.bus.publish(OperationWaits(Document.Operation.BuildFilterIndex));
    f.session.dispatchEvents();
    held.cancelled = Document.CancelOutcome.dropped;
    f.session.cancelMainView(id);
    const sets = f.session.filters(id).sets;
    assert(sets.length == 1 && !sets[0].enabled, "the view has no filter; the set stays, off");
    assert(held.viewFilters.length == 0, "nothing filtered anew");
}

@("AppSession: a stream joined by a tab is given no anchors of the recent list")
unittest
{
    auto settings = AppSettings.init;
    auto file = RecentFile("tcp://127.0.0.1:3490", FormatChoice.init, 1);
    file.anchors = [3];
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    auto held = new FakeDocument;
    held.shownState.loaded = true;
    const agent = f.store.add(held, "tcp://127.0.0.1:3490");
    scope (exit)
        f.store.release(agent);

    f.session.openFile("tcp://127.0.0.1:3490");
    assert(held.filteredAnew == [null] && held.anchored.length == 0, "its anchors are its own");
}

@("AppSession: a document held without a tab that failed, or reads other records, is not joined")
unittest
{
    auto settings = AppSettings.init;
    settings.recentFiles = [RecentFile(testPath("/logs/b.log"), FormatChoice("logcat", 0), 1)];
    auto f = Fixture.make(settings);
    const a = testPath("/logs/a.log"), b = testPath("/logs/b.log");
    auto failed = new FakeDocument;
    failed.shownState.error = TrText("broken");
    const failedHold = f.store.add(failed, a);
    auto other = new FakeDocument; // plain text, the file remembered as logcat
    const otherHold = f.store.add(other, b);
    scope (exit)
    {
        f.store.release(failedHold);
        f.store.release(otherHold);
    }

    assert(f.session.openFile(a).docId != failedHold.docId && a in f.records.opened, "opened anew");
    assert(f.session.openFile(b).docId != otherHold.docId && b in f.records.opened, "read as the file is remembered");

    // Of two held without a tab, the one that fits
    auto g = Fixture.make();
    auto broken = new FakeDocument;
    broken.shownState.error = TrText("broken");
    const first = g.store.add(broken, a);
    const second = g.store.add(new FakeDocument, a);
    assert(g.session.openFile(a).docId == second.docId);
    g.store.release(first);
    g.store.release(second);
}

@("AppSession: a document held without a tab is joined whatever variant its text format was remembered with, not of DLT")
unittest
{
    foreach (format; ["logcat", "dlt"])
    {
        auto settings = AppSettings.init;
        const path = testPath("/logs/a.log");
        settings.recentFiles = [RecentFile(path, FormatChoice(format, 0), 1)];
        auto f = Fixture.make(settings);
        auto agentsOwn = new FakeDocument;
        agentsOwn.choice = FormatChoice(format, 1);
        const agent = f.store.add(agentsOwn, path);
        scope (exit)
            f.store.release(agent);

        const joined = f.session.openFile(path).docId == agent.docId;
        assert(joined == (format == "logcat"), format);
        if (joined)
            assert(savedFormat(f.session.settings.recentFiles, path) == agentsOwn.choice, "remembered as it is read");
        else
            assert(f.records.lastOrigin == ChoiceOrigin.remembered);
    }
}

@("AppSession: a document held without a tab whose source is lost is not joined")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    auto lost = new FakeDocument;
    lost.shownState.sourceLost = true; // no error: lost between passes
    const agent = f.store.add(lost, path);
    scope (exit)
        f.store.release(agent);

    assert(f.session.openFile(path).docId != agent.docId && path in f.records.opened, "opened anew");
    assert(f.store.doc(agent.docId) is lost, "the agent keeps the old one");
}

@("AppSession: a file remembered with a FIBEX is not joined to a document decoding it without; the recent list keeps it")
unittest
{
    auto fibex = FormatChoice("dlt", 0);
    fibex.descriptions = testPath("/fibex/a.xml");
    auto settings = AppSettings.init;
    const path = testPath("/logs/a.dlt");
    settings.recentFiles = [RecentFile(path, fibex, 1)];
    auto f = Fixture.make(settings);
    auto agentsOwn = new FakeDocument; // the agent opened it detected: no FIBEX
    agentsOwn.choice = FormatChoice("dlt", 0);
    const agent = f.store.add(agentsOwn, path);
    scope (exit)
        f.store.release(agent);

    assert(f.session.openFile(path).docId != agent.docId && path in f.records.opened, "opened anew");
    assert(f.records.lastChoice == fibex, "with its FIBEX");
}

@("AppSession: an open that detects the format again joins a document whose format was detected, not one chosen")
unittest
{
    auto f = Fixture.make();
    const a = testPath("/logs/a.log"), b = testPath("/logs/b.log");
    auto chosen = new FakeDocument; // the tab closed before had it picked by hand
    chosen.told = FormatTold.chosen;
    const chosenHold = f.store.add(chosen, a);
    const detectedHold = f.store.add(new FakeDocument, b);
    scope (exit)
    {
        f.store.release(chosenHold);
        f.store.release(detectedHold);
    }

    assert(f.session.openFileAs(a, "").docId != chosenHold.docId && a in f.records.opened, "detected anew");
    assert(f.session.openFileAs(b, "").docId == detectedHold.docId);
}

@("AppSession: a log held without a tab, asked for in another format, is read beside it over the same bytes")
unittest
{
    auto settings = AppSettings.init;
    const address = "tcp://127.0.0.1:3490";
    settings.recentFiles = [RecentFile(address, FormatChoice("logcat", 0), 1)];
    auto f = Fixture.make(settings);
    auto held = new FakeDocument; // plain text
    auto beside = new FakeDocument;
    beside.choice = FormatChoice("logcat", 0);
    held.offered = beside;
    FormatChoice asked;
    held.asked = &asked;
    const agent = f.store.add(held, address);
    scope (exit)
        f.store.release(agent);
    const generation = f.store.generation(agent.docId);

    const opened = f.session.openFile(address).docId;
    assert(opened.isValid && opened != agent.docId, "a document of its own");
    assert(f.store.doc(opened) is beside && asked == FormatChoice("logcat", 0), "over the bytes of the held one");
    assert(address !in f.records.opened, "not connected again");
    assert(f.store.doc(agent.docId) is held && f.store.generation(agent.docId) == generation, "the agent's as it was");
}

@("AppSession: a document held without a tab, opened anew as it asks, gets no UI side of a tab")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    auto held = new FakeDocument;
    auto anew = new FakeDocument;
    anew.choice = FormatChoice("logcat", 0);
    held.offered = anew;
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);

    held.bus.publish(ReopenWanted(ReopenWanted.Why.formatTold, FormatChoice("logcat", 0)));
    f.session.dispatchEvents();
    assert(f.store.doc(agent.docId) !is held, "opened anew for its holder");
    assert(f.session.filters(agent.docId) is null, "no tab: nothing of one");

    anew.shownState.loaded = true;
    assert(f.session.openFile(path, FormatChoice("logcat", 0)).docId == agent.docId, "a tab joins it later");
    assert(f.session.filters(agent.docId) !is null);
}

@("AppSession: a stream joined by a tab shows the mark of what it told last")
unittest
{
    import domain.document : StreamStatus;
    import log_core.byte_source : ByteSource;
    import std.json : parseJSON;

    auto f = Fixture.make();
    auto stream = new FakeDocument;
    stream.shownState.loaded = true;
    stream.shownState.streamStatusTold = true;
    stream.shownState.streamStatus = StreamStatus(ByteSource.Link.online, false, false, true);
    const agent = f.store.add(stream, "tcp://127.0.0.1:3490");
    scope (exit)
        f.store.release(agent);

    assert(f.session.openFile("tcp://127.0.0.1:3490").docId == agent.docId, "no second connection");
    const docs = parseJSON(f.session.workspaceInfoJson()).array;
    assert(docs[0]["stream"]["indicator"].str == "receiving");
}

@("AppSession: a tab closed keeps its document open while another holder holds it")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const agent = f.store.hold(id); // an AI session, say
    assert(agent.isValid);

    f.session.closeTab(cast(int) id.toInt());
    assert(!f.session.findDocument(cast(int) id.toInt()).isValid, "no tab");
    assert(parseJSON(f.session.workspaceInfoJson()).array.length == 0);
    assert(f.store.doc(id) is f.docOf(testPath("/logs/a.log")), "still open for its holder");

    f.store.release(agent);
    assert(!f.store.isOpen(id), "closed by its last holder");
}

@("AppSession: the tab of a document going is told to everyone who subscribed, by closing it and by closing all")
unittest
{
    auto f = Fixture.make();
    DocumentId[] gone, alsoGone;
    f.session.subscribeDocumentClosed((DocumentId docId) { gone ~= docId; });
    f.session.subscribeDocumentClosed((DocumentId docId) { alsoGone ~= docId; });
    const a = f.session.openFile(testPath("/logs/a.log")).docId;
    const b = f.session.openFile(testPath("/logs/b.log")).docId;
    f.session.closeTab(cast(int) a.toInt());
    assert(gone == [a] && alsoGone == [a]);
    f.session.closeAll();
    assert(gone == [a, b] && alsoGone == [a, b]);
}

@("AppSession: another holder releasing its hold twice leaves the tab its document")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const agent = f.store.hold(id);
    f.store.release(agent);
    f.store.release(agent);
    assert(f.store.isOpen(id), "the hold of the tab stays");

    f.session.closeTab(cast(int) id.toInt());
    assert(!f.store.isOpen(id), "closed with its tab");
}

@("AppSession: the settings are written from the idle loop, once for the changes before it")
unittest
{
    auto f = Fixture.make();
    assert(!f.session.settingsDue, "nothing changed");

    f.session.openFile(testPath("/logs/a.log"));
    f.session.openFile(testPath("/logs/b.log"));
    assert(f.writes.length == 0, "not written during the calls");
    assert(f.session.settingsDue);
    f.session.saveSettings(`{"theme": "dark"}`);
    assert(f.writes.length == 1, "both changes in one write");
    assert(f.writes[0].theme == "dark", "the state of the script is merged in");
    assert(pathsOf(f.writes[0].recentFiles) == [testPath("/logs/b.log"), testPath("/logs/a.log")]);
    assert(!f.session.settingsDue, "written: nothing changed since");
}

@("AppSession: on close the settings are written at once, the open files on top")
unittest
{
    auto f = Fixture.make();
    f.session.openFile(testPath("/logs/a.log"));
    const closed = f.session.openFile(testPath("/logs/c.log")).docId;
    f.session.closeTab(cast(int) closed.toInt());
    assert(pathsOf(f.session.settings.recentFiles) == [testPath("/logs/c.log"), testPath("/logs/a.log")]);

    f.session.saveOnClose(`{"tableFontSize": 120}`);
    assert(f.writes.length == 1 && f.writes[0].tableFontSize == 120);
    assert(pathsOf(f.writes[0].recentFiles) == [testPath("/logs/a.log"), testPath("/logs/c.log")],
        "the open files were used until now");
}

@("AppSession: once the window closes the script is no longer asked; the rest is written on exit")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.saveOnClose(`{}`);
    assert(f.session.closing);

    f.session.closeTab(cast(int) id.toInt());
    f.session.dispatchEvents();
    assert(!f.session.settingsDue, "no getAppState() of a closing window");

    f.session.finish();
    assert(f.writes.length == 2, "written without the state of the script");
    assert(f.session.findDocument(cast(int) id.toInt()) == DocumentId.init);
}


@("AppSession.settingsChanged: the settings are due at once (a window moved or resized, a size zoomed), not once the window closes")
unittest
{
    auto f = Fixture.make();
    assert(!f.session.settingsDue);
    f.session.settingsChanged();
    assert(f.session.settingsDue, "written by the idle loop with the frame of getAppState()");
    f.session.saveSettings(`{"windowRect": {"left": 10, "top": 20, "width": 300, "height": 400}}`);
    assert(f.writes[$ - 1].windowRect == WindowRect(10, 20, 300, 400));

    f.session.saveOnClose(`{}`);
    f.session.settingsChanged();
    assert(!f.session.settingsDue, "no getAppState() of a closing window");
}

@("AppSession: the application terminates (macOS Quit): written with the state of the script, documents closed")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.terminate(`{"tableFontSize": 120}`);
    assert(f.writes.length == 1 && f.writes[0].tableFontSize == 120);
    assert(pathsOf(f.writes[0].recentFiles) == [testPath("/logs/a.log")]);
    assert(f.session.closing);
    assert(f.session.findDocument(cast(int) id.toInt()) == DocumentId.init, "documents closed");
}

@("AppSession: the application terminates: documents held by others are closed too")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.store.hold(id); // an AI session, say: main() never closes the store on this path
    f.session.terminate(`{}`);
    assert(!f.store.isOpen(id), "no document is left with its threads running");
}

@("AppSession: terminating after the window closed keeps what the window wrote")
unittest
{
    auto f = Fixture.make();
    f.session.saveOnClose(`{"tableFontSize": 130}`);
    f.session.terminate(`{"tableFontSize": 90}`); // the window is gone: no state of the script
    assert(f.writes.length == 1, "nothing changed since the window wrote");
    assert(f.session.settings.tableFontSize == 130);
}


@("AppSession: the info of a document: its file, its size, its format and how many records it has")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.docOf(testPath("/logs/a.log")).records = 1234;
    f.docOf(testPath("/logs/a.log")).bytes = 5_000_000_000;
    const info = parseJSON(f.session.documentInfoJson(id));
    assert(info["name"].str == "a.log");
    assert(info["path"].str == testPath("/logs/a.log"));
    assert(info["format"].str == "Plain text", info["format"].str);
    assert(info["records"].integer == 1234);
    assert(info["bytes"].integer == 5_000_000_000);
    assert(!info["openedTrimmed"].boolean, "nothing gone");
}

@("AppSession: the counts of the views: the document's, and whether it is searched")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    auto doc = f.docOf(testPath("/logs/a.log"));
    doc.counts = ViewCounts(90, 20, 7, false, 3);

    auto counts = parseJSON(f.session.viewCountsJson(id));
    assert(counts["total"].integer == 90 && counts["shown"].integer == 20 && counts["found"].integer == 7
        && counts["unshown"].integer == 3);
    assert(!counts["filtered"].boolean && !counts["searched"].boolean);

    doc.counts.filtered = true;
    assert(f.session.startChipSearch(id, `[{"text": "a", "kind": "text", "matchCase": false}]`) == "");
    counts = parseJSON(f.session.viewCountsJson(id));
    assert(counts["filtered"].boolean && counts["searched"].boolean);

    assert(f.session.viewCountsJson(DocumentId.init) == "null");
}

@("AppSession: the info of a stream whose head went tells the records and the bytes it keeps, its first message and whether it was opened trimmed")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    auto doc = f.docOf(testPath("/logs/a.log"));
    doc.records = 1234;
    doc.bytes = 5_000;
    doc.shownState.firstRecord = 1000;
    doc.shownState.head = 4_000;
    const info = parseJSON(f.session.documentInfoJson(id));
    assert(info["records"].integer == 234 && info["bytes"].integer == 1_000);
    assert(info["firstRecord"].integer == 1000, "Go to Message starts there");
    assert(!info["openedTrimmed"].boolean && !info["damaged"].boolean);
    doc.shownState.damaged = true;
    assert(parseJSON(f.session.documentInfoJson(id))["damaged"].boolean);
    doc.shownState.openedTrimmed = true;
    assert(parseJSON(f.session.documentInfoJson(id))["openedTrimmed"].boolean);
}

@("AppSession.loadDescriptions: a FIBEX asked of a DLT log, dropped by unloadDescriptions; refused for a text log")
unittest
{
    import formats.dlt.format : DltFormat;

    auto f = Fixture.make();
    const dlt = f.session.openFile(testPath("/logs/a.dlt")).docId;
    f.docOf(testPath("/logs/a.dlt")).shown = new DltFormat();
    assert(f.session.loadDescriptions(dlt, testPath("/fibex/ecu.xml")) == "");
    assert(f.session.unloadDescriptions(dlt) == "");
    assert(f.docOf(testPath("/logs/a.dlt")).loads == [testPath("/fibex/ecu.xml"), ""]);

    const text = f.session.openFile(testPath("/logs/b.log")).docId;
    assert(f.session.loadDescriptions(text, testPath("/fibex/ecu.xml")).length, "a text log takes none");
    assert(f.session.unloadDescriptions(text).length);
    assert(f.docOf(testPath("/logs/b.log")).loads.length == 0);
    assert(f.session.loadDescriptions(DocumentId.init, testPath("/fibex/ecu.xml")).length, "not open");
}

@("AppSession: the info of a document tells the descriptions of a DLT log, none for a text log")
unittest
{
    import formats.dlt.format : DltFormat;
    import utils.tr_text : trText;

    auto f = Fixture.make();
    const text = f.session.openFile(testPath("/logs/b.log")).docId;
    assert(parseJSON(f.session.documentInfoJson(text))["descriptions"].isNull, "no FIBEX row");

    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.shown = new DltFormat();
    auto none = parseJSON(f.session.documentInfoJson(id))["descriptions"];
    assert(none["taken"].str == "" && none["choice"].str == "" && none["read"].str == "");
    assert(!none["folder"].boolean && !none["reading"].boolean && none["problem"].str == "" && none["leftOut"].str == "");

    doc.choice = FormatChoice("dlt", 0);
    doc.choice.descriptions = testPath("/fibex");
    doc.described = DescriptionsState(testPath("/fibex"), true, trText("one left out"), testPath("/fibex/new.xml"), false,
        trText("no such file"));
    auto d = parseJSON(f.session.documentInfoJson(id))["descriptions"];
    assert(d["taken"].str == testPath("/fibex") && d["folder"].boolean && d["choice"].str == testPath("/fibex"));
    assert(d["read"].str == testPath("/fibex/new.xml") && !d["reading"].boolean);
    assert(d["problem"].str == "no such file" && d["leftOut"].str == "one left out", "the reasons for the user");
}

@("AppSession: a format choice replaced is written to the recent list in place, the File Info told")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    f.session.openFile(testPath("/logs/b.log"));
    f.session.saveSettings("{}");
    f.session.takeScriptCalls();
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.choice = FormatChoice("dlt", 0);
    doc.choice.descriptions = testPath("/fibex/ecu.xml");
    doc.bus.publish(FormatReplaced(true));
    f.session.dispatchEvents();

    assert(savedFormat(f.session.settings.recentFiles, testPath("/logs/a.dlt")) == doc.choice);
    assert(pathsOf(f.session.settings.recentFiles) == [testPath("/logs/b.log"), testPath("/logs/a.dlt")],
        "in place, not moved on top");
    assert(f.session.settingsDue, "written by the next idle round");
    const calls = f.session.takeScriptCalls();
    assert(calls.canFind(ScriptCall("onFileInfoChanged", cast(int) id.toInt())));

    f.session.saveSettings("{}");
    doc.bus.publish(FormatReplaced(true)); // the same FIBEX read anew
    f.session.dispatchEvents();
    assert(!f.session.settingsDue, "the same choice: nothing to write");
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onFileInfoChanged", cast(int) id.toInt())));
}

@("AppSession: the script is told when the descriptions of a document change, once a change")
unittest
{
    import std.algorithm : count;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    f.session.saveSettings("{}");
    f.session.takeScriptCalls();
    f.docOf(testPath("/logs/a.dlt")).bus.publish(DescriptionsChanged());
    f.session.dispatchEvents();
    f.docOf(testPath("/logs/a.dlt")).bus.publish(DescriptionsChanged());
    f.session.dispatchEvents(); // the script has not taken the calls yet
    assert(f.session.takeScriptCalls().count(ScriptCall("onFileInfoChanged", cast(int) id.toInt())) == 1, "told once");
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onFileInfoChanged"), "and not again");
    assert(!f.session.settingsDue, "the choice didn't change");
}

@("AppSession: the script is told when the time summary of a document grew: File Info shows its time range")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.takeScriptCalls();
    f.docOf(testPath("/logs/a.log")).bus.publish(TimeSummaryChanged());
    f.session.dispatchEvents();
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onFileInfoChanged", cast(int) id.toInt())));
}

@("AppSession.timeRangeJson: null while not known or not open")
unittest
{
    import std.datetime.timezone : UTC;
    import utils.date_order : DateOrder;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    assert(f.session.timeRangeJson(id, DateOrder.ymd, UTC()) == "null", "no records leased");
    assert(f.session.timeRangeJson(DocumentId.init, DateOrder.ymd, UTC()) == "null");
}

@("AppSession: the files sent in the log of a document, as the script lists them")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    Attachment a;
    a.id = 0;
    a.name = "trigger.tar.lz4";
    a.date = "Mon Nov  3 10:19:51 2025\n";
    a.size = 119_480_325;
    a.packets = 116_681;
    a.received = 32_590;
    a.inTurn = 32_590;
    a.state = AttachmentState.incomplete;
    a.record = 1234;
    a.lastRecord = 5678;
    a.hasSerial = true;
    a.serial = 3_033_975_044;
    a.type = FileType("tar.lz4", FileKind.archive, "tar.lz4");
    Attachment b;
    b.type = FileType("binary", FileKind.binary, "");
    b.id = 1;
    b.state = AttachmentState.failed;
    b.error = -400;
    b.osError = -2;
    f.docOf(testPath("/logs/a.dlt")).files = [a, b];

    const list = parseJSON(f.session.attachmentsJson(id)).array;
    assert(list.length == 2);
    assert(list[0]["id"].integer == 0 && list[0]["name"].str == "trigger.tar.lz4");
    assert(list[0]["date"].str == "Mon Nov  3 10:19:51 2025\n");
    assert(list[0]["size"].integer == 119_480_325 && list[0]["packets"].integer == 116_681);
    assert(list[0]["received"].integer == 32_590 && list[0]["inTurn"].integer == 32_590);
    assert(list[0]["state"].str == "incomplete" && list[0]["record"].integer == 1234);
    assert(list[0]["lastRecord"].integer == 5678);
    assert(list[0]["serial"].integer == 3_033_975_044);
    assert(list[1]["state"].str == "failed" && list[1]["serial"].isNull);
    assert(list[1]["error"].integer == -400 && list[1]["osError"].integer == -2);
    assert(list[0]["type"].str == "tar.lz4" && list[0]["kind"].str == "archive" && list[0]["ext"].str == "tar.lz4");
    assert(list[0]["preview"].str == "", "no picture");
    assert(list[1]["type"].str == "binary" && list[1]["kind"].str == "binary" && list[1]["ext"].str == "");
    assert(f.session.attachmentsJson(DocumentId.init) == "[]", "a document that isn't open");

    // The texts of the log go to the DOM: safe there (a NUL faults Sciter), as the text of a file
    Attachment d;
    d.id = 3;
    d.name = "a\x00b\x07.bin";
    d.date = "today\x00";
    f.docOf(testPath("/logs/a.dlt")).files = [d];
    const cleaned = parseJSON(f.session.attachmentsJson(id)).array[0];
    assert(cleaned["name"].str == "a\u2400b\u2407.bin" && cleaned["date"].str == "today\u2400");

    // A picture: the address it is loaded by, of the generation of the document and its state
    Attachment c;
    c.id = 2;
    c.name = "shot.png";
    c.inTurn = 3;
    c.state = AttachmentState.sending;
    c.type = FileType("png", FileKind.image, "png");
    f.docOf(testPath("/logs/a.dlt")).files = [a, b, c];
    const picture = parseJSON(f.session.attachmentsJson(id)).array[2];
    assert(picture["kind"].str == "image");
    assert(picture["preview"].str == attachmentUrl(cast(int) id.toInt(), f.store.generation(id), 2, "sending"));
    c.inTurn = 0;
    f.docOf(testPath("/logs/a.dlt")).files = [c];
    assert(parseJSON(f.session.attachmentsJson(id)).array[0]["preview"].str == "", "nothing of it came");
}

@("AppSession: the bytes of a picture by its address; none for an address of a log opened anew, or of no file")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    const doc = cast(int) id.toInt();
    const first = f.store.generation(id);
    assert(f.session.attachmentBytesOfUrl(attachmentUrl(doc, first, 0, "complete")) == [1, 2, 3, 4, 5]);
    assert(f.session.attachmentBytesOfUrl("this://attachment/x") is null);
    assert(f.session.attachmentBytesOfUrl(attachmentUrl(doc + 1, first, 0, "complete")) is null, "no such document");
    f.docOf(testPath("/logs/a.dlt")).refuse = true;
    assert(f.session.attachmentBytesOfUrl(attachmentUrl(doc, first, 0, "complete")) is null, "a file that can't be opened");
    assert(f.session.retryDocument(doc) == "");
    assert(f.session.attachmentBytesOfUrl(attachmentUrl(doc, first, 0, "complete")) is null,
        "the log opened anew numbers its files anew: the address of before names no file");
    const anew = f.store.generation(id);
    assert(anew != first);
    assert(f.session.attachmentBytesOfUrl(attachmentUrl(doc, anew, 0, "complete")) == [1, 2, 3, 4, 5]);
}

version (unittest)
{
    //! The calls of the script telling the end of a read of a text, till one comes (5 s at most)
    private ScriptCall[] textCalls(AppSession session)
    {
        import std.algorithm : filter;
        import std.array : array;

        ScriptCall[] calls;
        waitUntil(() {
            calls ~= session.takeScriptCalls().filter!(c => c.name == "onAttachmentText").array;
            return calls.length > 0;
        }, "the text of the file");
        return calls;
    }
}

@("AppSession: the text of a file is read in the background, the whole of it, safe for the DOM; its end is told with the number of the read")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.fileContent = cast(immutable(ubyte)[]) "a\x00b\n";
    const read = parseJSON(f.session.startAttachmentText(id, 0))["read"].integer;
    auto calls = textCalls(f.session);
    assert(calls.length == 1 && calls[0].docId == cast(int) id.toInt());
    assert(parseJSON(calls[0].json)["read"].integer == read);
    assert(calls[0].hasText && calls[0].text == "a\u2400b\n"w, "the text apart from the JSON, in UTF-16");

    auto big = new ubyte[](3 * 1024 * 1024);
    big[] = 'x';
    doc.fileContent = big.idup;
    const second = parseJSON(f.session.startAttachmentText(id, 0))["read"].integer;
    assert(second != read, "each read its own number");
    calls = textCalls(f.session);
    assert(parseJSON(calls[0].json)["read"].integer == second && calls[0].text.length == big.length,
        "no limit: a file of megabytes is shown whole");

    doc.refuse = true;
    assert(parseJSON(f.session.startAttachmentText(id, 0))["error"].str == "no such file in the log");
    doc.refuse = false;
    const closed = parseJSON(f.session.startAttachmentText(DocumentId.init, 0));
    assert("read" !in closed && closed["error"].str.canFind("not open"), closed.toString);
}

@("AppSession: a read or a save that fails to start by what is no TrTextException is refused, an internal error, not thrown at the script")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    f.docOf(testPath("/logs/a.dlt")).broken = true;
    const read = parseJSON(f.session.startAttachmentText(id, 0));
    assert("read" !in read && read["error"].str.canFind("internal error") && !read["error"].str.canFind("broken"),
        read.toString);
    const save = f.session.startSaveAttachment(id, 0, "/nowhere/a.bin");
    assert(save.canFind("internal error") && !save.canFind("broken"), save);
}

@("AppSession: the read of a text is given up when its tab closes, and when the application ends")
unittest
{
    import core.atomic : atomicLoad;
    import std.algorithm : canFind;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.gateClosed = true; // its second packet waits: only a cancel ends it
    f.session.startAttachmentText(id, 0);
    auto opened = doc.opened;
    opened.waitAtGate();
    f.session.closeTab(cast(int) id.toInt());
    waitUntil(() => atomicLoad(opened.closed), "cancelled: its log let go");
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onAttachmentText"), "not told");

    const other = f.session.openFile(testPath("/logs/b.dlt")).docId;
    auto second = f.docOf(testPath("/logs/b.dlt"));
    second.gateClosed = true;
    f.session.startAttachmentText(other, 0);
    auto stuck = second.opened; // the document goes with finish
    stuck.waitAtGate();
    f.session.finish(); // the gate stays shut: its cancel ends it, waited for
    assert(atomicLoad(stuck.closed));
}

@("AppSession: the read of a text is given up when its log is opened anew: its files are numbered anew")
unittest
{
    import core.atomic : atomicLoad;
    import std.algorithm : canFind;

    auto f = Fixture.make();
    scope (exit)
        f.session.finish(); // a read left waiting at its gate is stopped
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.gateClosed = true; // its second packet waits: only a cancel ends it
    f.session.startAttachmentText(id, 0);
    auto opened = doc.opened;
    opened.waitAtGate();
    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    waitUntil(() => atomicLoad(opened.closed), "cancelled: the old log let go");
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onAttachmentText"), "not told");
}

@("AppSession: the script is told when the files sent in a log change, once a change")
unittest
{
    import std.algorithm : count;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    f.session.takeScriptCalls();
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onAttachmentsChanged"), "none yet");

    f.docOf(testPath("/logs/a.dlt")).bus.publish(AttachmentsChanged());
    f.session.dispatchEvents();
    f.docOf(testPath("/logs/a.dlt")).bus.publish(AttachmentsChanged());
    f.session.dispatchEvents(); // the script has not taken the calls yet
    const calls = f.session.takeScriptCalls();
    assert(calls.count(ScriptCall("onAttachmentsChanged", cast(int) id.toInt())) == 1, "told once");
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onAttachmentsChanged"), "and not again");
}

@("AppSession: the order of a document is asked of it by its id; its state comes as JSON, null for none open")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    f.session.startTimeSort(id);
    f.session.cancelOrderChange(id);
    f.session.showFileOrder(id);
    assert(doc.orderCalls == ["startTimeSort", "cancelOrderChange", "showFileOrder"]);
    doc.sortState.phase = OrderChangePhase.runs;
    assert(parseJSON(f.session.orderStateJson(id))["phase"].str == "runs");

    const gone = DocumentId.init;
    assert(f.session.orderStateJson(gone) == "null");
    f.session.startTimeSort(gone); // none open: nothing
    f.session.cancelOrderChange(gone);
    f.session.showFileOrder(gone);
}

@("AppSession.tableHolds: a press of a table of a document holds the merges of its sorted views till it is let go")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    auto held = f.session.tableHolds(id);
    assert(held is doc);
    f.session.tableLetsGo(id, held);
    assert(doc.orderCalls == ["hold", "letGo"]);
    f.session.tableLetsGo(DocumentId.init, f.session.tableHolds(DocumentId.init)); // none open: the null document, which holds nothing
    f.session.tableLetsGo(id, null);
}

@("AppSession: once the window closes the order of a document is asked of it no more")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    f.session.saveOnClose(`{}`);
    f.session.startTimeSort(id);
    f.session.showFileOrder(id);
    f.session.cancelOrderChange(id);
    assert(doc.orderCalls.length == 0 && f.session.orderStateJson(id) == "null");
}

@("AppSession: the end of a change of the order is told to the script with the document")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    f.session.takeScriptCalls();
    f.docOf(testPath("/logs/a.dlt")).bus.publish(OrderChangeEnded(OrderChangeEnd.noTimes));
    f.session.dispatchEvents();
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onOrderChangeEnded", cast(int) id.toInt(), `"noTimes"`)));
}

@("AppSession: records that go by time now, or no more, are told to the File Info; another change of the order is not")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    f.session.takeScriptCalls();
    bool toldAfter(OrderState state)
    {
        doc.sortState = state;
        doc.bus.publish(OrderStateChanged());
        f.session.dispatchEvents();
        return f.session.takeScriptCalls().canFind(ScriptCall("onFileInfoChanged", cast(int) id.toInt()));
    }

    OrderState asked = {asked: ViewOrder.byTime}, inOrder = {unavailable: OrderUnavailable.alreadyByTime};
    assert(!toldAfter(asked));
    assert(toldAfter(inOrder), "a sort found it");
    assert(toldAfter(OrderState.init), "a record went back");
}

@("AppSession: the head of a stream's log gone is heard by the tables of its document at the dispatch, before the views shown; File Info is told")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    string[] heard;
    ViewListener listener;
    listener.viewShown = (bool search, ViewVersion v) { heard ~= "shown"; };
    listener.headTrimmed = () { heard ~= "trimmed"; };
    f.session.subscribeViews(id, listener);

    f.docOf(testPath("/logs/a.log")).bus.publish(HeadTrimmed());
    f.docOf(testPath("/logs/a.log")).bus.publish(OperationFinished(Document.Operation.BuildFilterIndex));
    f.session.dispatchEvents();
    assert(heard == ["trimmed"], "at once");
    const calls = f.session.takeScriptCalls();
    assert(heard[0] == "trimmed" && calls.canFind(ScriptCall("onFileInfoChanged", cast(int) id.toInt())), "the live numbers changed");
}

version (unittest)
{
    // What a table of a document hears of its order ("order <shown>", " changing") and of its views ("shown"), in turn
    private final class OrderHeard
    {
        string[] heard;
    }

    private OrderHeard hearOrder(ref Fixture f, DocumentId docId)
    {
        import std.algorithm : startsWith;
        import std.conv : to;

        auto ears = new OrderHeard;
        ViewListener listener;
        listener.viewShown = (bool search, ViewVersion v) { ears.heard ~= "shown"; };
        listener.orderChanged = (in OrderShown order) {
            ears.heard ~= "order " ~ order.shown.to!string ~ (order.changing ? " changing" : "");
        };
        f.session.subscribeViews(docId, listener);
        return ears;
    }
}

@("AppSession: the order shown is told to the tables once for a document opened, and when it changes, after the views of the round")
unittest
{
    import std.algorithm : count, startsWith;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto ears = hearOrder(f, id);
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    assert(ears.heard.count!(h => h.startsWith("order")) == 1 && ears.heard.canFind("order file"), "once for the document opened");
    ears.heard = null;
    f.session.takeScriptCalls();
    assert(ears.heard.length == 0, "nothing changed: not told again");

    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.sortState.asked = ViewOrder.byTime;
    doc.bus.publish(OrderStateChanged());
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    assert(ears.heard == ["order file changing"], "asked");
    assert(f.session.lastOrderShown(id) == OrderShown(ViewOrder.file, true));

    ears.heard = null;
    doc.sortState = OrderState.init;
    doc.sortState.shown = doc.sortState.asked = ViewOrder.byTime;
    doc.bus.publish(OrderReplaced());
    doc.bus.publish(OrderChangeEnded(OrderChangeEnd.shown));
    doc.bus.publish(OrderStateChanged());
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    assert(ears.heard.length && ears.heard[$ - 1] == "order byTime", "after the views of the round");
    assert(ears.heard.count!(h => h.startsWith("order")) == 1, "one tell for the round");
}

@("DocumentRows: rowRunsOf tells the rows of the messages of a range as runs, those before the first left out")
unittest
{
    import ptable.model : ModelChange;
    import ui.log_table.document_model : DocumentRows;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    auto doc = f.docOf(testPath("/logs/a.log"));
    doc.view.end = 10;
    doc.view.stride = 10; // the messages 0, 10, ... 90 shown
    f.session.dispatchEvents();
    auto rows = new DocumentRows(f.session, id, false);
    rows.subscribe((const ModelChange c) {});
    size_t[2][] runsOf(size_t first, size_t last)
    {
        size_t[2][] runs;
        rows.rowRunsOf(first, last, (size_t row, size_t count) nothrow {
            runs ~= [row, count];
            return true;
        });
        return runs;
    }

    assert(runsOf(30, 37) == [[3, 1]], "the rows of those shown");
    assert(runsOf(25, 1_000) == [[3, 7]], "past the end: up to the last row");
    assert(runsOf(31, 39).length == 0, "hidden whole: none");
    doc.view.first = 2;
    doc.bus.publish(HeadTrimmed());
    f.session.dispatchEvents();
    assert(runsOf(0, 37) == [[0, 2]], "the rows are those left");
    assert(runsOf(0, 15).length == 0, "before the first left: none");
}

@("DocumentRows: the head of a log gone is rows gone from the top of the table; its rows are the positions from the first left, a table made later too")
unittest
{
    import ptable.model : ModelChange;
    import ui.log_table.document_model : DocumentRows;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    auto doc = f.docOf(testPath("/logs/a.log"));
    doc.view.end = 10;
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    auto rows = new DocumentRows(f.session, id, false);
    ModelChange[] heard;
    const handle = rows.subscribe((const ModelChange c) { heard ~= c; });
    assert(rows.count == 10);

    doc.view.first = 4;
    doc.bus.publish(HeadTrimmed());
    f.session.dispatchEvents();
    assert(heard == [ModelChange(ModelChange.Kind.headGone, 0, 4)] && rows.count == 6);
    size_t row;
    assert(rows.rowOf(7, row) && row == 3 && !rows.rowOf(2, row), "a message gone has no row");
    assert(rows.nearestRowOf(1, row) && row == 0, "nearest to one gone: the first row left");
    auto later = new DocumentRows(f.session, id, false);
    later.subscribe((const ModelChange c) {});
    assert(later.count == 6, "a table made after the trim begins where the view does");
    rows.unsubscribe(handle);
}

@("DocumentRows: the same log opened anew by the format its first bytes tell is its rows read anew: following the end goes on")
unittest
{
    import std.algorithm : all, filter;

    auto heard = reopenHeard(ReopenWanted(ReopenWanted.Why.formatTold, FormatChoice("logcat", 0)));
    auto lists = heard.filter!(c => c.kind == ModelChange.Kind.everything);
    assert(!lists.empty && lists.all!(c => c.keepsFollowing));
}

@("DocumentRows: a log truncated and opened anew is another list")
unittest
{
    import std.algorithm : all, filter;

    auto heard = reopenHeard(ReopenWanted(ReopenWanted.Why.truncated));
    auto lists = heard.filter!(c => c.kind == ModelChange.Kind.everything);
    assert(!lists.empty && lists.all!(c => !c.keepsFollowing));
}

@("DocumentRows: a log written anew over itself is another list, its view of the same version with more rows too")
unittest
{
    import std.conv : to;
    import ui.log_table.document_model : DocumentRows;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.docOf(path).view.end = 3;
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    auto rows = new DocumentRows(f.session, id, false);
    ModelChange[] heard;
    const handle = rows.subscribe((const ModelChange c) { if (c.kind != ModelChange.Kind.looks) heard ~= c; });
    scope (exit)
        rows.unsubscribe(handle);
    static void load(FakeDocument doc)
    {
        doc.bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
        doc.bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex));
    }

    load(f.docOf(path));
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    heard = null;

    auto old = f.docOf(path);
    old.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    f.session.dispatchEvents();
    assert(f.docOf(path) !is old);
    f.docOf(path).view.end = 6;
    load(f.docOf(path)); // as short as the old one: loaded at once
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    assert(heard == [ModelChange(ModelChange.Kind.everything)], heard.to!string);
}

@("DocumentRows: a tab opened over a log held open: the lines written after are told as such")
unittest
{
    import std.conv : to;
    import ui.log_table.document_model : DocumentRows;

    auto f = Fixture.make();
    const path = testPath("/logs/held.log");
    const id = f.session.openFile(path).docId;
    f.docOf(path).view.end = 3;
    f.docOf(path).shownState.loaded = true;
    f.store.hold(id); // an agent's
    f.session.closeTab(cast(int) id.toInt());
    assert(f.session.openFile(path).docId == id, "the document held");
    f.session.dispatchEvents();
    f.session.takeScriptCalls(); // the script makes the tables now
    auto rows = new DocumentRows(f.session, id, false);
    ModelChange[] heard;
    const handle = rows.subscribe((const ModelChange c) { if (c.kind != ModelChange.Kind.looks) heard ~= c; });
    scope (exit)
        rows.unsubscribe(handle);
    f.docOf(path).view.end = 5;
    f.docOf(path).bus.publish(ContentGrown());
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    assert(heard == [ModelChange(ModelChange.Kind.count, 3, 5)], heard.to!string);
}

@("DocumentRows: merges of a sorted log untold for a while (a dialog is open) keep the place: told as one, from the first row replaced")
unittest
{
    import std.conv : to;
    import ui.log_table.document_model : DocumentRows;

    auto f = Fixture.make();
    const path = testPath("/logs/sorted.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    doc.view.end = 100;
    doc.bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex));
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    auto rows = new DocumentRows(f.session, id, false);
    ModelChange[] heard;
    const handle = rows.subscribe((const ModelChange c) { if (c.kind != ModelChange.Kind.looks) heard ~= c; });
    scope (exit)
        rows.unsubscribe(handle);
    foreach (from; [90, 80, 95])
    {
        doc.view.end += 2;
        doc.bus.publish(OrderReplaced(true, from, 0));
        f.session.dispatchEvents(); // all the loop of a dialog does
    }
    f.session.takeScriptCalls();
    assert(heard == [ModelChange(ModelChange.Kind.tailReplaced, 80)], heard.to!string);
}

version (unittest)
{
    import ptable.model : ModelChange;

    // The changes the rows of the main view of a log hear when `wanted` opens it anew
    private ModelChange[] reopenHeard(ReopenWanted wanted)
    {
        import ui.log_table.document_model : DocumentRows;

        auto f = Fixture.make();
        const path = testPath("/logs/a.log");
        const id = f.session.openFile(path).docId;
        f.session.dispatchEvents();
        f.session.takeScriptCalls();
        auto rows = new DocumentRows(f.session, id, false);
        ModelChange[] heard;
        const handle = rows.subscribe((const ModelChange c) { heard ~= c; });
        scope (exit)
            rows.unsubscribe(handle);
        if (wanted.why == ReopenWanted.Why.formatTold)
            f.docOf(path).offered = new FakeDocument;
        f.docOf(path).bus.publish(wanted);
        f.session.dispatchEvents();
        f.session.takeScriptCalls();
        return heard;
    }
}

version (unittest)
{
    //! The calls of the script about the save, till it is told it ended
    private ScriptCall[] saveCalls(AppSession session)
    {
        import std.algorithm : canFind, filter, startsWith;
        import std.array : array;

        ScriptCall[] calls;
        waitUntil(() {
            calls ~= session.takeScriptCalls().filter!(c => c.name.startsWith("onAttachmentSave")).array;
            return calls.canFind!(c => c.name == "onAttachmentSaved");
        }, "the end of the save");
        return calls;
    }
}

@("AppSession: an attachment is saved in the background where the script says; its end is told")
unittest
{
    import std.file : dirEntries, SpanMode, mkdirRecurse, read, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.range : walkLength;

    const dir = buildPath(tempDir(), "dlt_session_attachments");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    assert(f.session.startSaveAttachment(id, 3, path) == "");
    const calls = saveCalls(f.session);
    assert(calls.length && calls[$ - 1].name == "onAttachmentSaved" && calls[$ - 1].docId == cast(int) id.toInt());
    const told = parseJSON(calls[$ - 1].json);
    assert(told["id"].integer == 3 && told["path"].str == path);
    assert(told["error"].str == "" && !told["cancelled"].boolean);
    assert(cast(const(ubyte)[]) read(path) == [1, 2, 3, 4, 5]);
    assert(dirEntries(dir, SpanMode.shallow).walkLength == 1, "nothing else is left");
}

@("AppSession: a file that can't be opened is refused at once; a failure is told at the end; one save at a time")
unittest
{
    import std.file : dirEntries, SpanMode, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.range : empty;

    const dir = buildPath(tempDir(), "dlt_session_attachments_failed");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.refuse = true;
    const refused = f.session.startSaveAttachment(id, 0, buildPath(dir, "a.bin"));
    assert(refused.canFind("no such file in the log"), "why: " ~ refused);
    assert(dirEntries(dir, SpanMode.shallow).empty, "no file for a file refused");

    doc.refuse = false;
    doc.failMidway = true;
    assert(f.session.startSaveAttachment(id, 0, buildPath(dir, "a.bin")) == "");
    const busy = f.session.startSaveAttachment(id, 1, buildPath(dir, "b.bin"));
    assert(busy.length, "one save at a time");
    const calls = saveCalls(f.session);
    const told = parseJSON(calls[$ - 1].json);
    assert(told["id"].integer == 0 && told["error"].str.canFind("the log is no longer available"), told.toString);
    assert(dirEntries(dir, SpanMode.shallow).empty, "the second one isn't saved, nothing is left of the first");
    const closed = f.session.startSaveAttachment(DocumentId.init, 0, buildPath(dir, "c.bin"));
    assert(closed.canFind("not open"), closed);
}

@("AppSession: each session saves on its own: the one save at a time is of a session, not of every one")
unittest
{
    import core.atomic : atomicStore;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;

    const dir = buildPath(tempDir(), "dlt_session_attachments_two");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    auto f = Fixture.make();
    auto g = Fixture.make();
    const one = f.session.openFile(testPath("/logs/a.dlt")).docId;
    const two = g.session.openFile(testPath("/logs/a.dlt")).docId;
    f.docOf(testPath("/logs/a.dlt")).gateClosed = true;
    assert(f.session.startSaveAttachment(one, 0, buildPath(dir, "a.bin")) == "");
    assert(g.session.startSaveAttachment(two, 0, buildPath(dir, "b.bin")) == "", "the other session saves too");
    saveCalls(g.session);
    f.session.cancelAttachmentSave();
    saveCalls(f.session);
}

@("AppSession: a save cancelled is told so; the progress is told in packets")
unittest
{
    import core.atomic : atomicStore;
    import std.algorithm : canFind;
    import std.file : dirEntries, SpanMode, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.range : empty;

    const dir = buildPath(tempDir(), "dlt_session_attachments_cancel");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.gateClosed = true;
    assert(f.session.startSaveAttachment(id, 0, path) == "");
    scope (exit)
        f.session.cancelAttachmentSave(); // a failed check leaves no save waiting at the gate
    doc.opened.waitAtGate();
    const progress = f.session.takeScriptCalls().filter!(c => c.name == "onAttachmentSaveProgress").array;
    assert(progress.length == 1 && progress[0].docId == cast(int) id.toInt());
    assert(parseJSON(progress[0].json) == parseJSON(`{"id":0,"packets":3,"written":1}`), progress[0].json);
    f.session.cancelAttachmentSave(); // the gate stays shut: the cancel alone ends it
    const told = parseJSON(saveCalls(f.session)[$ - 1].json);
    assert(told["cancelled"].boolean && told["error"].str == "");
    assert(dirEntries(dir, SpanMode.shallow).empty, "nothing is left");
}

@("AppSession: a save goes on after its document is opened anew or its tab closes; the end of the application stops it")
unittest
{
    import core.atomic : atomicStore;
    import std.file : dirEntries, SpanMode, mkdirRecurse, read, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.range : walkLength;

    const dir = buildPath(tempDir(), "dlt_session_attachments_reopen");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.dlt")).docId;
    auto doc = f.docOf(testPath("/logs/a.dlt"));
    doc.gateClosed = true;
    assert(f.session.startSaveAttachment(id, 0, buildPath(dir, "a.bin")) == "");
    auto bytes = doc.opened; // Retry destroys the fake document
    bytes.waitAtGate();
    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    f.session.closeAll();
    atomicStore(bytes.gate, true);
    const told = parseJSON(saveCalls(f.session)[$ - 1].json);
    assert(told["error"].str == "" && !told["cancelled"].boolean);
    assert(cast(const(ubyte)[]) read(buildPath(dir, "a.bin")) == [1, 2, 3, 4, 5], "its file opened holds the log");

    auto g = Fixture.make();
    const other = g.session.openFile(testPath("/logs/a.dlt")).docId;
    auto otherDoc = g.docOf(testPath("/logs/a.dlt"));
    otherDoc.gateClosed = true;
    assert(g.session.startSaveAttachment(other, 0, buildPath(dir, "b.bin")) == "");
    otherDoc.opened.waitAtGate();
    g.session.finish(); // the gate stays shut: the cancel of the end ends it
    assert(dirEntries(dir, SpanMode.shallow).walkLength == 1, "cancelled, nothing left but the one saved");
}

@("AppSession: each session has its own formats detected, not one of every session")
unittest
{
    auto f = Fixture.make();
    auto g = Fixture.make();
    assert(f.session._detected !is null && f.session._detected !is g.session._detected,
        "an initializer of a field of a class with `new` makes one object for all of them");
}

@("AppSession: a document that isn't open has no info")
unittest
{
    auto f = Fixture.make();
    assert(f.session.documentInfoJson(DocumentId.init) == "null");
}

@("AppSession: a search is started in the document and kept in the history of its file")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const chips = `[{"text": "error", "kind": "text", "matchCase": false}]`;
    assert(f.session.startChipSearch(id, chips) == "");
    assert(f.docOf(testPath("/logs/a.log")).searches.length == 1);
    assert(parseJSON(f.session.searchHistoryJson(id))["searched"].array.length == 1);

    assert(f.session.startChipSearch(id, `[{"text": "(", "kind": "regex", "matchCase": true}]`).length,
        "an invalid regex is an error");
    assert(f.docOf(testPath("/logs/a.log")).searches.length == 1, "and searches nothing");
}

@("AppSession: a query is removed from the history of the file; one not in it, bad chips or no document remove nothing")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const error = `[{"text": "error", "kind": "text", "matchCase": false}]`;
    const warn = `[{"text": "warn", "kind": "regex", "matchCase": true}]`;
    f.session.startChipSearch(id, error);
    f.session.startChipSearch(id, warn);
    f.session.saveSettings(`{}`);

    assert(f.session.removeSearch(id, `[{"text": "warn", "kind": "regex", "matchCase": false}]`),
        "another case is another query, not there");
    assert(!f.session.removeSearch(id, `{"text": "warn"}`), "not chips");
    assert(!f.session.removeSearch(DocumentId.init, warn), "no document");
    assert(parseJSON(f.session.searchHistoryJson(id))["searched"].array.length == 2);
    assert(!f.session.settingsDue, "nothing changed");

    assert(f.session.removeSearch(id, warn));
    assert(parseJSON(f.session.searchHistoryJson(id))["searched"] == parseJSON("[" ~ error ~ "]"));
    assert(f.session.settingsDue, "the change is saved");
    f.session.saveSettings(`{}`);
    assert(f.session.removeSearch(id, warn) && !f.session.settingsDue, "it is gone already");
}

@("AppSession: a cancel of a filter that waited for the sort puts the boxes back and filters nothing; of one that ran, filters anew")
unittest
{
    import domain.document : OperationWaits;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    f.session.filterCommand(id, (DocumentFilters filters) {
        filters.newSet();
        return filters.addRule(0, `{"name": "A", "conditions": [{"column": "payload", "check": "equals", "value": "a"}]}`);
    });
    doc.bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents(); // the view complete: the boxes are its

    f.session.filterCommand(id, (DocumentFilters filters) => filters.enableSet(0, false));
    doc.bus.publish(OperationWaits(Document.Operation.BuildFilterIndex));
    f.session.dispatchEvents();
    const asked = doc.viewFilters.length;
    doc.cancelled = Document.CancelOutcome.dropped;
    f.session.cancelMainView(id);
    assert(doc.viewFilters.length == asked, "the view shows the boxes put back already");
    assert(f.session.filters(id).sets[0].enabled);

    doc.bus.publish(OperationFinished(Document.Operation.BuildFilterIndex, OperationFinished.Result.Cancelled));
    f.session.filterCommand(id, (DocumentFilters filters) => filters.enableSet(0, false));
    doc.bus.publish(OperationStarted(Document.Operation.BuildFilterIndex));
    f.session.dispatchEvents();
    doc.cancelled = Document.CancelOutcome.stopped;
    f.session.cancelMainView(id);
    assert(doc.viewFilters.length == asked + 2, "the view left incomplete is filtered anew");
    assert(f.session.filters(id).sets[0].enabled);
}

@("AppSession: a log open keeps what is remembered of it, whatever number of files is opened after it; the list shows the newest")
unittest
{
    import std.conv : to;
    import std.json : parseJSON;

    auto f = Fixture.make();
    const path = testPath("/logs/first.log");
    const id = f.session.openFile(path).docId;
    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    foreach (i; 0 .. recentFilesMax + 2)
        f.session.openFile(testPath("/logs/") ~ i.to!string ~ ".log");
    assert(f.session.startChipSearch(id, `[{"text": "late", "kind": "text", "matchCase": false}]`) == "");
    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    assert(parseJSON(f.session.recentFilesJson()).array.length == recentFilesMax);

    const filters = f.session.filters(id).saved.sets.length;
    assert(filters == 2);

    f.session.closeTab(cast(int) id.toInt());
    assert(f.session.settings.recentFiles[0].path == path);
    assert(savedFilters(f.session.settings.recentFiles, path).sets.length == filters
        && savedSearches(f.session.settings.recentFiles, path).length == 1, "kept once it is closed");
    f.session.openFile(path);
    foreach (i; 0 .. recentFilesMax + 2)
        f.session.closeTab(cast(int) f.session.openFile(testPath("/logs/") ~ i.to!string ~ ".log").docId.toInt());
    f.session.saveOnClose("{}");
    assert(savedFilters(f.session.settings.recentFiles, path).sets.length == filters, "written on exit");
    assert(f.session.settings.recentFiles.length <= recentFilesMax + 1, "of those closed as many as are shown");
}

@("AppSession: a cancel of a filter that ran asks the search it stopped again, over the view as it was; of one that waited, asks none")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    doc.bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();
    assert(f.session.startChipSearch(id, `[{"text": "a", "kind": "text", "matchCase": true, "color": 3}]`) == "");
    auto search = doc.current;

    void filterAsked()
    {
        f.session.filterCommand(id, (DocumentFilters filters) {
            filters.newSet();
            return filters.addRule(0, `{"name": "A", "conditions": [{"column": "payload", "check": "equals", "value": "a"}]}`);
        });
        doc.bus.publish(OperationStarted(Document.Operation.BuildFilterIndex));
        f.session.dispatchEvents();
    }

    filterAsked();
    doc.cancelled = Document.CancelOutcome.stopped;
    f.session.cancelMainView(id);
    assert(doc.searches.length == 2 && doc.current is search, "the same search: its colors stay");
    doc.bus.publish(OperationFinished(Document.Operation.BuildFilterIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();

    filterAsked();
    doc.cancelled = Document.CancelOutcome.dropped;
    f.session.cancelMainView(id);
    assert(doc.searches.length == 2, "its results are still shown");

    doc.searchWaits = true; // for the pass before it to stop
    assert(f.session.startChipSearch(id, `[{"text": "b", "kind": "text", "matchCase": true, "color": 3}]`) == "");
    auto asked = doc.searches[$ - 1];
    filterAsked();
    doc.cancelled = Document.CancelOutcome.stopped;
    f.session.cancelMainView(id);
    assert(doc.searches[$ - 1] is asked && doc.searches.length == 4, "the one the bar shows, though it hasn't begun");

    doc.searchWaits = false;
    assert(f.session.startChipSearch(id, "[]") == "");
    filterAsked();
    f.session.cancelMainView(id);
    assert(doc.current is null, "none was there to go back to");
}

@("AppSession: a filter that ended as the next one began to wait for the sort is what a cancel of the next goes back to")
unittest
{
    import domain.document : OperationWaits;
    import std.format : format;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    alias Op = Document.Operation;
    void addRule(string name, string kind = "include")
    {
        f.session.filterCommand(id, (DocumentFilters filters) => filters.addRule(0, format(
            `{"name": "%s", "kind": "%s", "conditions": [{"column": "payload", "check": "contains", "value": "%s"}]}`, name, kind, name)));
    }

    string[] names()
    {
        string[] result;
        foreach (rule; f.session.filters(id).sets[0].rules)
            result ~= rule.name;
        return result;
    }

    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    doc.bus.publish(OperationStarted(Op.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Op.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();
    addRule("first");
    doc.bus.publish(OperationStarted(Op.BuildFilterIndex));
    f.session.dispatchEvents();
    addRule("next"); // asked while the first runs
    addRule("marker", "marker");
    doc.filtersWait = 1;
    doc.bus.publish(OperationFinished(Op.BuildFilterIndex, OperationFinished.Result.Completed));
    doc.bus.publish(OperationWaits(Op.BuildFilterIndex)); // the sort goes first
    f.session.dispatchEvents();
    assert(names() == ["first", "next", "marker"]);
    doc.cancelled = Document.CancelOutcome.dropped;
    f.session.cancelMainView(id);
    assert(names() == ["first", "marker"], "the boxes of the view, and what filters nothing");
}

@("AppSession: a filter that ended after another was asked is not what a cancel of the other goes back to")
unittest
{
    import std.format : format;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    alias Op = Document.Operation;
    void addRule(string name)
    {
        f.session.filterCommand(id, (DocumentFilters filters) => filters.addRule(0,
            format(`{"name": "%s", "conditions": [{"column": "payload", "check": "contains", "value": "%s"}]}`, name, name)));
    }

    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    doc.bus.publish(OperationStarted(Op.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Op.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();
    addRule("shown");
    doc.bus.publish(OperationStarted(Op.BuildFilterIndex));
    doc.bus.publish(OperationFinished(Op.BuildFilterIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();

    addRule("passing");
    doc.bus.publish(OperationStarted(Op.BuildFilterIndex));
    f.session.dispatchEvents();
    // It ends, the next one asked before the window hears of it
    doc.bus.publish(OperationFinished(Op.BuildFilterIndex, OperationFinished.Result.Completed));
    addRule("last");
    doc.bus.publish(OperationStarted(Op.BuildFilterIndex));
    f.session.dispatchEvents();
    f.session.cancelMainView(id);
    const rules = f.session.filters(id).sets[0].rules;
    assert(rules.length == 1 && rules[0].name == "shown", "the last view the user saw complete");
}

@("AppSession: a cancel of a search that waited for the sort gives the query of the search kept, its colors too; of one that ran, none")
unittest
{
    import domain.document : OperationWaits;
    import std.json : parseJSON;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    doc.bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();
    assert(f.session.startChipSearch(id, `[{"text": "a", "kind": "text", "matchCase": true, "color": 3}]`) == "");
    auto shown = doc.current;
    // Two asked while the sort runs: the second takes the place of the first, which never showed
    doc.searchWaits = true;
    assert(f.session.startChipSearch(id, `[{"text": "b", "kind": "text", "matchCase": false}]`) == "");
    assert(f.session.startChipSearch(id, `[{"text": "c", "kind": "text", "matchCase": false}]`) == "");
    assert(doc.current is shown);
    doc.bus.publish(OperationWaits(Document.Operation.BuildSearchIndex));
    f.session.dispatchEvents();
    doc.cancelled = Document.CancelOutcome.dropped;
    const kept = parseJSON(f.session.cancelSearchView(id));
    assert(kept.array.length == 1 && kept[0]["text"].str == "a" && kept[0]["matchCase"].boolean, kept.toString);
    assert(kept[0]["color"].integer == 3, "the color its matches are shown in");

    doc.bus.publish(OperationFinished(Document.Operation.BuildSearchIndex, OperationFinished.Result.Cancelled));
    doc.bus.publish(OperationStarted(Document.Operation.BuildSearchIndex));
    f.session.dispatchEvents();
    doc.cancelled = Document.CancelOutcome.stopped;
    assert(f.session.cancelSearchView(id) == "", "a search stopped keeps the query it ran by");

    // Another one asked while a sort runs, dropped: the view says again that the one before was cancelled
    doc.bus.publish(OperationFinished(Document.Operation.BuildSearchIndex, OperationFinished.Result.Cancelled));
    f.session.dispatchEvents();
    assert(f.session.startChipSearch(id, `[{"text": "d", "kind": "text", "matchCase": false}]`) == "");
    doc.bus.publish(OperationWaits(Document.Operation.BuildSearchIndex));
    f.session.dispatchEvents();
    doc.cancelled = Document.CancelOutcome.dropped;
    const stopped = parseJSON(f.session.cancelSearchView(id));
    assert(stopped.array.length == 1 && stopped[0]["text"].str == "a" && stopped[0]["color"].integer == 3,
        "its query to run again: " ~ stopped.toString);
}

@("AppSession: boxes back to those of the view while a filter waits for the sort drop it, nothing filtered")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    f.session.filterCommand(id, (DocumentFilters filters) {
        filters.newSet();
        return filters.addRule(0, `{"name": "A", "conditions": [{"column": "payload", "check": "equals", "value": "a"}]}`);
    });
    doc.bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();

    f.session.filterCommand(id, (DocumentFilters filters) => filters.enableSet(0, false));
    const asked = doc.viewFilters.length;
    doc.waitingFilter = true;
    f.session.filterCommand(id, (DocumentFilters filters) => filters.enableSet(0, true));
    assert(doc.drops == 1 && doc.viewFilters.length == asked, "the view shows these already");
    f.session.filterCommand(id, (DocumentFilters filters) => filters.enableSet(0, false));
    assert(doc.viewFilters.length == asked + 1, "another filter: asked");
}

@("AppSession: a file removed from the recent list loses its filters, the change is saved")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    f.session.openFile(testPath("/logs/b.log"));
    f.session.closeTab(cast(int) id.toInt());
    f.session.saveSettings(`{}`);

    assert(f.session.removeRecentFile(testPath("/logs/a.log")));
    assert(pathsOf(f.session.settings.recentFiles) == [testPath("/logs/b.log")]);
    assert(f.session.settingsDue);
    f.session.saveSettings(`{}`);
    assert(pathsOf(f.writes[$ - 1].recentFiles) == [testPath("/logs/b.log")]);

    f.session.openFile(testPath("/logs/a.log"));
    assert(savedFilters(f.session.settings.recentFiles, testPath("/logs/a.log")).sets.length == 0, "opened anew, without its filters");
}

@("AppSession: a file is shown in the file manager, or the reason it can't be")
unittest
{
    auto f = Fixture.make();
    assert(f.session.showInFolder(testPath("/logs/a.log")) == "");
    assert(f.records.shown == [testPath("/logs/a.log")]);
    assert(f.session.showInFolder(testPath("/logs/missing.log")) == "no such file");
}

@("AppSession: a file on the disk is told from a folder and from nothing")
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;

    const folder = buildPath(tempDir, "log-tracy-is-file-" ~ randomUUID().toString());
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const file = buildPath(folder, "a.log");
    write(file, "a");

    assert(AppSession.isFile(file));
    assert(!AppSession.isFile(folder));
    assert(!AppSession.isFile(buildPath(folder, "missing.log")));
    assert(!AppSession.isFile(""));
    version (Posix)
    {
        import core.sys.posix.sys.stat : mkfifo;
        import std.string : toStringz;

        const pipe = buildPath(folder, "pipe");
        assert(mkfifo(pipe.toStringz, 384) == 0); // 0600
        assert(!AppSession.isFile(pipe), "a pipe is no log on the disk");
    }
}

@("AppSession: a file of an archive is shown as its archive")
unittest
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.archive_path : archiveMemberPath;

    const folder = testFolder("app_session_show_archive");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, "PK");
    auto f = Fixture.make();
    assert(f.session.showInFolder(archiveMemberPath(zip, "dir/b.log")) == "");
    assert(f.records.shown == [zip]);
}

@("AppSession: an open file is not removed from the recent list")
unittest
{
    auto f = Fixture.make();
    f.session.openFile(testPath("/logs/a.log"));
    f.session.saveSettings(`{}`);
    assert(!f.session.removeRecentFile(testPath("/logs/a.log")));
    assert(pathsOf(f.session.settings.recentFiles) == [testPath("/logs/a.log")]);
    assert(!f.session.settingsDue, "nothing changed");
}

@("AppSession: a filter command that succeeds is kept in the settings of the file")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    assert(f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet()) == "");
    assert(savedFilters(f.session.settings.recentFiles, testPath("/logs/a.log")).sets.length == 1);
}

@("AppSession: a filter command that changes the sets is told to the listeners of the document's views, one that changes nothing is not")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    const other = f.session.openFile(testPath("/logs/b.log")).docId;
    int rules, otherRules;
    ViewListener listener, otherListener;
    listener.rulesChanged = () { ++rules; };
    otherListener.rulesChanged = () { ++otherRules; };
    f.session.subscribeViews(id, listener);
    f.session.subscribeViews(other, otherListener);
    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    assert(rules == 1 && otherRules == 0, "the rows of the document may match another rule");
    f.session.filterCommand(id, (DocumentFilters filters) => filters.remove(7));
    assert(rules == 1, "a refused command changed nothing");
}

@("AppSession: a filter command that changes the sets is kept even when it has a note (what was lost)")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    assert(f.session.filterCommand(id, (DocumentFilters filters) { import utils.tr_text : plainText; filters.newSet(); return plainText("a.dlf: a note"); })
        == "a.dlf: a note");
    assert(savedFilters(f.session.settings.recentFiles, testPath("/logs/a.log")).sets.length == 1);
}

@("AppSession: a filter command that fails changes nothing in the settings")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    assert(f.session.filterCommand(id, (DocumentFilters filters) => filters.remove(7)).length);
    assert(savedFilters(f.session.settings.recentFiles, testPath("/logs/a.log")).sets.length == 0);
}

@("AppSession: a file opened again gets the filters it had")
unittest
{
    auto f = Fixture.make();
    auto id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    f.session.closeTab(cast(int) id.toInt());

    id = f.session.openFile(testPath("/logs/a.log")).docId;
    assert(f.session.filters(id).saved().sets.length == 1);
}

@("AppSession: a real file opens in a LogDocument and its main view gets ready")
unittest
{
    import core.thread : Thread;
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "log_tracy_session_test.log");
    enum lines = 30; // enough to tell the format by them
    enum text = "a line of a note\n".replicate(lines);
    write(path, text);
    scope (exit) remove(path);

    import domain.log_document : LogDocument;

    AppSettings[] written;
    auto session = new AppSession(AppSettings.init, new DocumentStore(),
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin),
        (in AppSettings s) { written ~= AppSettings(s); });
    scope (exit) session.closeAll();
    const id = session.openFile(path).docId;
    assert(id.isValid);

    waitForStatus(session, "onMainViewChanged", "ready");
    assert(session.doc(id).mainView.itemsCount == lines);
    assert(session.settings.recentFiles[0].format.id.length, "the format detected is remembered");
    const info = parseJSON(session.documentInfoJson(id));
    assert(info["records"].integer == lines && info["bytes"].integer == text.length);
}

@("AppSession: what the chips found is shown in the rows the search found, in both views")
unittest
{
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import domain.log_document : LogDocument;

    const path = buildPath(tempDir(), "log_tracy_session_matches.log");
    // Many lines after the three, so that a search can be cancelled before it ends
    write(path, "a timeout here\nnothing\nanother timeout\n" ~ "filler\n".replicate(500_000));
    scope (exit) remove(path);

    auto session = new AppSession(AppSettings.init, new DocumentStore(),
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin),
        (in AppSettings s) {});
    scope (exit) session.closeAll();
    const id = session.openFile(path).docId;

    waitForStatus(session, "onMainViewChanged", "ready");
    assert(session.doc(id).setAnchor(1, true), "listed in the results by its anchor only");
    enum timeout = `[{"text": "timeout", "kind": "text", "matchCase": false}]`;
    assert(session.startChipSearch(id, timeout) == "");
    waitForStatus(session, "onSearchViewChanged", "ready");

    DocumentItem item;
    MatchBuffer buffer;
    auto main = session.doc(id).mainView;
    assert(main.fetchItem(0, item) && session.matchesOf(id, item, buffer[]) == [MatchRange(2, 9, 0)]);
    assert(main.fetchItem(1, item) && session.matchesOf(id, item, buffer[]).length == 0, "not found");
    assert(main.fetchItem(2, item) && session.matchesOf(id, item, buffer[]) == [MatchRange(8, 15, 0)]);

    auto results = session.doc(id).searchView;
    assert(results.itemsCount == 3);
    assert(results.fetchItem(1, item) && item.realIndex == 1 && session.matchesOf(id, item, buffer[]).length == 0);
    assert(results.fetchItem(2, item) && session.matchesOf(id, item, buffer[]) == [MatchRange(8, 15, 0)]);

    // A cancelled search found nothing: no row shows its chips. Cancelled at
    // once (the machine hears of the search later); a search that ends first
    // is run again
    string reached;
    foreach (attempt; 0 .. 10)
    {
        assert(session.startChipSearch(id, timeout) == "");
        assert(session.doc(id).requestCancel(Document.Operation.BuildSearchIndex));
        reached = waitForStatus(session, "onSearchViewChanged", "searchCancelled", "ready");
        if (reached == "searchCancelled")
            break;
    }
    assert(reached == "searchCancelled", "the search always ended before the cancel");
    assert(main.fetchItem(0, item) && !item.found);
    assert(session.matchesOf(id, item, buffer[]).length == 0, "the cancelled search shows nothing");
}

@("AppSession: the text of a message for a like chip, which finds the messages like it")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import domain.log_document : LogDocument;

    const path = buildPath(tempDir(), "log_tracy_session_like.log");
    write(path, "retry  3 of 5\nnothing\nretry 41 of 50\nretry 1 of 5 done\n");
    scope (exit) remove(path);

    auto session = new AppSession(AppSettings.init, new DocumentStore(),
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin),
        (in AppSettings s) {});
    scope (exit) session.closeAll();
    const id = session.openFile(path).docId;
    waitForStatus(session, "onMainViewChanged", "ready");

    const text = session.likeTextOf(id, 0);
    assert(text == "retry 3 of 5", text);
    foreach (none; [-1, 0.5, 4, double.nan, double.infinity])
        assert(session.likeTextOf(id, none).length == 0, "no such message");

    assert(session.startChipSearch(id, `[{"text": "` ~ text ~ `", "kind": "like", "matchCase": false}]`) == "");
    waitForStatus(session, "onSearchViewChanged", "ready");
    auto results = session.doc(id).searchView;
    DocumentItem item;
    MatchBuffer buffer;
    assert(results.itemsCount == 2 && results.fetchItem(1, item) && item.realIndex == 2);
    assert(session.matchesOf(id, item, buffer[]) == [MatchRange(6, 8, 0), MatchRange(12, 14, 0)]);
    const kept = parseJSON(session.searchHistoryJson(id))["searched"][0][0];
    assert(kept["kind"].str == "like" && kept["text"].str == text, "in the history as it was asked");
}

@("AppSession: the recent list remembers the format the document was opened with")
unittest
{
    // The format saved last time is only asked for: the document opened in
    // another one (the saved one can't be made any more, say)
    AppSettings settings;
    settings.recentFiles = [RecentFile(testPath("/logs/a.log"), FormatChoice("logcat", 1), 1)];
    auto f = Fixture.make(settings);
    f.session.openFile(testPath("/logs/a.log"));
    assert(f.lastChoice == FormatChoice("logcat", 1), "the saved format is asked for");
    assert(f.session.settings.recentFiles[0].format == FormatChoice("plain-text", 0),
        "the format of the document is remembered");
}

@("AppSession: the state of the script written last is kept for the writes after it")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.saveOnClose(`{"theme": "dark", "tableFontSize": 130}`);

    f.session.closeTab(cast(int) id.toInt()); // after the window closed: a write without the script
    f.session.dispatchEvents();
    f.session.finish();
    assert(f.writes.length == 2);
    assert(f.writes[1].theme == "dark" && f.writes[1].tableFontSize == 130,
        "not the preferences the session started with");
}

@("AppSession: the languages of its translations; a language used translates the menu")
unittest
{
    import std.json : parseJSON;
    import ui.app_menu : MenuPlatform;
    import ui.translations : CatalogFile;

    auto f = Fixture.make();
    assert(parseJSON(f.session.languagesJson()).array.length == 0, "none until told where they are");
    assert(f.session.useLanguage("ru") is null);

    // the catalog translates two texts of the menu, as they are in english now
    const file = f.session.menuBar(MenuPlatform.mac)[1].label;
    f.session.showMenu(windowMenu(MenuPlatform.windows, ""));
    const openFile = parseJSON(f.session.menuJson())["menus"][0]["label"].str;
    const text = `{"locale": "ru", "name": "Русский", "messages": {"` ~ file ~ `": "Файл", "` ~ openFile ~ `": "Открыть файл..."}}`;
    f.session.useTranslations([CatalogFile("ru.json", text)]);
    const languages = parseJSON(f.session.languagesJson());
    assert(languages.array.length == 1 && languages[0]["locale"].str == "ru");

    assert(f.session.menuBar(MenuPlatform.mac)[1].label == file, "not used yet");
    assert(f.session.useLanguage("ru-RU") == text, "the catalog for the script");
    assert(f.session.menuBar(MenuPlatform.mac)[1].label == "Файл");
    assert(parseJSON(f.session.menuJson())["menus"][0]["label"].str == "Открыть файл...");

    assert(f.session.useLanguage("x-pseudo") is null, "the script makes the pseudo catalog itself");
    assert(f.session.menuBar(MenuPlatform.mac)[1].label == file, "the menu stays english");

    assert(f.session.useLanguage("de") is null);
    assert(f.session.menuBar(MenuPlatform.mac)[1].label == file, "no catalog: english");
}

@("AppSession: the errors for the user are in the language used: of opening, of a retry, of the views")
unittest
{
    import std.algorithm : filter;
    import std.array : array;
    import std.json : parseJSON;
    import ui.translations : CatalogFile;
    import utils.tr_text : trText;

    auto f = Fixture.make();
    f.session.useTranslations([CatalogFile("ru.json", `{"locale": "ru", "name": "Русский", "messages": {
        "not a log of {kinds}": "не журнал формата {kinds}", "the test refuses": "тест отказывает",
        "the test fails to load": "тест не загрузил", "the test fails to search": "тест не нашёл",
        "the document is not open": "документ не открыт"}}`)]);

    assert(parseJSON(f.session.openFile(testPath("/refused.log")).failureJson)["error"].str == "not a log of DLT or text");
    f.session.useLanguage("ru");
    assert(parseJSON(f.session.openFile(testPath("/refused.log")).failureJson)["error"].str == "не журнал формата DLT or text");
    assert(parseJSON(f.session.openFile(testPath("/missing.log")).failureJson)["error"].str == "no such file",
        "a message of the OS as it is");

    assert(f.session.retryDocument(12345) == "документ не открыт");

    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.records.refusal = trText("the test refuses");
    assert(f.session.retryDocument(cast(int) id.toInt()) == "тест отказывает");

    f.session.takeScriptCalls();
    auto bus = f.docOf(path).bus;
    bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Failed,
        trText("the test fails to load")));
    bus.publish(OperationStarted(Document.Operation.BuildSearchIndex));
    bus.publish(OperationFinished(Document.Operation.BuildSearchIndex, OperationFinished.Result.Failed,
        trText("the test fails to search")));
    f.session.dispatchEvents();
    const calls = f.session.takeScriptCalls();
    string errorOf(string call)
    {
        const views = calls.filter!(c => c.name == call).array;
        assert(views.length == 1, call);
        return parseJSON(views[0].json)["error"].str;
    }

    assert(errorOf("onMainViewChanged") == "тест не загрузил");
    assert(errorOf("onSearchViewChanged") == "тест не нашёл");
    const tab = parseJSON(f.session.workspaceInfoJson())[0]; // as a window reloaded is told them
    assert(tab["mainView"]["error"].str == "тест не загрузил" && tab["searchView"]["error"].str == "тест не нашёл",
        tab.toString);
}


@("AppSession: setAnchor tells why an anchor was refused, the limit, and whether there is room for more")
unittest
{
    import domain.anchors : Anchors;
    import std.json : parseJSON;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    auto doc = f.docOf(testPath("/logs/a.log"));

    auto answer = parseJSON(f.session.setAnchor(id, 3, true));
    assert(answer["refused"].isNull && !answer["full"].boolean);
    assert(answer["max"].integer == Anchors.MaxAnchors, "the limit comes from the constant");

    doc.full = true;
    answer = parseJSON(f.session.setAnchor(id, 3, true));
    assert(answer["refused"].isNull && answer["full"].boolean, "the last anchor that fits");

    doc.anchorChange = AnchorChange(AnchorRefusal.limit);
    answer = parseJSON(f.session.setAnchor(id, 4, true));
    assert(answer["refused"].str == "limit" && answer["full"].boolean);

    doc.anchorChange = AnchorChange(AnchorRefusal.unavailable);
    answer = parseJSON(f.session.setAnchor(id, 4, true));
    assert(answer["refused"].str == "unavailable" && answer["full"].boolean,
        "the reason of the document, though the anchors are full");

    assert(!answer["stream"].boolean, "a file: its refusal says the file");
    doc.anchorChange = AnchorChange.init;
    assert(parseJSON(f.session.setAnchor(id, -1, true))["refused"].str == "unavailable", "no such message");
    assert(parseJSON(f.session.setAnchor(id, double.nan, true))["refused"].str == "unavailable");
    assert(parseJSON(f.session.setAnchor(id, 1.5, true))["refused"].str == "unavailable", "no whole number");
    assert(parseJSON(f.session.setAnchor(id, 1.0e30, true))["refused"].str == "unavailable");
    doc.anchorChange = AnchorChange(AnchorRefusal.none, true);
    doc.anchored = null;
    f.session.setAnchor(id, 3_000_000_000.0, true); // a stream numbers past int.max with time
    assert(doc.anchored == [3_000_000_000UL]);

    const stream = f.session.openFile("tcp://127.0.0.1:3490").docId;
    f.docOf("tcp://127.0.0.1:3490").anchorChange = AnchorChange(AnchorRefusal.gone);
    answer = parseJSON(f.session.setAnchor(stream, 4, true));
    assert(answer["refused"].str == "gone" && answer["stream"].boolean, "the script words it as a stream's");
}

@("AppSession: setAnchor tells the tables the rows the anchor changed; one the views take later, that its row looks another way")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    auto doc = f.docOf(testPath("/logs/a.log"));

    RecordRows[] told;
    ViewListener ears;
    ears.anchorChanged = (in RecordRows rows) { told ~= rows; };
    f.session.subscribeViews(id, ears);
    f.session.takeScriptCalls();
    size_t scriptTold() { return f.session.takeScriptCalls().filter!(c => c.name == "onRowMoved").array.length; }

    AnchorChange applied;
    applied.rows = RecordRows(4, true, false);
    doc.anchorChange = applied;
    auto answer = parseJSON(f.session.setAnchor(id, 4, true));
    assert(!answer["pending"].boolean && told == [RecordRows(4, true, false)]);
    assert(scriptTold == 1, "the numbers of the records are others");

    AnchorChange pending;
    pending.pending = true;
    doc.anchorChange = pending;
    answer = parseJSON(f.session.setAnchor(id, 4, true));
    assert(answer["pending"].boolean && told.length == 2 && told[1] == RecordRows(4, false, false));

    doc.anchorChange = AnchorChange.init; // as asked already, or no view moved
    answer = parseJSON(f.session.setAnchor(id, 4, false));
    assert(!answer["pending"].boolean && told.length == 3 && told[2] == RecordRows(4, false, false), "no row came or went");

    doc.anchorChange = AnchorChange(AnchorRefusal.limit);
    f.session.setAnchor(id, 5, true);
    assert(told.length == 3, "refused: nothing changed");
    assert(scriptTold == 0, "no row came or went since the first");
}

@("AppSession: the script is told of an anchor the views took later")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.takeScriptCalls();

    f.docOf(testPath("/logs/a.log")).bus.publish(AnchorApplied(RecordRows(7, false, true)));
    f.session.dispatchEvents();
    const calls = f.session.takeScriptCalls().filter!(c => c.name == "onRowMoved").array;
    assert(calls.length == 1 && calls[0].docId == id.toInt());
}

@("DocumentRows: a text grown is told before the views of the round: its row read again, or that row came or left; rows that came are counted after")
unittest
{
    import domain.document : GrownRow, TextGrown;
    import std.conv : to;
    import ui.log_table.document_model : DocumentRows;

    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    auto doc = f.docOf(path);
    doc.view.end = 100;
    doc.bus.publish(OperationStarted(Document.Operation.BuildOffsetIndex));
    doc.bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex));
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    auto rows = new DocumentRows(f.session, id, false);
    ModelChange[] heard;
    const handle = rows.subscribe((const ModelChange c) { if (c.kind != ModelChange.Kind.looks) heard ~= c; });
    scope (exit)
        rows.unsubscribe(handle);
    // What the table hears and how often the script is told to count the records anew
    size_t round(TextGrown grown, size_t end)
    {
        heard = null;
        doc.view.end = end;
        doc.bus.publish(ContentGrown());
        doc.bus.publish(grown);
        f.session.dispatchEvents();
        return f.session.takeScriptCalls().filter!(c => c.name == "onRowMoved").array.length;
    }

    assert(round(TextGrown(99, GrownRow(GrownRow.Fate.stayed, 99)), 102) == 0);
    assert(heard == [ModelChange(ModelChange.Kind.rows, 99, 100), ModelChange(ModelChange.Kind.count, 100, 102)], heard.to!string);
    assert(round(TextGrown(101, GrownRow(GrownRow.Fate.left, 101)), 101) == 1, "left the view");
    assert(heard == [ModelChange(ModelChange.Kind.rowLeft, 101)], heard.to!string);
    assert(round(TextGrown(120, GrownRow(GrownRow.Fate.came, 101)), 104) == 1, "came, and two more");
    assert(heard == [ModelChange(ModelChange.Kind.count, 101, 104)], heard.to!string);
    assert(round(TextGrown(120, GrownRow.init, GrownRow(GrownRow.Fate.came, 3)), 104) == 1);
    assert(heard == [], "of the other view");

    // The search table picks no other row in the place of one that left it; the main table does
    auto found = new DocumentRows(f.session, id, true);
    ModelChange[] heardFound;
    const foundHandle = found.subscribe((const ModelChange c) { if (c.kind != ModelChange.Kind.looks) heardFound ~= c; });
    scope (exit)
        found.unsubscribe(foundHandle);
    round(TextGrown(120, GrownRow(GrownRow.Fate.left, 103), GrownRow(GrownRow.Fate.left, 103)), 103);
    assert(heard.length == 1 && heard[0].kind == ModelChange.Kind.rowLeft && !heard[0].leavesNonePicked, heard.to!string);
    assert(heardFound.length == 1 && heardFound[0].kind == ModelChange.Kind.rowLeft && heardFound[0].leavesNonePicked, heardFound.to!string);
}

@("AppSession: the tables hear of an anchor applied before the views that changed in the same round")
unittest
{
    import std.algorithm : countUntil;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.takeScriptCalls();
    string[] heard;
    ViewListener ears;
    ears.viewShown = (bool search, ViewVersion v) { heard ~= search ? "search" : "main"; };
    ears.anchorChanged = (in RecordRows rows) { heard ~= "anchor"; };
    f.session.subscribeViews(id, ears);

    auto bus = f.docOf(testPath("/logs/a.log")).bus;
    bus.publish(OperationProgress(Document.Operation.BuildOffsetIndex, 0.5f)); // the view grew
    bus.publish(AnchorApplied(RecordRows(7, true, false)));
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    const anchor = heard.countUntil("anchor"), view = heard.countUntil("main");
    assert(anchor >= 0 && view >= 0 && anchor < view, "the row of the anchor would be counted as grown");
}

@("AppSession: the pseudo locale is offered only when asked for (PSEUDO_LOCALE)")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    assert(parseJSON(f.session.languagesJson()).array.length == 0);
    f.session.offerPseudoLocale(true);
    const languages = parseJSON(f.session.languagesJson());
    assert(languages.array.length == 1 && languages[0]["locale"].str == "x-pseudo");
    assert(languages[0]["name"].str.length, "named, to be picked");
}

@("AppSession: the files to open at start (OPEN_AT_START), one per line")
unittest
{
    import std.json : parseJSON;

    auto f = Fixture.make();
    assert(parseJSON(f.session.startFilesJson()).array.length == 0, "none unless told");
    f.session.openAtStart("/logs/trace 10:06:05.dlt\n\r\nC:\\logs\\b.dlt\r\n");
    const files = parseJSON(f.session.startFilesJson());
    assert(files.array.length == 2, "empty lines dropped");
    assert(files[0].str == "/logs/trace 10:06:05.dlt", "a ':' of a name is not a separator");
    assert(files[1].str == "C:\\logs\\b.dlt", "nor of a drive, the line end taken off");
}

@("AppSession: the message of a filter command is in the language of the interface")
unittest
{
    import ui.translations : CatalogFile;
    import utils.tr_text : trText;

    auto f = Fixture.make();
    f.session.useTranslations([CatalogFile("ru.json",
        `{"locale": "ru", "name": "Русский", "messages": {"the test says": "тест говорит"}}`)]);
    const id = f.session.openFile(testPath("/logs/a.log")).docId;

    assert(f.session.filterCommand(id, (DocumentFilters filters) => trText("the test says")) == "the test says");
    f.session.useLanguage("ru");
    assert(f.session.filterCommand(id, (DocumentFilters filters) => trText("the test says")) == "тест говорит");
}

@("AppSession: checkRegex tells what is wrong with a regular expression, nothing for a valid one")
unittest
{
    auto f = Fixture.make();
    // The patterns themselves are the cases of log_core.search_filter.checkRegex. The case of
    // the chip doesn't change whether a pattern is valid, so it can't be told apart here
    assert(f.session.checkRegex(`time(out|d)\s+\d`, false) == "");
    assert(f.session.checkRegex("(unclosed", true).length > 0);
}

@("AppSession: the application terminates: what runs before the exit runs once, before the documents close")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile("/logs/a.log").docId;
    const agent = f.store.hold(id); // an AI session, say
    int ran;
    bool openThen;
    f.session.setBeforeExit({ ++ran; openThen = f.store.isOpen(id) && f.session.findDocument(cast(int) id.toInt()).isValid; });
    f.session.terminate(`{}`);
    assert(ran == 1, "ran");
    assert(openThen, "before the tabs and the store closed");
    assert(!f.store.isOpen(id));
    f.session.runBeforeExit(); // main() after the loop, had it got there
    assert(ran == 1, "once");
}

version (unittest)
{
    // The records of the core the server gives: the session itself names none of them (ui/mcp_control)
    import mcp.call_journal : CallEntry;
    import mcp.investigation_info : InvestigationInfo;
    import mcp.investigation_results : InvestigationResult;
    import ui.connect_commands : ConnectCommands;
    import ui.mcp_control : McpHeldLog, McpInvestigations, McpServerState;

    // The MCP server of the window as the session sees it: what it was given, a state of its own
    private final class FakeMcp : McpControl
    {
        McpSettings[] applied;
        TrText failure; // why it doesn't serve, empty if it does
        ushort busy; // the port checkPort says another program has

        void apply(in McpSettings settings)
        {
            applied ~= McpSettings(settings.enabled, settings.port, settings.token, settings.agents);
        }

        McpServerState state()
        {
            return McpServerState(true, failure.empty, 47_231, 2, failure);
        }

        TrText checkPort(ushort port)
        {
            return port == busy ? trText("Port {port} is busy: another program listens on it", "port", port) : TrText.init;
        }

        ConnectCommands commandsFor(ushort port, string token)
        {
            import std.conv : text;

            ConnectCommands commands = {stdio: "relay", http: text(port, " ", token)};
            return commands;
        }

        string[] copies; // the files it removes at the exit

        bool removedAtExit(string path)
        {
            return copies.canFind(path);
        }

        bool changed; // marked as the server marks it

        McpFinding[] findingsOf; // of the server

        McpFinding[] findings()
        {
            return findingsOf;
        }

        McpHeldLog[] heldLogs()
        {
            return [McpHeldLog(4, "/logs/a.log")];
        }

        CallEntry[] journal()
        {
            CallEntry call = {id: 1, tool: "search"};
            return [call];
        }

        InvestigationResult[] results()
        {
            return [InvestigationResult("boot")];
        }

        McpInvestigations investigations()
        {
            InvestigationInfo boot = {name: "boot"};
            return McpInvestigations([boot]);
        }

        ulong resultsRevision()
        {
            return 3;
        }

        ulong journalRevision()
        {
            return 7;
        }

        string[] closed; // the investigations the user closed

        bool closeInvestigation(string name)
        {
            closed ~= name;
            return true;
        }

        bool takeChanged()
        {
            const was = changed;
            changed = false;
            return was;
        }

        bool sharing;
        McpTabs tabsShared;

        void share(bool on)
        {
            sharing = on;
        }

        void shareFrom(McpTabs tabs)
        {
            tabsShared = tabs;
        }
    }
}

@("AppSession: the MCP section of Settings gets the settings of the server, whether it is on as the build says, and its state")
unittest
{
    auto settings = AppSettings.init;
    settings.mcp.port = 50_000;
    settings.mcp.token = "secret";
    auto f = Fixture.make(settings);
    auto mcp = new FakeMcp;
    mcp.failure = trText("Port {port} is busy: another program listens on it", "port", 50_000);
    f.session.setMcpControl(mcp, true);
    const j = parseJSON(f.session.mcpSettingsJson());
    assert(j["enabled"].boolean, "a debug build: on unless the settings say");
    assert(j["port"].integer == 50_000 && j["token"].str == "secret" && j["agentThreads"].str == "half", j.toString);
    assert(j["state"]["error"].str == "Port 50000 is busy: another program listens on it"
        && j["state"]["sessions"].integer == 2, "the state of the server: " ~ j.toString);
    f.session.useTranslations([CatalogFile("ru.json", `{"locale": "ru", "name": "Русский", "messages": {
        "Port {port} is busy: another program listens on it": "Порт {port} занят"}}`)]);
    f.session.useLanguage("ru");
    foreach (json; [f.session.mcpSettingsJson(), f.session.mcpStateJson()])
        assert(parseJSON(json)["state"]["error"].str == "Порт 50000 занят", "translated: " ~ json);
    import std.parallelism : totalCPUs;

    assert(j["cores"].integer == totalCPUs, "the cores, for the choice of threads");
    assert(parseJSON(f.session.mcpConnectJson(47_231, "draft"))["http"].str == "47231 draft", "the commands of the draft");
}

@("AppSession: before the MCP server is given the page finds it off, with nothing; no commands without a server or a port")
unittest
{
    auto f = Fixture.make();
    const j = parseJSON(f.session.mcpStateJson());
    assert(!j["state"]["enabled"].boolean && !j["state"]["running"].boolean && j["logs"].array.length == 0
        && j["investigations"]["investigations"].array.length == 0 && j["journal"].integer == 0, j.toString);
    assert(f.session.mcpFindingsJson() == "[]" && f.session.mcpJournalJson() == "[]" && f.session.mcpResultsJson() == "[]");
    assert(f.session.mcpConnectJson(47_231, "t") == "{}");
    f.session.setMcpControl(new FakeMcp, true);
    assert(f.session.mcpConnectJson(47_231, "t") != "{}" && f.session.mcpConnectJson(70_000, "t") == "{}"
        && f.session.mcpConnectJson(0, "t") == "{}", "no port");
}

@("AppSession: MCP settings saved go to the server and are written; the token is kept, made if turned on without one")
unittest
{
    import ui.app_settings : McpAgentThreads;

    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    f.session.setMcpControl(mcp, false); // a release build: off unless the settings say
    f.session.setMcpSettings(`{"enabled": false, "port": 47231, "token": "", "agentThreads": "max",`
        ~ ` "agentPriority": "normal", "agentFullSpeed": false}`);
    assert(mcp.applied.length == 1 && mcp.applied[0].enabled == McpEnabled.byBuild, "off as the build says: kept so");
    assert(mcp.applied[0].agents.threads == McpAgentThreads.max && !mcp.applied[0].agents.lowPriority
        && !mcp.applied[0].agents.fullSpeed, "the agent pool");
    assert(f.session.settingsDue(), "written in the next idle round");

    f.session.setMcpSettings(`{"enabled": true, "port": 48000, "token": ""}`);
    const on = mcp.applied[$ - 1];
    assert(on.enabled == McpEnabled.yes && on.port == 48_000 && on.token.length == 32, "turned on: a token made");
    assert(f.session.settings.mcp == on, "kept in the settings");

    f.session.setMcpSettings(`{"enabled": true, "port": 48000, "token": "changed"}`);
    assert(mcp.applied[$ - 1].token == "changed", "a token changed in the dialog");
}

@("AppSession: a port of MCP is checked before the settings are saved: in the range, not another program's")
unittest
{
    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    mcp.busy = 48_000;
    f.session.setMcpControl(mcp, true);
    assert(f.session.checkMcpPort(47_231) == "");
    assert(f.session.checkMcpPort(48_000) == "Port 48000 is busy: another program listens on it");
    assert(f.session.checkMcpPort(70_000).length && f.session.checkMcpPort(0).length, "not a port");
    assert(f.session.newMcpToken().length == 32 && f.session.newMcpToken() != f.session.newMcpToken());
}

@("AppSession: the MCP page gets the state, the logs, the investigations, the findings and the journal of the server; a change of the server is told the script once, from the idle loop")
unittest
{
    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    f.session.setMcpControl(mcp, true);
    const j = parseJSON(f.session.mcpStateJson());
    assert(j["state"]["sessions"].integer == 2 && "sessions" !in j, j.toString);
    assert(j["settings"]["port"].integer == 47_231 && "token" !in j["settings"], "the summary of the settings too");
    assert(j["logs"].array[0]["path"].str == "/logs/a.log", "the logs of the server, of no session");
    assert(j["investigations"]["investigations"].array[0]["name"].str == "boot", "its investigations");
    assert(j["results"].integer == 3, "the revision of its results, as of the journal");
    assert(j["journal"].integer == 7, "the revision of its journal: the journal itself is asked only when it changed");
    assert(parseJSON(f.session.mcpFindingsJson()).array.length == 0, "its findings, apart");
    assert(parseJSON(f.session.mcpJournalJson()).array[0]["tool"].str == "search", "its journal, apart");
    assert(parseJSON(f.session.mcpResultsJson()).array[0]["investigation"].str == "boot", "the results, apart");
    assert(f.session.closeMcpInvestigation("boot") && mcp.closed == ["boot"]);

    f.session.takeScriptCalls();
    mcp.changed = true;
    assert(namesOf(f.session.takeScriptCalls()) == ["onMcpChanged"]);
    assert(f.session.takeScriptCalls().length == 0, "once");
}

@("AppSession: the findings of an MCP session say where each leads; a jump opens the file in the finding's format or shows its tab, else says why not")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.datetime.date : DateTime;
    import std.datetime.systime : SysTime;
    import std.datetime.timezone : UTC;
    import utils.file_stamp : fileStamp;
    import utils.interval_set : Interval;

    const folder = buildPath(tempDir, "app_session_findings_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const a = buildPath(folder, "a.log"), b = buildPath(folder, "b.dlt");
    write(a, "one\ntwo\n");
    write(b, "bytes");
    auto changed = fileStamp(a);
    changed.size += 1;

    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    f.session.setMcpControl(mcp, true);
    const text = FormatChoice("plain-text", 0), dlt = FormatChoice("dlt", 0); // the fake documents read plain text
    mcp.findingsOf = [McpFinding(1, a, text, fileStamp(a), [Interval(1, 1)], 1, "here", 0, 0, "boot", "codex 0.9",
            SysTime(DateTime(2026, 12, 13, 10, 41), UTC())),
        McpFinding(2, b, dlt, fileStamp(b), [Interval(0, 3), Interval(7, 7)], 5, "there"),
        McpFinding(3, buildPath(folder, "gone.log"), text, fileStamp(a), [Interval(0, 0)], 1, "gone"),
        McpFinding(4, a, text, changed, [Interval(0, 0)], 1, "older")];

    string[] jumps()
    {
        string[] all;
        foreach (j; parseJSON(f.session.mcpFindingsJson()).array)
            all ~= j["jump"].str;
        return all;
    }

    const first_ = parseJSON(f.session.mcpFindingsJson()).array[0];
    assert(first_["investigation"].str == "boot" && first_["addedBy"].str == "codex 0.9"
        && first_["added"].integer == 1_797_158_460_000, first_.toString);
    const second = parseJSON(f.session.mcpFindingsJson()).array[1];
    assert(second["investigation"].str == "" && second["addedBy"].str == "", "none given");
    assert(second["id"].integer == 2 && second["path"].str == b && second["comment"].str == "there"
        && second["count"].integer == 5 && second["records"].array[1].array[0].integer == 7, second.toString);
    assert(jumps() == ["open", "open", "fileMissing", "fileChanged"], jumps().to!string);

    f.session.takeScriptCalls();
    const opened = parseJSON(f.session.goToMcpFinding(2));
    assert(f.lastChoice == dlt, "opened in the finding's format, not detected nor the recent one");
    assert(opened["docId"].integer == f.session.findDocument(cast(int) opened["docId"].integer).toInt);
    assert(namesOf(f.session.takeScriptCalls()).canFind("onDocumentOpened"), "the script shows it");
    assert(jumps()[1] == "formatDiffers", "its tab reads another format now: " ~ jumps().to!string);
    assert(parseJSON(f.session.goToMcpFinding(2))["refused"].str == "formatDiffers");

    const first = parseJSON(f.session.goToMcpFinding(1))["docId"].integer;
    assert(jumps()[0] == "tab");
    f.session.switchTab(cast(int) opened["docId"].integer);
    f.session.takeScriptCalls();
    assert(parseJSON(f.session.goToMcpFinding(1))["docId"].integer == first, "its tab shown again");
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onDocumentOpened", cast(int) first)), "the script shows it");
    const tabs = parseJSON(f.session.workspaceInfoJson()).array;
    assert(tabs.length == 2, "no tab more");
    foreach (tab; tabs)
        assert(tab["active"].boolean == (tab["id"].integer == first), "the tab of the finding is the one shown");

    assert(parseJSON(f.session.goToMcpFinding(3))["refused"].str == "fileMissing");
    assert(parseJSON(f.session.goToMcpFinding(4))["refused"].str == "fileChanged");
    assert(parseJSON(f.session.goToMcpFinding(9))["refused"].str == "gone");

    // Of the reading its tab shows: the file grew since, the numbers are the same; of an earlier reading they aren't
    const generation = f.session._documents.generation(DocumentId(cast(uint) first));
    mcp.findingsOf = [McpFinding(5, a, text, changed, [Interval(0, 0)], 1, "grown", cast(uint) first, generation),
        McpFinding(6, a, text, changed, [Interval(0, 0)], 1, "read anew", cast(uint) first, generation + 1)];
    assert(jumps() == ["tab", "fileChanged"], jumps().to!string);
    f.session.switchTab(cast(int) opened["docId"].integer);
    assert(parseJSON(f.session.goToMcpFinding(5))["docId"].integer == first);
}

version (unittest)
{
    private enum errorQuery = `[{"text": "error", "kind": "text", "matchCase": false}]`;
    private enum warnQuery = `[{"text": "warn", "kind": "regex", "matchCase": true}]`;

    /// The lists of searchHistoryJson are those, `canPin` as told
    private bool listsAre(string json, string pinned, string searched, bool canPin = true)
    {
        import ui.pinned_searches : pinnedSearchesMax;

        return parseJSON(json) == JSONValue(["pinned": parseJSON(pinned), "searched": parseJSON(searched),
            "canPin": JSONValue(canPin), "pinnedMax": JSONValue(pinnedSearchesMax)]);
    }
}

@("AppSession.setSearchPinned: a pinned query leaves the history shown, is every log's of the kind and outlives the file")
unittest
{
    auto f = Fixture.make();
    const a = f.session.openFile(testPath("/logs/a.log")).docId;
    const b = f.session.openFile(testPath("/logs/b.log")).docId;
    f.session.startChipSearch(a, errorQuery);
    f.session.startChipSearch(a, warnQuery);
    f.session.saveSettings(`{}`);

    assert(f.session.setSearchPinned(a, errorQuery, true));
    const lists = f.session.searchHistoryJson(a);
    assert(listsAre(lists, "[" ~ errorQuery ~ "]", "[" ~ warnQuery ~ "]"), lists);
    assert(f.session.settingsDue, "the change is saved");
    assert(f.session.setSearchPinned(a, errorQuery, true) && f.session.searchHistoryJson(a) == lists, "pinned already");
    assert(listsAre(f.session.searchHistoryJson(b), "[" ~ errorQuery ~ "]", "[]"), "another log of the kind");

    f.session.startChipSearch(a, errorQuery);
    assert(listsAre(f.session.searchHistoryJson(a), "[" ~ errorQuery ~ "]", "[" ~ warnQuery ~ "]"), "searched again: once");

    f.session.closeTab(cast(int) a.toInt());
    f.session.removeRecentFile(testPath("/logs/a.log"));
    assert(listsAre(f.session.searchHistoryJson(b), "[" ~ errorQuery ~ "]", "[]"));
}

@("AppSession.setSearchPinned: a query unpinned is in the history: at its place, or on top where it was not searched")
unittest
{
    auto f = Fixture.make();
    const a = f.session.openFile(testPath("/logs/a.log")).docId;
    const b = f.session.openFile(testPath("/logs/b.log")).docId;
    f.session.startChipSearch(a, errorQuery);
    f.session.startChipSearch(a, warnQuery);
    f.session.startChipSearch(b, warnQuery);
    f.session.setSearchPinned(a, errorQuery, true);

    assert(f.session.setSearchPinned(b, errorQuery, false));
    assert(listsAre(f.session.searchHistoryJson(b), "[]", "[" ~ errorQuery ~ "," ~ warnQuery ~ "]"));
    assert(listsAre(f.session.searchHistoryJson(a), "[]", "[" ~ warnQuery ~ "," ~ errorQuery ~ "]"));
}

@("AppSession.setSearchPinned: none over pinnedSearchesMax; those pinned take no place in the history of the file")
unittest
{
    import std.format : format;
    import ui.pinned_searches : pinnedSearchesMax;
    import ui.recent_files : searchHistoryMax;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    string query(string name, size_t i)
    {
        return format!`[{"text": "%s %s", "kind": "text", "matchCase": false}]`(name, i);
    }

    foreach (i; 0 .. pinnedSearchesMax)
    {
        f.session.startChipSearch(id, query("pinned", i));
        assert(f.session.setSearchPinned(id, query("pinned", i), true));
    }
    foreach (i; 0 .. searchHistoryMax + 1)
        f.session.startChipSearch(id, query("other", i));
    size_t shown(string part)
    {
        return parseJSON(f.session.searchHistoryJson(id))[part].array.length;
    }

    assert(shown("pinned") == pinnedSearchesMax && shown("searched") == searchHistoryMax);
    assert(!f.session.setSearchPinned(id, query("other", 5), true) && shown("pinned") == pinnedSearchesMax, "full");
    assert(f.session.setSearchPinned(id, query("pinned", 0), true), "pinned already");
    assert(f.session.setSearchPinned(id, query("pinned", 0), false));
    assert(f.session.setSearchPinned(id, query("other", 5), true), "room again");
}

@("AppSession.setSearchPinned: another format has its own; a guessed one shows its pinned queries, none pinned or unpinned")
unittest
{
    import formats.logcat : LogcatFormat;

    auto f = Fixture.make();
    const a = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.setSearchPinned(a, errorQuery, true);

    f.records.guess = true;
    const b = f.session.openFile(testPath("/logs/b.log")).docId;
    f.session.startChipSearch(b, warnQuery);
    assert(!f.session.setSearchPinned(b, warnQuery, true));
    const guessed = f.session.searchHistoryJson(b);
    assert(listsAre(guessed, "[" ~ errorQuery ~ "]", "[" ~ warnQuery ~ "]", false), guessed);
    assert(!f.session.setSearchPinned(b, errorQuery, false) && f.session.searchHistoryJson(b) == guessed, "nor unpinned: it could not be pinned back");
    f.docOf(testPath("/logs/b.log")).told = FormatTold.chosenByFewLines;
    assert(!parseJSON(f.session.searchHistoryJson(b))["canPin"].boolean, "its columns are a guess");

    auto doc = f.docOf(testPath("/logs/b.log"));
    doc.told = FormatTold.settled;
    doc.shown = new LogcatFormat(LogcatFormat.Variant.Threadtime);
    assert(listsAre(f.session.searchHistoryJson(b), "[]", "[" ~ warnQuery ~ "]"));
}

@("AppSession.setSearchPinned: bad chips, an empty query or no document change nothing")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.saveSettings(`{}`);
    foreach (bad; [`{"text": "a"}`, `[`, `[]`])
    {
        assert(!f.session.setSearchPinned(id, bad, true) && !f.session.setSearchPinned(id, bad, false), bad);
    }
    assert(!f.session.setSearchPinned(DocumentId.init, errorQuery, true));
    assert(listsAre(f.session.searchHistoryJson(DocumentId.init), "[]", "[]", false));
    f.session.setSearchPinned(id, errorQuery, false);
    assert(listsAre(f.session.searchHistoryJson(id), "[]", "[]"), "not pinned: not put into the history");
    assert(!f.session.settingsDue);
}

@("AppSession: a copy of a file sent in a log is no recent file, never saved; its searches, filters and anchors are kept")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import utils.file_stamp : fileStamp;
    import utils.interval_set : Interval;

    const folder = buildPath(tempDir, "session_copies_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const log = buildPath(folder, "a.log"), copy = buildPath(folder, "0-inner.log");
    write(log, "one\ntwo\n");
    write(copy, "one\ntwo\n");
    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    mcp.copies = [copy];
    mcp.findingsOf = [McpFinding(1, copy, FormatChoice("plain-text", 0), fileStamp(copy), [Interval(1, 1)], 1, "here")];
    f.session.setMcpControl(mcp, true);
    f.session.openFile(log);

    DocumentId opened()
    {
        return f.session.findDocument(cast(int) parseJSON(f.session.goToMcpFinding(1))["docId"].integer);
    }

    void onlyTheLog(string when)
    {
        assert(f.session.settings.recentFiles.pathsOf == [log], when ~ ": " ~ f.session.settings.recentFiles.pathsOf.to!string);
        assert(parseJSON(f.session.recentFilesJson()).array.length == 1, when);
        assert(f.session.settings.recentFolders == [ui.recent_folders.folderOf(log)], when ~ ": no folder of the copy");
    }

    const first = opened();
    onlyTheLog("open");
    enum chips = `[{"text": "two", "kind": "text", "matchCase": false}]`;
    assert(f.session.startChipSearch(first, chips) == "");
    const history = f.session.searchHistoryJson(first);
    assert(parseJSON(history)["searched"].array.length == 1, "the history of the tab open: " ~ history);
    f.session.filterCommand(first, (DocumentFilters filters) => filters.newSet());
    f.session.setAnchor(first, 1, true);
    onlyTheLog("searched, filtered, anchored");
    f.session.setSearchPinned(first, chips, true);
    const pinned = f.session.searchHistoryJson(first);
    assert(f.session.settings.pinnedSearches.length == 1, "a pinned query is of the kind, not of the copy: saved");
    f.session.setSearchPinned(first, chips, false);
    assert(pinned != history && f.session.searchHistoryJson(first) == history);
    f.session.closeTab(cast(int) first.toInt());
    onlyTheLog("closed");
    const again = opened();
    assert(f.session.searchHistoryJson(again) == history, "remembered as it is opened again");
    assert(f.session.filters(again).saved().sets.length == 1 && f.docOf(copy).anchored == [1], "with its filters and anchors");

    f.session.saveOnClose("{}");
    onlyTheLog("the window closed with its tab open");
}

@("AppSession: what is remembered of a copy of a file sent in a log is kept past recentFilesMax, and as it fails to open")
unittest
{
    import std.conv : to;
    import std.json : parseJSON;

    string[] copies;
    foreach (i; 0 .. recentFilesMax + 2)
        copies ~= testPath("/copies/" ~ i.to!string ~ "-a.log");
    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    mcp.copies = copies;
    f.session.setMcpControl(mcp, true);

    void openAndClose(string path)
    {
        const id = f.session.openFile(path).docId;
        assert(f.session.startChipSearch(id, `[{"text": "a", "kind": "text", "matchCase": false}]`) == "");
        f.session.closeTab(cast(int) id.toInt());
    }

    foreach (path; copies)
        openAndClose(path);
    f.records.refuseOpen = true;
    assert(parseJSON(f.session.openFile(copies[0]).failureJson)["path"].str == copies[0]);
    f.records.refuseOpen = false;
    const id = f.session.openFile(copies[0]).docId;
    assert(parseJSON(f.session.searchHistoryJson(id))["searched"].array.length == 1, "the first of them, closed long ago");
    assert(f.session.settings.recentFiles.length == 0, f.session.settings.recentFiles.pathsOf.to!string);
}

@("AppSession: a finding leads to the tab of its file whatever variant of its text format the tab reads, not of DLT")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import utils.file_stamp : fileStamp;
    import utils.interval_set : Interval;

    const path = buildPath(tempDir, "app_session_finding_variant.log");
    write(path, "one\ntwo\n");
    scope (exit)
        remove(path);
    foreach (format; ["logcat", "dlt"])
    {
        auto f = Fixture.make();
        auto mcp = new FakeMcp;
        f.session.setMcpControl(mcp, true);
        auto document = new FakeDocument;
        document.choice = FormatChoice(format, 1);
        const held = f.store.add(document, path);
        scope (exit)
            f.store.release(held);
        assert(f.session.openFile(path, document.choice).docId == held.docId, "its tab");
        mcp.findingsOf = [McpFinding(1, path, FormatChoice(format, 0), fileStamp(path), [Interval(1, 1)], 1, "here")];
        assert(parseJSON(f.session.mcpFindingsJson()).array[0]["jump"].str == (format == "logcat" ? "tab" : "formatDiffers"),
            format);
    }
}

@("AppSession: a finding of a file in an archive leads by the archive: there to open, changed once it is written again")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : textOf, zipOf;
    import utils.file_stamp : fileStamp;
    import utils.interval_set : Interval;

    const folder = buildPath(tempDir, "app_session_zip_finding_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf("b.log", textOf(10)));

    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    f.session.setMcpControl(mcp, true);
    mcp.findingsOf = [McpFinding(1, archiveMemberPath(zip, "b.log"), FormatChoice("plain-text", 0), fileStamp(zip),
        [Interval(0, 0)], 1, "here")];
    string jump() => parseJSON(f.session.mcpFindingsJson()).array[0]["jump"].str;

    assert(jump() == "open", jump());
    write(zip, zipOf("b.log", textOf(20)));
    assert(jump() == "fileChanged", jump());
}

@("AppSession: a finding of a stream leads to the tab of its document, not once its records went or the stream was closed")
unittest
{
    import utils.file_stamp : FileStamp;
    import utils.interval_set : Interval;

    enum address = "tcp://127.0.0.1:3490";
    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    f.session.setMcpControl(mcp, true);
    const id = f.session.openFile(address).docId;
    const other = f.session.openFile(testPath("/logs/a.log")).docId;
    const read = FormatChoice("dlt", 0); // the format doesn't matter: the document is the one
    mcp.findingsOf = [McpFinding(1, address, read, FileStamp.init, [Interval(2, 4)], 3, "here", id.toInt, 1),
        McpFinding(2, address, read, FileStamp.init, [Interval(2, 4)], 3, "before", id.toInt, 7)];
    string jumpOf(size_t i) => parseJSON(f.session.mcpFindingsJson()).array[i]["jump"].str;

    assert(jumpOf(0) == "tab", jumpOf(0));
    assert(jumpOf(1) == "streamClosed", "of another reading of it");
    f.session.takeScriptCalls();
    assert(parseJSON(f.session.goToMcpFinding(1))["docId"].integer == id.toInt);
    assert(namesOf(f.session.takeScriptCalls()).canFind("onDocumentOpened"), "the script shows it");
    assert(f.session.workspaceInfoJson().parseJSON.array.length == 2, "no tab more");
    JSONValue found() => parseJSON(f.session.mcpFindingsJson()).array[0];
    assert(found["name"].str == "TCP 127.0.0.1:3490" && found["firstRecord"].integer == 0, "named as its tab");

    f.docOf(address).shownState.firstRecord = 3;
    assert(jumpOf(0) == "tab" && found["firstRecord"].integer == 3);
    f.docOf(address).shownState.firstRecord = 5;
    assert(jumpOf(0) == "trimmed" && parseJSON(f.session.goToMcpFinding(1))["refused"].str == "trimmed");
    f.session.closeTab(id.toInt);
    assert(jumpOf(0) == "streamClosed" && parseJSON(f.session.goToMcpFinding(1))["refused"].str == "streamClosed");
    assert(f.session.workspaceInfoJson().parseJSON.array.length == 1, "not connected to anew");
}

@("selectedRecords: the records of both tables in order, one picked in both counted once; `max` of them; the rows not walked counted")
unittest
{
    import std.conv : to;

    const both = selectedRecords([PickedRecords([Interval(1, 2), Interval(10, 10)]),
            PickedRecords([Interval(3, 3), Interval(10, 10), Interval(30, 30)])], 9);
    assert(both.intervals == [Interval(1, 3), Interval(10, 10), Interval(30, 30)] && both.count == 5 && !both.hasMore,
        both.to!string);
    const part = selectedRecords([PickedRecords([Interval(1, 2), Interval(10, 10), Interval(30, 30)])], 1);
    assert(part.intervals == [Interval(1, 2)] && part.hasMore && part.count == 4, part.to!string);
    const cut = selectedRecords([PickedRecords([Interval(0, 1)], 8), PickedRecords([Interval(1, 1), Interval(5, 6)])], 9);
    assert(cut.intervals == [Interval(0, 1)] && cut.hasMore && cut.count == 10,
        "known up to the last record walked of a table cut; counted as the table that has the most: " ~ cut.to!string);
    const mirrored = selectedRecords([PickedRecords([Interval(0, 0), Interval(2, 2)], 30),
            PickedRecords([Interval(0, 0), Interval(2, 2)], 30)], 2);
    assert(mirrored.count == 32, "the same picks in both tables, cut alike: not counted twice, " ~ mirrored.to!string);
    assert(selectedRecords(null, 9) == McpSelection.init);
    auto current = PickedRecords([Interval(4, 6)]);
    current.hasCurrent = true;
    current.current = 6;
    const withCurrent = selectedRecords([PickedRecords([Interval(4, 6)]), current], 9);
    assert(withCurrent.hasCurrent && withCurrent.current == 6, "the record of the current row of either table");
}

@("AppSession: the tabs shared with the AI clients: their order, the one shown, filters, search, the records selected")
unittest
{
    import log_core.search_filter : ChipKind, SearchChip;

    auto f = Fixture.make();
    auto mcp = new FakeMcp;
    f.session.setMcpControl(mcp, true);
    const a = f.session.openFile("/logs/a.log").docId;
    const b = f.session.openFile("/logs/b.log").docId;
    assert(f.session.startChipSearch(b, `[{"text": "err", "kind": "text", "matchCase": false}]`) == "");
    assert(f.session.filterCommand(a, (DocumentFilters filters) => filters.newSet()) == "");
    size_t[2][] asked;
    f.session.setRowsSelected((int docId, size_t max) {
        asked ~= [docId, max];
        return docId == cast(int) b.toInt ? [PickedRecords([Interval(2, 3)]), PickedRecords([Interval(3, 3)])] : null;
    });
    f.session.setMcpSharing(true);
    assert(mcp.sharing);

    const listed = mcp.tabsShared.tabs(0);
    assert(asked.length == 0 && listed.length == 2 && listed[1].path == "/logs/b.log" && listed[1].active,
        "without the records selected: the tables aren't asked");
    assert(listed[1].search == [SearchChip("err", ChipKind.text, true)] && listed[1].selection.count == 0);

    const tabs = mcp.tabsShared.tabs(20);
    assert(tabs.length == 2 && tabs[0].id == a.toInt && tabs[0].path == "/logs/a.log" && !tabs[0].active);
    assert(tabs[1].active && tabs[1].search == [SearchChip("err", ChipKind.text, true)], "the search of the tab");
    assert(tabs[0].search.length == 0 && tabs[0].selection.intervals.length == 0 && tabs[0].selection.count == 0);
    assert(tabs[0].filters.length == 1 && tabs[0].filters[0].name == "New Filter" && tabs[1].filters.length == 0,
        "the filter sets of each tab");
    assert(tabs[1].selection.count == 2, "the records selected, one of them in both tables");
    assert(asked == [[cast(size_t) a.toInt, 20], [cast(size_t) b.toInt, 20]], "the tables asked for each tab");

    asked = null;
    McpSelection part;
    assert(mcp.tabsShared.selection(cast(uint) b.toInt, 500, part) && part.intervals == [Interval(2, 3)]);
    assert(asked == [[cast(size_t) b.toInt, 500]], "one tab asked");
    assert(!mcp.tabsShared.selection(999, 500, part), "no such tab");
    f.session.setMcpSharing(false);
    assert(!mcp.sharing);
}

@("AppSession: the anchors of a file are kept in its settings, and it gets them when opened again")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    auto id = f.session.openFile(path).docId;
    f.session.setAnchor(id, 9, true);
    f.session.setAnchor(id, 4, true);
    assert(savedAnchors(f.session.settings.recentFiles, path) == [4, 9]);
    assert(f.session.settingsDue);

    f.docOf(path).anchorChange = AnchorChange(AnchorRefusal.limit);
    f.session.saveSettings(`{}`);
    f.session.setAnchor(id, 5, true);
    assert(savedAnchors(f.session.settings.recentFiles, path) == [4, 9], "a refused one isn't");
    assert(!f.session.settingsDue, "nothing changed");

    f.docOf(path).anchorChange = AnchorChange.init;
    f.session.setAnchor(id, 9, false);
    assert(savedAnchors(f.session.settings.recentFiles, path) == [4], "a cleared one is dropped");

    f.session.closeTab(cast(int) id.toInt());
    id = f.session.openFile(path).docId;
    assert(f.docOf(path).anchored == [4], "opened again, with its anchors");
}

@("AppSession: the anchors of a stream are not kept: every open of it is a new capture, other messages")
unittest
{
    auto f = Fixture.make();
    const address = "tcp://127.0.0.1:3490";
    auto id = f.session.openFile(address).docId;
    f.session.setAnchor(id, 4, true);
    assert(f.docOf(address).anchored == [4], "the document has it while it is open");
    assert(savedAnchors(f.session.settings.recentFiles, address).length == 0, "not kept for the next open");

    f.session.closeTab(cast(int) id.toInt());
    id = f.session.openFile(address).docId;
    assert(f.docOf(address).anchored.length == 0, "a new capture: no marks on its lines");
}

@("AppSession: a document opened anew because its file asks it loses its anchors, truncated or told another format")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.setAnchor(id, 4, true);
    f.session.dispatchEvents();

    f.docOf(path).bus.publish(ReopenWanted(ReopenWanted.Why.formatTold));
    f.session.dispatchEvents();
    assert(f.docOf(path).anchored.length == 0, "the first bytes of the file tell another log");
    assert(savedAnchors(f.session.settings.recentFiles, path).length == 0, "nor kept for the next open");

    f.session.setAnchor(id, 4, true);
    f.docOf(path).bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    f.session.dispatchEvents();
    assert(f.docOf(path).anchored.length == 0, "a file truncated by a rotation is another log");
    assert(savedAnchors(f.session.settings.recentFiles, path).length == 0);
}

@("AppSession: a file told another format that can't be opened anew keeps no anchors for Retry")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.setAnchor(id, 4, true);
    f.session.dispatchEvents();

    f.records.refuseOpen = true;
    f.docOf(path).bus.publish(ReopenWanted(ReopenWanted.Why.formatTold));
    f.session.dispatchEvents(); // shown lost
    assert(savedAnchors(f.session.settings.recentFiles, path).length == 0, "dropped though not opened anew");
    f.records.refuseOpen = false;
    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(f.docOf(path).anchored.length == 0, "the anchors of the log the file had before");
}

version (unittest)
{
    /// A log of a tab whose format is a guess, and what is opened anew for a better one
    private struct GuessedLog
    {
        Fixture f;
        string path;
        DocumentId id;
        FakeDocument doc, over;

        static GuessedLog make()
        {
            GuessedLog g;
            g.f = Fixture.make();
            g.path = testPath("/logs/a.log");
            g.f.records.guess = true;
            g.id = g.f.session.openFile(g.path).docId;
            g.f.records.guess = false;
            g.f.session.dispatchEvents();
            g.doc = g.f.docOf(g.path);
            g.over = new FakeDocument;
            g.over.choice = columns;
            g.doc.offered = g.over;
            return g;
        }

        enum columns = FormatChoice("custom-text", 0);

        /// More lines tell the columns: whether the tab shows the log by them then
        bool taken()
        {
            f.session.takeScriptCalls();
            doc.bus.publish(BetterFormatFound(columns));
            f.session.dispatchEvents();
            const told = f.session.takeScriptCalls().canFind(ScriptCall("onDocumentReopened", cast(int) id.toInt(), "true"));
            const shown = f.session.doc(id) is over;
            assert(told == shown);
            return shown;
        }

        FormatChoice saved() { return savedFormat(f.session.settings.recentFiles, path); }
    }
}

@("AppSession: a log whose lines tell a better format is shown by it in its tab, detected, and remembered with it")
unittest
{
    auto g = GuessedLog.make();
    assert(!g.saved.isSet);
    ChoiceOrigin origin;
    g.doc.askedOrigin = &origin;
    assert(g.taken && origin == ChoiceOrigin.detected);
    assert(g.saved == GuessedLog.columns && !g.over.givenUp);
}

@("AppSession: a format chosen whose columns few lines told is remembered without them, opened anew to tell them itself")
unittest
{
    auto g = GuessedLog.make();
    g.doc.told = FormatTold.chosenByFewLines;
    g.doc.choice = FormatChoice("custom-text");
    g.doc.choice.lineTemplate = "{level} {rest}";
    g.doc.bus.publish(FormatReplaced(false));
    g.f.session.dispatchEvents();
    assert(g.saved == FormatChoice("custom-text"));
    g.f.session.setAnchor(g.id, 4, true);
    assert(g.saved == g.doc.choice, "an anchor is of its records");
    g.f.session.setAnchor(g.id, 4, false);
    assert(g.saved == FormatChoice("custom-text"));

    FormatChoice asked;
    ChoiceOrigin origin;
    g.doc.asked = &asked;
    g.doc.askedOrigin = &origin;
    FormatChoice better = g.doc.choice;
    better.lineTemplate = "{level} {word}: {rest}";
    g.doc.bus.publish(BetterFormatFound(better));
    g.f.session.dispatchEvents();
    assert(asked == FormatChoice("custom-text") && origin == ChoiceOrigin.given && g.f.session.doc(g.id) is g.over);
}

@("AppSession: a better format is not taken while an anchor or another holder has numbers of the records, nor once the source is lost")
unittest
{
    auto anchored = GuessedLog.make();
    anchored.f.session.setAnchor(anchored.id, 4, true);
    assert(!anchored.taken);
    assert(savedAnchors(anchored.f.session.settings.recentFiles, anchored.path) == [4] && !anchored.doc.givenUp);

    auto shared_ = GuessedLog.make();
    auto agent = shared_.f.store.hold(shared_.id);
    assert(!shared_.taken);

    auto lost = GuessedLog.make();
    lost.doc.lost = true;
    assert(!lost.taken);
}

@("AppSession: a better format is not taken while the log is sorted by time or being sorted: the order would be lost")
unittest
{
    import domain.document : OrderChangePhase, ViewOrder;

    auto sorted = GuessedLog.make();
    sorted.doc.sortState.shown = sorted.doc.sortState.asked = ViewOrder.byTime;
    assert(!sorted.taken && !sorted.doc.givenUp);

    auto sorting = GuessedLog.make();
    sorting.doc.sortState.asked = ViewOrder.byTime;
    sorting.doc.sortState.phase = OrderChangePhase.runs;
    assert(!sorting.taken);
}

@("AppSession.tableLetsGo: a press held as its document is replaced or its tab closed asks nothing of the document gone")
unittest
{
    auto g = GuessedLog.make();
    auto held = g.f.session.tableHolds(g.id);
    assert(held is g.doc && g.taken);
    g.f.session.tableLetsGo(g.id, held);
    assert(g.doc.orderCalls.length == 0 && g.over.orderCalls.length == 0, "one is destroyed, the other held nothing");

    auto closed = GuessedLog.make();
    held = closed.f.session.tableHolds(closed.id);
    closed.f.session.closeTab(cast(int) closed.id.toInt());
    closed.f.session.tableLetsGo(closed.id, held);
    assert(closed.doc.orderCalls.length == 0);
}

@("AppSession: a better format that can't be opened, or by a path that has another file, leaves the tab as it was")
unittest
{
    auto refused = GuessedLog.make();
    refused.doc.offered = null;
    refused.f.records.refuseOpen = true;
    assert(!refused.taken && refused.f.session.doc(refused.id) is refused.doc && !refused.doc.givenUp);

    auto other = GuessedLog.make();
    other.doc.sameLog = false;
    assert(!other.taken && other.f.session.doc(other.id) is other.doc && !other.doc.givenUp);
}

@("AppSession: a better format keeps the filters of the tab; found for a tab closed meanwhile, it opens nothing")
unittest
{
    auto g = GuessedLog.make();
    g.f.session.filterCommand(g.id, (DocumentFilters filters) => filters.newSet());
    assert(g.taken);
    assert(g.f.session.filters(g.id).saved().sets.length == 1);

    auto closed = GuessedLog.make();
    auto agent = closed.f.store.hold(closed.id);
    closed.f.session.closeTab(cast(int) closed.id.toInt());
    assert(!closed.taken && closed.f.session.doc(closed.id) is closed.doc);
    closed.f.store.release(agent);
}

@("AppSession: a better format whose document took its place and then failed is given up, the script told nothing")
unittest
{
    auto g = GuessedLog.make();
    g.f.session.subscribeViews(g.id, ViewListener((bool search, ViewVersion v) {}, () { throw new Exception("no columns"); }));
    g.f.session.takeScriptCalls();
    g.doc.bus.publish(BetterFormatFound(GuessedLog.columns));
    g.f.session.dispatchEvents();
    assert(g.f.session.doc(g.id) is g.over && g.over.givenUp);
    assert(!namesOf(g.f.session.takeScriptCalls()).canFind("onDocumentReopened"));
}

@("AppSession: Retry of a format chosen whose columns few lines told tells them anew, unless anchors name its records")
unittest
{
    auto g = GuessedLog.make();
    g.doc.told = FormatTold.chosenByFewLines;
    g.doc.choice = FormatChoice("custom-text");
    g.doc.choice.lineTemplate = "{level} {rest}";
    const shown = g.doc.choice;
    assert(g.f.session.retryDocument(cast(int) g.id.toInt()) == "");
    assert(g.f.records.lastChoice == FormatChoice("custom-text") && g.f.records.lastOrigin == ChoiceOrigin.given);

    auto anchored = g.f.docOf(g.path);
    anchored.told = FormatTold.chosenByFewLines;
    anchored.choice = shown;
    g.f.session.setAnchor(g.id, 4, true);
    assert(g.f.session.retryDocument(cast(int) g.id.toInt()) == "");
    assert(g.f.records.lastChoice == shown && g.f.records.lastOrigin == ChoiceOrigin.given, "the anchors are of its records");
}

@("AppSession: a file truncated is opened anew in the format it had: one detected for good or chosen; its columns told anew if few lines told them")
unittest
{
    // What the log of `doc` is opened anew by once its file is truncated
    static void truncated(ref GuessedLog g, out FormatChoice asked, out ChoiceOrigin origin)
    {
        g.doc.asked = &asked;
        g.doc.askedOrigin = &origin;
        g.doc.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
        g.f.session.dispatchEvents();
        assert(g.f.session.doc(g.id) is g.over);
    }

    FormatChoice asked;
    ChoiceOrigin origin;
    auto settled = GuessedLog.make();
    settled.doc.told = FormatTold.settled;
    truncated(settled, asked, origin);
    assert(asked == FormatChoice("plain-text") && origin == ChoiceOrigin.detected);

    auto chosen = GuessedLog.make();
    chosen.doc.told = FormatTold.chosen;
    truncated(chosen, asked, origin);
    assert(asked == FormatChoice("plain-text") && origin == ChoiceOrigin.given);

    auto fewLines = GuessedLog.make();
    fewLines.doc.told = FormatTold.chosenByFewLines;
    fewLines.doc.choice = FormatChoice("custom-text");
    fewLines.doc.choice.lineTemplate = "{level} {rest}";
    truncated(fewLines, asked, origin);
    assert(asked == FormatChoice("custom-text") && origin == ChoiceOrigin.given);
}

@("AppSession: a file truncated whose format was a guess is another log: detected anew, its descriptions kept, an agent's too")
unittest
{
    auto g = GuessedLog.make();
    g.doc.choice.descriptions = testPath("/fibex/ecu.xml");
    FormatChoice asked = g.doc.choice;
    g.doc.asked = &asked;
    g.doc.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    g.f.session.dispatchEvents();
    assert(!asked.isSet && asked.descriptions == testPath("/fibex/ecu.xml"));

    auto held = new FakeDocument; // without a tab: nobody opens it anew by a better format later
    held.told = FormatTold.byFewLines;
    held.offered = new FakeDocument;
    held.asked = &asked;
    asked = held.choice;
    const agent = g.f.store.add(held, testPath("/logs/b.log"));
    scope (exit)
        g.f.store.release(agent);
    held.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    g.f.session.dispatchEvents();
    assert(!asked.isSet);
}

@("AppSession: a guess that detection finds no format for any more is opened anew by the choice it had, truncated or by Retry")
unittest
{
    auto g = GuessedLog.make();
    g.doc.offered = null; // a file: opened by its path
    g.f.records.undetectable = true; // zeros at its start: no log detection knows, a text still
    g.doc.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    g.f.session.dispatchEvents();
    auto anew = g.f.docOf(g.path);
    assert(anew !is g.doc && g.f.session.doc(g.id) is anew && !anew.givenUp);
    assert(g.f.records.lastChoice == FormatChoice("plain-text") && g.f.records.lastOrigin == ChoiceOrigin.detected,
        "a guess still");

    anew.told = FormatTold.byFewLines;
    assert(g.f.session.retryDocument(cast(int) g.id.toInt()) == "");
    assert(g.f.session.doc(g.id) is g.f.docOf(g.path) && g.f.docOf(g.path) !is anew);

    g.f.docOf(g.path).told = FormatTold.byFewLines;
    g.f.records.refuseOpen = true;
    assert(g.f.session.retryDocument(cast(int) g.id.toInt()).canFind("no such file"), "not for want of a format");
}

@("AppSession.reopenAs: detected again, the log is decoded by its descriptions still; a document of an agent decoded without them is not taken")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.dlt");
    const id = f.session.openFile(path).docId;
    f.docOf(path).choice = FormatChoice("dlt", 1);
    f.docOf(path).choice.descriptions = testPath("/fibex/ecu.xml");
    auto held = new FakeDocument; // opened by an AI session: detected, with no FIBEX
    held.choice = FormatChoice("dlt", 1);
    held.shownState.loaded = true;
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);

    const moved = f.session.reopenAs(cast(int) id.toInt(), "");
    assert(moved.error == "" && moved.docId != agent.docId);
    assert(!f.records.lastChoice.isSet && f.records.lastChoice.descriptions == testPath("/fibex/ecu.xml"));
    assert(!held.loads.length, "the agent's is as it was");

    f.docOf(path).choice = FormatChoice("dlt", 1);
    f.docOf(path).choice.descriptions = testPath("/fibex/ecu.xml");
    f.session.reopenAs(cast(int) moved.docId.toInt(), "logcat");
    assert(f.records.lastChoice == FormatChoice("logcat"), "another format takes none of it");
}

@("AppSession.openFileAs: a file not open keeps the descriptions remembered for it, detected again or picked in the same format")
unittest
{
    auto dlt = FormatChoice("dlt", 1);
    dlt.descriptions = testPath("/fibex/ecu.xml");
    const path = testPath("/logs/a.dlt");
    foreach (id; ["", "dlt", "logcat"])
    {
        auto settings = AppSettings.init;
        settings.recentFiles = [RecentFile(path, dlt, 1)];
        auto f = Fixture.make(settings);
        f.session.openFileAs(path, id);
        assert(f.records.lastChoice.id == id);
        assert(f.records.lastChoice.descriptions == (id == "logcat" ? "" : dlt.descriptions), "opened as " ~ id);
    }
}

@("AppSession: a guessed format is remembered from the first anchor to the last, not for a stream")
unittest
{
    auto g = GuessedLog.make();
    g.f.session.setAnchor(g.id, 4, true);
    assert(g.saved == g.doc.choice, "the anchors are numbers of its records");
    assert(g.f.session.retryDocument(cast(int) g.id.toInt()) == "");
    assert(g.f.records.lastChoice == g.doc.choice && g.f.records.lastOrigin == ChoiceOrigin.detected, "Retry: by the same");

    g.f.docOf(g.path).told = FormatTold.byFewLines;
    g.f.session.setAnchor(g.id, 9, true);
    g.f.session.setAnchor(g.id, 4, false);
    assert(g.saved.isSet, "one is left");
    g.f.session.setAnchor(g.id, 9, false);
    assert(!g.saved.isSet, "detected at the next open");

    auto f = Fixture.make();
    const address = "tcp://127.0.0.1:3490";
    f.records.guess = true;
    const id = f.session.openFile(address).docId;
    f.session.setAnchor(id, 4, true);
    assert(!savedFormat(f.session.settings.recentFiles, address).isSet);
}

@("AppSession: a file truncated drops its anchors and the guess kept for them")
unittest
{
    auto g = GuessedLog.make();
    g.f.session.setAnchor(g.id, 4, true);
    assert(g.saved.isSet);
    g.f.records.guess = true;
    g.over.told = FormatTold.byFewLines;
    g.doc.bus.publish(ReopenWanted(ReopenWanted.Why.truncated));
    g.f.session.dispatchEvents();
    assert(!g.saved.isSet);
}

@("AppSession: Retry keeps the anchors of the file")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    f.session.setAnchor(id, 4, true);
    auto old = f.docOf(path);

    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(f.docOf(path) !is old, "opened anew");
    assert(f.docOf(path).anchored == [4], "the same file, its messages numbered as before");
    assert(savedAnchors(f.session.settings.recentFiles, path) == [4]);
}

@("AppSession: Retry reads a file grown by lines of another variant as before, its anchors kept")
unittest
{
    import domain.log_document : LogDocument;
    import std.array : replicate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.stdio : File;

    const path = buildPath(tempDir(), "log_tracy_session_retry_variant.log");
    enum noYear = "11-03 14:22:01.123  1234  1250 I Tag: text\n";
    write(path, noYear.replicate(20));
    scope (exit) remove(path);

    auto session = new AppSession(AppSettings.init, new DocumentStore(),
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin),
        (in AppSettings s) {});
    scope (exit) session.closeAll();
    const id = session.openFile(path).docId;
    waitForStatus(session, "onMainViewChanged", "ready");
    const had = session.doc(id).formatChoice;
    session.setAnchor(id, 4, true);

    // Most lines have a year now. Not std.file.append: Windows refuses it of a file a document holds
    File(path, "ab").rawWrite(("2026-" ~ noYear).replicate(200));
    assert(session.retryDocument(cast(int) id.toInt()) == "");
    assert(session.doc(id).formatChoice == had);
    assert(savedAnchors(session.settings.recentFiles, path) == [4]);
}

@("AppSession: Retry drops the anchors when the file opens in a format of other records")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const opened = f.session.openFile(path).docId;
    const id = f.session.reopenAs(cast(int) opened.toInt(), "logcat").docId;
    f.session.setAnchor(id, 4, true);

    // not by hand: the factory opens it as plain text, other records than logcat's
    assert(f.session.retryDocument(cast(int) id.toInt()) == "");
    assert(f.docOf(path).choice.id == "plain-text");
    assert(f.docOf(path).anchored.length == 0, "the messages are numbered by other records");
    assert(savedAnchors(f.session.settings.recentFiles, path).length == 0, "and not kept for the next open");
}

@("AppSession.logStatisticsJson: of an open document with something counted, with its load and the filter asked of it; else null")
unittest
{
    import domain.document : ColumnCounts, LogStatistics, ValueCount;
    import formats.dlt.format : DltFormat;
    import ui.quick_filters : quickFiltersOf;

    auto f = Fixture.make();
    f.records.format = new DltFormat();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    assert(f.session.logStatisticsJson(id) == "null" && f.session.logStatisticsJson(DocumentId.init) == "null");

    f.docOf(path).statisticsNow.state = LogStatistics.State.counting;
    f.docOf(path).statisticsNow.records.columns = [ColumnCounts("app", 0, 0, [ValueCount("A", 3)])];
    f.docOf(path).shownState.loaded = false;
    f.docOf(path).shownState.loadShare = 0.25;
    const quick = `{"values": {"app": {"hidden": ["B"]}}}`;
    assert(f.session.filterCommand(id, (DocumentFilters filters) => filters.setQuick(quickFiltersOf(parseJSON(quick)))) == "");
    const json = parseJSON(f.session.logStatisticsJson(id));
    assert(json["loadProgress"].floating == 0.25 && json["quick"] == parseJSON(quick));
    assert(json["columns"].array[0]["title"].str == "App" && json["columns"].array[0]["values"].array.length == 2);
}

@("AppSession: the script is told as the load gets further and ends: File Info shows the wait for it")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    const told = ScriptCall("onFileInfoChanged", cast(int) id.toInt());
    f.session.dispatchEvents();
    f.session.takeScriptCalls();

    float[Document.Operation.max + 1] values;
    values[Document.Operation.BuildOffsetIndex] = 0.5;
    f.docOf(path).bus.publish(OperationProgress(values));
    f.session.dispatchEvents();
    assert(f.session.takeScriptCalls().canFind(told));

    f.docOf(path).bus.publish(OperationFinished(Document.Operation.BuildOffsetIndex, OperationFinished.Result.Completed));
    f.session.dispatchEvents();
    assert(f.session.takeScriptCalls().canFind(told));
}

@("AppSession.wantStatistics: asked of the document till its tab lets it go")
unittest
{
    auto f = Fixture.make();
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    const agent = f.store.hold(id); // an AI session, say
    scope (exit)
        f.store.release(agent);
    f.session.wantStatistics(id, true);
    assert(f.docOf(path).statisticsWanted);
    f.session.closeDocument(id);
    assert(!f.docOf(path).statisticsWanted, "nobody sees them");
    f.session.wantStatistics(DocumentId.init, true); // not open: nothing
}

@("AppSession: the script is told when more records are counted: File Info shows them")
unittest
{
    import domain.document : LogStatisticsChanged;

    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.takeScriptCalls();
    f.docOf(testPath("/logs/a.log")).bus.publish(LogStatisticsChanged());
    f.session.dispatchEvents();
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onFileInfoChanged", cast(int) id.toInt())));
}

@("AppSession.filterCommand: the script is told of filters changed, whichever place changed them; not of a command that changed none")
unittest
{
    auto f = Fixture.make();
    const id = f.session.openFile(testPath("/logs/a.log")).docId;
    f.session.takeScriptCalls();
    f.session.filterCommand(id, (DocumentFilters filters) => filters.newSet());
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onFiltersChanged", cast(int) id.toInt())));
    f.session.filterCommand(id, (DocumentFilters filters) => filters.remove(7));
    assert(!namesOf(f.session.takeScriptCalls()).canFind("onFiltersChanged"));
}

@("AppSession: the levels hidden are remembered of the file, told with its statistics and restored when it is opened again")
unittest
{
    import domain.document : LogStatistics;
    import formats.logcat : LogcatFormat;
    import log_core.log_level : LogLevel;
    import ui.quick_filters : LevelSet, QuickFilters;

    const calmOnes = LevelSet(LogLevel.Info, LogLevel.Debug);
    auto f = Fixture.make();
    f.records.format = new LogcatFormat(LogcatFormat.Variant.Brief);
    const path = testPath("/logs/a.log");
    const id = f.session.openFile(path).docId;
    assert(f.session.filterCommand(id, (DocumentFilters filters) => filters.setQuick(QuickFilters(calmOnes))) == "");
    assert(savedFilters(f.session.settings.recentFiles, path).quick.hiddenLevels == calmOnes);
    f.docOf(path).statisticsNow.state = LogStatistics.State.complete;
    assert(parseJSON(f.session.logStatisticsJson(id))["quick"] == parseJSON(`{"hiddenLevels": ["info", "debug"]}`));

    f.session.closeDocument(id);
    const again = f.session.openFile(path).docId;
    assert(f.session.filters(again).quick.hiddenLevels == calmOnes);
}

@("AppSession: the restored levels cancelled: the script is told the view hides none, the settings keep them")
unittest
{
    import domain.document : OperationWaits;
    import formats.logcat : LogcatFormat;
    import log_core.log_level : LogLevel;
    import ui.quick_filters : LevelSet, QuickFilters;

    auto settings = AppSettings.init;
    const path = testPath("/logs/a.log");
    const quick = QuickFilters(LevelSet(LogLevel.Info));
    auto file = RecentFile(path, FormatChoice.init, 1);
    file.filters = KeptFilters(null, quick);
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    auto held = new FakeDocument;
    held.shownState.loaded = true;
    held.rebuildsAnew = true;
    held.shown = new LogcatFormat(LogcatFormat.Variant.Brief); // with levels
    const agent = f.store.add(held, path);
    scope (exit)
        f.store.release(agent);

    const id = f.session.openFile(path).docId;
    held.bus.publish(OperationWaits(Document.Operation.BuildFilterIndex));
    f.session.dispatchEvents();
    f.session.takeScriptCalls();
    assert(f.session.filters(id).quick.hiddenLevels == quick.hiddenLevels, "asked");
    held.cancelled = Document.CancelOutcome.dropped;
    f.session.cancelMainView(id);
    assert(f.session.filters(id).quick.hiddenLevels.empty);
    assert(f.session.takeScriptCalls().canFind(ScriptCall("onFiltersChanged", cast(int) id.toInt())));
    assert(savedFilters(f.session.settings.recentFiles, path).quick == quick);
}

@("AppSession.reopenAs: the levels cancelled don't come back to the tab, the settings keep them")
unittest
{
    import domain.document : OperationWaits;
    import formats.logcat : LogcatFormat;
    import log_core.log_level : LogLevel;
    import ui.quick_filters : LevelSet, QuickFilters;

    auto settings = AppSettings.init;
    const path = testPath("/logs/a.log");
    const quick = QuickFilters(LevelSet(LogLevel.Info));
    auto file = RecentFile(path, FormatChoice("plain-text", 0), 1);
    file.filters = KeptFilters(null, quick);
    settings.recentFiles = [file];
    auto f = Fixture.make(settings);
    f.records.format = new LogcatFormat(LogcatFormat.Variant.Brief); // with levels

    auto doc = new FakeDocument;
    doc.shownState.loaded = true;
    doc.rebuildsAnew = true;
    doc.shown = f.records.format;
    const agent = f.store.add(doc, path);
    scope (exit)
        f.store.release(agent);

    const id = f.session.openFile(path).docId;
    doc.bus.publish(OperationWaits(Document.Operation.BuildFilterIndex));
    f.session.dispatchEvents();
    doc.cancelled = Document.CancelOutcome.dropped;
    f.session.cancelMainView(id);
    assert(f.session.filters(id).quick.hiddenLevels.empty);

    const moved = f.session.reopenAs(cast(int) id.toInt(), "logcat").docId;
    assert(f.session.filters(moved).quick.hiddenLevels.empty, "as the view was");
    assert(savedFilters(f.session.settings.recentFiles, path).quick == quick);
    assert(f.session.filters(moved).saved.quick == quick, "and after the next command");
}
