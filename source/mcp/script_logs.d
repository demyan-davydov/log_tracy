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
import log_algebra.evaluation : DescribedLog, OpenedLog;
import core.time : Duration, MonoTime, msecs;
import log_algebra.log_ref : LogReading;
import mcp.agent_scans : AgentScans;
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

//! The most logs one program may open (openLog)
enum size_t maxOpenedByProgram = 8;

// How often a wait for a log looks at it
private enum pollSlice = 200.msecs;

//! @brief The logs of one run. Not thread-safe but yields(): the thread of the script opens them,
//! the thread of the call reads them once the script's has ended
final class ScriptLogs
{
    private static struct Asked
    {
        bool loading;
        MonoTime at;
    }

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
    private LogInfo[uint] _described; // the logs the program named, as they were then
    private LogInfo[] _byProgram; // those it opened (openLog), as they were then, in that order
    private bool[uint] _partLogs; // read as far as loaded: those waited for records
    private Asked[uint] _askedLoading; // what loading() said last of each log
    private LogReading[uint] _keptTo; // of the values kept it read: of each log the reading of the shortest snapshot
    private string _home;
    private AgentScans _scans; // gives the places of the waits; null: waits take none
    private shared Watched _watched; // the records of _opened, for yields() alone: read without a lock; null: none
    private Nullable!LogInfo _loading; // the log whose load stopped the program

    //! @param zones - given to the files of logs: each is read by its own; null: none is
    //! @param partial - a log still loading is read as far as it is loaded
    //! @param cancelled - of the call: stops a wait for the store's thread; null: never
    //! @param home - of the user, for a path starting with ~
    //! @param scans - bounds the runs waiting at once (AgentScans.waiting); null: no bound
    this(SessionLogs logs, LogZones zones, bool partial, bool delegate() cancelled = null, string home = null,
        AgentScans scans = null)
    {
        _logs = logs;
        _zones = zones;
        _partial = partial;
        _cancelled = cancelled;
        _home = home;
        _scans = scans;
    }

    //! @brief The LogOpener of the evaluation of the run
    //! @throws CoreException: logClosed for a log the session hasn't; cancelled for a store that
    //!   didn't serve, a call cancelled, or a log still loading without partial (stoppedByLoad)
    DescribedLog describe(DocumentId log)
    {
        const info = served(log, () => _logs.describe(log.toInt, _cancelled));
        _described[log.toInt] = info;
        return DescribedLog(info.columns, clockOf(info.path));
    }

    // What `ask` gives of the log `log`, a refusal of the session as an error of the engine
    private T served(T)(DocumentId log, scope T delegate() ask)
    {
        import log_algebra.core_error : CoreError, CoreErrorKind, CoreException, internalFault, logClosed;
        import mcp.logs : NoSuchLog, StoreRefusal, StoreRefused;

        enum where = "logs"; // the evaluation names the operation that asked
        try
            return ask();
        catch (NoSuchLog e)
            throw logClosed(where, e.msg, "list_logs tells the logs of the session");
        catch (StoreRefused e)
            throw new CoreException(CoreError(CoreErrorKind.cancelled, where, e.msg,
                e.why == StoreRefusal.busy ? "run the program again in a moment" : null));
        catch (Exception e)
            throw internalFault(where, e.msg);
    }

    //! ditto, the log read
    OpenedLog open(DocumentId log)
    {
        import log_algebra.core_error : CoreError, CoreErrorKind, CoreException;
        import log_algebra.log_ref : LogRef;

        enum where = "logs";
        LogInfo info;
        RecordsLease lease = served(log, () => _logs.leaseForTime(log.toInt, info, _cancelled));
        if (!info.state.loaded && !_partial && log.toInt !in _partLogs)
        {
            destroy(lease);
            _loading = info;
            throw new CoreException(CoreError(CoreErrorKind.cancelled, where, "log " ~ log.toString ~ " is loading"));
        }
        _opened ~= ScriptLog(info, lease);
        watch();
        return OpenedLog(LogRef(log, info.generation), lease, clockOf(info.path));
    }

    //! @brief Opens the log at `path` for a program, as the tool open_log does: the session keeps it
    //! @throws CoreException: badArgument for a path that can't be opened or past maxOpenedByProgram logs;
    //!   cancelled
    DocumentId openPath(string path)
    {
        import log_algebra.core_error : badArgument, CoreError, CoreErrorKind, CoreException;
        import mcp.arguments : resolvePath;
        import mcp.logs : StoreRefusal, StoreRefused;
        import mcp.session : ToolError;
        import std.algorithm.searching : canFind;
        import std.format : format;

        enum where = "openLog", usage = "an absolute path of a log file, ~/ for the home folder";
        LogInfo info;
        try
        {
            const resolved = resolvePath(path, _home);
            if (_byProgram.length >= maxOpenedByProgram && !_byProgram.canFind!(o => o.path == resolved))
                throw badArgument(where, format!"a program opens at most %s logs"(maxOpenedByProgram),
                    "name an opened one by logs(n); another program may open more");
            info = _logs.open(resolved, _cancelled);
        }
        catch (StoreRefused e)
            throw new CoreException(CoreError(CoreErrorKind.cancelled, where, e.msg,
                e.why == StoreRefusal.busy ? "run the program again in a moment" : null));
        catch (ToolError e)
            throw badArgument(where, e.msg, usage);
        if (!_byProgram.canFind!(o => o.id == info.id))
            _byProgram ~= info;
        return info.id;
    }

    //! @returns whether the log `log` is still loading: false once the load reached its end, a stream's too
    bool loading(DocumentId log)
    {
        const now = MonoTime.currTime;
        if (auto asked = log.toInt in _askedLoading)
            if (!asked.loading || now - asked.at < pollSlice) // loaded stays loaded; a loop asks the cache
                return asked.loading;
        const loading = !served(log, () => _logs.info(log.toInt, _cancelled)).state.loaded;
        _askedLoading[log.toInt] = Asked(loading, now);
        return loading;
    }

    //! @brief Waits, no longer than `timeout`, until the log has `records` records, until it is loaded if
    //! `records` is null. A log waited for its records is read as far as it is loaded
    //! @returns true if it did; false if the time ran out, or the log won't grow any more
    //! @throws CoreException: logClosed for a log gone; badArgument for one that failed to load; cancelled
    bool wait(DocumentId log, Nullable!size_t records, Duration timeout)
    {
        import core.thread : Thread;
        import log_algebra.core_error : CoreError, CoreErrorKind, CoreException;
        import std.algorithm.comparison : min;

        const deadline = MonoTime.currTime + timeout;
        bool stopped() => _cancelled !is null && _cancelled();
        bool over() => stopped() || MonoTime.currTime >= deadline;
        auto found = look(log, records);
        if (found.isNull && timeout > Duration.zero)
        {
            void poll()
            {
                while (found.isNull && !stopped)
                {
                    const left = deadline - MonoTime.currTime; // one look at the clock: a sleep is never negative
                    if (left <= Duration.zero)
                        break;
                    Thread.sleep(min(pollSlice, left));
                    if (!stopped)
                        found = look(log, records);
                }
            }

            if (_scans is null)
                poll();
            else
                _scans.waiting(&poll, &over);
        }
        if (stopped)
            throw new CoreException(CoreError(CoreErrorKind.cancelled, "wait", "the wait was cancelled"));
        return !found.isNull && found.get;
    }

    // Whether the wait of wait() is over, and how it ended; null: not yet
    private Nullable!bool look(DocumentId log, Nullable!size_t records)
    {
        import log_algebra.core_error : badArgument, logClosed;
        import mcp.logs : NoSuchLog, StoreRefusal, StoreRefused;

        LogInfo info;
        try
            info = _logs.info(log.toInt, _cancelled);
        catch (NoSuchLog e)
            throw logClosed("wait", e.msg, "list_logs tells the logs of the session");
        catch (StoreRefused e)
        {
            if (e.why == StoreRefusal.busy)
                return Nullable!bool.init; // looked at again
            throw logClosed("wait", e.msg);
        }
        const state = info.state;
        if (!state.loaded && state.sourceLost)
            throw badArgument("wait", "log " ~ log.toString ~ " failed to load: its source is lost");
        if (records.isNull ? state.loaded : state.records >= records.get)
        {
            if (!records.isNull)
                _partLogs[log.toInt] = true;
            return Nullable!bool(true);
        }
        return state.loaded && !state.expectsMore ? Nullable!bool(false) : Nullable!bool.init;
    }

    //! @brief Names in `result` the logs the program opened, each as it is now
    void noteOpened(ref ToolResult result)
    {
        import mcp.logs : loadStatus;
        import mcp.session : addNote;
        import std.format : format;
        import std.json : JSONType, JSONValue;

        JSONValue[] list;
        foreach (opened; _byProgram)
        {
            LogInfo info = opened;
            try
                info = _logs.info(opened.id.toInt, _cancelled);
            catch (Exception)
            {
                // closed or the store busy: said as it was when opened
            }
            const zone = _zones is null ? Nullable!int.init : _zones.of(info.path);
            JSONValue one = ["log": JSONValue(cast(long) info.id.toInt), "path": JSONValue(info.path),
                "records": JSONValue(cast(long) info.state.records)];
            string line = format!"Opened log %s: %s, %s"(info.id.toInt, info.path,
                info.state.loaded ? format!"%,d records"(info.state.records) : loadStatus(info));
            if (!info.state.loaded)
                one["loading"] = true;
            if (!zone.isNull)
            {
                one["timeZoneMinutes"] = zone.get;
                const minutes = zone.get, magnitude = minutes < 0 ? -minutes : minutes;
                line ~= format!", its times read by UTC%s%02d:%02d, given by a program"(minutes < 0 ? '-' : '+',
                    magnitude / 60, magnitude % 60);
            }
            list ~= one;
            addNote(result, line);
        }
        if (list.length && result.structured.type == JSONType.object)
            result.structured["opened"] = list;
    }

    //! @brief Keeps the zone `minutes` a program gave the log `log` (null: lets it go) for the file
    //! of the log, as the run read it (log_script ScriptHost.zoneGiven)
    //! @throws CoreException (internal) for a log the run didn't read: the program names a set of it
    void giveZone(DocumentId log, Nullable!int minutes)
    {
        import log_algebra.core_error : internalFault;

        auto named = log.toInt in _described;
        auto opened = find(log);
        if (named is null && opened is null)
            throw internalFault("setTimeZone", "log " ~ log.toString ~ " was not named by the program");
        if (_zones !is null)
            _zones.give(named !is null ? named.path : opened.info.path, minutes);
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

    //! @brief Notes the readings of a value kept that the program read (log_algebra/value, readingsOf):
    //! mark() names no records of a log past the end of one
    void keptRead(const(LogReading)[] readings)
    {
        foreach (ref reading; readings)
        {
            const id = reading.log.log.toInt;
            auto seen = id in _keptTo;
            if (seen is null || reading.snapshot < seen.snapshot)
                _keptTo[id] = cast() reading;
        }
    }

    //! @brief Says in `result`, if `answered`, the records of each log it computed over, and those the
    //! log has now if it has others: of a log read, as far as the run read it, but no further than a
    //! value kept it read of it was found in (an end to go on from, nothing missed); of a log only
    //! such values are of, theirs. How far a log was loaded (partial) is said of a failed run too;
    //! that a stream goes on, and that a log was read anew (SessionLogs.markSaid), of an answer only
    void mark(ref ToolResult result, bool answered)
    {
        import mcp.logs : goesOn, loadStatus;
        import mcp.session : addNote;
        import std.format : format;
        import std.algorithm.sorting : sort;
        import std.json : JSONType, JSONValue;

        JSONValue[] ranges;
        bool[uint] said;
        // The records [from, to) computed over of a log that has [nowFrom, nowTo): its note, without an end
        string range(uint id, size_t from, size_t to, size_t nowFrom, size_t nowTo)
        {
            JSONValue one = ["log": JSONValue(cast(long) id), "from": JSONValue(cast(long) from),
                "to": JSONValue(cast(long) to)];
            if (nowFrom != from || nowTo != to)
                one["now"] = JSONValue(["from": JSONValue(cast(long) nowFrom), "to": JSONValue(cast(long) nowTo)]);
            ranges ~= one;
            said[id] = true;
            return format!"Log %s: %s"(id, rangeText(from, to, nowFrom, nowTo));
        }

        void partial()
        {
            if (result.structured.type == JSONType.object)
                result.structured["partial"] = true;
        }

        foreach (ref opened; _opened)
        {
            const info = opened.info, records = opened.lease.records;
            const id = info.id.toInt;
            if (!answered) // nothing was computed
            {
                if (!info.state.loaded)
                {
                    addNote(result, format!"Log %s: read as far as it was loaded: %s"(id, loadStatus(info)));
                    partial();
                }
                continue;
            }
            const from = records.first, end = records.length;
            size_t nowFrom = from, nowTo = end;
            if (!info.state.loaded || goesOn(info))
            {
                try
                {
                    const now = _logs.info(id, _cancelled);
                    nowFrom = now.state.firstRecord;
                    nowTo = now.state.records;
                }
                catch (Exception)
                {
                    // gone or busy: what was computed over is said all the same
                }
            }
            size_t to = end;
            if (auto kept = id in _keptTo)
                if (kept.log.generation == info.generation && kept.snapshot < to)
                    to = kept.snapshot > from ? kept.snapshot : from; // the head of a stream may be past it
            auto note = range(id, from, to, nowFrom, nowTo);
            if (!info.state.loaded)
            {
                note ~= ", as far as it was loaded: " ~ loadStatus(info);
                partial();
            }
            else if (goesOn(info))
                note ~= ", a stream: more may come";
            addNote(result, note);
        }
        if (answered)
            foreach (id; _keptTo.keys.sort)
            {
                if (id in said)
                    continue;
                const kept = _keptTo[id];
                try
                {
                    const now = _logs.info(id, _cancelled);
                    if (now.generation == kept.log.generation)
                        addNote(result, range(id, kept.first, kept.snapshot, now.state.firstRecord,
                            now.state.records));
                }
                catch (Exception)
                {
                    // closed: no records of it to name
                }
            }
        if (ranges.length && result.structured.type == JSONType.object)
            result.structured["ranges"] = ranges;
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

// The records [from, to) computed over, and [nowFrom, nowTo) the log has now if they are others
private string rangeText(size_t from, size_t to, size_t nowFrom, size_t nowTo)
{
    import std.format : format;

    auto text = format!"computed over records [#%s, #%s)"(from, to);
    if (nowFrom != from || nowTo != to)
        text ~= format!"; it has [#%s, #%s) now"(nowFrom, nowTo);
    return text;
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
    assert(result.text.canFind("Log " ~ id.to!string ~ ": computed over records [#0, #20), as far as it was loaded: loading"),
        result.text);
    assert(result.structured["partial"].boolean && notesOf(result).length == 1);
    assert(result.structured["ranges"][0]["to"].integer == 20, result.text);
}

@("rangeText: the records computed over, and those the log has now if it has others")
unittest
{
    assert(rangeText(0, 20, 0, 20) == "computed over records [#0, #20)");
    assert(rangeText(0, 20, 0, 35) == "computed over records [#0, #20); it has [#0, #35) now");
    assert(rangeText(0, 20, 7, 20) == "computed over records [#0, #20); it has [#7, #20) now");
}

@("ScriptLogs.mark: every log read is said with the records computed over, a file loaded too")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_range");
    scope (exit)
        f.close();
    const id = f.open("a.log", cast(const(ubyte)[]) "one\ntwo\n").to!uint;
    auto logs = new ScriptLogs(f.logs, null, false);
    scope (exit)
        logs.close();
    logs.open(DocumentId(id));
    auto result = ToolResult("answer", JSONValue(string[string].init));
    logs.mark(result, true);
    assert(result.text.canFind("Log " ~ id.to!string ~ ": computed over records [#0, #2)"), result.text);
    assert("partial" !in result.structured.object && result.structured["ranges"][0]["from"].integer == 0);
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
    assert(result.text.canFind("Log " ~ stream.to!string ~ ": computed over records [#0, #5), a stream: more may come"),
        result.text);
    assert("partial" !in result.structured.object, "a stream needs no partial");
}
