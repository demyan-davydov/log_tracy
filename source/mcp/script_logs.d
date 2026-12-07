//! ScriptLogs: the logs of one run of a program (mcp/run_script), opened for the engine as it
//! asks for them (open: a log_algebra/evaluation.LogOpener over SessionLogs.leaseForTime), each
//! with a lease of its own beside the evaluation's, for the answer to read; a log still loading
//! stops the program unless the call reads what is loaded (partial); and what the answer says of
//! the logs read (mark); each read by the zone given to its file (mcp/log_zones), and a zone a
//! program gives kept there (giveZone); whether the ring of a stream read needs its room back
//! (yields, asked by the stop of the run from any thread). Its errors are of the engine (CoreException), told from the types of
//! SessionLogs, never from their text. Used by the thread of the script while it runs, by the
//! thread of the call after it; closed on every path (docs/stories/scripts.md, stage 2).
module mcp.script_logs;

import domain.document_id : DocumentId;
import domain.index.record_store : RecordsLease;
import log_algebra.evaluation : OpenedLog;
import mcp.log_zones : LogZones;
import mcp.logs : LogInfo, SessionLogs;
import mcp.session : ToolResult;
import std.typecons : Nullable;

//! A log a run read: as it was when leased, and its records
struct ScriptLog
{
    LogInfo info;
    RecordsLease lease;
}

//! @brief The logs of one run. Not thread-safe but yields(): the thread of the script opens them,
//! the thread of the call reads them once the script's has ended
final class ScriptLogs
{
    // The records of the logs opened, for yields(): replaced whole as a log opens, never changed
    private static final class Watched
    {
        import domain.index.record_store : Records;

        const(Records)[] records;
    }

    private SessionLogs _logs;
    private LogZones _zones;
    private bool _partial;
    private bool delegate() _cancelled;
    private ScriptLog[] _opened; // in the order they were opened
    private shared Watched _watched; // the records of _opened, for yields() alone: read without a lock; null: none
    private Nullable!LogInfo _loading; // the log whose load stopped the program

    //! @param zones - given to the files of logs: each is read by its own; null: none is
    //! @param partial - a log still loading is read as far as it is loaded
    //! @param cancelled - of the call: stops a wait for the store's thread; null: never
    this(SessionLogs logs, LogZones zones, bool partial, bool delegate() cancelled = null)
    {
        _logs = logs;
        _zones = zones;
        _partial = partial;
        _cancelled = cancelled;
    }

    //! @brief The LogOpener of the evaluation of the run
    //! @throws CoreException: logClosed for a log the session hasn't; cancelled for a store that
    //!   didn't serve, a call cancelled, or a log still loading without partial (stoppedByLoad)
    OpenedLog open(DocumentId log)
    {
        import log_algebra.core_error : CoreError, CoreErrorKind, CoreException, internalFault, logClosed;
        import log_algebra.log_ref : LogRef;
        import mcp.logs : NoSuchLog, StoreRefusal, StoreRefused;

        enum where = "logs"; // the evaluation names the operation that asked
        LogInfo info;
        RecordsLease lease;
        try
            lease = _logs.leaseForTime(log.toInt, info, _cancelled);
        catch (NoSuchLog e)
            throw logClosed(where, e.msg, "list_logs tells the logs of the session");
        catch (StoreRefused e)
            throw new CoreException(CoreError(CoreErrorKind.cancelled, where, e.msg,
                e.why == StoreRefusal.busy ? "run the program again in a moment" : null));
        catch (Exception e)
            throw internalFault(where, e.msg);
        if (!info.state.loaded && !_partial)
        {
            destroy(lease);
            _loading = info;
            throw new CoreException(CoreError(CoreErrorKind.cancelled, where, "log " ~ log.toString ~ " is loading"));
        }
        _opened ~= ScriptLog(info, lease);
        watch();
        return OpenedLog(LogRef(log, info.generation), lease, clockOf(info.path));
    }

    //! @brief Keeps the zone `minutes` a program gave the log `log` (null: lets it go) for the file
    //! of the log, as the run read it (log_script ScriptHost.zoneGiven)
    //! @throws CoreException (internal) for a log the run didn't read: the program names a set of it
    void giveZone(DocumentId log, Nullable!int minutes)
    {
        import log_algebra.core_error : internalFault;

        auto opened = find(log);
        if (opened is null)
            throw internalFault("setTimeZone", "log " ~ log.toString ~ " was not read by the program");
        if (_zones !is null)
            _zones.give(opened.info.path, minutes);
    }

    // The clock of the file `path`: by the zone given to it, else as the log says
    private auto clockOf(string path)
    {
        import log_algebra.clock : LogClock;

        const zone = _zones is null ? Nullable!int.init : _zones.of(path);
        return zone.isNull ? LogClock.init : LogClock.zoned(zone.get);
    }

    //! @returns the log still loading that stopped the program, as it was then; null if none did
    const(Nullable!LogInfo) stoppedByLoad() const
    {
        return _loading;
    }

    //! @returns the logs read, in the order they were opened
    const(ScriptLog)[] opened() const
    {
        return _opened;
    }

    //! @returns the log `log` if it was read; null otherwise
    const(ScriptLog)* find(DocumentId log) const
    {
        foreach (ref opened; _opened)
            if (opened.info.id == log)
                return &opened;
        return null;
    }

    //! @brief Says in `result` what it read of each log: as far as it was loaded (partial), a
    //! stream that goes on; and, if `answered`, that a log was read anew (SessionLogs.markSaid,
    //! once a call answered: a failed one says nothing of it)
    void mark(ref ToolResult result, bool answered)
    {
        import mcp.logs : goesOn, loadStatus;
        import mcp.session : addNote;
        import std.format : format;
        import std.json : JSONType;

        foreach (ref opened; _opened)
        {
            const info = opened.info, records = opened.lease.records.length;
            if (!info.state.loaded)
            {
                addNote(result, format!"Only the %,d records of log %s loaded so far were read: %s"(records,
                    info.id.toInt, loadStatus(info)));
                if (result.structured.type == JSONType.object)
                    result.structured["partial"] = true;
            }
            else if (goesOn(info) && records > 0)
                addNote(result, format!"Log %s is a stream: its records up to #%s were read, more may have come"(
                    info.id.toInt, records - 1));
        }
        if (answered)
            foreach (ref opened; _opened)
                _logs.markSaid(result, opened.info);
    }

    //! @returns whether the ring of a stream read needs the room of its records back
    //!   (Records.yields): the run has to stop. On any thread, without a lock
    bool yields() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        auto watched = cast(const Watched) atomicLoad(_watched);
        if (watched is null)
            return false;
        foreach (ref records; watched.records)
            if (records.yields)
                return true;
        return false;
    }

    // Publishes the records of the logs opened for yields()
    private void watch()
    {
        import core.atomic : atomicStore;

        auto watched = new Watched;
        foreach (ref opened; _opened)
            watched.records ~= opened.lease.records;
        atomicStore(_watched, cast(shared) watched);
    }

    //! @brief Lets its leases go; again: nothing
    void close()
    {
        import core.atomic : atomicStore;

        atomicStore(_watched, cast(shared Watched) null);
        foreach (ref opened; _opened)
            destroy(opened.lease);
        _opened = null;
    }
}

version (unittest)
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import mcp.tool_testing : notesOf, ToolFixture;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.exception : collectException;

    private CoreException openError(ScriptLogs logs, uint id)
    {
        return collectException!CoreException(logs.open(DocumentId(id)));
    }
}

@("ScriptLogs.open: the log of the session by its id, of its generation, with a lease of its own")
unittest
{
    auto f = ToolFixture.make("script_logs_open");
    scope (exit)
        f.close();
    const id = f.openText(10).to!uint;
    auto logs = new ScriptLogs(f.logs, null, false);
    auto opened = logs.open(DocumentId(id));
    assert(opened.log.log == DocumentId(id) && opened.log.generation == f.logs.info(id).generation);
    assert(opened.lease.records.length == 10);
    assert(logs.opened.length == 1 && logs.find(DocumentId(id)) !is null
        && logs.find(DocumentId(id)).lease.records.length == 10, "its own lease");
    assert(logs.find(DocumentId(id + 1)) is null);
    destroy(opened); // the evaluation lets its lease go: its own still reads
    assert(logs.find(DocumentId(id)).lease.records.length == 10);
    logs.close();
    logs.close();
    assert(logs.opened.length == 0);
}

@("ScriptLogs.close: lets its leases go: the ring of a stream takes their room")
unittest
{
    auto f = ToolFixture.make("script_logs_close");
    scope (exit)
        f.close();
    const stream = f.openStream(10);
    auto logs = new ScriptLogs(f.logs, null, false);
    logs.open(DocumentId(stream.to!uint));
    logs.close();
    assert(f.trimStream(stream, 5) == 5, "no lease holds them");
}

@("ScriptLogs.yields: once the ring of a stream it read needs the room; never for a file, nor once closed")
unittest
{
    auto f = ToolFixture.make("script_logs_yields");
    scope (exit)
        f.close();
    const text = f.openText(10).to!uint;
    const stream = f.openStream(10);
    auto logs = new ScriptLogs(f.logs, null, false);
    scope (exit)
        logs.close();
    assert(!logs.yields, "nothing read");
    logs.open(DocumentId(text));
    logs.open(DocumentId(stream.to!uint));
    assert(!logs.yields);
    f.askStreamRoom(stream, 5);
    assert(logs.yields, "the stream, the second log read");
    logs.close();
    assert(!logs.yields, "its leases let go");
}

@("ScriptLogs.open: a log the session hasn't is closed for the engine, with the session's words and a hint")
unittest
{
    auto f = ToolFixture.make("script_logs_none");
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, null, false);
    scope (exit)
        logs.close();
    auto e = openError(logs, 7);
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.message.canFind("no log with id 7")
        && e.error.hint.canFind("list_logs"), e is null ? "none" : e.msg);
}

@("ScriptLogs.open: a store that didn't serve is a cancel of the engine: cancelled, stopping, busy with a hint")
unittest
{
    import core.thread : Thread;
    import core.time : Duration, msecs, seconds;
    import domain.document : Document;
    import domain.document_store : DocumentStore;
    import domain.log_document : LogDocument;
    import log_core.log_format : FormatChoice;
    import mcp.store_thread : QueueStoreThread;

    auto f = ToolFixture.make("script_logs_refused");
    scope (exit)
        f.close();
    const path = f.logs.info(f.openText(3).to!uint).path;
    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();

    // The error of opening the log of `path` in a session whose store's thread (this one) pumps
    // nothing and gives up after `budget`; the session refusing all if `refusing`
    CoreException refusedBy(Duration budget, bool delegate() cancelled, bool refusing = false)
    {
        auto session = new SessionLogs(store, new QueueStoreThread(budget),
            (string path, FormatChoice choice) => cast(Document) new LogDocument(path, choice));
        const id = session.open(path).id.toInt;
        scope (exit)
            session.closeAll();
        if (refusing)
            session.refuse();
        auto logs = new ScriptLogs(session, null, false, cancelled);
        scope (exit)
            logs.close();
        CoreException e;
        auto call = new Thread({ e = openError(logs, id); });
        call.start();
        call.join();
        assert(e !is null && e.error.kind == CoreErrorKind.cancelled, e is null ? "none" : e.msg);
        return e;
    }

    const cancelled = refusedBy(30.seconds, () => true);
    assert(cancelled.error.message == "the call was cancelled" && cancelled.error.hint is null, cancelled.msg);
    const stopping = refusedBy(30.seconds, () => false, true);
    assert(stopping.error.message.canFind("stopping") && stopping.error.hint is null, stopping.msg);
    const busy = refusedBy(20.msecs, () => false);
    assert(busy.error.message.canFind("busy") && busy.error.hint == "run the program again in a moment", busy.msg);
}

@("ScriptLogs.open: a log loading stops the program unless partial; with it, a note of how far it was read")
unittest
{
    auto f = ToolFixture.make("script_logs_loading");
    scope (exit)
        f.close();
    const id = f.openLoading(20).to!uint;
    auto strict = new ScriptLogs(f.logs, null, false);
    scope (exit)
        strict.close();
    auto e = openError(strict, id);
    assert(e !is null && e.error.kind == CoreErrorKind.cancelled);
    assert(!strict.stoppedByLoad.isNull && strict.stoppedByLoad.get.id == DocumentId(id)
        && !strict.stoppedByLoad.get.state.loaded);
    assert(strict.opened.length == 0, "its lease let go");

    auto partial = new ScriptLogs(f.logs, null, true);
    scope (exit)
        partial.close();
    assert(partial.open(DocumentId(id)).lease.records.length == 20);
    assert(partial.stoppedByLoad.isNull);
    import std.json : JSONValue;

    auto result = ToolResult("answer", JSONValue(string[string].init));
    partial.mark(result, true);
    assert(result.text.canFind("Only the 20 records of log " ~ id.to!string ~ " loaded so far were read: loading"),
        result.text);
    assert(result.structured["partial"].boolean && notesOf(result).length == 1);
}

@("ScriptLogs.mark: a stream that goes on is said, without partial")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_mark");
    scope (exit)
        f.close();
    const stream = f.openStream(5).to!uint;
    auto logs = new ScriptLogs(f.logs, null, false);
    scope (exit)
        logs.close();
    logs.open(DocumentId(stream));
    auto result = ToolResult("answer", JSONValue(string[string].init));
    logs.mark(result, true);
    assert(result.text.canFind("Log " ~ stream.to!string ~ " is a stream: its records up to #4 were read"),
        result.text);
    assert("partial" !in result.structured.object, "a stream needs no partial");
}
