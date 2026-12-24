//! InvestigationLogs: the logs the investigations of an MCP server hold, of every client (docs/stories/scripts.md, the plan of
//! investigations, stage 3), held in the document store while an investigation holds them, known to the model by the
//! ids of their documents. The store lives on one thread (the window's, or the core's own without a window): every call
//! to it goes through a StoreThread (mcp/store_thread), and only holding and short reads run there; the files are
//! resolved here. A program of an investigation opens a file (open) or takes a document by its id (take): a log of
//! another investigation, or the document of a tab of the user while the user shares the state of the app
//! (mcp/app_state), or opens a file sent in a log of the server as a log (openAttachedLog: a copy of it written by
//! mcp/attachment_files, the log knowing where it came from, AttachedFrom); nothing is taken otherwise. A log
//! is held until every investigation that holds it is closed (release) or lets it go alone (releaseOne, close_log);
//! both called by mcp/investigations alone, once no run of the investigation goes on: none opens or takes a log after,
//! which nothing here checks; sharing tells the model what the user has open, not which documents an investigation may
//! keep, so sharing off lets nothing go; the copy of a file sent in a log goes with its log, unless a finding names it or a
//! tab still shows it. The tabs are read by mcp/user_tabs (userTabs), on the same store's thread; a log is looked at here
//! without holding it (look, for findings: one is added under the lock here, before the log can be let go). The files sent in a log are read of a log of the server only (attachments, openAttachments). Why an id
//! the model gives is no log of the server is what happened to it last (mcp/id_history, one object with the tabs: the
//! logs let go written here, the tabs shown there), said in the words of mcp/log_texts (pastText). The store's thread
//! is the server's (mcp/store_access), shared with the tabs too; the work makes all three and gives them here, and
//! the tabs know nothing of InvestigationLogs.
//! That a log was read anew is said once (renumberedSaid; the words are of mcp/log_texts).
module mcp.logs;

import core.time : Duration, MonoTime;
import domain.attachments : Attachment, AttachmentBytes;
import domain.document : Document, DocumentState;
import domain.document_id : DocumentId;
import domain.document_store : DocumentHold, DocumentStore;
import domain.index.record_store : RecordsLease;
import domain.format_request : FormatRequest;
import log_core.log_format : ChoiceOrigin, ColumnInfo, FormatChoice, FormatInfo;
import mcp.app_state : AppState, SharedTab;
import domain.attachment_kind : AttachmentKind;
import mcp.attachment_files : AttachmentFiles;
public import mcp.log_info : AttachedFrom, LogInfo, NoSuchLog, NotShared; // what the callers of InvestigationLogs get of it
import mcp.attachment_files : attachedName;
import mcp.log_texts : attachedText, noAttachmentText, pastText, sendingText;
import mcp.id_history : IdHistory;
import mcp.user_tabs : UserTabs;
import mcp.tool : ToolResult;
import mcp.tool_error : ToolError;
import mcp.store_access : StoreAccess, StoreRefusal, StoreRefused;
import mcp.store_thread : StoreThread;
import mcp.investigation_id : InvestigationId;
import log_core.stream_address : isStreamAddress, sourceStamp;
import utils.file_stamp : FileStamp, fileStamp;

//! Opens the document of a log file (throws for a file it can't open) in the format `choice`, from `origin`: what the
//! window opens files with too (`main()` gives both the same). MCP gives a format picked as (its id, picked), and
//! none as (unset, given): detected
alias OpenDocument = Document delegate(string path, FormatChoice choice, ChoiceOrigin origin);

//! A log the investigations of a server hold, as the user sees it (SharedWork.heldLogs)
struct HeldLog
{
    uint id;
    string path; // shown: of a file sent in a log, "attachment 4 of log 3" (its file is a copy in the temp folder)
    const(InvestigationId)[] owners; // the investigations that hold it
}

//! Of a document the store has (InvestigationLogs.numbering): what tells the numbers of a finding of it
struct Numbering
{
    uint generation;
    size_t firstRecord;
}

//! @brief The logs of a server. Thread-safe: the calls of a server run on threads of
//! their own. The store only through the StoreThread, its own lock held meanwhile, but for the
//! logs let go (closerOf: the calls of other clients would wait up to the budget each): the
//! store's thread calls nothing of it but closeAll() after refuse(), or it would wait for a
//! call waiting for it (docs/stories/mcp.md, «Потоки: правила»).
final class InvestigationLogs
{
    import core.sync.mutex : Mutex;
    import log_core.rule_filter : FilterSet;
    import utils.interval_set : Interval;

    private Mutex _lock; // over the logs of the server: every public call
    private DocumentStore _store;
    private StoreAccess _served; // the store's thread for the calls of the server, shared with the tabs
    private OpenDocument _open;
    private AttachmentFiles _files; // where openAttachedLog writes the copies; null: it opens none
    private bool delegate(string path) _namedByFinding; // the copy `path` stays though its log goes; null: none does
    private MonoTime delegate() _now;
    private Entry[] _logs; // in the order they were opened
    private UserTabs _tabs; // of the user: read there, taken here (take)
    // What happened last to an id the model may give that is no log of the server (noSuchLog): written here (let
    // go) and by the tabs (shown)
    private IdHistory _history;

    //! Told the logs of the server after each change, of the owners of one too, under its lock (to take a leaf lock
    //! only, SharedWork.held); null: none
    void delegate(const(HeldLog)[] logs) nothrow onChanged;

    //! Told under its lock each time an investigation takes a log (open, take, openAttachedLog), one it holds already
    //! too: what cancels a close_log waiting for a run of that investigation (Investigations.taken; a leaf lock only);
    //! null: none
    void delegate(InvestigationId investigation, uint log) nothrow onTaken;

    private static struct Entry
    {
        DocumentHold hold;
        string path;
        MonoTime openedAt;
        uint toldGeneration; // of the document as the answers told of it last (renumberedSaid): behind it, read anew since
        FileStamp stamp; // of the file when it was opened, or found read anew
        InvestigationId[] owners; // the investigations that hold it: never empty while it is a log of the server
        AttachedFrom from; // of a file sent in a log: where it came from; its path is of its copy (closerOf)
        uint stampedGeneration; // of the document `stamp` was taken for

        this(DocumentHold hold, string path, MonoTime openedAt, uint generation, FileStamp stamp,
            InvestigationId[] owners)
        {
            this.hold = hold;
            this.path = path;
            this.openedAt = openedAt;
            toldGeneration = generation;
            this.stamp = stamp;
            this.owners = owners;
            stampedGeneration = generation;
        }
    }

    //! @param served - the store's thread of the server, the one `tabs` reads the window on
    //! @param tabs - of the user, read here and taken (take)
    //! @param history - of the ids of the server, shared with `tabs`: the logs let go are written there
    //! @param files - where the files sent in logs opened as logs are written (openAttachedLog); null: none are. What is
    //!   left there its maker removes (closeAll doesn't)
    //! @param namedByFinding - whether a finding names the copy `path` of such a file, which stays then as its log goes
    //!   (Findings.namesFile); asked on the store's thread, not under the lock here; null: none does
    this(DocumentStore store, StoreAccess served, OpenDocument open, UserTabs tabs, IdHistory history,
        MonoTime delegate() now = null, AttachmentFiles files = null, bool delegate(string path) namedByFinding = null)
    {
        _store = store;
        _files = files;
        _namedByFinding = namedByFinding;
        _served = served;
        _open = open;
        _history = history;
        _tabs = tabs;
        _now = now !is null ? now : () => MonoTime.currTime;
        _lock = new Mutex;
    }

    //! @brief ditto, with a store's thread, tabs of `state` (null: none) and a history of their own: logs whose
    //! parts no one else is given (the tests)
    this(DocumentStore store, StoreThread thread, OpenDocument open, MonoTime delegate() now = null,
        AppState state = null, AttachmentFiles files = null, bool delegate(string path) namedByFinding = null)
    {
        auto served = new StoreAccess(thread);
        auto history = new IdHistory;
        this(store, served, open, new UserTabs(state, store, served, history), history, now, files,
            namedByFinding);
    }

    //! @brief The server stops: every call waiting for the store's thread, and every later one, is refused with a tool
    //! error at once (StoreAccess.refuse); closeAll still runs
    void refuse() nothrow @nogc
    {
        _served.refuse();
    }

    //! @brief Opens the log at `path` for the investigation `owner`, as asked: its format detected (`formatId` null),
    //!   or the
    //! format `formatId` picked (the variant and the encoding are the file's). A document the store has of the file
    //! read so already (a tab of the window, a log of another investigation; not one done for) is taken instead of
    //! reading the file again: what a program gets is the same either way. The log is held until every investigation
    //! that holds it is let go (release)
    //! @param owner - an investigation with a run going (Investigations.begin .. end): it is not let go meanwhile; not
    //!   checked here
    //! @param path - absolute and normalized: as a model's path is resolved
    //!   (mcp/tools/arguments.resolvePath); a file, or a file of an archive by its path in it
    //!   (utils/archive/archive_path), never a stream
    //! @param cancelled - checked while it waits for the store's thread, as of lease; the file being
    //!   read there is not stopped
    //! @throws ToolError if the file can't be opened, with why
    LogInfo open(string path, string formatId, InvestigationId owner, scope bool delegate() cancelled = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return openLocked(path, formatId, owner, cancelled);
    }

    // open, under the lock
    private LogInfo openLocked(string path, string formatId, InvestigationId owner, scope bool delegate() cancelled)
    {
        import std.file : exists, isDir;
        import utils.archive.archive : archiveKindAt, holdsFiles;
        import utils.archive.archive_path : archiveMemberPath, diskFileOf;
        import utils.tr_text : english, trTextOf;

        const request = FormatRequest.pick(formatId);
        if (const at = takeStored(path, request, owner, cancelled)) // read so already: read once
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
        _served.run({
            Document doc;
            bool stored;
            try
            {
                doc = _open(path, request.chosen, request.origin);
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
            throw new ToolError("can't open " ~ path ~ ": " ~ english(trTextOf(failure)));
        _logs ~= Entry(hold, path, _now(), generation, stamp, [owner]);
        tellTaken(owner, hold.docId.toInt);
        tellChanged();
        return infoOf(_logs[$ - 1]);
    }

    //! @brief Opens the file `file` sent in the log `parent` (a log of the server) as a log for the investigation
    //!   `owner`: its
    //! bytes as far as they came in turn written to a copy (AttachmentFiles), opened as open opens a
    //! file, its format detected (`formatId` null) or picked. The same file of the same reading of the parent (its
    //! generation) in the same format is one log: a later call, of this investigation or another, takes it, unless more
    //! of the file came since: that is another log, the one opened before stays as it was; another
    //! format is another log, as open opens a file in another format. The copy goes with the log (release),
    //! unless a finding names it or a tab still shows it (closerOf)
    //! @param owner - an investigation with a run going (Investigations.begin .. end): it is not let go meanwhile; not
    //!   checked here
    //! @param cancelled - stops the writing (nothing is left) and the waits for the store's thread
    //! @param opensAnew - called before the file is written for a log of its own, not when a log opened before is taken;
    //!   what it throws refuses the log; null: none
    //! @throws NoSuchLog if `parent` is no log of the server; StoreRefused if the store's thread didn't serve or the
    //!   call was cancelled (the writing too); ToolError if the file is not in it, is still sending, can't be read (its
    //!   start is not in the log), is an archive (told by its first bytes: it isn't written whole) or a log no format
    //!   reads, or the parent was read anew meanwhile
    LogInfo openAttachedLog(uint parent, size_t file, string formatId, InvestigationId owner,
        scope bool delegate() cancelled = null, scope void delegate() opensAnew = null)
    {
        import domain.attachment_kind : AttachmentKind, attachmentKindHead;
        import domain.attachments : AttachmentState;
        import std.exception : ErrnoException;
        import std.file : FileException;
        import std.format : format;
        import utils.tr_text : TrTextException;
        import utils.whole_file : WriteRefused;

        if (_files is null)
            throw new ToolError("this server opens no attachments");
        Attachment a;
        uint generation;
        string parentKey;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            Attachment[] list;
            const info = infoOf(_logs[indexOf(parent)], (Document doc) { list = doc.attachments(); }, cancelled);
            a = fileOf(list, file, info);
            if (a.state == AttachmentState.sending)
                throw new ToolError(sendingText(a, info));
            generation = info.generation;
            parentKey = info.fileKey;
            if (const at = attachedAt(DocumentId(parent), generation, a, formatId))
                return takeAttached(_logs[at - 1], owner, cancelled);
        }

        if (opensAnew !is null)
            opensAnew();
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
        catch (WriteRefused e) // before the reading's: it is a text for the user too
            throw new ToolError(format!"attachment %s of log %s can't be written to a file: %s"(file, parent, e.msg));
        catch (TrTextException e)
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
        if (const at = attachedAt(DocumentId(parent), generation, a, formatId)) // another run opened it meanwhile
        {
            _files.remove(path);
            return takeAttached(_logs[at - 1], owner, cancelled);
        }
        LogInfo opened;
        try
            opened = openLocked(path, formatId, owner, cancelled);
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
                    written, a.size, formatId.length ? formatId : null, a.inTurn, parentKey);
                opened.attachedFrom = entry.from;
            }
        tellChanged(); // named as a file of its log now
        return opened;
    }

    //! @brief The document `id` for the investigation `owner`, exactly that one: a log an investigation of the server
    //!   holds, or the
    //! document of a tab of the user while the user shares the state of the app. Held as open holds it
    //! @param owner - an investigation with a run going (Investigations.begin .. end): it is not let go meanwhile; not
    //!   checked here
    //! @throws NoSuchLog if it is neither, saying what happened to it
    LogInfo take(uint id, InvestigationId owner, scope bool delegate() cancelled = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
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

    //! @brief The investigation `owner` is closed: it holds no log any more. A log no other investigation holds is let
    //!   go: the store
    //! closes it unless another (a tab) holds it. Called by the one that closes investigations
    //! (mcp/investigations.Investigations) once no run of the investigation goes on: none of it opens or takes a log
    //! after, which nothing here checks. It may wait for the store's thread, out of its lock (closerOf)
    //! @param name - of the investigation, for what is said of its logs later
    //! @returns the logs let go, as they were last
    LogInfo[] release(InvestigationId owner, string name)
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        LogInfo[] gone;
        Closer[] closers;
        scope (exit)
            runClosers(closers); // out of the lock: they may wait for the store's thread
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach_reverse (i, ref entry; _logs)
        {
            const at = entry.owners.countUntil(owner);
            if (at < 0)
                continue;
            entry.owners = entry.owners.remove(at);
            if (entry.owners.length)
                continue;
            gone = LogInfo(entry.hold.docId, entry.path) ~ gone; // its id and path alone: infoOf would ask the store
            closers ~= closerOf(entry);
            _history.released(entry.hold.docId.toInt, name, entry.path, entry.from);
            _logs = _logs.remove(i);
        }
        tellChanged();
        return gone;
    }

    //! @brief The investigation `owner` lets the log `id` go (close_log): its hold alone. A log no other investigation
    //!   holds is let go,
    //! as release lets it go: the store closes it unless another (a tab) holds it. A log the server no longer has, or
    //! one the investigation doesn't hold, is left as it is: whether it holds it the caller asks first (info), and a
    //! log let go later (Investigations.end, a run ending) may be gone by then. It may wait for the store's thread,
    //! out of its lock (closerOf)
    //! @param investigationName - of `owner`, for what is said of the log later
    //! @returns true if the log was let go: no investigation holds it any more
    bool releaseOne(InvestigationId owner, uint id, string investigationName)
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        Closer[] closers;
        scope (exit)
            runClosers(closers); // out of the lock: it may wait for the store's thread
        _lock.lock();
        scope (exit)
            _lock.unlock();
        const i = _logs.countUntil!(e => e.hold.docId.toInt == id);
        if (i < 0)
            return false;
        auto entry = &_logs[i];
        const at = entry.owners.countUntil(owner);
        if (at < 0)
            return false;
        entry.owners = entry.owners.remove(at);
        if (entry.owners.length)
        {
            tellChanged();
            return false;
        }
        closers ~= closerOf(*entry);
        _history.closed(id, investigationName, entry.path, entry.from);
        _logs = _logs.remove(i);
        tellChanged();
        return true;
    }

    //! @returns the log `id` of the server now
    //! @throws ToolError if the server has no such log, naming those it has
    //! @param cancelled - as of lease
    LogInfo info(uint id, scope bool delegate() cancelled = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return infoOf(_logs[indexOf(id)], null, cancelled);
    }

    //! @returns a lease of the records of the log `id` loaded so far, to read on this thread: let it go (a scope,
    //!   destroy()) once read; `info`, the log at the same moment (`info.state` tells of the records leased). The
    //!   lease has what of the time summary of the log is built (a file's passes build it as they load); a later one,
    //!   more
    //! @throws ToolError if the server has no such log
    //! @param cancelled - checked while it waits for the store's thread: once true, it stops
    //!   waiting (StoreRefused, cancelled); null: never
    RecordsLease lease(uint id, out LogInfo info, scope bool delegate() cancelled = null)
    {
        RecordsLease lease;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        info = infoOf(_logs[indexOf(id)], (Document doc) { lease = doc.leaseRecords(); }, cancelled);
        return lease;
    }

    //! @returns the log `id` now without holding it: a log of the server, or the document of a tab of the user
    //!   while the user shares the state of the app (a finding of a tab no investigation opened). Its stamp is of its
    //!   file now; `renumbered` is false for a tab
    //! @param underLock - called with it on this thread before a log of the server can be let go: a finding it adds
    //!   keeps the copy of a file sent in a log (closerOf). Every call of the server waits meanwhile: short, it takes a leaf
    //!   lock only and calls neither the store nor the logs; what it throws goes out. The document of a tab no
    //!   investigation holds may close meanwhile. null: nothing
    //! @throws NoSuchLog if it is neither; StoreRefused if the store's thread didn't serve: `underLock` isn't called then
    LogInfo look(uint id, scope void delegate(in LogInfo info) underLock = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto info = onLooked(id, (Document doc) {});
        if (underLock !is null)
            underLock(info);
        return info;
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
        _served.run({
            foreach (id; ids)
            {
                const docId = DocumentId(id);
                if (_store.isOpen(docId))
                    found[id] = Numbering(_store.generation(docId), _store.doc(docId).state.firstRecord);
            }
        });
        return found;
    }

    //! @returns the files sent in the log `id` of the server found so far (Document.attachments; none of a format
    //!   that carries none), and the log at the same moment
    //! @param cancelled - stops the wait for the store's thread (StoreRefused); null: never
    //! @throws NoSuchLog if the server has no such log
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
    //!   its TrTextException). close() each once read. `info`: the log then (its generation: the reading the ids are of)
    //! @param cancelled - stops the wait for the store's thread (StoreRefused); null: never
    //! @throws NoSuchLog if the server has no log `id`
    AttachmentBytes[] openAttachments(uint id, const(size_t)[] files, out string[] refusals, out LogInfo info,
        scope bool delegate() cancelled = null)
    {
        import utils.tr_text : TrTextException;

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
                catch (TrTextException e)
                    why[i] = e.msg;
            }
        }, cancelled);
        refusals = why;
        return opened;
    }

    //! @returns the logs of the server, in the order they were opened, each with the investigations that hold it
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

    //! @brief Lets every log of the server go: the server stops. The copies findings name stay (closerOf), those
    //! a tab shows too: the maker of the AttachmentFiles removes them at its end
    void closeAll()
    {
        Closer[] closers;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            foreach (ref entry; _logs)
            {
                closers ~= closerOf(entry);
                _history.ended(entry.hold.docId.toInt);
            }
            _logs = null;
            tellChanged();
        }
        runClosers(closers); // out of the lock: they may wait for the store's thread
    }

    version (unittest)
    {
        //! @brief Lets the log `id` go whoever holds it, as the end of the server does: a test of what is said of
        //! a value of a log gone (no investigation lets a log go while it holds a value of it)
        void letGoForTest(uint id)
        {
            import std.algorithm.mutation : remove;

            Closer[] closers;
            scope (exit)
                runClosers(closers);
            _lock.lock();
            scope (exit)
                _lock.unlock();
            const at = indexOf(id);
            closers ~= closerOf(_logs[at]);
            _history.ended(id);
            _logs = _logs.remove(at);
            tellChanged();
        }
    }

    //! An answer said that the log of `info` was read anew (log_texts.markRenumbered), if it was: a later one doesn't say
    //! it again (LogInfo.renumbered)
    void renumberedSaid(in LogInfo info)
    {
        if (!info.renumbered)
            return;
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (ref entry; _logs)
            if (entry.hold.docId == info.id && info.generation > entry.toldGeneration)
                entry.toldGeneration = info.generation;
    }

    //! @returns the tabs of the user, as the server reads them
    UserTabs userTabs()
    {
        return _tabs;
    }

    // Under the lock: 1 + the index in _logs of the log of the file `a` of `parent` read as of `generation`, in
    // the format `formatId` (null: detected); 0 if none, or if more packets of the file came since it was written
    private size_t attachedAt(DocumentId parent, uint generation, in Attachment a, string formatId)
    {
        foreach (i, ref entry; _logs)
            if (entry.from.isSet && entry.from.parent == parent && entry.from.generation == generation
                && entry.from.file == a.id && entry.from.format == (formatId.length ? formatId : null)
                && entry.from.inTurn >= a.inTurn)
                return i + 1;
        return 0;
    }

    // Under the lock: the log `entry` of a file sent in a log (attachedAt) for `owner`, as it was opened
    private LogInfo takeAttached(ref Entry entry, InvestigationId owner, scope bool delegate() cancelled)
    {
        addOwner(entry, owner);
        return infoOf(entry, null, cancelled);
    }

    // The refusal of a file that is an archive
    private static ToolError archiveRefused(size_t file, uint parent, in AttachmentKind kind)
    {
        import std.format : format;

        return new ToolError(format!"attachment %s of log %s is an archive (%s): it can't be opened as a log"(file,
            parent, kind.kind));
    }

    // The file `file` of the files `list` of the log of `info`
    private static Attachment fileOf(Attachment[] list, size_t file, in LogInfo info)
    {
        const first = list.length ? list[0].id : 0;
        if (file < first || file - first >= list.length)
            throw new ToolError(noAttachmentText(file, info, first, list.length));
        return list[file - first];
    }

    // Under the lock: `owner` holds `entry`, told to onTaken (held already too), and to onChanged if it didn't
    private void addOwner(ref Entry entry, InvestigationId owner)
    {
        import std.algorithm.searching : canFind;

        if (!entry.owners.canFind(owner))
        {
            entry.owners ~= owner;
            tellChanged();
        }
        tellTaken(owner, entry.hold.docId.toInt);
    }

    // Under the lock: `owner` took the log `id`, to onTaken
    private void tellTaken(InvestigationId owner, uint id) nothrow
    {
        if (onTaken !is null)
            onTaken(owner, id);
    }

    // Under the lock: holds for `owner` the document the store has of the file `path` read as `request` asks
    // (FormatRequest.readBy), one that may be taken
    // (DocumentState.mayBeTaken: not done for, its source not lost); a log of the server already
    // gets the owner. A stream is no file to open
    // @returns 1 + the index in _logs of the log taken; 0 if none is read so
    private size_t takeStored(string path, FormatRequest request, InvestigationId owner, scope bool delegate() cancelled)
    {
        if (isStreamAddress(path))
            return 0;
        DocumentId id;
        _served.run({
            id = _store.findBySourcePath(path, (DocumentId found) {
                auto doc = _store.doc(found);
                return doc.state.mayBeTaken && request.readBy(doc.knownFormat);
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
        _served.run({
            hold = _store.hold(id);
            if (hold.isValid)
                generation = _store.generation(id);
        }, cancelled);
        if (!hold.isValid)
            return 0;
        _logs ~= Entry(hold, path, _now(), generation, sourceStamp(path), [owner]);
        tellTaken(owner, hold.docId.toInt);
        tellChanged();
        return _logs.length;
    }

    // Under the lock, while shared: holds for `owner` the document of the tab of the log `id`, added to the logs of
    // the server; false if there is none
    private bool takeTab(uint id, InvestigationId owner, scope bool delegate() cancelled)
    {
        if (!_tabs.sharing)
            return false;
        SharedTab found;
        bool taken;
        DocumentHold hold;
        uint generation;
        _served.run({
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
        tellTaken(owner, hold.docId.toInt);
        tellChanged();
        return true;
    }

    // Under the lock: runs `work` on the store's thread with the document of the log `id`: a log of the server, or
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
            _served.run({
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

    // What lets the hold of a log go for good, run by runClosers
    private alias Closer = void delegate() nothrow;

    // @returns what lets the hold of `entry` go for good: the server has it no more. The caller takes it out of _logs
    // under the lock and runs it after (runClosers): it waits for the store's thread, and the calls of the
    // other clients would wait for the lock all that time.
    // An error of a document as it closes is swallowed, now or later: nobody is left to tell, and the caller's answer
    // and the logs it lets go after this one are not to be lost to it
    // The copy of a file sent in a log is removed with its log, unless the store has another document of it then (a tab
    // shows it, reopened as another format say) or a finding names it: asked once, as the closer runs, maybe later than the
    // log was let go. One that stays here stays till the end of its folder's owner: nothing removes it as the tab closes or
    // the finding is removed
    // `entry` is read only
    private Closer closerOf(const ref Entry entry)
    {
        auto hold = entry.hold;
        const file = entry.from.isSet ? entry.path : null;
        auto files = _files;
        auto named = _namedByFinding;

        void close() nothrow
        {
            try
            {
                _store.release(hold);
                if (file.length == 0)
                    return;
                foreach (path; files.spellings(file)) // a tab may be opened by either, a finding is of what it shows
                    if (_store.findBySourcePath(path).isValid || (named !is null && named(path)))
                        return;
                files.remove(file);
            }
            catch (Exception)
            {
            }
        }

        return &close;
    }

    // Runs each of `closers` (closerOf) on the store's thread: now, if it takes them in time (a wait up to the budget
    // of StoreThread.run each); else (a modal loop of the window, a server that restarts or stops) once it has the
    // time. Out of the lock
    private void runClosers(Closer[] closers)
    {
        foreach (close; closers)
            _served.runOrLater(close);
    }

    // The logs now to onChanged; under the lock
    private void tellChanged() nothrow
    {
        if (onChanged is null)
            return;
        HeldLog[] logs;
        foreach (ref entry; _logs)
        {
            string name = entry.path;
            if (entry.from.isSet) // a file of a log: named so, not by the file it was written to
                try
                    name = attachedText(entry.from);
                catch (Exception)
                {
                }
            logs ~= HeldLog(entry.hold.docId.toInt, name, entry.owners.dup);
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

    // Under the lock: what is said of the id `id` that is no log of the server
    private NoSuchLog noSuchLog(uint id)
    {
        import std.algorithm.iteration : map;
        import std.format : format;

        if (const past = pastText(id, _history.last(id), _tabs.sharing))
            return new NoSuchLog(id, past);
        if (_tabs.canShare && !_tabs.sharing) // a tab the model saw elsewhere, or guessed: it cannot be told apart
        {
            import mcp.app_state : askToShare;

            return new NoSuchLog(id, format!("no log with id %s among the logs of the investigations%s; the user's tabs are not "
                ~ "shared with you now: to take one by its id, %s")(id, _logs.length ? format!" (%-(%s, %))"(
                _logs.map!(e => e.hold.docId.toInt)) : "", askToShare));
        }
        if (_logs.length == 0)
            return new NoSuchLog(id, format!"no log with id %s: a program opens one with openLog, or takes a tab of the user with openLogById (list_tabs)"(id));
        return new NoSuchLog(id, format!"no log with id %s; logs of the investigations: %-(%s, %)"(id,
            _logs.map!(e => e.hold.docId.toInt)));
    }

    // A snapshot of the log: its document read on the store's thread. One found read anew has the stamp of its file
    // taken anew, kept in `entry`
    private LogInfo infoOf(ref Entry entry, scope void delegate(Document) alsoThere = null,
        scope bool delegate() cancelled = null)
    {
        auto info = LogInfo(entry.hold.docId, entry.path);
        _served.run({
            auto doc = _store.doc(entry.hold.docId);
            if (alsoThere !is null)
                alsoThere(doc); // first: the state then counts what it took
            info.format = doc.formatInfo;
            info.choice = doc.formatChoice;
            info.columns = doc.columns;
            info.state = doc.state;
            info.generation = _store.generation(entry.hold.docId);
        }, cancelled);
        if (info.generation != entry.stampedGeneration) // read anew: its numbers are of the file as it is now
        {
            entry.stamp = sourceStamp(entry.path);
            entry.stampedGeneration = info.generation;
        }
        info.stamp = entry.stamp;
        info.elapsed = _now() - entry.openedAt;
        info.renumbered = info.generation != entry.toldGeneration;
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

    //! Appends `text` to the file at `path` a document holds open: std.file.append shares it with
    //! nobody on Windows
    private void appendTo(string path, string text)
    {
        import std.stdio : File;

        File(path, "ab").rawWrite(text);
    }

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

    private InvestigationLogs testLogs(DocumentStore store, MonoTime delegate() now = null)
    {
        return new InvestigationLogs(store, new DirectStoreThread,
            (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin),
            now);
    }

    // Pumps the events of the store until the log `id` is loaded
    private LogInfo loaded(DocumentStore store, InvestigationLogs logs, uint id)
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
        import mcp.tool : ToolResult;
        import mcp.tool_error : ToolError;
        import std.exception : collectException;

        auto e = collectException!ToolError(call());
        return e is null ? null : e.msg;
    }
}

version (unittest)
{
    private enum InvestigationId investigationA = InvestigationId(1), investigationB = InvestigationId(2);

    // A test log in the window's tab: held by the store as a tab holds it, read in `choice` (unset: detected)
    private DocumentHold tabOf(DocumentStore store, string path, FormatChoice choice = FormatChoice.init)
    {
        import domain.log_document : LogDocument;

        return store.add(new LogDocument(path, choice, choice.isSet ? ChoiceOrigin.picked : ChoiceOrigin.given), path);
    }

    private InvestigationLogs sharedLogs(DocumentStore store, AppState state)
    {
        return new InvestigationLogs(store, new DirectStoreThread, (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o),
            null, state);
    }
}

@("InvestigationLogs: a log opened is held for its investigation and listed, with its format, columns, state and owners")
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

    const opened = logs.open(path, null, investigationA);
    assert(opened.id.isValid && opened.path == path && opened.owners == [investigationA]);
    assert(store.holders(opened.id) == 1 && store.sourcePath(opened.id) == path);
    assert(opened.format.id.length && opened.columns.length);
    assert(opened.choice.id == opened.format.id, "the format it was read in, detected");
    assert(opened.stamp == fileStamp(path) && opened.stamp.exists, "the file as it was opened");

    const info = loaded(store, logs, opened.id.toInt);
    assert(info.state.loaded && info.state.records == 100);
    {
        import std.stdio : File;

        // Written on as a logger writes, the log open: std.file.write would want the file alone (Windows)
        auto file = File(path, "a");
        file.write("changed\n");
        file.close();
        assert(fileStamp(path) != opened.stamp, "the file changed");
        assert(logs.info(opened.id.toInt).stamp == opened.stamp, "as it was opened, not now");
    }
    assert(logs.list.length == 1 && logs.list[0].id == opened.id);
}

@("InvestigationLogs: one document of a file for every investigation that opens it; let go when the last investigation is released")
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

    const first = logs.open(path, null, investigationA);
    assert(logs.open(path, null, investigationA).id == first.id && store.holders(first.id) == 1);
    const again = logs.open(path, null, investigationB);
    assert(again.id == first.id && again.owners == [investigationA, investigationB] && store.holders(first.id) == 1);

    assert(logs.release(investigationA, "a").length == 0, "investigation b holds it still");
    assert(store.isOpen(first.id) && logs.list[0].owners == [investigationB]);
    const gone = logs.release(investigationB, "b");
    assert(gone.length == 1 && gone[0].id == first.id && gone[0].path == path);
    assert(!store.isOpen(first.id) && logs.list.length == 0);
    const third = logs.open(path, null, InvestigationId(3));
    assert(third.id != first.id, "read anew");
}

@("InvestigationLogs: the logs let go wait for the store's thread out of the lock: the calls of other clients don't wait for them")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import domain.log_document : LogDocument;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    // The store's thread: as the work of a log let go waits for it, another thread calls the logs
    static final class Probing : StoreThread
    {
        InvestigationLogs logs; // set: each work probes
        bool othersWaited;
        Thread[] probes;

        void run(scope void delegate() work, scope bool delegate() refused = null)
        {
            if (logs !is null)
            {
                shared bool done;
                auto probe = new Thread({ logs.release(InvestigationId(9), "none"); atomicStore(done, true); });
                probe.start();
                probes ~= probe;
                const until = MonoTime.currTime + 2.seconds;
                while (!atomicLoad(done) && MonoTime.currTime < until)
                    Thread.sleep(1.msecs);
                othersWaited = othersWaited || !atomicLoad(done);
            }
            work();
        }

        void later(void delegate() nothrow work) nothrow
        {
            work();
        }
    }

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new Probing;
    auto logs = new InvestigationLogs(store, thread,
        (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new LogDocument(p, c, o));
    const path = writeTextLog("probe.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const a = logs.open(path, null, investigationA);
    const b = logs.open(writeTextLog("probe2.log", 10), null, investigationB); // in the same folder
    thread.logs = logs;
    logs.release(investigationA, "a");
    logs.releaseOne(investigationB, b.id.toInt, "b");
    thread.logs = null;
    foreach (probe; thread.probes)
        probe.join();
    assert(thread.probes.length >= 2 && !thread.othersWaited, "the lock is free while the store's thread is waited for");
    assert(!store.isOpen(a.id) && !store.isOpen(b.id), "let go all the same");
}

@("InvestigationLogs.releaseOne: an investigation lets one log go, its others kept; another investigation's hold keeps it; one not held or gone is left")
unittest
{
    import mcp.tool_testing : errorOf;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const big = writeTextLog("big.log", 10);
    const small = writeTextLog("small.log", 10); // in the same folder
    scope (exit)
        rmdirRecurse(big.dirName);

    const one = logs.open(big, null, investigationA);
    const other = logs.open(small, null, investigationA);
    assert(logs.releaseOne(investigationA, one.id.toInt, "boot"), "its only investigation let it go");
    assert(!store.isOpen(one.id) && logs.list.length == 1 && logs.list[0].id == other.id, "the other log is kept");
    const why = errorOf({ logs.info(one.id.toInt); });
    assert(why.canFind("log " ~ one.id.toString) && why.canFind("close_log") && why.canFind(`"boot"`) && why.canFind("path"),
        why);

    const shared_ = logs.open(big, null, investigationA);
    logs.open(big, null, investigationB);
    assert(!logs.releaseOne(investigationA, shared_.id.toInt, "boot") && store.isOpen(shared_.id), "investigation b holds it still");
    assert(logs.info(shared_.id.toInt).owners == [investigationB]);
    assert(!logs.releaseOne(investigationA, shared_.id.toInt, "boot") && logs.info(shared_.id.toInt).owners == [investigationB],
        "one it doesn't hold: nothing done");
    assert(!logs.releaseOne(investigationA, one.id.toInt, "boot"), "one gone already: nothing done, nothing thrown");
}

@("InvestigationLogs.onTaken: told each time an investigation takes a log, by its path or its id, one it holds already too")
unittest
{
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("taken.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    string[] told;
    logs.onTaken = (InvestigationId investigation, uint log) nothrow {
        try
            told ~= investigation.id.to!string ~ ":" ~ log.to!string;
        catch (Exception)
        {
        }
    };
    const opened = logs.open(path, null, investigationA);
    const id = opened.id.toInt.to!string;
    logs.open(path, null, investigationA); // held already: taken again
    logs.take(opened.id.toInt, investigationB);
    assert(told == [investigationA.id.to!string ~ ":" ~ id, investigationA.id.to!string ~ ":" ~ id, investigationB.id.to!string ~ ":" ~ id],
        told.to!string);
}

@("InvestigationLogs.releaseOne: a log let go keeps its tab's own hold")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("d.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);

    const opened = logs.open(path, null, investigationA);
    const tab = store.hold(opened.id); // a tab of the window took it too
    assert(logs.releaseOne(investigationA, opened.id.toInt, "boot"), "no investigation holds it");
    assert(store.isOpen(opened.id) && store.holders(opened.id) == 1 && logs.list.length == 0);
    store.release(tab);
}

@("InvestigationLogs: a log let go keeps its tab's own hold")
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

    const opened = logs.open(path, null, investigationA);
    const tab = store.hold(opened.id); // a tab of the window took it too
    logs.release(investigationA, "a");
    assert(store.isOpen(opened.id) && store.holders(opened.id) == 1);
    store.release(tab);
    assert(!store.isOpen(opened.id));
}

@("InvestigationLogs: unknown and let go ids, missing files, folders and streams are refused with a reason")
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

    const none = errorOf(() { logs.info(7); });
    assert(none.canFind("id 7") && none.canFind("openLog") && none.canFind("list_tabs"), "none yet, how to get one: " ~ none);
    const opened = logs.open(path, null, investigationA);
    const id = opened.id.toInt;
    assert(errorOf(() { logs.info(id + 5); }).canFind("logs of the investigations: " ~ opened.id.toString));
    assert(errorOf(() { logs.take(id + 5, investigationB); }).canFind("no log with id"), "no tab is shared: nothing to take");
    logs.release(investigationA, "boot");
    const gone = errorOf(() { logs.info(id); });
    assert(gone.canFind("log " ~ opened.id.toString) && gone.canFind(`"boot"`) && !gone.canFind("close_log")
        && gone.canFind("path"), "let go as its investigation closed: " ~ gone);

    assert(errorOf(() { logs.open(buildPath(path.dirName, "none.log"), null, investigationB); }).canFind("no file"));
    assert(errorOf(() { logs.open(path.dirName, null, investigationB); }).canFind("folder"));
    assert(errorOf(() { logs.open("tcp://127.0.0.1:3490", null, investigationB); }).canFind("no file"),
        "a stream is no file to open");
}

@("InvestigationLogs: a log in an archive is opened by its path in it, stamped by the archive; the archive itself is refused, a file not in it fails to load")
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
    const opened = logs.open(member, null, investigationA);
    assert(opened.path == member && store.sourcePath(opened.id) == member);
    assert(opened.stamp == fileStamp(zip) && opened.stamp.exists, "the archive as it was opened");

    { // found only as it is unpacked: the load fails with why, as in the window
        import core.thread : Thread;
        import core.time : msecs;

        const missing = logs.open(archiveMemberPath(zip, "none.log"), null, investigationA);
        const deadline = MonoTime.currTime + 3000.msecs;
        while (logs.info(missing.id.toInt).state.error.empty && MonoTime.currTime < deadline)
        {
            store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
        assert(!logs.info(missing.id.toInt).state.error.empty, "the load failed");
    }
    const ofArchive = errorOf(() { logs.open(zip, null, investigationA); });
    assert(ofArchive.canFind("is an archive") && ofArchive.canFind(archiveMemberPath(zip, "dir/trace.dlt")), ofArchive);
}

@("InvestigationLogs: closeAll lets every log go; elapsed counts from the opening")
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

    const first = logs.open(a, null, investigationA);
    clock += 5.seconds;
    assert(logs.info(first.id.toInt).elapsed == 5.seconds);
    const second = logs.open(b, null, investigationB);
    logs.closeAll();
    assert(!store.isOpen(first.id) && !store.isOpen(second.id) && logs.list.length == 0);
    assert(errorOf(() { logs.info(first.id.toInt); }).canFind("the server stopped"));
}

@("InvestigationLogs: a file the format can't open is refused with why")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = new InvestigationLogs(store, new DirectStoreThread, (string path, FormatChoice choice, ChoiceOrigin origin) {
        throw new Exception("not a log");
        return Document.init;
    });
    const path = writeTextLog("g.log", 1);
    scope (exit)
        rmdirRecurse(path.dirName);

    const refused = errorOf(() { logs.open(path, null, investigationA); });
    assert(refused.canFind(path) && refused.canFind("not a log"), refused);
    assert(logs.list.length == 0);
}

@("InvestigationLogs.open: a format picked opens the file in it, by its id: the variant and the encoding are the file's; one there is none of is refused")
unittest
{
    import formats.dlt.format : DltDetector;
    import formats.dlt.testing_utils : BuildV1;
    import log_core.text_encoding : TextEncoding;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath, dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("picked.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);

    const text = logs.open(path, "text", investigationA);
    assert(text.format.id == "text" && !store.doc(text.id).knownFormat.detected);
    const dlt = logs.open(path, "dlt", investigationA);
    assert(dlt.format.id == "dlt" && dlt.id != text.id, "picked as the window does: no other format stands in");

    BuildV1 record;
    record.storage = false;
    const bare = buildPath(path.dirName, "picked.dlt");
    write(bare, record.bytes());
    assert(logs.open(bare, "dlt", investigationA).choice.variant == DltDetector.Variant.noStorageHeader,
        "the variant the file has");
    const wide = buildPath(path.dirName, "picked_utf16.log");
    write(wide, cast(const(ubyte)[]) "\xFF\xFEo\0n\0e\0\n\0");
    assert(logs.open(wide, "text", investigationA).choice.encoding == TextEncoding.utf16le, "the encoding the file has");
    assert(errorOf(() { logs.open(path, "nope", investigationA); }).canFind("can't open " ~ path));
}

@("InvestigationLogs.open: a log more lines tell a better format of is not taken as it is shown, but detected anew")
unittest
{
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import domain.log_document : LogDocument;
    import std.array : replicate;
    import std.file : rmdirRecurse, write;
    import std.path : dirName;

    enum line = "2026-01-01 10:00:00 INFO [net] a line\n";
    const path = writeTextLog("outdone.log", 1);
    scope (exit)
        rmdirRecurse(path.dirName);
    write(path, line);
    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    auto shown = new LogDocument(path); // a tab
    const tab = store.add(shown, path);
    appendTo(path, line.replicate(40));
    const deadline = MonoTime.currTime + 5.seconds;
    while (!shown.knownFormat.outdone && MonoTime.currTime < deadline)
    {
        store.dispatchEvents();
        Thread.sleep(5.msecs);
    }
    assert(shown.knownFormat.outdone && shown.formatChoice.id == "text");

    const opened = logs.open(path, null, investigationA);
    assert(opened.id != tab.docId && opened.format.id == "custom-text");
}

@("InvestigationLogs.open: custom text asked by its id is not a log held without the columns its lines tell by now")
unittest
{
    import domain.first_bytes : FirstBytes;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import std.array : replicate;
    import std.file : rmdirRecurse, write;
    import std.path : dirName;

    enum line = "2026-01-01 10:00:00 INFO [net] a line\n";
    const path = writeTextLog("asked.log", 1);
    scope (exit)
        rmdirRecurse(path.dirName);
    write(path, "");
    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const first = logs.open(path, "custom-text", investigationA);
    void waitFor(scope bool delegate() done)
    {
        const deadline = MonoTime.currTime + 5.seconds;
        while (!done() && MonoTime.currTime < deadline)
        {
            store.dispatchEvents();
            Thread.sleep(5.msecs);
        }
    }

    appendTo(path, line[0 .. $ - 1] ~ "e".replicate(FirstBytes.detectBytes) ~ "\n"); // enough bytes to look at them, one line
    waitFor(() => store.doc(first.id).messageCount == 1);
    appendTo(path, line.replicate(40));
    waitFor(() => store.doc(first.id).knownFormat.outdone);
    assert(store.doc(first.id).knownFormat.outdone && !store.doc(first.id).formatChoice.lineTemplate.length);

    const anew = logs.open(path, "custom-text", investigationA);
    assert(anew.id != first.id && store.doc(anew.id).formatChoice.lineTemplate.length);
}

@("InvestigationLogs: a log read anew is said until an answer says it, with the generation of its document")
unittest
{
    import mcp.log_texts : markRenumbered, renumberedNote;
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

    const opened = logs.open(path, null, investigationA);
    assert(!opened.renumbered && opened.generation == store.generation(opened.id) && renumberedNote(opened) is null);
    auto old = store.replace(opened.id, new LogDocument(path, FormatChoice.init)); // reopened: Retry
    destroy(old);
    const anew = logs.info(opened.id.toInt);
    assert(anew.renumbered && anew.generation == opened.generation + 1);
    assert(logs.info(opened.id.toInt).renumbered, "not said yet: a failed call doesn't say it");
    auto answer = ToolResult("Answer", JSONValue(["log": 1]));
    markRenumbered(answer, anew);
    logs.renumberedSaid(anew);
    assert(answer.text.canFind("Answer\nNote: log ") && answer.text.canFind("read anew") && answer.structured["renumbered"].boolean);
    assert(answer.structured["notes"].array.length == 1 && answer.structured["notes"][0].str.canFind("read anew"));
    assert(!logs.info(opened.id.toInt).renumbered, "said once");
    auto later = ToolResult("Later", JSONValue(["log": 1]));
    markRenumbered(later, logs.info(opened.id.toInt));
    assert(later.text == "Later" && "renumbered" !in later.structured.object);
}

version (unittest)
{
    // A store thread the test makes refuse: run on the spot otherwise
    private final class RefusingStoreThread : StoreThread
    {
        import mcp.store_thread : StoreStopping, StoreUnavailable;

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

@("InvestigationLogs: a store that refuses is a tool error, and the logs stay as they were")
unittest
{
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new RefusingStoreThread;
    auto logs = new InvestigationLogs(store, thread,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("refused.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);

    thread.refusing = true;
    assert(errorOf(() { logs.open(path, null, investigationA); }).canFind("busy"));
    thread.refusing = false;
    assert(logs.list.length == 0, "not opened");
    const id = logs.open(path, null, investigationA).id;
    thread.refusing = true;
    assert(errorOf(() { logs.info(id.toInt); }).canFind("busy"));
    thread.refusing = false;
    assert(logs.list.length == 1 && store.holders(id) == 1, "still held");
}

@("InvestigationLogs.refuse: a call waiting for the store thread is refused at once, closeAll still runs")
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
    auto logs = new InvestigationLogs(store, queue,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const first = writeTextLog("first.log", 3);
    const second = writeTextLog("second.log", 3);
    scope (exit)
        rmdirRecurse(first.dirName);
    logs.open(first, null, investigationA);

    string error;
    shared bool done;
    auto call = new Thread({
        error = errorOf(() { logs.open(second, null, investigationA); });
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

@("InvestigationLogs: a log it hasn't is NoSuchLog; a store that didn't serve is StoreRefused, saying why")
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.exception : collectException;
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new RefusingStoreThread;
    auto logs = new InvestigationLogs(store, thread,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("typed.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    auto none = collectException!NoSuchLog(logs.info(7));
    assert(none !is null && none.log == 7, "no log at all");
    const id = logs.open(path, null, investigationA).id.toInt;
    logs.release(investigationA, "boot");
    none = collectException!NoSuchLog(logs.info(id));
    assert(none !is null && none.log == id && none.msg.canFind("log " ~ id.to!string) && none.msg.canFind(`"boot"`)
        && !none.msg.canFind("close_log") && none.msg.canFind("path"), none is null ? "found" : none.msg);

    const again = logs.open(path, null, investigationB).id.toInt;
    LogInfo info;
    thread.busyTimes = 1;
    auto refused = collectException!StoreRefused(logs.lease(again, info));
    assert(refused !is null && refused.why == StoreRefusal.busy, "busy");
    logs.refuse();
    thread.refusing = true;
    refused = collectException!StoreRefused(logs.lease(again, info, () => true));
    assert(refused !is null && refused.why == StoreRefusal.stopping, "the session ends: that first");
    logs.closeAll();
}

@("InvestigationLogs.lease: a call cancelled while it waits for the store's thread is refused at once")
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
    auto logs = new InvestigationLogs(store, queue,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("cancelled.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = logs.open(path, null, investigationA).id.toInt;

    shared bool cancel, done;
    StoreRefusal why = StoreRefusal.busy;
    bool leased;
    auto call = new Thread({
        LogInfo info;
        try
        {
            logs.lease(id, info, () => atomicLoad(cancel));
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

@("InvestigationLogs: closeAll and release with a busy store, a stopping one too, let the logs go once it has the time")
unittest
{
    import std.file : rmdirRecurse;
    import std.path : dirName;

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto thread = new RefusingStoreThread;
    auto logs = new InvestigationLogs(store, thread,
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const path = writeTextLog("busy.log", 3);
    scope (exit)
        rmdirRecurse(path.dirName);
    const id = logs.open(path, null, investigationA).id;
    thread.busyTimes = 1;
    logs.closeAll();
    thread.runLater();
    assert(!store.isOpen(id) && logs.list.length == 0, "let go once the store took it");

    const again = logs.open(path, null, investigationA).id;
    thread.stopping = true;
    logs.closeAll(); // no throw
    thread.stopping = false;
    assert(logs.list.length == 0);
    thread.runLater(); // the store goes on though its thread refused (the server restarted)
    assert(!store.isOpen(again));

    const third = logs.open(path, null, investigationB).id;
    thread.busyTimes = 1;
    assert(logs.release(investigationB, "b").length == 1 && logs.list.length == 0);
    thread.runLater();
    assert(!store.isOpen(third), "release: let go once the store took it too");
}

@("InvestigationLogs: a tab of the user is no log of the server until an investigation takes it, which it may while shared: the same document")
unittest
{
    import mcp.app_state : askToShare, TestAppState;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.path : dirName;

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

    const unshared = errorOf({ logs.take(id, investigationA); });
    assert(unshared.canFind("id " ~ id.to!string) && unshared.canFind(askToShare), "not shared: no such log, and how to "
        ~ "get one: " ~ unshared);
    imported!"mcp.user_tabs".TabInfo[] listed;
    assert(!logs.userTabs.list(listed, 20));
    assert(store.holders(tab.docId) == 1);

    state.share(true);
    assert(errorOf({ logs.info(id); }).canFind("no log with id"), "shared, not taken: no log of the server");
    assert(store.holders(tab.docId) == 1, "nothing taken by reading it");
    const taken = logs.take(id, investigationA);
    assert(taken.id == tab.docId && taken.path == path && taken.owners == [investigationA], "the tab's own document");
    assert(store.holders(tab.docId) == 2 && logs.list.length == 1);
    assert(state.asked.length && !state.asked.canFind!(n => n != 0), "a tab found without the records selected");
    assert(logs.take(id, investigationB).owners == [investigationA, investigationB] && store.holders(tab.docId) == 2, "another investigation: the same");
    assert(logs.userTabs.list(listed, 20) && state.asked[$ - 1] == 20, "listed with the records selected");
    assert(listed.length == 1 && listed[0].tab.active && listed[0].info.id == tab.docId && listed[0].info.columns.length);
    state.share(false);
    const other = errorOf({ logs.take(id + 90, investigationA); });
    assert(other.canFind("id " ~ (id + 90).to!string) && other.canFind("(" ~ id.to!string ~ ")") && other.canFind(askToShare),
        "not shared: the logs the investigations hold still named: " ~ other);
}

@("InvestigationLogs.open: a file open in a tab read so is read once, shared or not; read otherwise, it is read anew")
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

    const opened = logs.open(path, null, investigationA);
    assert(opened.id == detected.docId, "the tab's document, not another reading of the file");
    assert(store.holders(detected.docId) == 2 && logs.list.length == 1);
    assert(state.asked.length == 0, "the state of the app is not looked at");
    state.share(true);
    assert(logs.open(path, null, investigationB).id == detected.docId && store.holders(detected.docId) == 2,
        "shared: the same");

    assert(logs.open(path, "text", investigationA).id == detected.docId,
        "picked as the window does, by its id: the one detected as text reads it so");
    const dlt = logs.open(path, "dlt", investigationA);
    assert(dlt.id != detected.docId, "another format picked: read anew");
    const picked = tabOf(store, writeTextLog("picked_tab.log", 10), FormatChoice("text"));
    const pickedPath = store.sourcePath(picked.docId);
    assert(logs.open(pickedPath, "text", investigationA).id == picked.docId, "the format picked by its id");
    assert(logs.open(pickedPath, null, investigationA).id != picked.docId, "detection asked: not a format picked");

    logs.release(investigationA, "a");
    logs.release(investigationB, "b");
    assert(store.isOpen(detected.docId) && store.holders(detected.docId) == 1, "the tab keeps its own hold");
}

@("InvestigationLogs.open: a document done for is not taken: the file is read anew; a stream is no file")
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

    const opened = logs.open(path, null, investigationA);
    assert(opened.id != dead.docId, "read anew: the dead one would only fail again");
    assert(store.holders(dead.docId) == 1 && store.holders(opened.id) == 1);

    const stream = store.add(new LogDocument(path, FormatChoice.init), "tcp://127.0.0.1:3490");
    assert(errorOf({ logs.open("tcp://127.0.0.1:3490", null, investigationA); }).canFind("no file"),
        "a stream is not opened by its address");
    assert(store.holders(stream.docId) == 1);
}

@("InvestigationLogs.open: a document whose source is lost is not taken: the file is read anew, or said gone")
unittest
{
    import domain.document : DocumentState;
    import std.algorithm.searching : canFind;
    import std.file : rmdirRecurse;
    import std.path : buildPath, dirName;

    static class Lost : LogDocument
    {
        this(string path)
        {
            super(path, FormatChoice.init);
        }

        override DocumentState state()
        {
            auto s = super.state();
            s.sourceLost = true; // no error: lost between passes
            return s;
        }
    }

    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = testLogs(store);
    const path = writeTextLog("lost.log", 10);
    scope (exit)
        rmdirRecurse(path.dirName);
    const dead = store.add(new Lost(path), path);

    const opened = logs.open(path, null, investigationA);
    assert(opened.id != dead.docId, "read anew: the file may be back");
    assert(store.holders(dead.docId) == 1 && store.holders(opened.id) == 1);

    const gone = buildPath(path.dirName, "gone.log");
    const lost = store.add(new Lost(path), gone);
    assert(errorOf({ logs.open(gone, null, investigationA); }).canFind("no file"), "not the lost one");
    assert(store.holders(lost.docId) == 1);
}

@("InvestigationLogs: a tab of a file in an archive is stamped by the archive")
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
    const info = logs.take(tab.docId.toInt, investigationA);
    assert(info.stamp == fileStamp(zip) && info.stamp.exists);
}

@("InvestigationLogs: a tab let go by its investigation is taken again while shared")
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
    const(HeldLog)[] told;
    auto logs = sharedLogs(store, state);
    logs.onChanged = (const(HeldLog)[] now) nothrow { told = now; };
    const id = tab.docId.toInt;

    logs.take(id, investigationA);
    logs.release(investigationA, "a");
    assert(store.holders(tab.docId) == 1 && told.length == 0);
    logs.take(id, investigationB); // taken again
    assert(store.holders(tab.docId) == 2 && told.length == 1 && told[0].owners == [investigationB], "with its owner");
    logs.closeAll();
}

@("InvestigationLogs.lease: a lease holds the ring of a stream from its first record, let go it cuts on")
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
        assert(lease.records.first == 0 && lease.records.length == 20);
        assert(!lease.records.timeBlocks.exists, "a stream has no time summary");
        f.askStreamRoom(id, 3); // held from the first record of the leases: nothing goes
        assert(f.logs.info(id.to!uint).state.firstRecord == 0);
    }
    assert(f.trimStream(id, 3) == 3);
    auto later = f.logs.lease(id.to!uint, info);
    f.askStreamRoom(id, 7);
    assert(later.records.first == 3 && f.logs.info(id.to!uint).state.firstRecord == 3, "from its own first record");
}

@("InvestigationLogs: a tab taken that moved to another format is the investigation's log still, numbered as before")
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
    const generation = logs.take(id, investigationA).generation;

    // The user reopens the tab in another format: the window's tab moves to another document
    const moved = tabOf(store, path, FormatChoice("text"));
    state.all = [SharedTab(moved.docId.toInt, path, true)];
    store.release(tab);

    const info = logs.info(id);
    assert(info.generation == generation && !info.renumbered, "its own log still, numbered as before");
    imported!"mcp.user_tabs".TabInfo[] listed;
    assert(logs.userTabs.list(listed, 20) && listed.length == 1 && listed[0].info.id == moved.docId, "the tab by its new id");
    assert(store.isOpen(tab.docId) && logs.list.length == 1 && logs.info(id).id == tab.docId, "held on");
    logs.closeAll();
}

@("InvestigationLogs: a tab listed that is a tab no more (reopened in another format, closed) is no log to take: the answer says so")
unittest
{
    import mcp.app_state : askToShare, TestAppState;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : rmdirRecurse;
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
    imported!"mcp.user_tabs".TabInfo[] listed;
    assert(logs.userTabs.list(listed, 20) && listed[0].info.id == tab.docId);
    const id = tab.docId.toInt;

    const moved = tabOf(store, path, FormatChoice("text"));
    state.all = [SharedTab(moved.docId.toInt, path, true)];
    store.release(tab); // nobody else held it: closed

    const told = errorOf({ logs.take(id, investigationA); });
    assert(told.canFind("log " ~ id.to!string) && told.canFind(path) && told.canFind("list_tabs")
        && !told.canFind(askToShare), "a tab no more: " ~ told);
    assert(errorOf({ logs.userTabs.rules(DocumentId(id)); }) == told);
    state.all = null; // closed instead: no longer a tab either
    assert(errorOf({ logs.take(id, investigationA); }) == told);
    state.share(false);
    const unshared = errorOf({ logs.take(id, investigationA); });
    assert(unshared.canFind(path) && unshared.canFind("list_tabs") && unshared.canFind(askToShare),
        "not shared: the tab the model saw, and how to get it: " ~ unshared);
}

@("InvestigationLogs: a listed tab an investigation took and let go is answered as let go, not as a tab no more; listed again, as a tab no more once it goes")
unittest
{
    import mcp.app_state : askToShare, TestAppState;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.file : rmdirRecurse;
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
    imported!"mcp.user_tabs".TabInfo[] listed;
    assert(logs.userTabs.list(listed, 20));
    const id = tab.docId.toInt;
    logs.take(id, investigationA);
    logs.release(investigationA, "boot");
    assert(errorOf({ logs.info(id); }).canFind("was let go"), "what happened last");

    assert(logs.userTabs.list(listed, 20) && listed[0].info.id == tab.docId, "a tab of the user still: the model saw it so last");
    state.all = null; // then the user closed the tab
    store.release(tab);
    const told = errorOf({ logs.take(id, investigationB); });
    assert(told.canFind("log " ~ id.to!string) && told.canFind(path) && told.canFind("list_tabs") && !told.canFind(`"boot"`)
        && !told.canFind(askToShare), "what happened last is told: " ~ told);
}

@("InvestigationLogs: a tab taken while shared is the investigation's log once sharing stops: the same document, not let go")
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
    const generation = logs.take(id, investigationA).generation;

    // Sharing tells the model what the user has open, not which documents an investigation may keep
    state.share(false);
    const info = logs.info(id);
    assert(info.id == tab.docId && info.generation == generation && !info.renumbered, "the same document, its numbers");
    assert(store.holders(tab.docId) == 2 && logs.list.length == 1, "held by the investigation still");
    assert(logs.take(id, investigationB).id == tab.docId, "a log of an investigation: taken by another, shared or not");

    state.all = null; // the user closes the tab: the investigation's log lives on
    store.release(tab);
    assert(store.isOpen(tab.docId) && logs.info(id).id == tab.docId);
    logs.closeAll();
}

@("InvestigationLogs.look: a log of an investigation, or a tab while shared, without holding it; seen: whoever holds the document")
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
    assert(errorOf({ logs.attachments(id, info); }).canFind("no log with id"), "the files of a log of the server only");

    const opened = logs.open(other, null, investigationA);
    state.share(false);
    assert(logs.look(opened.id.toInt).owners == [investigationA], "a log of an investigation, shared or not");
    const seen = logs.numbering([id, opened.id.toInt, 999]);
    assert(seen.length == 2 && seen[id].generation == store.generation(tab.docId), "the tab's too, not shared");
}

@("InvestigationLogs: the rules, the records selected and the anchors of a tab while shared; refused otherwise")
unittest
{
    import mcp.app_state : SharedSelection, TestAppState;
    import mcp.user_tabs : UserTabs;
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
    assert(tabs.selection(tab.docId).intervals == [Interval(3, 5)] && state.parts == [UserTabs.intervalsLimit],
        "the selection of that tab read");
    assert(tabs.selection(tab.docId, 9).intervals == [Interval(3, 5)] && state.parts[$ - 1] == 9, "so many at most");
    assert(state.asked.canFind!(n => n != 0) == false, "no other tab's selection read");
    assert(tabs.anchors(tab.docId) == [2, 7]);
    const noTab = collectException!NoSuchLog(tabs.rules(DocumentId(id + 50))).msg;
    assert(noTab.canFind("log " ~ (id + 50).to!string) && noTab.canFind("list_tabs"), noTab);
    assert(logs.list.length == 0 && store.holders(tab.docId) == 1, "nothing held");
}

@("InvestigationLogs.openAttachedLog: a file that is a log opened for an investigation, once for every investigation; its file goes with it")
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
    const opened = f.logs.openAttachedLog(parent, 0, null, investigationA);
    assert(opened.id.toInt != parent && opened.format.id == "dlt", opened.format.id);
    assert(opened.path.startsWith(f.attachments) && exists(opened.path), opened.path);
    const from = opened.attachedFrom;
    assert(from.isSet && from.parent.toInt == parent && from.file == 0 && from.whole && from.bytes == inner.length
        && from.size == inner.length);
    assert(f.logs.info(opened.id.toInt).attachedFrom.isSet, "the log knows where it came from");

    const again = f.logs.openAttachedLog(parent, 0, null, investigationB);
    assert(again.id == opened.id && again.owners == [investigationA, investigationB], "one log of the file");
    f.logs.release(investigationA, "a");
    assert(exists(opened.path), "held by the other investigation");
    f.logs.release(investigationB, "b");
    assert(!exists(opened.path), "let go: its file removed");
}

@("InvestigationLogs.openAttachedLog: a file opened with packets missing is opened anew once more of them came")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;
    import mcp.tool_testing : ToolFixture;

    auto f = ToolFixture.make("open_attached_grown");
    scope (exit)
        f.close();
    ubyte[] inner = buildDltMessage() ~ buildDltMessage() ~ buildDltMessage() ~ buildDltMessage();
    const half = inner.length / 2;
    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(1).str("inner.dlt").u32(cast(uint) inner.length).str("today").u32(2)
        .u32(4096).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(1).u32(1).raw(inner[0 .. half]).str("FLDA").record();
    const parent = f.openComplete("outer.dlt", data);
    const first = f.logs.openAttachedLog(parent, 0, null, investigationA);
    assert(!first.attachedFrom.whole && first.attachedFrom.bytes == half);
    assert(f.logs.openAttachedLog(parent, 0, null, investigationA).id == first.id, "nothing more came: the same log");

    ubyte[] rest = VerboseArgs().str("FLDA").u32(1).u32(2).raw(inner[half .. $]).str("FLDA").record();
    rest ~= VerboseArgs().str("FLFI").u32(1).str("FLFI").record();
    f.grow(parent, rest, 2);
    const again = f.logs.openAttachedLog(parent, 0, null, investigationB);
    assert(again.id != first.id && again.attachedFrom.whole && again.attachedFrom.bytes == inner.length);
    assert(f.logs.openAttachedLog(parent, 0, null, investigationA).id == again.id, "the whole one from now on");
}

@("InvestigationLogs.openAttachedLog: a file another run opened whole while this one wrote a part of it stays whole")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;
    import mcp.tool_testing : ToolFixture;

    auto f = ToolFixture.make("open_attached_raced");
    scope (exit)
        f.close();
    ubyte[] inner = buildDltMessage() ~ buildDltMessage();
    const half = inner.length / 2;
    ubyte[] data = VerboseArgs().str("FLST").u32(1).str("inner.dlt").u32(cast(uint) inner.length).str("today").u32(2)
        .u32(4096).str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(1).u32(1).raw(inner[0 .. half]).str("FLDA").record();
    const parent = f.openComplete("outer.dlt", data);
    uint whole; // the log the other run opened, 0 before
    // The writing asks whether to stop, no lock held: the rest comes then
    const taken = f.logs.openAttachedLog(parent, 0, null, investigationA, () {
        if (whole == 0)
        {
            ubyte[] rest = VerboseArgs().str("FLDA").u32(1).u32(2).raw(inner[half .. $]).str("FLDA").record();
            rest ~= VerboseArgs().str("FLFI").u32(1).str("FLFI").record();
            f.grow(parent, rest, 2);
            whole = f.logs.openAttachedLog(parent, 0, null, investigationB).id.toInt;
        }
        return false;
    });
    assert(whole != 0 && taken.id.toInt == whole, "the one opened meanwhile");
    assert(taken.attachedFrom.whole && f.logs.info(whole).attachedFrom.whole);
}

@("InvestigationLogs: a log read anew is stamped by its file as it is now: its numbers are of it")
unittest
{
    import domain.log_document : LogDocument;
    import mcp.tool_testing : ToolFixture;
    import std.conv : to;
    import utils.file_stamp : fileStamp;

    auto f = ToolFixture.make("stamp_anew");
    scope (exit)
        f.close();
    const id = f.openText(20).to!uint;
    const path = f.logs.info(id).path;
    const opened = f.logs.look(id).stamp;
    appendTo(path, "one\ntwo\n");
    assert(f.logs.look(id).stamp == opened, "not read anew yet");
    destroy(f.store.replace(DocumentId(id), new LogDocument(path, FormatChoice.init)));
    f.waitLoaded(id);
    assert(f.logs.look(id).stamp == fileStamp(path));
}

@("InvestigationLogs.openAttachedLog: a file with fewer bytes than its start told is no whole one, though every packet came")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;
    import mcp.tool_testing : ToolFixture;

    auto f = ToolFixture.make("open_attached_short");
    scope (exit)
        f.close();
    const inner = buildDltMessage() ~ buildDltMessage();
    const told = cast(uint) inner.length * 2;
    ubyte[] data = VerboseArgs().str("FLST").u32(1).str("inner.dlt").u32(told).str("today").u32(1).u32(4096)
        .str("FLST").record();
    data ~= VerboseArgs().str("FLDA").u32(1).u32(1).raw(inner).str("FLDA").record();
    data ~= VerboseArgs().str("FLFI").u32(1).str("FLFI").record();
    const from = f.logs.openAttachedLog(f.open("outer.dlt", data), 0, null, investigationA).attachedFrom;
    assert(from.complete && !from.whole && from.bytes == inner.length && from.size == told);
}

@("InvestigationLogs.openAttachedLog: refused for a file not in the log, without its start, an archive, no log; a log of no investigation")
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
    const noFile = errorOf({ f.logs.openAttachedLog(log, 4, null, investigationA); });
    assert(noFile.canFind("log " ~ id) && noFile.canFind("attachment 4") && noFile.canFind("[0, 4)"), noFile);
    const noStart = errorOf({ f.logs.openAttachedLog(log, 1, null, investigationA); });
    assert(noStart.canFind("attachment 1 of log " ~ id) && noStart.canFind("can't be read"), noStart);
    const archived = errorOf({ f.logs.openAttachedLog(log, 0, null, investigationA); });
    assert(archived.canFind("attachment 0 of log " ~ id) && archived.canFind("LZ4 archive"), archived);
    assert(errorOf({ f.logs.openAttachedLog(999, 0, null, investigationA); }).canFind("no log with id 999"));
    assert(!exists(f.attachments) || dirEntries(f.attachments, SpanMode.shallow).walkLength == 0, "no file left");
    assert(f.logs.list.length == 1);
}

@("InvestigationLogs.openAttachedLog: a writing cancelled leaves no file and opens no log")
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
    auto e = collectException!StoreRefused(f.logs.openAttachedLog(parent, 0, null, investigationA, () => true));
    assert(e !is null && e.why == StoreRefusal.cancelled, "a cancel, not a word of the file");
    assert(!exists(f.attachments) || dirEntries(f.attachments, SpanMode.shallow).walkLength == 0, "no file left");
    assert(f.logs.list.length == 1, "no log opened");
}

@("InvestigationLogs.openAttachedLog: an archive longer than a head is refused by its first bytes, not written whole")
unittest
{
    import domain.attachment_kind : attachmentKindHead;
    import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;
    import mcp.tool_testing : ToolFixture;
    import std.algorithm.searching : canFind;
    import std.file : dirEntries, exists, SpanMode;
    import std.range : walkLength;

    auto f = ToolFixture.make("open_attached_archive");
    scope (exit)
        f.close();
    // Sent in packets of half a head: two of them tell its kind
    enum packets = 10, packetBytes = attachmentKindHead / 2;
    ubyte[] data = buildDltMessage();
    data ~= VerboseArgs().str("FLST").u32(1).str("inner.dlt").u32(packets * packetBytes).str("today").u32(packets)
        .u32(packetBytes).str("FLST").record();
    foreach (i; 0 .. packets)
    {
        auto packet = new ubyte[packetBytes];
        if (i == 0)
            packet[0 .. 4] = [0x04, 0x22, 0x4D, 0x18]; // LZ4
        data ~= VerboseArgs().str("FLDA").u32(1).u32(i + 1).raw(packet).str("FLDA").record();
    }
    data ~= VerboseArgs().str("FLFI").u32(1).str("FLFI").record();
    const parent = f.open("outer.dlt", data);
    size_t asked; // the writing asks before each packet it reads whether to stop
    const refused = errorOf({
        f.logs.openAttachedLog(parent, 0, null, investigationA, () {
            ++asked;
            return false;
        });
    });
    assert(refused.canFind("is an archive (LZ4 archive)"), refused);
    assert(asked == 2, "no packet read, so none written, past the head");
    assert(!exists(f.attachments) || dirEntries(f.attachments, SpanMode.shallow).walkLength == 0, "no file left");
}

@("InvestigationLogs.openAttachedLog: a file still sending as its log was lost opens as far as it came: nothing to wait for")
unittest
{
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;
    import mcp.tool_testing : ToolFixture;
    import std.algorithm.searching : canFind;

    auto f = ToolFixture.make("open_attached_lost");
    scope (exit)
        f.close();
    const parent = f.openGrowing(VerboseArgs().str("FLST").u32(1).str("inner.dlt")
        .u32(cast(uint) buildDltMessage().length * 3).str("today").u32(3).u32(4096).str("FLST").record()
        ~ VerboseArgs().str("FLDA").u32(1).u32(1).raw(buildDltMessage()).str("FLDA").record(), 2, new DltFormat());
    const sending = errorOf({ f.logs.openAttachedLog(parent, 0, null, investigationA); });
    assert(sending.canFind("still sending") && sending.canFind("waitLoaded"), sending);

    f.loseSource(parent);
    const from = f.logs.openAttachedLog(parent, 0, null, investigationA).attachedFrom;
    assert(!from.complete && from.inTurn == 1, "its first packet of three");
}

@("InvestigationLogs.openAttachedLog: the parent read anew gives its file anew; closeAll removes the copies of the logs")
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
    const first = f.logs.openAttachedLog(parent, 0, null, investigationA);
    auto old = f.store.replace(DocumentId(parent), new LogDocument(f.logs.info(parent).path, FormatChoice.init));
    destroy(old);
    const deadline = MonoTime.currTime + 3000.msecs;
    while (!f.logs.info(parent).state.loaded && MonoTime.currTime < deadline)
    {
        f.store.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    const second = f.logs.openAttachedLog(parent, 0, null, investigationA);
    assert(second.id != first.id && second.path != first.path, "another reading of the parent, another file");
    assert(second.attachedFrom.generation == first.attachedFrom.generation + 1);

    f.logs.closeAll();
    assert(!exists(first.path) && !exists(second.path));
}

@("InvestigationLogs.openAttachedLog: the copy stays while another document shows it (a tab reopened as another format)")
unittest
{
    import domain.log_document : LogDocument;
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.file : exists;

    auto f = ToolFixture.make("open_attached_tab");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage()));
    const copy = f.logs.openAttachedLog(parent, 0, null, investigationA);
    f.store.add(new LogDocument(copy.path, FormatChoice("plain-text", 0)), copy.path); // held by the tab
    f.logs.release(investigationA, "q");
    assert(!f.store.isOpen(copy.id) && exists(copy.path));
}

@("InvestigationLogs.openAttachedLog: the copy stays while a tab shows it by its path with the links resolved")
unittest
{
    import domain.log_document : LogDocument;
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.file : exists;
    import utils.real_path : realPath;

    auto f = ToolFixture.make("open_attached_link");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage()));
    const copy = f.logs.openAttachedLog(parent, 0, null, investigationA);
    const other = realPath(copy.path); // another one on macOS: the temp folder is behind a link
    f.store.add(new LogDocument(other, FormatChoice("plain-text", 0)), other);
    f.logs.release(investigationA, "q");
    assert(exists(copy.path));
}

version (Posix)
@("InvestigationLogs.openAttachedLog: a file that can't be written says so, not that the file of the log can't be read")
unittest
{
    import core.sys.posix.unistd : geteuid;
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.conv : octal;
    import std.file : setAttributes;

    if (geteuid() == 0)
        return; // writes any folder
    auto f = ToolFixture.make("open_attached_unwritten");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage()));
    f.logs.openAttachedLog(parent, 0, null, investigationA); // makes the folder of the copies
    setAttributes(f.attachments, octal!500);
    scope (exit)
        setAttributes(f.attachments, octal!700);
    const refused = errorOf({ f.logs.openAttachedLog(parent, 0, "text", investigationA); });
    assert(refused.canFind("can't be written to a file: ") && !refused.canFind("can't be read"), refused);
}

@("InvestigationLogs.openAttachedLog: another format of the file is another log, as openLog opens a file in another format")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;

    auto f = ToolFixture.make("open_attached_format");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage() ~ buildDltMessage()));
    const detected = f.logs.openAttachedLog(parent, 0, null, investigationA);
    const text = f.logs.openAttachedLog(parent, 0, "text", investigationA);
    assert(text.id != detected.id && text.format.id == "text" && detected.format.id == "dlt", text.format.id);
    assert(f.logs.openAttachedLog(parent, 0, "text", investigationA).id == text.id, "asked so again: the same log");
    assert(f.logs.openAttachedLog(parent, 0, null, investigationA).id == detected.id);
}

@("InvestigationLogs.openAttachedLog: the logs told to the app and a log let go are named as files of a log, not by path")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    auto f = ToolFixture.make("open_attached_named");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage()));
    string[] told;
    f.logs.onChanged = (const(HeldLog)[] logs) nothrow {
        told = null;
        foreach (log; logs)
            told ~= log.path;
    };
    const opened = f.logs.openAttachedLog(parent, 0, null, investigationA);
    assert(told.canFind("attachment 0 of log " ~ parent.to!string), told.to!string);
    f.logs.release(investigationA, "a");
    const why = errorOf({ f.logs.info(opened.id.toInt); });
    assert(why.canFind("(attachment 0 of log " ~ parent.to!string ~ ")") && why.canFind("openLogById("
        ~ parent.to!string ~ ").openAttachment(0)") && !why.canFind("by its path"), why);
}

@("InvestigationLogs: a log another investigation takes is told with its new owner, however it takes it; taken again, not told")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage;
    import mcp.tool_testing : nestedLog, ToolFixture;
    import std.conv : to;

    auto f = ToolFixture.make("owner_told");
    scope (exit)
        f.close();
    const parent = f.open("outer.dlt", nestedLog(buildDltMessage()));
    const inner = f.logs.openAttachedLog(parent, 0, null, investigationA).id.toInt;
    const path = f.logs.info(parent).path;
    size_t told;
    const(InvestigationId)[][uint] owners; // by the id of the log, as told last
    f.logs.onChanged = (const(HeldLog)[] logs) nothrow {
        ++told;
        foreach (log; logs)
            owners[log.id] = log.owners;
    };
    f.logs.open(path, null, investigationA);
    assert(told == 1 && owners[parent] == [f.owner, investigationA], "opened by its path: " ~ told.to!string);
    f.logs.take(parent, investigationB);
    assert(told == 2 && owners[parent] == [f.owner, investigationA, investigationB], "by its id: " ~ told.to!string);
    f.logs.openAttachedLog(parent, 0, null, investigationB);
    assert(told == 3 && owners[inner] == [investigationA, investigationB], "a file sent in it: " ~ told.to!string);

    f.logs.open(path, null, investigationA);
    f.logs.take(parent, investigationB);
    f.logs.openAttachedLog(parent, 0, null, investigationB);
    assert(told == 3, "held already: nothing changed");
}
