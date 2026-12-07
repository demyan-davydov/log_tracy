//! SessionLogs: the logs an MCP session opened, held in the document store while the session
//! uses them, known to the model by the ids of their documents. The store lives on one
//! thread (the window's, or the core's own without a window): every call to it goes through
//! a StoreThread (mcp/store_thread), and only holding and short reads run there; the files
//! are resolved here. While the user shares the state of the app (mcp/app_state), the logs
//! of the tabs of the window are the session's too, by the ids of their documents: the same
//! documents, the same numbers; once the user stops sharing, the session lets them go, but not
//! one that is a tab no more (moved to another format, closed): that one it holds on as its own.
//! And what every tool says of a log besides its own answer: how far it has loaded
//! (loadStatus), that it was read anew (SessionLogs.markSaid), that it can't be read any more.
module mcp.logs;

import core.time : Duration, MonoTime;
import domain.attachments : Attachment, AttachmentBytes;
import domain.document : Document, DocumentState;
import domain.document_id : DocumentId;
import domain.document_store : DocumentHold, DocumentStore;
import domain.index.record_store : RecordsLease;
import log_core.log_format : ColumnInfo, FormatChoice, FormatInfo;
import mcp.app_state : AppState, SharedTab;
import mcp.session : ToolError, ToolResult;
import mcp.session_status : SessionLog;
import mcp.store_thread : StoreThread, StoreUnavailable;
import log_core.stream_address : sourceStamp;
import utils.file_stamp : FileStamp, fileStamp;

//! Opens the document of a log file (throws for a file it can't open): what the window opens
//! files with too (`main()` gives both the same)
alias OpenDocument = Document delegate(string path, FormatChoice choice);

//! A log of the session, at one moment
struct LogInfo
{
    DocumentId id;
    string path; // as resolved when it was opened
    FormatInfo format;
    const(ColumnInfo)[] columns;
    DocumentState state;
    Duration elapsed; // since the session opened it
    uint generation; // of the document (DocumentStore.generation): one more each time it is read anew
    bool renumbered; // read anew since an answer last said so (SessionLogs.noteOf): numbers of earlier answers may be wrong
    FormatChoice choice; // the format it was read in, to read it so again
    FileStamp stamp; // of its file when the session opened it: its numbers are of that file
    bool tab; // the document of a tab of the user, shared: the numbers the user sees
}

//! A tab of the user with its log at one moment (SessionLogs.tabs)
struct TabInfo
{
    SharedTab tab;
    LogInfo info; // its log as the session would have it: `elapsed` is 0
}

//! A log the session doesn't have (none of that id, one it closed, a tab no longer shared),
//! told apart by its type, not its text
final class NoSuchLog : ToolError
{
    uint log;

    this(uint log, string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
        this.log = log;
    }
}

//! Why the store's thread didn't serve a call of the session (StoreRefused)
enum StoreRefusal
{
    busy, /// the app was busy past the budget of the work: another try may work
    stopping, /// the session ends
    cancelled, /// the call itself was cancelled while it waited
}

//! The store's thread didn't serve a call of the session: the work was never done
final class StoreRefused : ToolError
{
    StoreRefusal why;

    this(StoreRefusal why, string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
        this.why = why;
    }
}

//! @returns what a tool adds to its answer of a log read anew (LogInfo.renumbered): a line
//!   that warns of the numbers of earlier answers; empty otherwise
string renumberedNote(in LogInfo info)
{
    import std.format : format;

    return info.renumbered ? format!("Note: log %s was read anew from its file; its records may be numbered "
        ~ "otherwise than in earlier answers")(info.id.toInt) : null;
}

//! @returns the error of a log whose records can't be read any more while a tool reads them
ToolError unreadableError(uint id)
{
    import std.format : format;

    return new ToolError(format!"log %s can't be read any more: it was closed or its file was lost"(id));
}

//! @returns the error of a call that had nothing to answer when the ring of its stream needed the
//!   room of the records it read (Records.yields)
ToolError roomError(uint id)
{
    import std.format : format;

    return new ToolError(format!("log %s: the stream needed the room of the records being read before there was "
        ~ "anything to answer. Call again: its earlier records are going")(id));
}

//! @returns what is said of a stream whose ring let the records before `first` go; they keep
//!   their numbers, the first one left is `first`
string goneText(size_t first)
{
    import std.format : format;

    return format!"Records before #%s are gone: the stream keeps only its latest ones"(first);
}

//! @brief Says in `result` that records asked for are gone (goneText, `goneBefore` in its data):
//! the answer is of those left
void markGone(ref ToolResult result, size_t first)
{
    import mcp.session : addNote;
    import std.json : JSONType;

    addNote(result, goneText(first));
    if (result.structured.type == JSONType.object)
        result.structured["goneBefore"] = cast(long) first;
}

//! @returns true for a stream that goes on: what came is loaded (DocumentState.loaded, its first
//!   pass is over), more may come
bool goesOn(in LogInfo info) pure nothrow @nogc
{
    return info.state.loaded && info.state.expectsMore;
}

//! @returns how far a log that is loading has got, for a tool that can't answer all of it:
//!   `loading 37%, about 16 s left`
string loadStatus(in LogInfo info)
{
    import std.format : format;

    auto text = format!"loading %s%%"(cast(int)(loadProgress(info) * 100));
    const left = secondsLeft(info);
    return left >= 0 ? text ~ ", about " ~ secondsText(left) ~ " left" : text;
}

//! @returns the part of the log loaded, 0 to 1
double loadProgress(in LogInfo info)
{
    import std.algorithm.comparison : min;

    if (info.state.loaded)
        return 1;
    // Below 1 until it is loaded: every byte may be split while records are still held back
    return info.state.totalBytes ? min(0.99, cast(double) info.state.loadedBytes / info.state.totalBytes) : 0;
}

//! @returns the seconds the load may still take, at the pace it had so far; -1 if unknown
double secondsLeft(in LogInfo info)
{
    if (info.state.loaded || info.state.loadedBytes == 0 || info.state.totalBytes < info.state.loadedBytes)
        return -1;
    const elapsed = info.elapsed.total!"msecs" / 1000.0;
    return elapsed * (info.state.totalBytes - info.state.loadedBytes) / info.state.loadedBytes;
}

//! @returns seconds as people read them: "12 s", "0.4 s", "3 min 20 s"
string secondsText(double seconds)
{
    import std.format : format;
    import std.math : round;

    if (seconds < 1)
        return format!"%.1f s"(seconds);
    const whole = cast(long) round(seconds);
    return whole < 60 ? format!"%s s"(whole) : format!"%s min %s s"(whole / 60, whole % 60);
}

//! @brief The logs of one session. Thread-safe: the calls of a session run on threads of
//! their own. The store only through the StoreThread, its own lock held meanwhile: the
//! store's thread calls nothing of it but closeAll() after refuse(), or it would wait for a
//! call waiting for it (docs/stories/mcp.md, «Потоки: правила»).
final class SessionLogs
{
    import core.sync.mutex : Mutex;

    private Mutex _lock; // over the logs of the session: every public call
    private shared bool _refused; // the session ends: calls waiting for the store's thread are refused
    private DocumentStore _store;
    private StoreThread _thread;
    private OpenDocument _open;
    private MonoTime delegate() _now;
    private Entry[] _logs; // in the order they were opened
    private uint[] _closed; // the ids of the logs the session closed
    private AppState _state; // null: no window, no tabs
    private uint[] _unshared; // the ids of the tabs let go once the user stopped sharing
    private string[uint] _listedTabs; // the paths of the tabs list_logs showed, by their ids

    //! Told the logs of the session after each change, under its lock (to take a leaf lock
    //! only, mcp/session_status); null: none
    void delegate(const(SessionLog)[] logs) nothrow onChanged;

    private static struct Entry
    {
        DocumentHold hold;
        string path;
        MonoTime openedAt;
        uint generation; // of the document when the session last looked at it
        FileStamp stamp; // of the file when it was opened
        bool tab; // a tab of the user: held while the user shares the state of the app
    }

    //! @param state - of the app, with the tabs of the window; null: none
    this(DocumentStore store, StoreThread thread, OpenDocument open, MonoTime delegate() now = null,
        AppState state = null)
    {
        _store = store;
        _thread = thread;
        _open = open;
        _state = state;
        _now = now !is null ? now : () => MonoTime.currTime;
        _lock = new Mutex;
    }

    //! @brief The session ends: every call waiting for the store's thread, and every later
    //! one, is refused with a tool error at once (the thread that ends the session may be the
    //! store's: it couldn't run them while it waits for them); closeAll still runs
    void refuse() nothrow @nogc
    {
        import core.atomic : atomicStore;

        atomicStore(_refused, true);
    }

    //! @brief Opens the log at `path`, or gives the one the session already has open there, or
    //! takes the document the store already has of the file (a tab of the window, shared or not;
    //! not one done for). A log so given is held until close or closeAll: sharing off doesn't let
    //! it go, and a tab of the session at that path becomes such a log
    //! @param path - absolute and normalized: as a model's path is resolved
    //!   (mcp/arguments.resolvePath); a file, or a file of an archive by its path in it
    //!   (utils/archive/archive_path), never a stream
    //! @throws ToolError if the file can't be opened, with why
    LogInfo open(string path)
    {
        import std.file : exists, isDir;
        import utils.archive.archive : archiveKindAt, holdsFiles;
        import utils.archive.archive_path : archiveMemberPath, diskFileOf;
        import utils.ui_text : english, uiTextOf;

        const resolved = path;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        foreach (ref entry; _logs)
            if (entry.path == resolved)
            {
                entry.tab = false; // asked for by its path: the session holds it for good
                return infoOf(entry);
            }
        if (takeStored(resolved)) // the file is open already (a tab of the user, say): read once
            return infoOf(_logs[$ - 1]);
        if (!exists(diskFileOf(resolved))) // of a file in an archive, the archive; a stream is no file
            throw new ToolError("no file " ~ resolved);
        if (resolved.exists && resolved.isDir) // a path in an archive is no file on the disk
            throw new ToolError(resolved ~ " is a folder: give the path of a log file in it");
        if (holdsFiles(archiveKindAt(resolved)))
            throw new ToolError(resolved ~ " is an archive: open a log in it by the path of the archive and the path in it, "
                    ~ archiveMemberPath(resolved, "dir/trace.dlt"));
        const stamp = sourceStamp(resolved); // before it is read: a later change makes it differ

        DocumentHold hold;
        uint generation;
        Exception failure;
        onStore({
            Document doc;
            bool stored;
            try
            {
                doc = _open(resolved, FormatChoice.init);
                hold = _store.add(doc, resolved);
                stored = true;
                generation = _store.generation(hold.docId);
            }
            catch (Exception e)
            {
                if (doc !is null && !stored)
                    destroy(doc); // opened, but not the store's: nobody else closes it
                failure = e;
            }
        });
        if (failure !is null)
            throw new ToolError("can't open " ~ resolved ~ ": " ~ english(uiTextOf(failure)));
        _logs ~= Entry(hold, resolved, _now(), generation, stamp);
        tellChanged();
        return infoOf(_logs[$ - 1]);
    }

    //! @returns the log `id` of the session now
    //! @throws ToolError if the session has no such log, naming those it has
    LogInfo info(uint id)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        return infoOf(_logs[indexOf(id)]);
    }

    //! @returns a lease of the records of the log `id` loaded so far, to read on this
    //!   thread: let it go (a scope, destroy()) once read
    //! @throws ToolError if the session has no such log
    RecordsLease lease(uint id)
    {
        LogInfo info;
        return lease(id, info);
    }

    //! ditto, with the log at the same moment: `info.state` tells of the records leased
    RecordsLease lease(uint id, out LogInfo info)
    {
        RecordsLease lease;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        info = infoOf(_logs[indexOf(id)], (Document doc) { lease = doc.leaseRecords(); });
        return lease;
    }

    //! @brief lease(id, info) for a reader by time: the time summary of the log is asked for
    //! too (Document.wantTimeSummary), in the same work on the store's thread. The lease has
    //! what of it is built; a later one, more
    //! @param cancelled - checked while it waits for the store's thread: once true, it stops
    //!   waiting (StoreRefused, cancelled); null: never
    RecordsLease leaseForTime(uint id, out LogInfo info, scope bool delegate() cancelled = null)
    {
        RecordsLease lease;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared(cancelled);
        info = infoOf(_logs[indexOf(id)], (Document doc) {
            doc.wantTimeSummary();
            lease = doc.leaseRecords();
        }, cancelled);
        return lease;
    }

    //! @returns the files sent in the log `id` found so far (Document.attachments), and the log at
    //!   the same moment; `carriesFiles`: its format may send files at all
    //! @throws ToolError if the session has no such log
    Attachment[] attachments(uint id, out LogInfo info, out bool carriesFiles)
    {
        import log_core.log_format : TransferringFormat;

        Attachment[] list;
        bool carries;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        info = infoOf(_logs[indexOf(id)], (Document doc) {
            carries = cast(const TransferringFormat) doc.format() !is null;
            list = doc.attachments();
        });
        carriesFiles = carries;
        return list;
    }

    //! @brief Opens the files `files` of the log `id` to be read on this thread
    //! (Document.openAttachment): each holds the log from its start till it is closed
    //! @returns each file opened, null for one that can't be: `refusals` tells why (the text of
    //!   its UiTextException). close() each once read
    //! @throws ToolError if the session has no such log
    AttachmentBytes[] openAttachments(uint id, const(size_t)[] files, out string[] refusals)
    {
        import utils.ui_text : UiTextException;

        auto opened = new AttachmentBytes[files.length];
        auto why = new string[files.length];
        scope (failure) // the store's thread may fail after it opened them: a hold left to the GC is never let go
            foreach (file; opened)
                if (file !is null)
                    file.close();
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        infoOf(_logs[indexOf(id)], (Document doc) {
            foreach (i, file; files)
            {
                try
                    opened[i] = doc.openAttachment(file);
                catch (UiTextException e)
                    why[i] = e.msg;
            }
        });
        refusals = why;
        return opened;
    }

    //! @returns the logs of the session, in the order they were opened
    LogInfo[] list()
    {
        LogInfo[] infos;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        foreach (ref entry; _logs)
            infos ~= infoOf(entry);
        return infos;
    }

    //! @brief The session lets the log `id` go: the store closes it unless another (a tab)
    //! holds it
    //! @throws ToolError if the session has no such log
    void close(uint id)
    {
        import std.algorithm.mutation : remove;

        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        const index = indexOf(id);
        const hold = _logs[index].hold;
        onStore({ _store.release(hold); });
        _logs = _logs.remove(index);
        _closed ~= id;
        tellChanged();
    }

    //! @param all - the tabs of the user with their logs, in their order
    //! @returns false if the user doesn't share the state of the app
    bool tabs(out TabInfo[] all)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
        if (_state is null || !_state.sharing)
            return false;
        TabInfo[] found;
        onStore({
            foreach (tab; _state.tabs(true))
            {
                const id = DocumentId(tab.log);
                auto doc = _store.doc(id);
                auto info = LogInfo(id, tab.path, doc.formatInfo, doc.columns, doc.state);
                info.generation = _store.generation(id);
                info.choice = doc.formatChoice;
                info.tab = true;
                found ~= TabInfo(tab, info);
                _listedTabs[tab.log] = tab.path;
            }
        });
        all = found;
        return true;
    }

    //! @returns true if there is a state of the app to share (a window)
    bool canShare() const pure nothrow @nogc
    {
        return _state !is null;
    }

    //! @brief The user turned the sharing of the state of the app on or off: once off, the
    //! logs of the tabs are let go now. Any thread but the store's
    void sharingChanged()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        letTabsGoUnlessShared();
    }

    // Under the lock: the logs of the tabs let go if the user doesn't share them any more;
    // `cancelled`: of the call, stops a wait for the store's thread (letGo)
    private void letTabsGoUnlessShared(scope bool delegate() cancelled = null)
    {
        import std.algorithm.iteration : filter;
        import std.algorithm.searching : any;
        import std.array : array;

        if (_state is null || _state.sharing || !_logs.any!(e => e.tab))
            return;
        keepFormerTabs(cancelled);
        foreach (ref entry; _logs)
            if (entry.tab)
            {
                letGo(entry.hold, cancelled);
                _unshared ~= entry.hold.docId.toInt;
            }
        _logs = _logs.filter!(e => !e.tab).array;
        tellChanged();
    }

    // Under the lock: the logs of tabs that are tabs no more (the tab moved to another document, in
    // another format, or closed) are the session's own from now on, held till close: the model
    // works with them still, whether the user shares the tabs or not. A store that doesn't answer
    // (busy, the call cancelled) leaves them as they are: a log is found so at each look at it
    // too (infoOf), and the call doesn't wait for this
    private void keepFormerTabs(scope bool delegate() cancelled = null)
    {
        TabOfWindow[] tabs;
        try
            onStore({ tabs = tabsOfWindow(); }, cancelled);
        catch (StoreRefused)
            return;
        foreach (ref entry; _logs)
            keepIfNoTab(entry, tabs);
    }

    // A tab of the window by its log and file: what tells a tab moved to another document
    private static struct TabOfWindow
    {
        uint log;
        string path;
    }

    // On the store's thread: the tabs of the window now, shared or not: only their logs and files,
    // compared to tell a log that is a tab from one that is a tab no more (no state of the user is read)
    private TabOfWindow[] tabsOfWindow()
    {
        TabOfWindow[] all;
        foreach (tab; _state.tabs(false))
            all ~= TabOfWindow(tab.log, tab.path);
        return all;
    }

    // Under the lock: the log of `entry`, a tab of the user, is the session's own from now on if its
    // tab moved to another document (a tab of its file with another log: reopened in another
    // format, keepFormerTabs). One closed is a tab of the user still: let go when sharing stops
    private void keepIfNoTab(ref Entry entry, const(TabOfWindow)[] tabs)
    {
        import std.algorithm.searching : any;

        const log = entry.hold.docId.toInt;
        if (!entry.tab || tabs.any!(t => t.log == log) || !tabs.any!(t => t.path == entry.path))
            return;
        entry.tab = false;
        tellChanged();
    }

    // Under the lock: holds the document the store has of the file `path` (a tab of the window
    // opened it, say) and adds it to the logs of the session, held for good; false if none does.
    // The file is no state of the app: this doesn't ask the user to share it. A document done for
    // (DocumentState.doneFor) is left: nothing brings it back, the file is read anew. A stream is no
    // file to open
    private bool takeStored(string path)
    {
        import log_core.stream_address : isStreamAddress;

        if (isStreamAddress(path))
            return false;
        bool taken;
        DocumentHold hold;
        uint generation;
        onStore({
            // Of several documents of the file (a tab moved to another format while another session held
            // the one before), the one in the format the user chose last
            DocumentId id = _state is null ? DocumentId.init : DocumentId(_state.rememberedLog(path));
            if (!_store.isOpen(id) || _store.doc(id).state.doneFor)
                id = _store.findBySourcePath(path, (DocumentId found) => !_store.doc(found).state.doneFor);
            if (!id.isValid)
                return;
            hold = _store.hold(id);
            if (!hold.isValid)
                return;
            taken = true;
            generation = _store.generation(id);
        });
        if (!taken)
            return false;
        _logs ~= Entry(hold, path, _now(), generation, sourceStamp(path));
        tellChanged();
        return true;
    }

    // Under the lock, while shared: holds the document of the first tab `which` takes, added to
    // the logs of the session; false if none does
    private bool takeTab(scope bool delegate(ref const SharedTab) which)
    {
        if (_state is null || !_state.sharing)
            return false;
        SharedTab found;
        bool taken;
        DocumentHold hold;
        uint generation;
        onStore({
            foreach (tab; _state.tabs(false)) // found by its log or path: no rows selected read
                if (which(tab))
                {
                    hold = _store.hold(DocumentId(tab.log));
                    if (!hold.isValid)
                        return;
                    found = tab;
                    taken = true;
                    generation = _store.generation(hold.docId);
                    return;
                }
        });
        if (!taken)
            return false;
        _logs ~= Entry(hold, found.path, _now(), generation, sourceStamp(found.path), true);
        tellChanged();
        return true;
    }

    //! @brief Lets every log of the session go: the session ends
    void closeAll()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (ref entry; _logs)
        {
            letGo(entry.hold);
            _closed ~= entry.hold.docId.toInt;
        }
        _logs = null;
        tellChanged();
    }

    // Lets `hold` go for good: the session has it no more. Now, if the store's thread takes it
    // in time; else (a modal loop of the window, a server that restarts, the session ending, the
    // call `cancelled`) once it has the time
    private void letGo(DocumentHold hold, scope bool delegate() cancelled = null)
    {
        import core.atomic : atomicLoad;

        try
            _thread.run({ _store.release(hold); },
                () => atomicLoad(_refused) || (cancelled !is null && cancelled()));
        catch (StoreUnavailable)
            _thread.later(() nothrow {
                try
                    _store.release(hold);
                catch (Exception) // of a document as it closes: nobody is left to tell
                {
                }
            });
    }

    // The logs now to onChanged; under the lock
    private void tellChanged() nothrow
    {
        if (onChanged is null)
            return;
        SessionLog[] logs;
        foreach (ref entry; _logs)
            logs ~= SessionLog(entry.hold.docId.toInt, entry.path);
        onChanged(logs);
    }

    private size_t indexOf(uint id)
    {
        import std.algorithm.iteration : map;
        import std.algorithm.searching : canFind;
        import std.format : format;

        foreach (i, ref entry; _logs)
            if (entry.hold.docId.toInt == id)
                return i;
        if (takeTab((ref const SharedTab t) => t.log == id)) // a tab of the user, shared
            return _logs.length - 1;

        if (_unshared.canFind(id))
        {
            import mcp.app_state : notSharedText;

            throw new NoSuchLog(id, format!"log %s is a tab of the user who no longer shares it; "(id) ~ notSharedText);
        }
        if (_closed.canFind(id))
            throw new NoSuchLog(id, format!"log %s was closed; open it again with open_log"(id));
        // Shown by list_logs, a tab no more (takeTab found none): reopened in another format, or closed
        if (auto path = id in _listedTabs)
            if (_state.sharing)
                throw new NoSuchLog(id, format!"log %s was the user's tab of %s, no longer a tab: see list_logs"(id, *path));
        if (_logs.length == 0)
            throw new NoSuchLog(id, format!"no log with id %s; no logs are open: open one with open_log"(id));
        throw new NoSuchLog(id, format!"no log with id %s; open logs: %-(%s, %)"(id, _logs.map!(e => e.hold.docId.toInt)));
    }

    //! @brief Adds to `result`, the answer of a tool of the log of `info`, what it says of a
    //! log read anew (renumberedNote in its text, `renumbered` in its data) and remembers it
    //! was said: a later answer doesn't say it again. Called once the answer is made: a call
    //! that fails says nothing, and the next answer says it
    void markSaid(ref ToolResult result, in LogInfo info)
    {
        import mcp.session : addNote;
        import std.json : JSONType;

        if (!info.renumbered)
            return;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        addNote(result, renumberedNote(info));
        if (result.structured.type == JSONType.object)
            result.structured["renumbered"] = true;
        foreach (ref entry; _logs)
            if (entry.hold.docId == info.id && info.generation > entry.generation)
                entry.generation = info.generation;
    }

    // Runs `work` on the store's thread; a refusal is a tool error (StoreRefused), the work not
    // done. `cancelled`: of the call, checked while it waits; null: never
    private void onStore(scope void delegate() work, scope bool delegate() cancelled = null)
    {
        import core.atomic : atomicLoad;

        try
            _thread.run(work, () => atomicLoad(_refused) || (cancelled !is null && cancelled()));
        catch (StoreUnavailable)
        {
            if (atomicLoad(_refused))
                throw new StoreRefused(StoreRefusal.stopping, "the session is stopping: the call was cancelled");
            if (cancelled !is null && cancelled())
                throw new StoreRefused(StoreRefusal.cancelled, "the call was cancelled");
            throw new StoreRefused(StoreRefusal.busy, "the app is busy and didn't answer in time: try again in a moment");
        }
    }

    // A snapshot of the log: its document read on the store's thread
    private LogInfo infoOf(ref Entry entry, scope void delegate(Document) alsoThere = null,
        scope bool delegate() cancelled = null)
    {
        auto info = LogInfo(entry.hold.docId, entry.path);
        const askTabs = entry.tab && _state !is null;
        TabOfWindow[] tabs; // of the window, if the log is a tab: is it one still (keepIfNoTab)
        onStore({
            if (askTabs)
                tabs = tabsOfWindow();
            auto doc = _store.doc(entry.hold.docId);
            if (alsoThere !is null)
                alsoThere(doc); // first: the state then counts what it took
            info.format = doc.formatInfo;
            info.choice = doc.formatChoice;
            info.columns = doc.columns;
            info.state = doc.state;
            info.generation = _store.generation(entry.hold.docId);
        }, cancelled);
        if (askTabs)
            keepIfNoTab(entry, tabs);
        info.stamp = entry.stamp;
        info.tab = entry.tab;
        info.elapsed = _now() - entry.openedAt;
        info.renumbered = info.generation != entry.generation;
        return info;
    }
}

version (unittest)
{
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin;
    import mcp.store_thread : DirectStoreThread, QueueStoreThread;

    // A text log of `lines` lines in a folder of its own, removed by the caller
    private string writeTextLog(string name, size_t lines)
    {
        import std.array : appender;
        import std.conv : to;
        import std.file : mkdirRecurse, tempDir, write;
        import std.path : buildPath;
        import std.process : thisProcessID;

        const folder = buildPath(tempDir, "mcp_logs_test_" ~ thisProcessID.to!string);
        mkdirRecurse(folder);
        auto text = appender!string;
        foreach (i; 0 .. lines)
            text ~= "line " ~ i.to!string ~ " of the test log\n";
        const path = buildPath(folder, name);
        write(path, text.data);
        return path;
    }

    private SessionLogs testLogs(DocumentStore store, MonoTime delegate() now = null)
    {
        return new SessionLogs(store, new DirectStoreThread,
            (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice), now);
    }

    // Pumps the events of the store until the log `id` is loaded
    private LogInfo loaded(DocumentStore store, SessionLogs logs, uint id)
    {
        import core.thread : Thread;
        import core.time : msecs;

        const deadline = MonoTime.currTime + 3000.msecs;
        auto info = logs.info(id);
        while (!info.state.loaded && MonoTime.currTime < deadline)
        {
            store.dispatchEvents();
            Thread.sleep(1.msecs);
            info = logs.info(id);
        }
        return info;
    }

    private string errorOf(scope void delegate() call)
    {
        import mcp.session : ToolError, ToolResult;
        import std.exception : collectException;

        auto e = collectException!ToolError(call());
        return e is null ? null : e.msg;
    }
}

@("SessionLogs: a log opened is held and listed, with its format, columns and state")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("a.log", 100);
    scope (exit)
        rmdirRecurse(path.dirName);

    const opened = logs.open(path);
    assert(opened.id.isValid && opened.path == path);
    assert(store.holders(opened.id) == 1 && store.sourcePath(opened.id) == path);
    assert(opened.format.id.length && opened.columns.length);
    assert(opened.choice.id == opened.format.id, "the format it was read in, detected");
    assert(opened.stamp == fileStamp(path) && opened.stamp.exists, "the file as it was opened");

    const info = loaded(store, logs, opened.id.toInt);
    assert(info.state.loaded && info.state.records == 100);
    {
        import std.file : write;

        write(path, "changed\n");
        assert(logs.info(opened.id.toInt).stamp == opened.stamp, "as it was opened, not now");
    }
    assert(logs.list.length == 1 && logs.list[0].id == opened.id);
}

@("SessionLogs: the same path again gives the log the session has, a closed one a new id")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("b.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);

    const first = logs.open(path);
    assert(logs.open(path).id == first.id && store.holders(first.id) == 1);
    logs.close(first.id.toInt);
    assert(!store.isOpen(first.id) && logs.list.length == 0);
    const second = logs.open(path);
    assert(second.id != first.id);
}

@("SessionLogs: closing lets the document go, a tab keeps its own hold")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("c.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);

    const opened = logs.open(path);
    const tab = store.hold(opened.id); // a tab of the window took it too
    logs.close(opened.id.toInt);
    assert(store.isOpen(opened.id) && store.holders(opened.id) == 1);
    store.release(tab);
    assert(!store.isOpen(opened.id));
}

@("SessionLogs: unknown and closed ids, missing files, folders and streams are refused with a reason")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : buildPath, dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("d.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);

    assert(errorOf(() { logs.info(7); }) == "no log with id 7; no logs are open: open one with open_log");
    const opened = logs.open(path);
    const id = opened.id.toInt;
    assert(errorOf(() { logs.info(id + 5); }).canFind("open logs: " ~ opened.id.toString));
    logs.close(id);
    assert(errorOf(() { logs.info(id); }).canFind("was closed"));
    assert(errorOf(() { logs.close(id); }).canFind("was closed"));

    assert(errorOf(() { logs.open(buildPath(path.dirName, "none.log")); }).canFind("no file"));
    assert(errorOf(() { logs.open(path.dirName); }).canFind("folder"));
    assert(errorOf(() { logs.open("tcp://127.0.0.1:3490"); }).canFind("no file"), "a stream is no file to open");
}

@("SessionLogs: a log in an archive is opened by its path in it, stamped by the archive; the archive itself is refused, a file not in it fails to load")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath, dirName;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : textOf, zipOf;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const folder = writeTextLog("h.log", 1).dirName;
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf("dir/b.log", textOf(100)));

    const member = archiveMemberPath(zip, "dir/b.log");
    const opened = logs.open(member);
    assert(opened.path == member && store.sourcePath(opened.id) == member);
    assert(opened.stamp == fileStamp(zip) && opened.stamp.exists, "the archive as it was opened");

    { // found only as it is unpacked: the load fails with why, as in the window
        import core.thread : Thread;
        import core.time : msecs;

        const missing = logs.open(archiveMemberPath(zip, "none.log"));
        const deadline = MonoTime.currTime + 3000.msecs;
        while (logs.info(missing.id.toInt).state.error.empty && MonoTime.currTime < deadline)
        {
            store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
        assert(!logs.info(missing.id.toInt).state.error.empty, "the load failed");
    }
    const ofArchive = errorOf(() { logs.open(zip); });
    assert(ofArchive.canFind("is an archive") && ofArchive.canFind(archiveMemberPath(zip, "dir/trace.dlt")), ofArchive);
}

@("SessionLogs: closeAll lets every log go; elapsed counts from the opening")
unittest
{
    import core.time : seconds;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto clock = MonoTime.currTime;
    auto logs = testLogs(store, () => clock);
    const a = writeTextLog("e.log", 10);
    const b = writeTextLog("f.log", 10);
    scope (exit)
        rmdirRecurse(a.dirName);

    const first = logs.open(a);
    clock += 5.seconds;
    assert(logs.info(first.id.toInt).elapsed == 5.seconds);
    const second = logs.open(b);
    logs.closeAll();
    assert(!store.isOpen(first.id) && !store.isOpen(second.id) && logs.list.length == 0);
}

@("SessionLogs: a file the format can't open is refused with why")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = new SessionLogs(store, new DirectStoreThread, (string path, FormatChoice choice) {
        throw new Exception("not a log");
        return Document.init;
    });
    const path = writeTextLog("g.log", 1);
    scope (exit)
        rmdirRecurse(path.dirName);

    assert(errorOf(() { logs.open(path); }) == "can't open " ~ path ~ ": not a log");
    assert(logs.list.length == 0);
}

@("SessionLogs: a log read anew is said until an answer says it, with the generation of its document")
unittest
{
    import std.json : JSONValue;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("h.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);

    const opened = logs.open(path);
    assert(!opened.renumbered && opened.generation == store.generation(opened.id) && renumberedNote(opened) is null);
    auto old = store.replace(opened.id, new LogDocument(path, FormatChoice.init)); // reopened: Retry
    destroy(old);
    const anew = logs.info(opened.id.toInt);
    assert(anew.renumbered && anew.generation == opened.generation + 1);
    assert(logs.info(opened.id.toInt).renumbered, "not said yet: a failed call doesn't say it");
    auto answer = ToolResult("Answer", JSONValue(["log": 1]));
    logs.markSaid(answer, anew);
    assert(answer.text.canFind("Answer\nNote: log ") && answer.text.canFind("read anew") && answer.structured["renumbered"].boolean);
    assert(answer.structured["notes"].array.length == 1 && answer.structured["notes"][0].str.canFind("read anew"));
    assert(!logs.info(opened.id.toInt).renumbered, "said once");
    auto later = ToolResult("Later", JSONValue(["log": 1]));
    logs.markSaid(later, logs.info(opened.id.toInt));
    assert(later.text == "Later" && "renumbered" !in later.structured.object);
}

@("loadStatus: the part loaded and the time left at the pace so far")
unittest
{
    import core.time : seconds;

    LogInfo info;
    info.state = DocumentState(loadedBytes: 43, totalBytes: 100, records: 5000);
    info.elapsed = 43.seconds;
    assert(loadStatus(info) == "loading 43%, about 57 s left");
    info.state.loadedBytes = 0;
    assert(loadStatus(info) == "loading 0%");
    assert(secondsText(0.42) == "0.4 s" && secondsText(200) == "3 min 20 s");
}

version (unittest)
{
    // A store thread the test makes refuse: run on the spot otherwise
    private final class RefusingStoreThread : StoreThread
    {
        import mcp.store_thread : StoreStopping;

        bool refusing, stopping;
        int busyTimes; // the next runs refused as busy

        void run(scope void delegate() work, scope bool delegate() refused = null)
        {
            if (stopping)
                throw new StoreStopping;
            if (refusing)
                throw new StoreUnavailable;
            if (busyTimes > 0)
            {
                busyTimes--;
                throw new StoreUnavailable;
            }
            work();
        }

        private void delegate() nothrow[] _later;

        void later(void delegate() nothrow work) nothrow
        {
            _later ~= work;
        }

        // The store's thread has the time now
        void runLater()
        {
            foreach (work; _later)
                work();
            _later = null;
        }
    }
}

@("SessionLogs: a store that refuses is a tool error, and the session stays as it was")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new RefusingStoreThread;
    auto logs = new SessionLogs(store, thread,
        (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice));
    const path = writeTextLog("refused.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);

    thread.refusing = true;
    assert(errorOf(() { logs.open(path); }).canFind("busy"));
    thread.refusing = false;
    assert(logs.list.length == 0, "not opened");
    const id = logs.open(path).id;
    thread.refusing = true;
    assert(errorOf(() { logs.close(id.toInt); }).canFind("busy"));
    thread.refusing = false;
    assert(logs.list.length == 1 && store.holders(id) == 1, "still held");
}

@("SessionLogs.refuse: a call waiting for the store thread is refused at once, closeAll still runs")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto queue = new QueueStoreThread(30.seconds); // this thread is the store's
    auto logs = new SessionLogs(store, queue,
        (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice));
    const first = writeTextLog("first.log", 3);
    const second = writeTextLog("second.log", 3);
    scope (exit)
        rmdirRecurse(first.dirName);
    logs.open(first);

    string error;
    shared bool done;
    auto call = new Thread({
        error = errorOf(() { logs.open(second); });
        atomicStore(done, true);
    });
    call.start();
    Thread.sleep(20.msecs); // waits for the store thread, which doesn't pump
    logs.refuse();
    const deadline = MonoTime.currTime + 3.seconds;
    while (!atomicLoad(done) && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(atomicLoad(done), "refused at once, though nobody pumps");
    call.join();
    assert(error.canFind("stopping"), error);
    queue.pump();
    logs.closeAll(); // on the store thread: runs
    assert(logs.list.length == 0 && store.length == 0);
}

@("SessionLogs: a log it hasn't is NoSuchLog; a store that didn't serve is StoreRefused, saying why")
unittest
{
    import std.conv : to;
    import std.exception : collectException;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new RefusingStoreThread;
    auto logs = new SessionLogs(store, thread,
        (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice));
    const path = writeTextLog("typed.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    auto none = collectException!NoSuchLog(logs.info(7));
    assert(none !is null && none.log == 7, "no log at all");
    const id = logs.open(path).id.toInt;
    logs.close(id);
    none = collectException!NoSuchLog(logs.info(id));
    assert(none !is null && none.log == id && none.msg == "log " ~ id.to!string ~ " was closed; open it again with "
        ~ "open_log", "closed: the text as before");

    const again = logs.open(path).id.toInt;
    LogInfo info;
    thread.busyTimes = 1;
    auto refused = collectException!StoreRefused(logs.leaseForTime(again, info));
    assert(refused !is null && refused.why == StoreRefusal.busy, "busy");
    logs.refuse();
    thread.refusing = true;
    refused = collectException!StoreRefused(logs.leaseForTime(again, info, () => true));
    assert(refused !is null && refused.why == StoreRefusal.stopping, "the session ends: that first");
    logs.closeAll();
}

@("SessionLogs.leaseForTime: a call cancelled while it waits for the store's thread is refused at once")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto queue = new QueueStoreThread(30.seconds); // this thread is the store's
    auto logs = new SessionLogs(store, queue,
        (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice));
    const path = writeTextLog("cancelled.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = logs.open(path).id.toInt;

    shared bool cancel, done;
    StoreRefusal why = StoreRefusal.busy;
    bool leased;
    auto call = new Thread({
        LogInfo info;
        try
        {
            logs.leaseForTime(id, info, () => atomicLoad(cancel));
            leased = true;
        }
        catch (StoreRefused e)
            why = e.why;
        atomicStore(done, true);
    });
    call.start();
    Thread.sleep(20.msecs); // waits for the store thread, which doesn't pump
    atomicStore(cancel, true);
    const deadline = MonoTime.currTime + 3.seconds;
    while (!atomicLoad(done) && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(atomicLoad(done), "refused at once, though nobody pumps");
    call.join();
    assert(!leased && why == StoreRefusal.cancelled);
    logs.closeAll();
}

@("SessionLogs.leaseForTime: a tab no longer shared is let go later, not waited for, by a call cancelled")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab-cancelled.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path)];
    state.share(true);
    auto queue = new QueueStoreThread(30.seconds); // this thread is the store's
    auto logs = new SessionLogs(store, queue,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    logs.info(tab.docId.toInt);
    const other = writeTextLog("other.log", 3); // in the folder of the first
    const id = logs.open(other).id.toInt;
    assert(store.holders(tab.docId) == 2);

    state.share(false);
    shared bool cancel, done;
    StoreRefusal why = StoreRefusal.busy;
    auto call = new Thread({
        LogInfo info;
        try
            logs.leaseForTime(id, info, () => atomicLoad(cancel));
        catch (StoreRefused e)
            why = e.why;
        atomicStore(done, true);
    });
    call.start();
    Thread.sleep(20.msecs); // waits for the store thread, which doesn't pump
    atomicStore(cancel, true);
    const deadline = MonoTime.currTime + 3.seconds;
    while (!atomicLoad(done) && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(atomicLoad(done), "the tab not waited for");
    call.join();
    assert(why == StoreRefusal.cancelled);
    queue.pump();
    assert(store.holders(tab.docId) == 1, "let go once the store has the time");
    logs.closeAll();
}

@("SessionLogs.closeAll: a busy store, a stopping one too, lets the logs go once it has the time")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new RefusingStoreThread;
    auto logs = new SessionLogs(store, thread,
        (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice));
    const path = writeTextLog("busy.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = logs.open(path).id;
    thread.busyTimes = 1;
    logs.closeAll();
    thread.runLater();
    assert(!store.isOpen(id) && logs.list.length == 0, "let go once the store took it");

    const again = logs.open(path).id;
    thread.stopping = true;
    logs.closeAll(); // no throw
    thread.stopping = false;
    assert(logs.list.length == 0);
    thread.runLater(); // the store goes on though its thread refused (the server restarted)
    assert(!store.isOpen(again));
}

@("SessionLogs: a tab no longer shared is let go though the app is busy then: once it has the time")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab3.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path)];
    state.share(true);
    auto thread = new RefusingStoreThread;
    auto logs = new SessionLogs(store, thread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    logs.info(tab.docId.toInt);
    assert(store.holders(tab.docId) == 2);

    state.share(false);
    thread.busyTimes = 1;
    logs.sharingChanged();
    thread.runLater();
    assert(store.holders(tab.docId) == 1 && logs.list.length == 0);
}

@("SessionLogs: a tab of the user is a log of the session by its id while shared: the same document")
unittest
{
    import mcp.app_state : TestAppState;
    import domain.log_document : LogDocument;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path); // the window's tab holds it
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    const id = tab.docId.toInt;

    assert(errorOf({ logs.info(id); }).canFind("no log with id"), "not shared: no such log");
    TabInfo[] listed;
    assert(!logs.tabs(listed));
    assert(store.holders(tab.docId) == 1);

    state.share(true);
    const info = logs.info(id);
    assert(info.id == tab.docId && info.path == path && info.tab, "the tab's own document");
    assert(store.holders(tab.docId) == 2 && logs.list.length == 1 && logs.list[0].tab);
    assert(state.asked.length && !state.asked.canFind(true), "a tab found without the records selected");
    assert(logs.tabs(listed) && state.asked[$ - 1], "listed with the records selected");
    assert(listed.length == 1 && listed[0].tab.active && listed[0].info.id == tab.docId && listed[0].info.columns.length);

    state.share(false);
    assert(errorOf({ logs.info(id); }).canFind("no longer shares it"), "let go once not shared");
    assert(store.holders(tab.docId) == 1 && logs.list.length == 0, "the tab keeps its own hold");
}

@("SessionLogs.open: a file open in a tab is read once: the session takes its document by the path, shared or not")
unittest
{
    import mcp.app_state : TestAppState;
    import domain.log_document : LogDocument;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_by_path.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path); // the window's tab holds it
    auto state = new TestAppState; // the user shares nothing
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);

    const opened = logs.open(path);
    assert(opened.id == tab.docId, "the tab's document, not another reading of the file");
    assert(!opened.tab && store.holders(tab.docId) == 2);
    assert(logs.list.length == 1 && !logs.list[0].tab, "a log of the session, no tab of the user");
    assert(state.asked.length == 0, "the state of the app is not looked at");

    state.share(true);
    assert(logs.open(path).id == tab.docId && store.holders(tab.docId) == 2, "shared: the same");
    state.share(false);
    logs.sharingChanged();
    assert(logs.list.length == 1 && store.holders(tab.docId) == 2, "it is no tab: not let go with the sharing");

    logs.close(opened.id.toInt);
    assert(store.isOpen(tab.docId) && store.holders(tab.docId) == 1, "the tab keeps its own hold");
}

@("SessionLogs.open: a tab taken by its id is the log's of the session for good once opened by its path")
unittest
{
    import mcp.app_state : TestAppState;
    import domain.log_document : LogDocument;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_then_path.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path)];
    state.share(true);
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);

    assert(logs.info(tab.docId.toInt).tab, "taken as a tab");
    assert(logs.open(path).id == tab.docId && !logs.info(tab.docId.toInt).tab, "asked for by its path: held for good");
    state.share(false);
    logs.sharingChanged();
    assert(logs.list.length == 1 && store.holders(tab.docId) == 2, "not let go with the sharing");
}

@("SessionLogs.open: a document done for is not taken: the file is read anew; a stream is no file")
unittest
{
    import domain.document : DocumentState;
    import domain.log_document : LogDocument;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    static class DoneFor : LogDocument
    {
        this(string path)
        {
            super(path, FormatChoice.init);
        }

        override DocumentState state()
        {
            auto s = super.state();
            s.spoolFailed = true; // the bytes can't be kept: done for
            return s;
        }
    }

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("done_for.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const dead = store.add(new DoneFor(path), path);

    const opened = logs.open(path);
    assert(opened.id != dead.docId, "read anew: the dead one would only fail again");
    assert(store.holders(dead.docId) == 1 && store.holders(opened.id) == 1);

    const stream = store.add(new LogDocument(path, FormatChoice.init), "tcp://127.0.0.1:3490");
    assert(errorOf({ logs.open("tcp://127.0.0.1:3490"); }).canFind("no file"), "a stream is not taken by open_log");
    assert(store.holders(stream.docId) == 1);
}

@("SessionLogs: a tab of a file in an archive is stamped by the archive")
unittest
{
    import domain.log_document : LogDocument;
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath, dirName;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : textOf, zipOf;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const folder = writeTextLog("tab_zip.log", 1).dirName;
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf("b.log", textOf(100)));
    const member = archiveMemberPath(zip, "b.log");
    const tab = store.add(new LogDocument(member, FormatChoice.init), member);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, member)];
    state.share(true);
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);

    const info = logs.info(tab.docId.toInt);
    assert(info.tab && info.stamp == fileStamp(zip) && info.stamp.exists);
}

@("SessionLogs: sharingChanged lets the tabs go at once; a tab closed by the session is taken again while shared")
unittest
{
    import mcp.app_state : TestAppState;
    import domain.log_document : LogDocument;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab2.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path)];
    state.share(true);
    const(SessionLog)[] told;
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    logs.onChanged = (const(SessionLog)[] now) nothrow { told = now; };
    const id = tab.docId.toInt;

    logs.info(id);
    logs.close(id);
    assert(store.holders(tab.docId) == 1);
    logs.info(id); // taken again
    assert(store.holders(tab.docId) == 2 && told.length == 1);

    state.share(false);
    logs.sharingChanged();
    assert(store.holders(tab.docId) == 1 && told.length == 0, "let go now, told");
}

@("SessionLogs.lease: a lease holds the ring of a stream from its first record, let go it cuts on")
unittest
{
    import mcp.tool_testing : ToolFixture;
    import std.conv : to;

    auto f = ToolFixture.make("whole_lease");
    scope (exit)
        f.close();
    const id = f.openStream(20);
    LogInfo info;
    {
        auto lease = f.logs.lease(id.to!uint, info);
        auto byTime = f.logs.leaseForTime(id.to!uint, info);
        assert(lease.records.first == 0 && lease.records.length == 20 && byTime.records.length == 20);
        assert(!byTime.records.timeBlocks.exists, "a stream has no time summary");
        f.askStreamRoom(id, 3); // held from the first record of the leases: nothing goes
        assert(f.logs.info(id.to!uint).state.firstRecord == 0);
    }
    assert(f.trimStream(id, 3) == 3);
    auto later = f.logs.lease(id.to!uint);
    f.askStreamRoom(id, 7);
    assert(later.records.first == 3 && f.logs.info(id.to!uint).state.firstRecord == 3, "from its own first record");
}

@("SessionLogs: a shared tab that moved to another format is the session's log still, no tab, not let go when sharing stops")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_moved.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    const id = tab.docId.toInt;
    const generation = logs.info(id).generation;
    assert(logs.info(id).tab);

    // The user reopens the tab in another format: the window's tab moves to another document
    const moved = store.add(new LogDocument(path, FormatChoice("text"), ChoiceOrigin.picked), path);
    state.all = [SharedTab(moved.docId.toInt, path, true)];
    store.release(tab);

    const info = logs.info(id);
    assert(!info.tab && info.generation == generation && !info.renumbered, "its own log now, numbered as before");
    assert(!logs.list[0].tab);
    TabInfo[] listed;
    assert(logs.tabs(listed) && listed.length == 1 && listed[0].info.id == moved.docId, "the tab by its new id");
    state.share(false);
    logs.sharingChanged();
    assert(store.isOpen(tab.docId) && logs.list.length == 1 && logs.info(id).id == tab.docId, "held on");
}

@("SessionLogs: a tab only listed that is a tab no more (reopened in another format, closed) is no log: the answer says so")
unittest
{
    import mcp.app_state : TestAppState;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_listed.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    TabInfo[] listed;
    assert(logs.tabs(listed) && listed[0].info.id == tab.docId);
    const id = tab.docId.toInt;

    const moved = store.add(new LogDocument(path, FormatChoice("text"), ChoiceOrigin.picked), path);
    state.all = [SharedTab(moved.docId.toInt, path, true)];
    store.release(tab); // nobody else held it: closed

    import std.format : format;

    const told = format!"log %s was the user's tab of %s, no longer a tab: see list_logs"(id, path);
    assert(errorOf({ logs.info(id); }) == told);
    state.all = null; // closed instead: no longer a tab either
    assert(errorOf({ logs.info(id); }) == told);
    state.share(false);
    assert(errorOf({ logs.info(id); }).canFind("no log with id"), "not shared: nothing of the tabs is said");
}

@("SessionLogs.open: of several documents of the file, the one in the format remembered for it, else any")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("remembered.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const before = store.add(new LogDocument(path, FormatChoice.init), path); // another session's, in the format before
    const chosen = store.add(new LogDocument(path, FormatChoice("text"), ChoiceOrigin.picked), path); // the tab's now
    auto state = new TestAppState;
    state.remembered[path] = chosen.docId.toInt;
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    assert(logs.open(path).id == chosen.docId, "the format the user chose last");

    auto other = testLogs(store); // no window: no format remembered
    assert(other.open(path).id == before.docId, "any, the first");
    other.closeAll();
    logs.closeAll();
}

@("SessionLogs.sharingChanged: a tab that moved to another format, not looked at since, is held on when sharing stops")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_moved_unseen.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    const id = tab.docId.toInt;
    assert(logs.info(id).tab);

    const moved = store.add(new LogDocument(path, FormatChoice("text"), ChoiceOrigin.picked), path);
    state.all = [SharedTab(moved.docId.toInt, path, true)];
    store.release(tab);
    state.share(false);
    logs.sharingChanged(); // the first look at the logs since the tab moved
    assert(store.isOpen(tab.docId) && store.holders(tab.docId) == 1, "held on by the session");
    assert(logs.info(id).id == tab.docId && !logs.info(id).tab);
}

@("SessionLogs.sharingChanged: a shared tab the user closed, no tab of its file left, is let go as before")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_closed.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    const id = tab.docId.toInt;
    assert(logs.info(id).tab);

    state.all = null; // the user closed the tab
    store.release(tab);
    assert(logs.info(id).tab, "a tab of the user still: closed, not moved to another format");
    state.share(false);
    logs.sharingChanged();
    assert(!store.isOpen(tab.docId) && logs.list.length == 0, "let go with the sharing");
}

@("SessionLogs: a listed tab the session took and closed itself is answered as closed, not as a tab no more")
unittest
{
    import mcp.app_state : TestAppState;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_closed_by_session.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = store.add(new LogDocument(path, FormatChoice.init), path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = new SessionLogs(store, new DirectStoreThread,
        (string p, FormatChoice c) => cast(Document) new LogDocument(p, c), null, state);
    TabInfo[] listed;
    assert(logs.tabs(listed));
    const id = tab.docId.toInt;
    logs.info(id);
    logs.close(id);
    state.all = null; // then the user closed the tab
    store.release(tab);
    assert(errorOf({ logs.info(id); }).canFind("was closed; open it again"), errorOf({ logs.info(id); }));
}
