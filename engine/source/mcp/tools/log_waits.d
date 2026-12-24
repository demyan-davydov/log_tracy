//! LogWaits: the waits of one run of a program for its logs (mcp/tools/script_logs): until a log has some records, or is
//! loaded, no longer than a time, looked at once a poll; a wait soon after the one before of the same log looks only
//! after a poll's pause, as a part of the wait (AgentScans.waiting); and whether a log still loads, asked of the
//! session no more often than a poll. Its errors are of the engine (CoreException). The thread of the script alone.
module mcp.tools.log_waits;

import core.time : Duration, MonoTime, msecs;
import domain.document_id : DocumentId;
import mcp.agent_scans : AgentScans;
import mcp.logs : LogInfo, InvestigationLogs;
import std.typecons : Nullable;

// How often a wait for a log looks at it
package enum pollSlice = 200.msecs;

//! The waits for the logs of one run, and what was said last of each loading
struct LogWaits
{
    @disable this(this); // one per run: a copy would part from it silently

    private static struct Asked
    {
        bool loading;
        MonoTime at;
    }

    private InvestigationLogs _logs;
    private bool delegate() _cancelled;
    private AgentScans _scans; // gives the places of the waits; null: waits take none
    private Asked[uint] _askedLoading; // what loading() said last of each log
    private MonoTime[uint] _waitedAt; // when a wait for each log ended last

    //! @param cancelled - of the call: stops a wait; null: never
    //! @param scans - bounds the runs waiting at once (AgentScans.waiting); null: no bound
    this(InvestigationLogs logs, bool delegate() cancelled, AgentScans scans)
    {
        _logs = logs;
        _cancelled = cancelled;
        _scans = scans;
    }

    //! @returns whether the load of the log `log` goes on by `info`, what it is now (DocumentState.loadGoesOn: not
    //!   one lost or failed, which loads no further): asked again no more often than a poll; once it doesn't, not
    //!   again until a wait (which forgets what was said). The errors are those of `info`
    bool loading(DocumentId log, scope LogInfo delegate() info)
    {
        const now = MonoTime.currTime;
        if (auto asked = log.toInt in _askedLoading)
            if (!asked.loading || now - asked.at < pollSlice) // an ended load stays ended; a loop asks the cache
                return asked.loading;
        const loading = info().state.loadGoesOn;
        _askedLoading[log.toInt] = Asked(loading, now);
        return loading;
    }

    //! @brief Waits, no longer than `timeout`, until the log has `records` records, until it is loaded if
    //! `records` is null. A wait soon after the one before of the same log looks only after a poll's pause (its
    //! time, if less), as a part of the wait (AgentScans.waiting): a program waiting in a loop on a stream
    //! (waitFirst) reads it no more often
    //! @param readGeneration - the generation of the log the run read, if it read it: a log of another one now was
    //!   read anew, and is closed for the run
    //! @returns true if it did; false if the time ran out, or the log won't grow any more
    //! @throws CoreException: logClosed for a log gone or read anew since the run read it; badArgument for one that
    //!   failed to load (lost or failed: DocumentState.loadGoesOn); cancelled (the call's cancel, or the store
    //!   refusing but busy, as ScriptLogs.served says it)
    bool wait(DocumentId log, Nullable!size_t records, Duration timeout, Nullable!uint readGeneration)
    {
        import core.thread : Thread;
        import log_algebra.core_error : CoreError, CoreErrorKind, CoreException;
        import std.algorithm.comparison : min;

        _askedLoading = null; // loading() is asked anew after it
        const deadline = MonoTime.currTime + timeout;
        bool stopped() => _cancelled !is null && _cancelled();
        scope (exit)
            _waitedAt[log.toInt] = MonoTime.currTime;
        const ended = log.toInt in _waitedAt;
        // the pause of a program that waits again at once is a part of the wait: it holds no place
        const paced = ended !is null && MonoTime.currTime - *ended < pollSlice && timeout > Duration.zero;
        Nullable!bool found;
        if (!paced && !stopped)
            found = look(log, records, readGeneration);
        if (found.isNull && timeout > Duration.zero)
        {
            void poll()
            {
                if (paced)
                {
                    Thread.sleep(min(pollSlice, timeout));
                    if (!stopped)
                        found = look(log, records, readGeneration);
                }
                while (found.isNull && !stopped)
                {
                    const left = deadline - MonoTime.currTime; // one look at the clock: a sleep is never negative
                    if (left <= Duration.zero)
                        break;
                    Thread.sleep(min(pollSlice, left));
                    if (!stopped)
                        found = look(log, records, readGeneration);
                }
            }

            if (_scans is null)
                poll();
            else
                _scans.waiting(&poll);
        }
        if (stopped)
            throw new CoreException(CoreError(CoreErrorKind.cancelled, "wait", "the wait was cancelled"));
        return !found.isNull && found.get;
    }

    // Whether the wait of wait() is over, and how it ended; null: not yet. A log read, then read anew, is
    // closed: what the program found of it no longer holds
    private Nullable!bool look(DocumentId log, Nullable!size_t records, Nullable!uint readGeneration)
    {
        import log_algebra.core_error : badArgument, CoreError, CoreErrorKind, CoreException, logClosed;
        import mcp.log_texts : endedText;
        import mcp.logs : NoSuchLog;
        import mcp.store_access : StoreRefusal, StoreRefused;

        LogInfo info;
        try
            info = _logs.info(log.toInt, _cancelled);
        catch (NoSuchLog e)
            throw logClosed("wait", e.msg, "list_investigations tells the logs of the investigations");
        catch (StoreRefused e)
        {
            if (e.why == StoreRefusal.busy)
                return Nullable!bool.init; // looked at again
            throw new CoreException(CoreError(CoreErrorKind.cancelled, "wait", e.msg)); // as ScriptLogs.served says it
        }
        if (!readGeneration.isNull && info.generation != readGeneration.get)
            throw logClosed("wait", "log " ~ log.toString ~ " was read anew while the program waited: what it "
                ~ "found of it no longer holds", "run the program again");
        const state = info.state;
        if (!state.loaded && !state.loadGoesOn) // nothing more will load
            throw badArgument("wait", "log " ~ log.toString ~ " will load no further" ~ endedText(info));
        if (records.isNull ? state.loaded : state.records >= records.get)
            return Nullable!bool(true);
        return state.loaded && !state.streamGoesOn ? Nullable!bool(false) : Nullable!bool.init;
    }
}

@("LogWaits.loading: a log whose source is lost or whose load failed is not loading")
unittest
{
    import domain.document : DocumentState;
    import utils.tr_text : TrText;

    LogInfo info;
    info.state = DocumentState(records: 40);
    LogWaits waits;
    assert(waits.loading(DocumentId(1), () => info), "a load that goes on");
    info.state = DocumentState(sourceLost: true, records: 40); // lost while loading: nothing more comes
    assert(!waits.loading(DocumentId(2), () => info), "lost: a program run later finds no more");
    info.state = DocumentState(error: TrText("broken"), records: 40);
    assert(!waits.loading(DocumentId(3), () => info), "failed: a program run later finds no more");
}

@("LogWaits.wait: a stream lost after its load has no more records to wait for, though its source goes on")
unittest
{
    import core.time : seconds;
    import domain.document : DocumentState;
    import domain.document_store : DocumentStore;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.investigation_id : InvestigationId;
    import mcp.store_thread : DirectStoreThread;
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    static class LostStream : LogDocument
    {
        this(string path, FormatChoice choice, ChoiceOrigin origin)
        {
            super(path, choice, origin);
        }

        override DocumentState state()
        {
            return DocumentState(records: 1, loaded: true, expectsMore: true, sourceLost: true);
        }
    }

    const folder = buildPath(tempDir, "log_waits_lost_test_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "lost.log");
    write(path, "a line\n");
    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = new InvestigationLogs(store, new DirectStoreThread, (string p, FormatChoice c,
        ChoiceOrigin o) => cast(imported!"domain.document".Document) new LostStream(p, c, o));
    const id = logs.open(path, null, InvestigationId(1)).id;

    auto waits = LogWaits(logs, null, null);
    const start = MonoTime.currTime;
    assert(!waits.wait(id, Nullable!size_t(2), 5.seconds, Nullable!uint.init), "it won't grow any more");
    assert(MonoTime.currTime - start < 2.seconds, "at once, not at the end of the time");
}

@("LogWaits.wait: a log whose load failed is refused at once, not waited for")
unittest
{
    import core.time : seconds;
    import domain.document : Document, DocumentState;
    import domain.document_store : DocumentStore;
    import domain.log_document : LogDocument;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.investigation_id : InvestigationId;
    import mcp.store_thread : DirectStoreThread;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.exception : collectException;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import utils.tr_text : TrText;

    static class Failed : LogDocument
    {
        this(string path, FormatChoice choice, ChoiceOrigin origin)
        {
            super(path, choice, origin);
        }

        override DocumentState state()
        {
            auto s = super.state();
            s.loaded = false;
            s.error = TrText("broken"); // its load failed, its source not lost
            return s;
        }
    }

    const folder = buildPath(tempDir, "log_waits_test_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "failed.log");
    write(path, "a line\n");
    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto logs = new InvestigationLogs(store, new DirectStoreThread,
        (string p, FormatChoice c, ChoiceOrigin o) => cast(Document) new Failed(p, c, o));
    const id = logs.open(path, null, InvestigationId(1)).id;

    auto waits = LogWaits(logs, null, null);
    const start = MonoTime.currTime;
    auto e = collectException!CoreException(waits.wait(id, Nullable!size_t.init, 5.seconds, Nullable!uint.init));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.msg.canFind("no further, failed: broken"),
        "refused: nothing more will load");
    assert(MonoTime.currTime - start < 2.seconds, "at once, not at the end of the time");
}
