//! SessionLogs: the logs the tasks of an MCP session hold (docs/stories/scripts.md, the plan of tasks, stage 3), held
//! in the document store while a task holds them, known to the model by the ids of their documents. The store lives
//! on one thread (the window's, or the core's own without a window): every call to it goes through a StoreThread
//! (mcp/store_thread), and only holding and short reads run there; the files are resolved here. A program of a task
//! opens a file (open) or takes a document by its id (take): a log of another task, or the document of a tab of the
//! user while the user shares the state of the app (mcp/app_state), or opens a file sent in a log of the session as a
//! log (openAttachedLog: written to a file of the session, mcp/attachment_files, the log knowing where it came from,
//! AttachedFrom); nothing is taken otherwise. A log is held until every task that holds it is closed (release):
//! sharing tells the model what the user has open, not which documents a task may keep, so sharing off lets nothing
//! go; the file of an attachment goes with its log. The tabs are read by mcp/session_tabs (userTabs), on the same
//! store's thread; a log is looked at here without holding it (look, for findings). The files sent in a log are read
//! of a log of the session only (attachments, openAttachments).
//! And what every tool says of a log besides its own answer: how far it has loaded (loadStatus), that it was read
//! anew (SessionLogs.markSaid), that records asked for are gone (markGone); and why a file sent in a log still
//! sending is not opened yet (sendingText, in the words of a program: only a program opens one).
module mcp.logs;

import core.time : Duration, MonoTime;
import domain.attachments : Attachment, AttachmentBytes;
import domain.document : Document, DocumentState;
import domain.document_id : DocumentId;
import domain.document_store : DocumentHold, DocumentStore;
import domain.index.record_store : RecordsLease;
import log_core.log_format : ChoiceOrigin, ColumnInfo, FormatChoice, FormatInfo;
import mcp.app_state : AppState, SharedTab;
import domain.attachment_kind : AttachmentKind;
import mcp.attachment_files : AttachmentFiles;
public import mcp.log_info : AttachedFrom, attachedName, attachedText, LogInfo, NoSuchLog, NotShared; // what the callers of SessionLogs get of it
import mcp.session_tabs : SessionTabs;
import mcp.session : ToolError, ToolResult;
import mcp.session_status : SessionLog;
import mcp.store_thread : StoreThread, StoreUnavailable;
import mcp.task_id : TaskId;
import log_core.stream_address : isStreamAddress, sourceStamp;
import utils.file_stamp : FileStamp, fileStamp;

//! Opens the document of a log file (throws for a file it can't open) in the format `choice`, from `origin`: what the
//! window opens files with too (`main()` gives both the same). MCP gives a format picked as (its id, picked), and
//! none as (unset, given): detected
alias OpenDocument = Document delegate(string path, FormatChoice choice, ChoiceOrigin origin);

//! Of a document the store has (SessionLogs.numbering): what tells the numbers of a finding of it
struct Numbering
{
    uint generation;
    size_t firstRecord;
}

//! The task was let go (SessionLogs.release): it takes no log any more. A guard: close_task lets a task go only once no
//! run of it goes (the last run to end does it otherwise), so no program of it asks after; kept should that change
final class TaskReleased : ToolError
{
    this(string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super("the task is closed: it opens no log", file, line);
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

//! @returns why the file `a` of the log `log`, still sending while the log loads, isn't opened yet: how much of it came,
//!   and what to wait for: the load of the log, or more of a `stream` (it loads never)
string sendingText(in Attachment a, uint log, bool stream = false)
{
    import std.format : format;

    const came = a.packets ? format!"%,d of %,d packets"(a.inTurn, a.packets) : format!"%,d packets"(a.received);
    const wait = stream ? format!"a stream sends the rest later: log.waitRecords(%s) waits for more of it, then try again"(
        a.lastRecord + 2) : "log.waitLoaded() first";
    return format!"attachment %s of log %s is still sending: %s so far; %s"(a.id, log, came, wait);
}

//! @brief The logs of one session. Thread-safe: the calls of a session run on threads of
//! their own. The store only through the StoreThread, its own lock held meanwhile: the
//! store's thread calls nothing of it but closeAll() after refuse(), or it would wait for a
//! call waiting for it (docs/stories/mcp.md, «Потоки: правила»).
final class SessionLogs
{
    import core.sync.mutex : Mutex;
    import log_core.rule_filter : FilterSet;
    import utils.interval_set : Interval;

    private Mutex _lock; // over the logs of the session: every public call
    private shared bool _refused; // the session ends: calls waiting for the store's thread are refused
    private DocumentStore _store;
    private StoreThread _thread;
    private OpenDocument _open;
    private AttachmentFiles _files; // where openAttachedLog writes the files; null: it opens none
    private MonoTime delegate() _now;
    private Entry[] _logs; // in the order they were opened
    private SessionTabs _tabs; // of the user: read there, taken here (take)
    // Why an id the model may give is no log of the session: what happened to it last. Not bounded:
    // ids are never used again (DocumentIdGenerator), one entry per document the session let go
    private Gone[uint] _gone;
    // The tasks let go (release): they take no log any more, a run of one still going included
    private bool[uint] _released;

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
        TaskId[] owners; // the tasks that hold it: never empty while it is a log of the session
        AttachedFrom from; // of a file sent in a log: where it came from; its path is the file written, removed with it
    }

    // What happened last to an id that is no log of the session (indexOf tells it so)
    private static struct Gone
    {
        enum Reason
        {
            released, // its last task was closed (`task` names it)
            ended, // the session ended (closeAll)
        }

        Reason reason;
        string task;
        string path; // of the log
        AttachedFrom from; // of a file sent in a log: opened again from it, not by its path
    }

    //! @param state - of the app, with the tabs of the window; null: none
    //! @param files - where the files sent in logs opened as logs are written (openAttachedLog); null: none are
    this(DocumentStore store, StoreThread thread, OpenDocument open, MonoTime delegate() now = null,
        AppState state = null, AttachmentFiles files = null)
    {
        _store = store;
        _files = files;
        _thread = thread;
        _open = open;
        _tabs = new SessionTabs(state, store, (scope void delegate() work, scope bool delegate() cancelled) {
            onStore(work, cancelled);
        }, (const(uint)[] ids) {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            foreach (id; ids)
                _gone.remove(id); // what happened to it last: shown as a tab
        });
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

    //! @brief Opens the log at `path` for the task `owner`, as asked: its format detected (`formatId` null), or the
    //! format `formatId` picked (the variant and the encoding are the file's). A document the store has of the file
    //! read so already (a tab of the window, a log of another task; not one done for) is taken instead of reading
    //! the file again: what a program gets is the same either way. The log is held until every task that holds it is
    //! let go (release)
    //! @param path - absolute and normalized: as a model's path is resolved
    //!   (mcp/arguments.resolvePath); a file, or a file of an archive by its path in it
    //!   (utils/archive/archive_path), never a stream
    //! @param cancelled - checked while it waits for the store's thread, as of leaseForTime; the file being
    //!   read there is not stopped
    //! @throws ToolError if the file can't be opened, with why, or `owner` was let go (TaskReleased)
    LogInfo open(string path, string formatId, TaskId owner, scope bool delegate() cancelled = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return openLocked(path, formatId, owner, cancelled);
    }

    // open, under the lock
    private LogInfo openLocked(string path, string formatId, TaskId owner, scope bool delegate() cancelled)
    {
        import std.file : exists, isDir;
        import utils.archive.archive : archiveKindAt, holdsFiles;
        import utils.archive.archive_path : archiveMemberPath, diskFileOf;
        import utils.ui_text : english, uiTextOf;

        checkOwner(owner);
        const choice = FormatChoice(formatId);
        if (const at = takeStored(path, choice, owner, cancelled)) // read so already: read once
            return infoOf(_logs[at - 1]);
        if (!exists(diskFileOf(path))) // of a file in an archive, the archive; a stream is no file
            throw new ToolError("no file " ~ path);
        if (path.exists && path.isDir) // a path in an archive is no file on the disk
            throw new ToolError(path ~ " is a folder: give the path of a log file in it");
        if (holdsFiles(archiveKindAt(path)))
            throw new ToolError(path ~ " is an archive: open a log in it by the path of the archive and the path in it, "
                    ~ archiveMemberPath(path, "dir/trace.dlt"));
        const stamp = sourceStamp(path); // before it is read: a later change makes it differ

        DocumentHold hold;
        uint generation;
        Exception failure;
        onStore({
            Document doc;
            bool stored;
            try
            {
                doc = _open(path, choice, choice.isSet ? ChoiceOrigin.picked : ChoiceOrigin.given); // given unset: detected
                hold = _store.add(doc, path);
                stored = true;
                generation = _store.generation(hold.docId);
            }
            catch (Exception e)
            {
                if (doc !is null && !stored)
                    destroy(doc); // opened, but not the store's: nobody else closes it
                failure = e;
            }
        }, cancelled);
        if (failure !is null)
            throw new ToolError("can't open " ~ path ~ ": " ~ english(uiTextOf(failure)));
        _logs ~= Entry(hold, path, _now(), generation, stamp, [owner]);
        tellChanged();
        return infoOf(_logs[$ - 1]);
    }

    //! @brief Opens the file `file` sent in the log `parent` (a log of the session) as a log for the task `owner`: its
    //! bytes as far as they came in turn written to a file of the session (AttachmentFiles), opened as open opens a
    //! file, its format detected (`formatId` null) or picked. The same file of the same reading of the parent (its
    //! generation) in the same format is one log: a later call, of this task or another, takes it; another format is
    //! another log, as open opens a file in another format. The file goes with the log (release)
    //! @param cancelled - stops the writing (nothing is left) and the waits for the store's thread
    //! @throws NoSuchLog if `parent` is no log of the session; StoreRefused if the store's thread didn't serve or the
    //!   call was cancelled (the writing too); ToolError if the file is not in it, is still sending, can't be read (its
    //!   start is not in the log), is an archive (told by its first bytes: it isn't written whole) or a log no format
    //!   reads, the parent was read anew meanwhile, or `owner` was let go
    LogInfo openAttachedLog(uint parent, size_t file, string formatId, TaskId owner,
        scope bool delegate() cancelled = null)
    {
        import domain.attachment_kind : AttachmentKind, attachmentKindHead;
        import domain.attachments : AttachmentState;
        import std.exception : ErrnoException;
        import std.file : FileException;
        import std.format : format;
        import utils.ui_text : UiTextException;

        if (_files is null)
            throw new ToolError("this session opens no attachments");
        Attachment a;
        uint generation;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            checkOwner(owner);
            Attachment[] list;
            const info = infoOf(_logs[indexOf(parent)], (Document doc) { list = doc.attachments(); }, cancelled);
            a = fileOf(list, parent, file);
            if (a.state == AttachmentState.sending)
                throw new ToolError(sendingText(a, parent, goesOn(info)));
            generation = info.generation;
            if (const at = attachedAt(DocumentId(parent), generation, file, formatId))
            {
                addOwner(_logs[at - 1], owner);
                return infoOf(_logs[at - 1], null, cancelled);
            }
        }

        // Written with no lock held: a file may be large
        string[] refusals;
        LogInfo now;
        auto bytes = openAttachments(parent, [file], refusals, now, cancelled)[0];
        if (bytes !is null && now.generation != generation) // read anew meanwhile: its file `file` is another
        {
            bytes.close();
            throw new ToolError(format!"log %s was read anew from its file meanwhile: list its attachments again"(
                parent));
        }
        if (bytes is null)
            throw new ToolError(format!"attachment %s of log %s can't be read: %s"(file, parent, refusals[0]));
        static final class IsArchive : Exception
        {
            this() pure nothrow @safe
            {
                super("an archive");
            }
        }

        ubyte[] head; // its first bytes tell its kind
        bool kindKnown; // told by a whole head: an archive stops the writing there
        ulong written;
        string path;
        try
        {
            scope (exit)
                bytes.close();
            path = _files.write(a, (scope write) {
                bytes.write((const(ubyte)[] chunk) {
                    if (head.length < attachmentKindHead)
                        head ~= chunk[0 .. (attachmentKindHead - head.length < chunk.length
                            ? attachmentKindHead - head.length : chunk.length)];
                    if (!kindKnown && head.length >= attachmentKindHead)
                    {
                        kindKnown = true;
                        if (AttachmentKind(a, head).archive)
                            throw new IsArchive; // nothing is kept
                    }
                    write(chunk);
                    written += chunk.length;
                }, cancelled);
                if (cancelled !is null && cancelled()) // stopped before its end: nothing is kept
                    throw new StoreRefused(StoreRefusal.cancelled, "the call was cancelled");
            });
        }
        catch (IsArchive)
            throw archiveRefused(file, parent, AttachmentKind(a, head));
        catch (UiTextException e)
            throw new ToolError(format!"attachment %s of log %s can't be read: %s"(file, parent, e.msg));
        catch (FileException e)
            throw new ToolError(format!"attachment %s of log %s can't be written to a file: %s"(file, parent, e.msg));
        catch (ErrnoException e)
            throw new ToolError(format!"attachment %s of log %s can't be written to a file: %s"(file, parent, e.msg));
        const kind = AttachmentKind(a, head);
        if (kind.archive) // shorter than a head: written whole
        {
            _files.remove(path);
            throw archiveRefused(file, parent, kind);
        }

        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (const at = attachedAt(DocumentId(parent), generation, file, formatId)) // another run opened it meanwhile
        {
            _files.remove(path);
            checkOwner(owner);
            addOwner(_logs[at - 1], owner);
            return infoOf(_logs[at - 1], null, cancelled);
        }
        LogInfo opened;
        try
            opened = openLocked(path, formatId, owner, cancelled);
        catch (TaskReleased e)
        {
            _files.remove(path);
            throw e;
        }
        catch (StoreRefused e) // the app busy, the call cancelled: not a word of the file
        {
            _files.remove(path);
            throw e;
        }
        catch (ToolError e)
        {
            _files.remove(path);
            import std.array : replace;

            // Named by its name, not the file it was written to
            throw new ToolError(format!"attachment %s of log %s%s is not a log a format reads: %s"(file, parent,
                kind.kind.length ? " (" ~ kind.kind ~ ")" : "", e.msg.replace(path, attachedName(path))));
        }
        foreach (ref entry; _logs)
            if (entry.hold.docId == opened.id)
            {
                entry.from = AttachedFrom(DocumentId(parent), generation, file, a.state == AttachmentState.complete,
                    written, a.size, formatId.length ? formatId : null);
                opened.attachedFrom = entry.from;
            }
        tellChanged(); // named as a file of its log now
        return opened;
    }

    //! @brief The document `id` for the task `owner`, exactly that one: a log a task of the session holds, or the
    //! document of a tab of the user while the user shares the state of the app. Held as open holds it
    //! @throws NoSuchLog if it is neither, saying what happened to it; ToolError (TaskReleased) if `owner` was let go
    LogInfo take(uint id, TaskId owner, scope bool delegate() cancelled = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        checkOwner(owner);
        foreach (ref entry; _logs)
            if (entry.hold.docId.toInt == id)
            {
                addOwner(entry, owner);
                return infoOf(entry, null, cancelled);
            }
        if (takeTab(id, owner, cancelled))
            return infoOf(_logs[$ - 1]);
        throw noSuchLog(id);
    }

    //! @brief The task `owner` is closed: it holds no log any more, and takes none (open and take refuse it, a run
    //! of it still going too). A log no other task holds is let go: the store closes it unless another (a tab)
    //! holds it
    //! @param name - of the task, for what is said of its logs later
    //! @returns the logs let go, as they were last
    LogInfo[] release(TaskId owner, string name)
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        _lock.lock();
        scope (exit)
            _lock.unlock();
        _released[owner.id] = true;
        LogInfo[] gone;
        foreach_reverse (i, ref entry; _logs)
        {
            const at = entry.owners.countUntil(owner);
            if (at < 0)
                continue;
            entry.owners = entry.owners.remove(at);
            if (entry.owners.length)
                continue;
            gone = LogInfo(entry.hold.docId, entry.path) ~ gone; // the store isn't asked: it may be busy
            letGo(entry);
            _gone[entry.hold.docId.toInt] = Gone(Gone.Reason.released, name, entry.path, entry.from);
            _tabs.forget(entry.hold.docId); // what happened to it last: let go
            _logs = _logs.remove(i);
        }
        tellChanged();
        return gone;
    }

    //! @returns the log `id` of the session now
    //! @throws ToolError if the session has no such log, naming those it has
    //! @param cancelled - as of leaseForTime
    LogInfo info(uint id, scope bool delegate() cancelled = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return infoOf(_logs[indexOf(id)], null, cancelled);
    }

    //! @brief info(id) for a reader by time that reads no record yet: the time summary of the
    //! log is asked for (Document.wantTimeSummary), as leaseForTime
    //! @param cancelled - as of leaseForTime
    LogInfo describe(uint id, scope bool delegate() cancelled = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return infoOf(_logs[indexOf(id)], (Document doc) { doc.wantTimeSummary(); }, cancelled);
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
        info = infoOf(_logs[indexOf(id)], (Document doc) {
            doc.wantTimeSummary();
            lease = doc.leaseRecords();
        }, cancelled);
        return lease;
    }

    //! @returns the log `id` now without holding it: a log of the session, or the document of a tab of the user
    //!   while the user shares the state of the app (a finding of a tab no task opened). Its stamp is of its file
    //!   now; `renumbered` is false for a tab
    //! @throws NoSuchLog if it is neither
    LogInfo look(uint id)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return onLooked(id, (Document doc) {});
    }

    //! @returns of the documents `ids` the store still has, whoever holds them, their generation and the first
    //!   record left (a stream whose head went): what the findings of them say of their numbers. An id the store
    //!   has not is not in it
    Numbering[uint] numbering(const(uint)[] ids)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        Numbering[uint] found;
        onStore({
            foreach (id; ids)
            {
                const docId = DocumentId(id);
                if (_store.isOpen(docId))
                    found[id] = Numbering(_store.generation(docId), _store.doc(docId).state.firstRecord);
            }
        });
        return found;
    }

    //! @returns the files sent in the log `id` of the session found so far (Document.attachments; none of a format
    //!   that carries none), and the log at the same moment
    //! @param cancelled - stops the wait for the store's thread (StoreRefused); null: never
    //! @throws NoSuchLog if the session has no such log
    Attachment[] attachments(uint id, out LogInfo info, scope bool delegate() cancelled = null)
    {
        Attachment[] list;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        info = infoOf(_logs[indexOf(id)], (Document doc) { list = doc.attachments(); }, cancelled);
        return list;
    }

    //! @brief Opens the files `files` of the log `id` to be read on this thread
    //! (Document.openAttachment): their bytes, not logs (openAttachedLog). Each holds the log from its start till it
    //! is closed
    //! @returns each file opened, null for one that can't be: `refusals` tells why (the text of
    //!   its UiTextException). close() each once read. `info`: the log then (its generation: the reading the ids are of)
    //! @param cancelled - stops the wait for the store's thread (StoreRefused); null: never
    //! @throws NoSuchLog if the session has no log `id`
    AttachmentBytes[] openAttachments(uint id, const(size_t)[] files, out string[] refusals, out LogInfo info,
        scope bool delegate() cancelled = null)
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
        info = infoOf(_logs[indexOf(id)], (Document doc) {
            foreach (i, file; files)
            {
                try
                    opened[i] = doc.openAttachment(file);
                catch (UiTextException e)
                    why[i] = e.msg;
            }
        }, cancelled);
        refusals = why;
        return opened;
    }

    //! @returns the logs of the session, in the order they were opened, each with the tasks that hold it
    LogInfo[] list()
    {
        LogInfo[] infos;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (ref entry; _logs)
            infos ~= infoOf(entry);
        return infos;
    }

    //! @brief Lets every log of the session go: the session ends
    void closeAll()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (ref entry; _logs)
        {
            letGo(entry);
            _gone[entry.hold.docId.toInt] = Gone(Gone.Reason.ended);
        }
        _logs = null;
        if (_files !is null)
            _files.removeAll(); // what is still open (a log let go later, on Windows) a later start sweeps
        tellChanged();
    }

    version (unittest)
    {
        //! @brief Lets the log `id` go whoever holds it, as the end of the session does: a test of what is said of
        //! a value of a log gone (no task lets a log go while it holds a value of it)
        void letGoForTest(uint id)
        {
            import std.algorithm.mutation : remove;

            _lock.lock();
            scope (exit)
                _lock.unlock();
            const at = indexOf(id);
            letGo(_logs[at]);
            _gone[id] = Gone(Gone.Reason.ended);
            _logs = _logs.remove(at);
            tellChanged();
        }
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

    //! @returns the tabs of the user, as the session reads them
    SessionTabs userTabs()
    {
        return _tabs;
    }

    // Under the lock: 1 + the index in _logs of the log of the file `file` of `parent` read as of `generation`, in
    // the format `formatId` (null: detected); 0 if none
    private size_t attachedAt(DocumentId parent, uint generation, size_t file, string formatId)
    {
        foreach (i, ref entry; _logs)
            if (entry.from.isSet && entry.from.parent == parent && entry.from.generation == generation
                && entry.from.file == file && entry.from.format == (formatId.length ? formatId : null))
                return i + 1;
        return 0;
    }

    // The refusal of a file that is an archive
    private static ToolError archiveRefused(size_t file, uint parent, in AttachmentKind kind)
    {
        import std.format : format;

        return new ToolError(format!"attachment %s of log %s is an archive (%s): it can't be opened as a log"(file,
            parent, kind.kind));
    }

    // The file `file` of the files `list` of the log `parent`
    private static Attachment fileOf(Attachment[] list, uint parent, size_t file)
    {
        import std.format : format;

        const first = list.length ? list[0].id : 0;
        if (file < first || file - first >= list.length)
            throw new ToolError(list.length ? format!"log %s has no attachment %s; its attachments: [%s, %s)"(parent,
                file, first, first + list.length) : format!"log %s has no attachments"(parent));
        return list[file - first];
    }

    // Under the lock: refuses a task let go
    private void checkOwner(TaskId owner)
    {
        if (owner.id in _released)
            throw new TaskReleased;
    }

    private static void addOwner(ref Entry entry, TaskId owner)
    {
        import std.algorithm.searching : canFind;

        if (!entry.owners.canFind(owner))
            entry.owners ~= owner;
    }

    // Under the lock: holds for `owner` the document the store has of the file `path` read as `choice` asks
    // (FormatRequest.readBy of the window: detected, or picked by its id), not one done for; a log of the session
    // already gets the owner. A stream is no file to open
    // @returns 1 + the index in _logs of the log taken; 0 if none is read so
    private size_t takeStored(string path, FormatChoice choice, TaskId owner, scope bool delegate() cancelled)
    {
        if (isStreamAddress(path))
            return 0;
        DocumentId id;
        onStore({
            id = _store.findBySourcePath(path, (DocumentId found) {
                auto doc = _store.doc(found);
                return !doc.state.doneFor && (choice.isSet ? doc.formatChoice.id == choice.id : doc.formatDetected);
            });
        }, cancelled);
        if (!id.isValid)
            return 0;
        foreach (i, ref entry; _logs)
            if (entry.hold.docId == id)
            {
                addOwner(entry, owner);
                return i + 1;
            }
        DocumentHold hold;
        uint generation;
        onStore({
            hold = _store.hold(id);
            if (hold.isValid)
                generation = _store.generation(id);
        }, cancelled);
        if (!hold.isValid)
            return 0;
        _logs ~= Entry(hold, path, _now(), generation, sourceStamp(path), [owner]);
        tellChanged();
        return _logs.length;
    }

    // Under the lock, while shared: holds for `owner` the document of the tab of the log `id`, added to the logs of
    // the session; false if there is none
    private bool takeTab(uint id, TaskId owner, scope bool delegate() cancelled)
    {
        if (!_tabs.sharing)
            return false;
        SharedTab found;
        bool taken;
        DocumentHold hold;
        uint generation;
        onStore({
            if (!_tabs.tabOnStore(DocumentId(id), found))
                return;
            hold = _store.hold(DocumentId(id));
            if (!hold.isValid)
                return;
            taken = true;
            generation = _store.generation(hold.docId);
        }, cancelled);
        if (!taken)
            return false;
        _logs ~= Entry(hold, found.path, _now(), generation, sourceStamp(found.path), [owner]);
        tellChanged();
        return true;
    }

    // Under the lock: runs `work` on the store's thread with the document of the log `id`: a log of the session, or
    // a tab while shared (found there, in the same work: it can't close meanwhile)
    // @returns the log then, after `work`
    private LogInfo onLooked(uint id, scope void delegate(Document doc) work)
    {
        foreach (ref entry; _logs)
            if (entry.hold.docId.toInt == id)
                return infoOf(entry, work);
        bool found;
        LogInfo info;
        if (_tabs.sharing)
            onStore({
                SharedTab tab;
                if (!_tabs.tabOnStore(DocumentId(id), tab))
                    return;
                const docId = DocumentId(id);
                auto doc = _store.doc(docId);
                work(doc); // first: the state then counts what it took
                info = LogInfo(docId, tab.path, doc.formatInfo, doc.columns, doc.state);
                info.generation = _store.generation(docId);
                info.choice = doc.formatChoice;
                found = true;
            });
        if (!found)
            throw noSuchLog(id);
        info.stamp = sourceStamp(info.path);
        return info;
    }

    // Lets `hold` go for good: the session has it no more. Now, if the store's thread takes it
    // in time; else (a modal loop of the window, a server that restarts, the session ending) once
    // it has the time
    // An error of a document as it closes is swallowed, now or later: nobody is left to tell, and the caller's answer
    // and the logs it lets go after this one are not to be lost to it
    // The file of an attachment is removed once the store closed its document: not while a tab still reads it.
    // `entry` is read only: the caller takes it out of _logs
    private void letGo(const ref Entry entry)
    {
        import core.atomic : atomicLoad;

        auto hold = entry.hold;
        const file = entry.from.isSet ? entry.path : null;
        auto files = _files;

        void close() nothrow
        {
            try
            {
                _store.release(hold);
                if (file.length && !_store.isOpen(hold.docId))
                    files.remove(file);
            }
            catch (Exception)
            {
            }
        }

        try
            _thread.run({ close(); }, () => atomicLoad(_refused));
        catch (StoreUnavailable)
            _thread.later(&close);
    }

    // The logs now to onChanged; under the lock
    private void tellChanged() nothrow
    {
        if (onChanged is null)
            return;
        SessionLog[] logs;
        foreach (ref entry; _logs)
        {
            string name = entry.path;
            if (entry.from.isSet) // a file of a log: named so, not by the file it was written to
                try
                    name = attachedText(entry.from);
                catch (Exception)
                {
                }
            logs ~= SessionLog(entry.hold.docId.toInt, name);
        }
        onChanged(logs);
    }

    private size_t indexOf(uint id)
    {
        foreach (i, ref entry; _logs)
            if (entry.hold.docId.toInt == id)
                return i;
        throw noSuchLog(id);
    }

    // Under the lock: what is said of the id `id` that is no log of the session
    private NoSuchLog noSuchLog(uint id)
    {
        import std.algorithm.iteration : map;
        import std.format : format;

        if (auto gone = id in _gone)
            final switch (gone.reason)
            {
            case Gone.Reason.released:
                if (gone.from.isSet)
                    return new NoSuchLog(id, format!("log %s (%s) was let go when task \"%s\" was closed; open it "
                        ~ "again from its log: openLogById(%s).openAttachment(%s)")(id, attachedText(gone.from),
                        gone.task, gone.from.parent.toInt, gone.from.file));
                return new NoSuchLog(id, format!"log %s was let go when task \"%s\" was closed; %s"(id, gone.task,
                    isStreamAddress(gone.path) ? "a stream is taken again from a tab of the user (list_tabs, openLogById)"
                    : "open it again by its path"));
            case Gone.Reason.ended:
                return new NoSuchLog(id, format!"log %s was let go: the session ended"(id));
            }
        // Shown by list_tabs: a tab no more (reopened in another format, or closed), or the tabs not shared now
        if (const path = _tabs.shownPath(DocumentId(id)))
        {
            import mcp.app_state : askToShare;

            if (!_tabs.sharing)
                return new NoSuchLog(id, format!("log %s was the user's tab of %s as list_tabs showed it; the user's tabs "
                    ~ "are not shared with you now: to take it, %s")(id, path, askToShare));
            return new NoSuchLog(id, format!"log %s was the user's tab of %s, no longer a tab: see list_tabs"(id, path));
        }
        if (_tabs.canShare && !_tabs.sharing) // a tab the model saw elsewhere, or guessed: it cannot be told apart
        {
            import mcp.app_state : askToShare;

            return new NoSuchLog(id, format!("no log with id %s among the logs of the tasks%s; the user's tabs are not "
                ~ "shared with you now: to take one by its id, %s")(id, _logs.length ? format!" (%-(%s, %))"(
                _logs.map!(e => e.hold.docId.toInt)) : "", askToShare));
        }
        if (_logs.length == 0)
            return new NoSuchLog(id, format!"no log with id %s: a program opens one with openLog, or takes a tab of the user with openLogById (list_tabs)"(id));
        return new NoSuchLog(id, format!"no log with id %s; logs of the tasks: %-(%s, %)"(id,
            _logs.map!(e => e.hold.docId.toInt)));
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
        onStore({
            auto doc = _store.doc(entry.hold.docId);
            if (alsoThere !is null)
                alsoThere(doc); // first: the state then counts what it took
            info.format = doc.formatInfo;
            info.choice = doc.formatChoice;
            info.columns = doc.columns;
            info.state = doc.state;
            info.generation = _store.generation(entry.hold.docId);
        }, cancelled);
        info.stamp = entry.stamp;
        info.elapsed = _now() - entry.openedAt;
        info.renumbered = info.generation != entry.generation;
        info.owners = entry.owners.idup;
        info.attachedFrom = entry.from;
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
            (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin),
            now);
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

version (unittest)
{
    private enum TaskId taskA = TaskId(1), taskB = TaskId(2);

    // A test log in the window's tab: held by the store as a tab holds it, read in `choice` (unset: detected)
    private DocumentHold tabOf(DocumentStore store, string path, FormatChoice choice = FormatChoice.init)
    {
        import domain.log_document : LogDocument;

        return store.add(new LogDocument(path, choice, choice.isSet ? ChoiceOrigin.picked : ChoiceOrigin.given), path);
    }

    private SessionLogs sharedLogs(DocumentStore store, AppState state)
    {
        return new SessionLogs(store, new DirectStoreThread, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o),
            null, state);
    }
}

@("SessionLogs: a log opened is held for its task and listed, with its format, columns, state and owners")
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

    const opened = logs.open(path, null, taskA);
    assert(opened.id.isValid && opened.path == path && opened.owners == [taskA]);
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

@("SessionLogs: one document of a file for every task that opens it; let go when the last task is released")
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

    const first = logs.open(path, null, taskA);
    assert(logs.open(path, null, taskA).id == first.id && store.holders(first.id) == 1);
    const again = logs.open(path, null, taskB);
    assert(again.id == first.id && again.owners == [taskA, taskB] && store.holders(first.id) == 1);

    assert(logs.release(taskA, "a").length == 0, "task b holds it still");
    assert(store.isOpen(first.id) && logs.list[0].owners == [taskB]);
    const gone = logs.release(taskB, "b");
    assert(gone.length == 1 && gone[0].id == first.id && gone[0].path == path);
    assert(!store.isOpen(first.id) && logs.list.length == 0);
    const third = logs.open(path, null, TaskId(3));
    assert(third.id != first.id, "read anew");
}

@("SessionLogs.release: a task let go opens and takes no log, so a run of it still going holds nothing past it")
unittest
{
    import std.exception : collectException;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("released.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = logs.open(path, null, taskB).id.toInt;

    logs.release(taskA, "a"); // nothing held: released all the same
    assert(collectException!TaskReleased(logs.open(path, null, taskA)) !is null);
    assert(collectException!TaskReleased(logs.take(id, taskA)) !is null);
    assert(logs.list.length == 1 && logs.list[0].owners == [taskB], "not added");
}

@("SessionLogs: a log let go keeps its tab's own hold")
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

    const opened = logs.open(path, null, taskA);
    const tab = store.hold(opened.id); // a tab of the window took it too
    logs.release(taskA, "a");
    assert(store.isOpen(opened.id) && store.holders(opened.id) == 1);
    store.release(tab);
    assert(!store.isOpen(opened.id));
}

@("SessionLogs: unknown and let go ids, missing files, folders and streams are refused with a reason")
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

    assert(errorOf(() { logs.info(7); }).canFind("no log with id 7: a program opens one with openLog"));
    const opened = logs.open(path, null, taskA);
    const id = opened.id.toInt;
    assert(errorOf(() { logs.info(id + 5); }).canFind("logs of the tasks: " ~ opened.id.toString));
    assert(errorOf(() { logs.take(id + 5, taskB); }).canFind("no log with id"), "no tab is shared: nothing to take");
    logs.release(taskA, "boot");
    assert(errorOf(() { logs.info(id); }).canFind(`was let go when task "boot" was closed; open it again by its path`));

    assert(errorOf(() { logs.open(buildPath(path.dirName, "none.log"), null, taskB); }).canFind("no file"));
    assert(errorOf(() { logs.open(path.dirName, null, taskB); }).canFind("folder"));
    assert(errorOf(() { logs.open("tcp://127.0.0.1:3490", null, taskB); }).canFind("no file"),
        "a stream is no file to open");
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
    const opened = logs.open(member, null, taskA);
    assert(opened.path == member && store.sourcePath(opened.id) == member);
    assert(opened.stamp == fileStamp(zip) && opened.stamp.exists, "the archive as it was opened");

    { // found only as it is unpacked: the load fails with why, as in the window
        import core.thread : Thread;
        import core.time : msecs;

        const missing = logs.open(archiveMemberPath(zip, "none.log"), null, taskA);
        const deadline = MonoTime.currTime + 3000.msecs;
        while (logs.info(missing.id.toInt).state.error.empty && MonoTime.currTime < deadline)
        {
            store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
        assert(!logs.info(missing.id.toInt).state.error.empty, "the load failed");
    }
    const ofArchive = errorOf(() { logs.open(zip, null, taskA); });
    assert(ofArchive.canFind("is an archive") && ofArchive.canFind(archiveMemberPath(zip, "dir/trace.dlt")), ofArchive);
}

@("SessionLogs: closeAll lets every log go; elapsed counts from the opening")
unittest
{
    import core.time : seconds;
    import std.algorithm.searching : canFind;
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

    const first = logs.open(a, null, taskA);
    clock += 5.seconds;
    assert(logs.info(first.id.toInt).elapsed == 5.seconds);
    const second = logs.open(b, null, taskB);
    logs.closeAll();
    assert(!store.isOpen(first.id) && !store.isOpen(second.id) && logs.list.length == 0);
    assert(errorOf(() { logs.info(first.id.toInt); }).canFind("the session ended"));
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
    auto logs = new SessionLogs(store, new DirectStoreThread, (string path, FormatChoice choice, ChoiceOrigin origin) {
        throw new Exception("not a log");
        return Document.init;
    });
    const path = writeTextLog("g.log", 1);
    scope (exit)
        rmdirRecurse(path.dirName);

    assert(errorOf(() { logs.open(path, null, taskA); }) == "can't open " ~ path ~ ": not a log");
    assert(logs.list.length == 0);
}

@("SessionLogs.open: a format picked opens the file in it, by its id: the variant and the encoding are the file's; one there is none of is refused")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("picked.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);

    const text = logs.open(path, "text", taskA);
    assert(text.format.id == "text" && !store.doc(text.id).formatDetected);
    const dlt = logs.open(path, "dlt", taskA);
    assert(dlt.format.id == "dlt" && dlt.id != text.id, "picked as the window does: no other format stands in");
    assert(errorOf(() { logs.open(path, "nope", taskA); }).canFind("can't open " ~ path));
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

    const opened = logs.open(path, null, taskA);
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
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("refused.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);

    thread.refusing = true;
    assert(errorOf(() { logs.open(path, null, taskA); }).canFind("busy"));
    thread.refusing = false;
    assert(logs.list.length == 0, "not opened");
    const id = logs.open(path, null, taskA).id;
    thread.refusing = true;
    assert(errorOf(() { logs.info(id.toInt); }).canFind("busy"));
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
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const first = writeTextLog("first.log", 3);
    const second = writeTextLog("second.log", 3);
    scope (exit)
        rmdirRecurse(first.dirName);
    logs.open(first, null, taskA);

    string error;
    shared bool done;
    auto call = new Thread({
        error = errorOf(() { logs.open(second, null, taskA); });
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
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("typed.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    auto none = collectException!NoSuchLog(logs.info(7));
    assert(none !is null && none.log == 7, "no log at all");
    const id = logs.open(path, null, taskA).id.toInt;
    logs.release(taskA, "boot");
    none = collectException!NoSuchLog(logs.info(id));
    assert(none !is null && none.log == id && none.msg == "log " ~ id.to!string ~ ` was let go when task "boot" was `
        ~ "closed; open it again by its path");

    const again = logs.open(path, null, taskB).id.toInt;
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
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("cancelled.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = logs.open(path, null, taskA).id.toInt;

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

@("SessionLogs: closeAll and release with a busy store, a stopping one too, let the logs go once it has the time")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new RefusingStoreThread;
    auto logs = new SessionLogs(store, thread,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("busy.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = logs.open(path, null, taskA).id;
    thread.busyTimes = 1;
    logs.closeAll();
    thread.runLater();
    assert(!store.isOpen(id) && logs.list.length == 0, "let go once the store took it");

    const again = logs.open(path, null, taskA).id;
    thread.stopping = true;
    logs.closeAll(); // no throw
    thread.stopping = false;
    assert(logs.list.length == 0);
    thread.runLater(); // the store goes on though its thread refused (the server restarted)
    assert(!store.isOpen(again));

    const third = logs.open(path, null, taskB).id;
    thread.busyTimes = 1;
    assert(logs.release(taskB, "b").length == 1 && logs.list.length == 0);
    thread.runLater();
    assert(!store.isOpen(third), "release: let go once the store took it too");
}

@("SessionLogs: a tab of the user is no log of the session until a task takes it, which it may while shared: the same document")
unittest
{
    import mcp.app_state : TestAppState;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;
    import std.format : format;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = tabOf(store, path); // the window's tab holds it
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    auto logs = sharedLogs(store, state);
    const id = tab.docId.toInt;

    assert(errorOf({ logs.take(id, taskA); }).canFind("not shared with you now: to take one by its id, ask them"),
        "not shared: no such log, and how to get one");
    imported!"mcp.session_tabs".TabInfo[] listed;
    assert(!logs.userTabs.list(listed, 20));
    assert(store.holders(tab.docId) == 1);

    state.share(true);
    assert(errorOf({ logs.info(id); }).canFind("no log with id"), "shared, not taken: no log of the session");
    assert(store.holders(tab.docId) == 1, "nothing taken by reading it");
    const taken = logs.take(id, taskA);
    assert(taken.id == tab.docId && taken.path == path && taken.owners == [taskA], "the tab's own document");
    assert(store.holders(tab.docId) == 2 && logs.list.length == 1);
    assert(state.asked.length && !state.asked.canFind!(n => n != 0), "a tab found without the records selected");
    assert(logs.take(id, taskB).owners == [taskA, taskB] && store.holders(tab.docId) == 2, "another task: the same");
    assert(logs.userTabs.list(listed, 20) && state.asked[$ - 1] == 20, "listed with the records selected");
    assert(listed.length == 1 && listed[0].tab.active && listed[0].info.id == tab.docId && listed[0].info.columns.length);
    state.share(false);
    assert(errorOf({ logs.take(id + 90, taskA); }).canFind(format!("among the logs of the tasks (%s); the user's tabs are "
        ~ "not shared")(id)), "not shared: the logs the tasks hold still named");
}

@("SessionLogs.open: a file open in a tab read so is read once, shared or not; read otherwise, it is read anew")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_by_path.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const detected = tabOf(store, path); // the window's tab holds it
    auto state = new TestAppState; // the user shares nothing
    state.all = [SharedTab(detected.docId.toInt, path, true)];
    auto logs = sharedLogs(store, state);

    const opened = logs.open(path, null, taskA);
    assert(opened.id == detected.docId, "the tab's document, not another reading of the file");
    assert(store.holders(detected.docId) == 2 && logs.list.length == 1);
    assert(state.asked.length == 0, "the state of the app is not looked at");
    state.share(true);
    assert(logs.open(path, null, taskB).id == detected.docId && store.holders(detected.docId) == 2,
        "shared: the same");

    assert(logs.open(path, "text", taskA).id == detected.docId,
        "picked as the window does, by its id: the one detected as text reads it so");
    const dlt = logs.open(path, "dlt", taskA);
    assert(dlt.id != detected.docId, "another format picked: read anew");
    const picked = tabOf(store, writeTextLog("picked_tab.log", 10), FormatChoice("text"));
    const pickedPath = store.sourcePath(picked.docId);
    assert(logs.open(pickedPath, "text", taskA).id == picked.docId, "the format picked by its id");
    assert(logs.open(pickedPath, null, taskA).id != picked.docId, "detection asked: not a format picked");

    logs.release(taskA, "a");
    logs.release(taskB, "b");
    assert(store.isOpen(detected.docId) && store.holders(detected.docId) == 1, "the tab keeps its own hold");
}

@("SessionLogs.open: a document done for is not taken: the file is read anew; a stream is no file")
unittest
{
    import domain.document : DocumentState;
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

    const opened = logs.open(path, null, taskA);
    assert(opened.id != dead.docId, "read anew: the dead one would only fail again");
    assert(store.holders(dead.docId) == 1 && store.holders(opened.id) == 1);

    const stream = store.add(new LogDocument(path, FormatChoice.init), "tcp://127.0.0.1:3490");
    assert(errorOf({ logs.open("tcp://127.0.0.1:3490", null, taskA); }).canFind("no file"),
        "a stream is not opened by its address");
    assert(store.holders(stream.docId) == 1);
}

@("SessionLogs: a tab of a file in an archive is stamped by the archive")
unittest
{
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
    const tab = tabOf(store, member);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, member)];
    state.share(true);
    auto logs = sharedLogs(store, state);

    assert(logs.look(tab.docId.toInt).stamp == fileStamp(zip));
    const info = logs.take(tab.docId.toInt, taskA);
    assert(info.stamp == fileStamp(zip) && info.stamp.exists);
}

@("SessionLogs: a tab let go by its task is taken again while shared")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab2.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = tabOf(store, path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path)];
    state.share(true);
    const(SessionLog)[] told;
    auto logs = sharedLogs(store, state);
    logs.onChanged = (const(SessionLog)[] now) nothrow { told = now; };
    const id = tab.docId.toInt;

    logs.take(id, taskA);
    logs.release(taskA, "a");
    assert(store.holders(tab.docId) == 1 && told.length == 0);
    logs.take(id, taskB); // taken again
    assert(store.holders(tab.docId) == 2 && told.length == 1);
    logs.closeAll();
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

@("SessionLogs: a tab taken that moved to another format is the task's log still, numbered as before")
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
    const tab = tabOf(store, path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = sharedLogs(store, state);
    const id = tab.docId.toInt;
    const generation = logs.take(id, taskA).generation;

    // The user reopens the tab in another format: the window's tab moves to another document
    const moved = tabOf(store, path, FormatChoice("text"));
    state.all = [SharedTab(moved.docId.toInt, path, true)];
    store.release(tab);

    const info = logs.info(id);
    assert(info.generation == generation && !info.renumbered, "its own log still, numbered as before");
    imported!"mcp.session_tabs".TabInfo[] listed;
    assert(logs.userTabs.list(listed, 20) && listed.length == 1 && listed[0].info.id == moved.docId, "the tab by its new id");
    assert(store.isOpen(tab.docId) && logs.list.length == 1 && logs.info(id).id == tab.docId, "held on");
    logs.closeAll();
}

@("SessionLogs: a tab listed that is a tab no more (reopened in another format, closed) is no log to take: the answer says so")
unittest
{
    import mcp.app_state : TestAppState;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.format : format;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_listed.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = tabOf(store, path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = sharedLogs(store, state);
    imported!"mcp.session_tabs".TabInfo[] listed;
    assert(logs.userTabs.list(listed, 20) && listed[0].info.id == tab.docId);
    const id = tab.docId.toInt;

    const moved = tabOf(store, path, FormatChoice("text"));
    state.all = [SharedTab(moved.docId.toInt, path, true)];
    store.release(tab); // nobody else held it: closed

    const told = format!"log %s was the user's tab of %s, no longer a tab: see list_tabs"(id, path);
    assert(errorOf({ logs.take(id, taskA); }) == told);
    assert(errorOf({ logs.userTabs.rules(DocumentId(id)); }) == told);
    state.all = null; // closed instead: no longer a tab either
    assert(errorOf({ logs.take(id, taskA); }) == told);
    state.share(false);
    assert(errorOf({ logs.take(id, taskA); }).canFind("was the user's tab of " ~ path ~ " as list_tabs showed it; the user's "
        ~ "tabs are not shared with you now: to take it, ask them"), "not shared: the tab the model saw, and how to get it");
}

@("SessionLogs: a listed tab a task took and let go is answered as let go, not as a tab no more; listed again, as a tab no more once it goes")
unittest
{
    import mcp.app_state : TestAppState;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.format : format;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_closed_by_session.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = tabOf(store, path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = sharedLogs(store, state);
    imported!"mcp.session_tabs".TabInfo[] listed;
    assert(logs.userTabs.list(listed, 20));
    const id = tab.docId.toInt;
    logs.take(id, taskA);
    logs.release(taskA, "boot");
    assert(errorOf({ logs.info(id); }).canFind("was let go"), "what happened last");

    assert(logs.userTabs.list(listed, 20) && listed[0].info.id == tab.docId, "a tab of the user still: the model saw it so last");
    state.all = null; // then the user closed the tab
    store.release(tab);
    assert(errorOf({ logs.take(id, taskB); }) == format!"log %s was the user's tab of %s, no longer a tab: see list_tabs"(
        id, path), "what happened last is told");
}

@("SessionLogs: a tab taken while shared is the task's log once sharing stops: the same document, not let go")
unittest
{
    import mcp.app_state : TestAppState;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_kept.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = tabOf(store, path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    state.share(true);
    auto logs = sharedLogs(store, state);
    const id = tab.docId.toInt;
    const generation = logs.take(id, taskA).generation;

    // Sharing tells the model what the user has open, not which documents a task may keep
    state.share(false);
    const info = logs.info(id);
    assert(info.id == tab.docId && info.generation == generation && !info.renumbered, "the same document, its numbers");
    assert(store.holders(tab.docId) == 2 && logs.list.length == 1, "held by the task still");
    assert(logs.take(id, taskB).id == tab.docId, "a log of a task: taken by another, shared or not");

    state.all = null; // the user closes the tab: the task's log lives on
    store.release(tab);
    assert(store.isOpen(tab.docId) && logs.info(id).id == tab.docId);
    logs.closeAll();
}

@("SessionLogs.look: a log of a task, or a tab while shared, without holding it; seen: whoever holds the document")
unittest
{
    import mcp.app_state : TestAppState;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("looked.log", 10);
    const other = writeTextLog("looked_other.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = tabOf(store, path);
    auto state = new TestAppState;
    state.all = [SharedTab(tab.docId.toInt, path, true)];
    auto logs = sharedLogs(store, state);
    const id = tab.docId.toInt;

    assert(errorOf({ logs.look(id); }).canFind("no log with id"), "not shared");
    state.share(true);
    const looked = logs.look(id);
    assert(looked.id == tab.docId && looked.path == path && looked.owners.length == 0 && looked.columns.length);
    assert(store.holders(tab.docId) == 1 && logs.list.length == 0, "nothing held");
    LogInfo info;
    assert(errorOf({ logs.attachments(id, info); }).canFind("no log with id"), "the files of a log of the session only");

    const opened = logs.open(other, null, taskA);
    state.share(false);
    assert(logs.look(opened.id.toInt).owners == [taskA], "a log of a task, shared or not");
    const seen = logs.numbering([id, opened.id.toInt, 999]);
    assert(seen.length == 2 && seen[id].generation == store.generation(tab.docId), "the tab's too, not shared");
}

@("SessionLogs: the rules, the records selected and the anchors of a tab while shared; refused otherwise")
unittest
{
    import mcp.app_state : SharedSelection, TestAppState;
    import mcp.session_tabs : SessionTabs;
    import log_core.rule_filter : Condition, FilterRule, FilterSet, RuleKind, Check;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.exception : collectException;
    import std.file : rmdirRecurse;
    import std.path : dirName;
    import utils.interval_set : Interval;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    const path = writeTextLog("tab_rules.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const tab = tabOf(store, path);
    store.doc(tab.docId).importAnchors([7, 2]);
    auto state = new TestAppState;
    const sets = [FilterSet("mine", "", true, [FilterRule("errors", RuleKind.Include, true, "",
        [Condition("payload", Check.Contains, "line 1")])])];
    state.all = [SharedTab(tab.docId.toInt, path, true, sets, null, SharedSelection([Interval(3, 5)], count: 3))];
    auto logs = sharedLogs(store, state);
    const id = tab.docId.toInt;

    auto tabs = logs.userTabs;
    assert(collectException!NotShared(tabs.rules(tab.docId)).msg.canFind("not shared"));
    state.share(true);
    assert(tabs.rules(tab.docId) == sets);
    assert(tabs.selection(tab.docId).intervals == [Interval(3, 5)] && state.parts == [SessionTabs.intervalsLimit],
        "the selection of that tab read");
    assert(tabs.selection(tab.docId, 9).intervals == [Interval(3, 5)] && state.parts[$ - 1] == 9, "so many at most");
    assert(state.asked.canFind!(n => n != 0) == false, "no other tab's selection read");
    assert(tabs.anchors(tab.docId) == [2, 7]);
    assert(collectException!NoSuchLog(tabs.rules(DocumentId(id + 50))).msg == "no tab of the user has log "
        ~ (id + 50).to!string ~ ": see list_tabs");
    assert(logs.list.length == 0 && store.holders(tab.docId) == 1, "nothing held");
}

@("SessionLogs.openAttachedLog: a file that is a log opened for a task, once for every task; its file goes with it")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.algorithm.searching : startsWith;
    import std.file : exists;

    auto f = ToolFixture.make("open_attached");
    scope (exit)
        f.close();
    const inner = buildDltMessage() ~ buildDltMessage() ~ buildDltMessage();
    const parent = f.open("outer.dlt", nestedLog(inner));
    const opened = f.logs.openAttachedLog(parent, 0, null, taskA);
    assert(opened.id.toInt != parent && opened.format.id == "dlt", opened.format.id);
    assert(opened.path.startsWith(f.attachments) && exists(opened.path), opened.path);
    const from = opened.attachedFrom;
    assert(from.isSet && from.parent.toInt == parent && from.file == 0 && from.whole && from.bytes == inner.length
        && from.size == inner.length);
    assert(f.logs.info(opened.id.toInt).attachedFrom.isSet, "the log knows where it came from");

    const again = f.logs.openAttachedLog(parent, 0, null, taskB);
    assert(again.id == opened.id && again.owners == [taskA, taskB], "one log of the file");
    f.logs.release(taskA, "a");
    assert(exists(opened.path), "held by the other task");
    f.logs.release(taskB, "b");
    assert(!exists(opened.path), "let go: its file removed");
}

@("SessionLogs.openAttachedLog: refused for a file not in the log, without its start, an archive, no log; a log of no task")
unittest
{
    import mcp.tool_testing : attachmentsLog, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : dirEntries, exists, SpanMode;
    import std.range : walkLength;

    auto f = ToolFixture.make("open_attached_refused");
    scope (exit)
        f.close();
    const log = f.openComplete("a.dlt", attachmentsLog());
    const id = log.to!string;
    assert(errorOf({ f.logs.openAttachedLog(log, 4, null, taskA); }) == "log " ~ id
        ~ " has no attachment 4; its attachments: [0, 4)");
    assert(errorOf({ f.logs.openAttachedLog(log, 1, null, taskA); }).canFind("attachment 1 of log " ~ id
        ~ " can't be read:"));
    assert(errorOf({ f.logs.openAttachedLog(log, 0, null, taskA); }) == "attachment 0 of log " ~ id
        ~ " is an archive (LZ4 archive): it can't be opened as a log");
    assert(errorOf({ f.logs.openAttachedLog(999, 0, null, taskA); }).canFind("no log with id 999"));
    assert(!exists(f.attachments) || dirEntries(f.attachments, SpanMode.shallow).walkLength == 0, "no file left");
    assert(f.logs.list.length == 1);
}

@("SessionLogs.openAttachedLog: a writing cancelled leaves no file and opens no log")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.exception : collectException;
    import std.file : dirEntries, exists, SpanMode;
    import std.range : walkLength;

    auto f = ToolFixture.make("open_attached_cancel");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage()));
    // The store's thread of the fixture runs every work at once: the writing is what the cancel stops
    auto e = collectException!StoreRefused(f.logs.openAttachedLog(parent, 0, null, taskA, () => true));
    assert(e !is null && e.why == StoreRefusal.cancelled && e.msg == "the call was cancelled", "a cancel, not a word of "
        ~ "the file");
    assert(!exists(f.attachments) || dirEntries(f.attachments, SpanMode.shallow).walkLength == 0, "no file left");
    assert(f.logs.list.length == 1, "no log opened");
}

@("sendingText: how much of a file still sending came")
unittest
{
    Attachment a;
    a.id = 2;
    a.inTurn = 32_590;
    a.received = 32_590;
    a.packets = 116_681;
    assert(sendingText(a, 3) == "attachment 2 of log 3 is still sending: 32,590 of 116,681 packets so far; "
        ~ "log.waitLoaded() first", sendingText(a, 3));
    a.packets = 0; // its start is not in the log
    a.received = 3;
    assert(sendingText(a, 3) == "attachment 2 of log 3 is still sending: 3 packets so far; log.waitLoaded() first");
    a.lastRecord = 40;
    assert(sendingText(a, 3, true) == "attachment 2 of log 3 is still sending: 3 packets so far; a stream sends "
        ~ "the rest later: log.waitRecords(42) waits for more of it, then try again", sendingText(a, 3, true));
}

@("SessionLogs.openAttachedLog: an archive longer than a head is refused by its first bytes, not written whole")
unittest
{
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.file : dirEntries, exists, SpanMode;
    import std.range : walkLength;

    auto f = ToolFixture.make("open_attached_archive");
    scope (exit)
        f.close();
    auto archive = new ubyte[20_000];
    archive[0 .. 4] = [0x04, 0x22, 0x4D, 0x18]; // LZ4
    const parent = f.open("outer.dlt", nestedLog(archive));
    assert(errorOf({ f.logs.openAttachedLog(parent, 0, null, taskA); }).canFind("is an archive (LZ4 archive)"));
    assert(!exists(f.attachments) || dirEntries(f.attachments, SpanMode.shallow).walkLength == 0, "no file left");
}

@("SessionLogs.openAttachedLog: the parent read anew gives its file anew; closeAll removes the files of the session")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs;
    import domain.log_document : LogDocument;
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.file : exists;

    auto f = ToolFixture.make("open_attached_anew");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage() ~ buildDltMessage()));
    const first = f.logs.openAttachedLog(parent, 0, null, taskA);
    auto old = f.store.replace(DocumentId(parent), new LogDocument(f.logs.info(parent).path, FormatChoice.init));
    destroy(old);
    const deadline = MonoTime.currTime + 3000.msecs;
    while (!f.logs.info(parent).state.loaded && MonoTime.currTime < deadline)
    {
        f.store.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    const second = f.logs.openAttachedLog(parent, 0, null, taskA);
    assert(second.id != first.id && second.path != first.path, "another reading of the parent, another file");
    assert(second.attachedFrom.generation == first.attachedFrom.generation + 1);

    f.logs.closeAll();
    assert(!exists(f.attachments), "the folder of the session goes with it");
}

@("SessionLogs.openAttachedLog: another format of the file is another log, as openLog opens a file in another format")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;

    auto f = ToolFixture.make("open_attached_format");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage() ~ buildDltMessage()));
    const detected = f.logs.openAttachedLog(parent, 0, null, taskA);
    const text = f.logs.openAttachedLog(parent, 0, "text", taskA);
    assert(text.id != detected.id && text.format.id == "text" && detected.format.id == "dlt", text.format.id);
    assert(f.logs.openAttachedLog(parent, 0, "text", taskA).id == text.id, "asked so again: the same log");
    assert(f.logs.openAttachedLog(parent, 0, null, taskA).id == detected.id);
}

@("SessionLogs.openAttachedLog: the logs told to the app and a log let go are named as files of a log, not by path")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.session_status : SessionLog;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = ToolFixture.make("open_attached_named");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage()));
    string[] told;
    f.logs.onChanged = (const(SessionLog)[] logs) nothrow {
        told = null;
        foreach (log; logs)
            told ~= log.path;
    };
    const opened = f.logs.openAttachedLog(parent, 0, null, taskA);
    assert(told.canFind("attachment 0 of log " ~ parent.to!string), told.to!string);
    f.logs.release(taskA, "a");
    const why = errorOf({ f.logs.info(opened.id.toInt); });
    assert(why.canFind("(attachment 0 of log " ~ parent.to!string ~ ")") && why.canFind("openLogById("
        ~ parent.to!string ~ ").openAttachment(0)") && !why.canFind("by its path"), why);
}
