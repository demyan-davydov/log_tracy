//! ScriptLogs: the logs of one run of a program (mcp/tools/run_script), opened for the engine as it
//! asks for them (open: a log_algebra/evaluation.LogOpener over InvestigationLogs.lease), those the program opens
//! (openPath, openById, and the files sent in a log opened as logs: openAttachment) held for the investigation of the
//! run, the files sent in a log as the program lists them (AttachmentHost: their kinds by their first bytes, read a few
//! at a time) and the tabs of the user as the program reads them (TabHost), each
//! with a lease of its own beside the evaluation's, for the answer to read. A wait of the program
//! lets them go, so that it holds nothing of a stream meanwhile (the waits: mcp/tools/log_waits); a log read again takes the lease's
//! place, and one not read again is leased for the answer alone (leaseAgain). A log still loading
//! is read as far as it is loaded (whileLoading); and what the answer says of
//! the logs read (mark); each read by the zone its investigation gave its file (mcp/log_zones), or the one the program
//! gave it (giveZone), noted for the investigation until run_script saves it (givenZones); whether the ring of a stream
//! read needs its room back
//! (yields, asked by the stop of the run from any thread). Its errors are of the engine (CoreException), told from the types of
//! InvestigationLogs, never from their text. Used by the thread of the script while it runs, by the
//! thread of the call after it; closed on every path (docs/stories/scripts.md, the plan of scripts, stage 2).
module mcp.tools.script_logs;

import domain.document_id : DocumentId;
import domain.index.record_store : RecordsLease;
import log_algebra.evaluation : DescribedLog, OpenedLog;
import core.time : Duration;
import log_algebra.log_ref : LogReading;
import mcp.agent_scans : AgentScans;
import mcp.tools.log_waits : LogWaits;
import mcp.log_zones : GivenZone, GivenZones, LogZones, utcText;
import log_core.rule_filter : FilterSet;
import log_script.script_attachments : AttachedFile, AttachmentHost;
import log_script.script_tabs : TabHost, TabPart;
import mcp.user_tabs : UserTabs;
import mcp.log_texts : attachedData, attachedText;
import mcp.logs : LogInfo, InvestigationLogs;
import mcp.investigation_id : InvestigationId;
import utils.interval_set : Interval;
import mcp.tool : ToolResult;
import std.typecons : Nullable;

//! A read of a log not loaded to its end (ScriptLogs.whileLoading): one loading then, or one whose load had ended before
//! its end (log_texts.whyEnded of `info`: no more will load): the log as it was then and the records [from, to)
//! read; of a list of its files only (filesOnly), [from, to) are the records it had then, none of them read
struct LoadingRead
{
    LogInfo info;
    size_t from, to;
    bool filesOnly; //!< only its files were listed (attachments): the records it had then, none read
}

//! A log a run read: as it was when last read, and its records
struct ScriptLog
{
    LogInfo info;
    RecordsLease lease; //!< none while not held
    size_t from, to; //!< the records [from, to) the program computed over, those of the last read
    bool held; //!< the lease is taken: false after a wait, until it is read or leased again
    size_t firstTo; //!< the end of the first read: less than `to` for a log that grew over a wait
    Nullable!LoadingRead loading; //!< its last read while it was loading, kept once it is read loaded; null: none
}

//! How a run ended, for what its answer says of the logs it read (ScriptLogs.mark)
enum RunEnd
{
    answered, //!< with an answer: the records each log was computed over
    failed, //!< with an error: no ranges
    timedOut, //!< with an error, past its time
}

// A file sent in a log a program opened (openAttachment), with the format asked
private struct AttachmentAsked
{
    DocumentId log;
    size_t file;
    string format;
}

//! The most logs one program may open (openLog)
enum size_t maxOpenedByProgram = 8;

//! The zones given by programs so far, of every run: a test of a call on another thread knows by it that its
//! program got that far. One of the process: right while the D tests run on one thread (dub.sdl, unittest)
version (unittest) package shared size_t zonesGiven;

//! @brief The logs of one run. Not thread-safe but yields(): the thread of the script opens them,
//! the thread of the call reads them once the script's has ended
final class ScriptLogs : TabHost, AttachmentHost
{
    // The records of the logs opened, for yields(): replaced whole as a log opens, never changed
    private static final class Watched
    {
        import domain.index.record_store : Records;

        const(Records)[] records;
    }

    private InvestigationLogs _logs;
    private InvestigationId _investigation; // of the run: what it opens is held for it
    private LogZones _zones;
    private GivenZones _given; // the zones the program gave the files
    private bool delegate() _cancelled;
    private ScriptLog[] _opened; // in the order they were opened
    private LogInfo[uint] _described; // the logs the program named, as they were then
    private LogInfo[] _byProgram; // those it opened (openLog), as they were then, in that order
    private string[2][] _asked; // the path and format of each openLog that gave a log: asked again, the same log
    private AttachmentAsked[] _askedFiles; // each file sent in a log the program opened: asked again, the same log, but
                                           // for a file more of which came since
    private LoadingRead[] _listedLoading; // the logs whose files the program listed while they loaded
    version (unittest) package void delegate() beforeKinds; // called before the files of a batch are opened
    private LogReading[uint] _keptTo; // of the values kept it read: of each log the reading of the shortest snapshot
    private string _home;
    private LogWaits _waits; // the waits for logs and what loading() said last
    private shared Watched _watched; // the records of _opened, for yields() alone: read without a lock; null: none

    //! @param investigation - of the run: the logs the program opens are held for it
    //! @param zones - the investigation gave the files of logs: each is read by its own; null: none is
    //! @param cancelled - of the call: stops a wait for the store's thread; null: never
    //! @param home - of the user, for a path starting with ~
    //! @param scans - bounds the runs waiting at once (AgentScans.waiting); null: no bound
    this(InvestigationLogs logs, InvestigationId investigation, LogZones zones, bool delegate() cancelled = null, string home = null,
        AgentScans scans = null)
    {
        _logs = logs;
        _investigation = investigation;
        _zones = zones;
        _cancelled = cancelled;
        _home = home;
        _waits = LogWaits(logs, cancelled, scans);
    }

    //! @brief The LogDescriber of the evaluation of the run: the columns and the clock of a log, no record read,
    //!   of a log still loading too
    //! @throws CoreException: logClosed for a log the session hasn't; cancelled for a store that
    //!   didn't serve, or a call cancelled
    DescribedLog describe(DocumentId log)
    {
        const info = served(log, () => _logs.info(log.toInt, _cancelled));
        _described[log.toInt] = info;
        return DescribedLog(info.columns, clockOf(info.fileKey));
    }

    // What `ask` gives of the log `log`, a refusal of the session as an error of the engine
    private T served(T)(DocumentId log, scope T delegate() ask)
    {
        import log_algebra.core_error : internalFault, logClosed;
        import mcp.logs : NoSuchLog;
        import mcp.store_access : StoreRefused;

        enum where = "logs"; // the evaluation names the operation that asked
        try
            return ask();
        catch (NoSuchLog e)
            throw logClosed(where, e.msg, "list_investigations tells the logs of the investigations");
        catch (StoreRefused e)
            throw unserved(where, e);
        catch (Exception e)
            throw internalFault(where, e.msg);
    }

    // A store that didn't serve `where`, as the engine says it: cancelled, to run again if it was busy
    private static Exception unserved(string where, imported!"mcp.store_access".StoreRefused e)
    {
        import log_algebra.core_error : CoreError, CoreErrorKind, CoreException;
        import mcp.store_access : StoreRefusal;

        return new CoreException(CoreError(CoreErrorKind.cancelled, where, e.msg,
            e.why == StoreRefusal.busy ? "run the program again in a moment" : null));
    }

    // Refuses a log `where` would open past the most a program opens (maxOpenedByProgram), unless the program asked
    // for it before (`askedBefore`); `keep`, how to keep logs for later programs, begins the hint of the refusal
    private void refuseOverOpened(string where, bool askedBefore, string keep)
    {
        import log_algebra.core_error : badArgument;
        import std.format : fmt = format;

        if (_byProgram.length >= maxOpenedByProgram && !askedBefore)
            throw badArgument(where, fmt!"a program opens at most %s logs"(maxOpenedByProgram),
                keep ~ "; another program may open more");
    }

    //! @brief The LogOpener of the evaluation of the run: the log with its records; one still loading as far as it is
    //! loaded (whileLoading, mark say so)
    //! @throws CoreException: as describe
    OpenedLog open(DocumentId log)
    {
        import log_algebra.core_error : CoreError, CoreErrorKind, CoreException;
        import log_algebra.log_ref : LogRef;

        enum where = "logs";
        LogInfo info;
        RecordsLease lease = served(log, () => _logs.lease(log.toInt, info, _cancelled));
        auto records = lease.records;
        auto read = ScriptLog(info, lease, records.first, records.length, true, records.length);
        if (!info.state.loaded)
            read.loading = LoadingRead(info, records.first, records.length);
        bool again;
        foreach (ref opened; _opened)
            if (opened.info.id == log)
            {
                read.firstTo = opened.firstTo;
                if (read.loading.isNull)
                    read.loading = opened.loading; // read while loading before a wait: what it got then stays so
                opened = read;
                again = true;
            }
        if (!again)
            _opened ~= read;
        watch();
        return OpenedLog(LogRef(log, info.generation), lease, clockOf(info.fileKey));
    }

    //! @brief Opens the log at `path` for a program (openLog), its format detected, or the format of the id `format`
    //! (null: detected), held for the investigation of the run (InvestigationLogs.open)
    //! @throws CoreException: badArgument for a path that can't be opened, a format there is none of or past
    //!   maxOpenedByProgram logs; cancelled
    DocumentId openPath(string path, string format)
    {
        import mcp.tools.arguments : resolvePath;
        import std.algorithm.searching : canFind;

        enum where = "openLog", usage = "an absolute path of a log file, ~/ for the home folder";
        if (format !is null)
            knownFormat(format);
        LogInfo info = asked(where, usage, {
            const resolved = resolvePath(path, _home);
            // counted by logs: another format of a file is another log
            const string[2] ask = [resolved, format];
            refuseOverOpened(where, _asked.canFind(ask), "keep the logs in fields of the investigation: investigation.ecu = openLog(path)");
            scope (success)
                if (!_asked.canFind(ask))
                    _asked ~= ask;
            return _logs.open(resolved, format, _investigation, _cancelled);
        });
        noteByProgram(info);
        return info.id;
    }

    //! @brief Takes the log `id` for a program (openLogById), held for the investigation of the run (InvestigationLogs.take);
    //!   the
    //! answer doesn't name it as opened: the model gave its id
    //! @throws CoreException: badArgument for an id it may not take, saying why; cancelled
    DocumentId openById(DocumentId id)
    {
        return asked("openLogById", "the id of a tab of the user (list_tabs) or of a log of an investigation, as log.id() gives "
            ~ "it", () => _logs.take(id.toInt, _investigation, _cancelled)).id;
    }

    //! The filter sets of a tab (TabHost.rules)
    const(FilterSet)[] rules(DocumentId tab)
    {
        return asked("filter", tabUsage, () => _logs.userTabs.rules(tab, _cancelled));
    }

    //! The records selected in a tab, UserTabs.intervalsLimit intervals at most (TabHost.selection)
    TabPart selection(DocumentId tab)
    {
        const part = asked("selected", tabUsage, () => _logs.userTabs.selection(tab, UserTabs.intervalsLimit,
            _cancelled));
        return TabPart(part.intervals, part.hasMore, part.count);
    }

    //! The records anchored in a tab, UserTabs.intervalsLimit intervals at most (TabHost.anchors)
    TabPart anchors(DocumentId tab)
    {
        return intervalsOf(asked("anchored", tabUsage, () => _logs.userTabs.anchors(tab, _cancelled)),
            UserTabs.intervalsLimit);
    }

    //! The record of the current row of a tab (TabHost.current)
    bool current(DocumentId tab, out size_t record)
    {
        const part = asked("active", tabUsage, () => _logs.userTabs.selection(tab, UserTabs.currentOnly, _cancelled));
        record = part.current;
        return part.hasCurrent;
    }

    private enum tabUsage = "the id of a tab of the user, as list_tabs gives it";

    //! The files the log keeps an index of read in one go on the store's thread for their kinds (attachments)
    enum size_t kindsAtOnce = 64;

    //! The files sent in a log of the session (AttachmentHost.attachments): their kinds by their first bytes, read
    //! kindsAtOnce files at a time. Once `stopped`, those read so far: the run stops, its program gets none of them
    //! (log_script guarded makes the stop its error). A log loading is noted as listed while loading (whileLoading)
    AttachedFile[] attachments(DocumentId log, scope bool delegate() stopped)
    {
        import domain.attachment_kind : AttachmentKind, attachmentKindHead;
        import domain.attachments : readAttachment;
        import log_algebra.core_error : badArgument;
        import std.algorithm.comparison : min;
        import std.conv : to;
        import std.format : fmt = format;
        import utils.tr_text : TrTextException;

        LogInfo info;
        const list = served(log, () => _logs.attachments(log.toInt, info, _cancelled));
        if (!info.state.loaded)
            _listedLoading ~= LoadingRead(info, info.state.firstRecord, info.state.records, true);
        auto files = new AttachedFile[list.length];
        for (size_t from = 0; from < list.length; from += kindsAtOnce)
        {
            if (stopped())
                return files[0 .. from]; // the run stops: what it got is no answer
            version (unittest)
                if (beforeKinds !is null)
                    beforeKinds();
            const end = min(list.length, from + kindsAtOnce);
            size_t[] ids;
            foreach (ref a; list[from .. end])
                ids ~= a.id;
            string[] refusals;
            LogInfo now;
            auto opened = served(log, () => _logs.openAttachments(log.toInt, ids, refusals, now, _cancelled));
            scope (exit)
                foreach (file; opened)
                    if (file !is null)
                        file.close();
            if (now.generation != info.generation) // the ids are of another reading now: its files are others
                throw badArgument("attachments", fmt!("log %s was read anew from its file meanwhile: list its "
                    ~ "attachments again")(log.toInt), "log.attachments() again");
            foreach (k, ref a; list[from .. end])
            {
                const(ubyte)[] head;
                if (auto file = opened[k])
                {
                    opened[k] = null; // closed by readAttachment
                    try
                        head = readAttachment(file, attachmentKindHead);
                    catch (TrTextException)
                    {
                        // unread: its kind by its name alone
                    }
                }
                const kind = AttachmentKind(a, head);
                AttachedFile file = {id: a.id, name: a.name, date: a.date,
                    sizeKnown: a.started, size: a.size,
                    packets: a.packets, received: a.received, inTurn: a.inTurn, state: a.state.to!string,
                    firstRecordNumber: a.record, lastRecordNumber: a.lastRecord, hasSerial: a.hasSerial, serial: a.serial,
                    error: a.error, osError: a.osError, kind: kind.kind, logFormat: kind.logFormat};
                files[from + k] = file;
            }
        }
        return files;
    }

    //! The file `file` sent in the log `log` opened as a log for the investigation of the run
    //! (AttachmentHost.openAttachment, InvestigationLogs.openAttachedLog): named in the answer as a log the program opened,
    //! counted in maxOpenedByProgram
    DocumentId openAttachment(DocumentId log, size_t file, string format, scope bool delegate() stopped)
    {
        import log_algebra.core_error : logClosed;
        import mcp.logs : NoSuchLog;
        import std.algorithm.searching : canFind;

        enum where = "openAttachment", usage = "the id of a file of log.attachments(); its format is detected as "
            ~ "openLog(path) detects it, or log.openAttachment(id, format)";
        if (format !is null)
            knownFormat(format);
        const ask = AttachmentAsked(log, file, format);
        enum keep = "keep the logs in fields of the investigation: investigation.inner = log.openAttachment(0)";
        refuseOverOpened(where, _askedFiles.canFind(ask), keep);
        LogInfo info = asked(where, usage, () {
            try
                return _logs.openAttachedLog(log.toInt, file, format, _investigation,
                    () => stopped() || (_cancelled !is null && _cancelled()),
                    () => refuseOverOpened(where, false, keep)); // asked before, but more of the file came
            catch (NoSuchLog e) // let go meanwhile: closed, not a wrong argument
                throw logClosed(where, e.msg, "list_investigations tells the logs of the investigations");
        });
        if (!_askedFiles.canFind(ask))
            _askedFiles ~= ask;
        noteByProgram(info);
        return info.id;
    }

    // What `ask` gives of the session, its refusals as errors of the engine: a wrong argument the program may catch,
    // a store that didn't serve as cancelled
    private T asked(T)(string where, string usage, scope T delegate() ask)
    {
        import log_algebra.core_error : badArgument;
        import mcp.store_access : StoreRefused;
        import mcp.tool_error : ToolError;

        try
            return ask();
        catch (StoreRefused e)
            throw unserved(where, e);
        catch (ToolError e)
            throw badArgument(where, e.msg, usage);
    }

    private void noteByProgram(in LogInfo info)
    {
        import std.algorithm.searching : canFind;

        if (!_byProgram.canFind!(o => o.id == info.id))
            _byProgram ~= info;
    }

    // Refuses a format there is none of, naming those there are
    private static void knownFormat(string id)
    {
        import formats.registry : formatInfos;
        import log_algebra.core_error : badArgument;
        import std.algorithm.iteration : map;
        import std.algorithm.searching : canFind;
        import std.format : format;

        const all = formatInfos;
        if (!all.canFind!(f => f.id == id))
            throw badArgument("openLog", format!"there is no format %s"(id), format!"the formats: %-(%s, %)"(
                all.map!(f => f.id)));
    }

    //! @returns whether the log `log` is still loading: false once the load reached its end, a stream's too, or
    //!   will go no further (its source lost, its load failed: LogWaits.loading)
    bool loading(DocumentId log)
    {
        return _waits.loading(log, () => served(log, () => _logs.info(log.toInt, _cancelled)));
    }

    //! @brief Waits, no longer than `timeout`, until the log has `records` records, until it is loaded if
    //! `records` is null (LogWaits.wait). The logs are
    //! let go first: the evaluation of the run reads them anew after it (LogSources.release, by the caller)
    //! @returns true if it did; false if the time ran out, or the log won't grow any more
    //! @throws CoreException: logClosed for a log gone or read anew since it was read; badArgument for one that
    //!   failed to load; cancelled
    bool wait(DocumentId log, Nullable!size_t records, Duration timeout)
    {
        letGo();
        const read = find(log);
        return _waits.wait(log, records, timeout,
            read is null ? Nullable!uint.init : Nullable!uint(read.info.generation));
    }

    //! @brief Names in `result` the logs the program opened, each as it is now; of one that can't be asked now (closed,
    //! the store busy) its id and path, not how much it has
    void noteOpened(ref ToolResult result)
    {
        import mcp.log_texts : endedText, loadStatus, putLoadState;
        import mcp.store_access : StoreRefused;
        import mcp.tool : addNote;
        import std.format : format;
        import std.json : JSONType, JSONValue;

        JSONValue[] list;
        bool served = true; // the store: once it refused, the others aren't asked, each would wait as long
        foreach (opened; _byProgram)
        {
            LogInfo info = opened;
            bool known;
            // Asked without the cancel of the run: of one stopped by its time or its memory it is requested, and a
            // store thread would drop the question
            if (served)
                try
                {
                    info = _logs.info(opened.id.toInt);
                    known = true;
                }
                catch (StoreRefused)
                    served = false;
                catch (Exception)
                {
                    // closed: how much it has is not said
                }
            const zone = zoneOf(info.fileKey);
            JSONValue one = ["logId": JSONValue(cast(long) info.id.toInt), "path": JSONValue(info.path)];
            string line = format!"Opened log %s: %s"(info.id.toInt, info.attachedFrom.isSet
                ? attachedText(info.attachedFrom) : info.path);
            if (known)
            {
                one["records"] = cast(long) info.state.records;
                line ~= ", " ~ (info.state.loadGoesOn ? loadStatus(info)
                    : format!"%,d records"(info.state.records) ~ endedText(info));
                putLoadState(one, info);
            }
            if (info.attachedFrom.isSet)
                one["attachmentOf"] = attachedData(info.attachedFrom);
            if (!zone.isNull)
            {
                one["timeZoneMinutes"] = zone.get;
                line ~= ", its times read by " ~ utcText(zone.get) ~ ", given by a program";
            }
            list ~= one;
            addNote(result, line);
        }
        if (list.length && result.structured.type == JSONType.object)
            result.structured["opened"] = list;
    }

    //! @brief Notes the zone `minutes` a program gave the log `log` (null: lets it go) for the file of the log, as
    //! the run read it (log_script ScriptHost.zoneGiven): the run reads it so, its investigation once run_script saves
    //! it
    //! @throws CoreException (internal) for a log the run didn't read: the program names a set of it
    void giveZone(DocumentId log, Nullable!int minutes)
    {
        import log_algebra.core_error : internalFault;

        auto named = log.toInt in _described;
        auto opened = find(log);
        if (named is null && opened is null)
            throw internalFault("setTimeZone", "log " ~ log.toString ~ " was not named by the program");
        const fileKey = named !is null ? named.fileKey : opened.info.fileKey;
        version (unittest)
        {
            import core.atomic : atomicOp;

            atomicOp!"+="(zonesGiven, 1);
        }
        _given.give(fileKey, minutes);
    }

    //! @returns the zones the program gave the files of logs, null letting one go; in the order first given
    const(GivenZone)[] givenZones() const
    {
        return _given.all;
    }

    // The zone of the file `fileKey` (LogInfo.fileKey): given by the program, else by the investigation; null: none
    private Nullable!int zoneOf(string fileKey) const
    {
        Nullable!int given;
        if (_given.find(fileKey, given))
            return given;
        return _zones is null ? Nullable!int.init : (cast() _zones).of(fileKey);
    }

    // The clock of the file `fileKey` (LogInfo.fileKey): by the zone given to it, else as the log says
    private auto clockOf(string fileKey)
    {
        import log_algebra.clock : LogClock;

        const zone = zoneOf(fileKey);
        return zone.isNull ? LogClock.init : LogClock.zoned(zone.get);
    }

    //! @returns the logs the program read while they were not loaded to their end (LoadingRead), each as it was at its last read so and the records
    //!   read then, in the order opened: one read again once loaded too (what the program got before stays of then);
    //!   after them those whose files alone it listed while they loaded (attachments), with the records they had then
    const(LoadingRead)[] whileLoading() const
    {
        import std.algorithm.searching : canFind;

        const(LoadingRead)[] all;
        foreach (ref opened; _opened)
            if (!opened.loading.isNull)
                all ~= opened.loading.get;
        foreach (ref listed; _listedLoading) // its files listed, its records not read
            if (!all.canFind!(read => read.info.id == listed.info.id))
                all ~= listed;
        return all;
    }

    //! @returns the logs read, in the order they were opened
    const(ScriptLog)[] opened() const
    {
        return _opened;
    }

    //! @brief Leases again the logs let go by a wait and not read since, for the answer to print their
    //! records; what the program computed over stays as it was (ScriptLog.from, to). One closed or
    //! read anew meanwhile stays not held
    void leaseAgain()
    {
        foreach (ref opened; _opened)
        {
            if (opened.held)
                continue;
            try
            {
                LogInfo info;
                auto lease = _logs.lease(opened.info.id.toInt, info, _cancelled);
                if (info.generation != opened.info.generation)
                    continue;
                opened.lease = lease;
                opened.held = true;
            }
            catch (Exception)
            {
                // closed, or the store busy: its records can't be printed
            }
        }
        watch();
    }

    //! @returns the log `log` the program named (opened, took or read from a field) as it is now, for the answer of
    //!   a log, asked of the store's thread (waits for it, as long as the run isn't cancelled); as it was when named
    //!   if the session can't tell now (let go, the store busy)
    LogInfo infoNow(DocumentId log) const
    {
        auto named = log.toInt in _described;
        LogInfo info = named !is null ? *named : LogInfo(log);
        foreach (ref opened; _byProgram)
            if (opened.id == log)
                info = opened;
        try
            return (cast() _logs).info(log.toInt, _cancelled); // asks the store, changes nothing of the run
        catch (Exception)
            return info;
    }

    //! @returns the log `log` if it was read; null otherwise
    const(ScriptLog)* find(DocumentId log) const
    {
        foreach (ref opened; _opened)
            if (opened.info.id == log)
                return &opened;
        return null;
    }

    //! @brief Notes the readings of a value kept that the program read as it was kept (a list, a table, spans; not
    //! a set that goes on with its log: ScriptResult.eachFixed) (log_algebra/value, readingsOf):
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

    //! @brief Says in `result` what the run read of its logs, by how it `ended`. Answered: the records of each log it
    //! computed over (ranges), and those the log has now if it has others: of a log read, as far as the run read it, but no further than a
    //! value kept it read of it was found in (an end to go on from, nothing missed); of a log only
    //! such values are of, theirs. A log read shorter before a wait is said up to where
    //! (beforeWaitTo): values got then stay as they were. Failed: no ranges; of a log read while loading, how far it
    //! was read (and that it was read again once loaded). Timed out: as failed, and a file still loading as the answer
    //! is written is told to run again once it is loaded; none whose file is lost or whose load failed. Every way,
    //! the logs read while loading are listed (whileLoading);
    //! that a stream goes on, and that a log was read anew (log_texts.markRenumbered), of an answer only
    void mark(ref ToolResult result, RunEnd ended)
    {
        import mcp.log_texts : loadStatus, markRenumbered;
        import mcp.tool : addNote;
        import std.format : format;
        import std.algorithm.sorting : sort;
        import std.json : JSONType, JSONValue;

        const answered = ended == RunEnd.answered;
        JSONValue[] ranges;
        bool[uint] said;
        // The records [from, to) computed over of a log that has [nowFrom, nowTo): its note, without an end
        string range(uint id, size_t from, size_t to, size_t nowFrom, size_t nowTo)
        {
            JSONValue one = ["logId": JSONValue(cast(long) id), "from": JSONValue(cast(long) from),
                "to": JSONValue(cast(long) to)];
            if (nowFrom != from || nowTo != to)
                one["now"] = JSONValue(["from": JSONValue(cast(long) nowFrom), "to": JSONValue(cast(long) nowTo)]);
            ranges ~= one;
            said[id] = true;
            return format!"Log %s: %s"(id, rangeText(from, to, nowFrom, nowTo));
        }

        // Whether the log `id` will be loaded still, as the answer is written: a file past its time is told to run
        // again. Asked without the cancel of the run: the stop of one past its time is requested, a store thread
        // would drop the question
        bool stillLoading(uint id)
        {
            try
                return willLoad(_logs.info(id));
            catch (Exception)
                return false; // gone or busy: nothing to tell
        }

        foreach (ref opened; _opened)
        {
            const info = opened.info;
            const id = info.id.toInt;
            if (!answered) // nothing was computed
            {
                if (!info.state.loaded)
                    addNote(result, format!"Log %s: read %s%s"(id, howFar(info), ended == RunEnd.timedOut
                        && willLoad(info) && stillLoading(id) ? "; the log is still loading: run again once it is loaded"
                        : ""));
                else if (!opened.loading.isNull) // read while loading before a wait, as whileLoading names it
                    addNote(result, format!"Log %s: read %s, then again once it was loaded"(id,
                        howFar(opened.loading.get.info)));
                continue;
            }
            const from = opened.from, end = opened.to;
            size_t nowFrom = from, nowTo = end;
            if (!info.state.loaded || info.state.streamGoesOn)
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
            // What the program got before a wait was computed over no more than the first read had
            const shorter = opened.firstTo < to;
            if (shorter)
                ranges[$ - 1]["beforeWaitTo"] = JSONValue(cast(long) opened.firstTo);
            if (!info.state.loaded)
                note ~= ", " ~ howFar(info) ~ (willLoad(info) ? "; log.waitLoaded() first to cover all of it" : "");
            else if (info.state.streamGoesOn)
                note ~= ", a stream: more may come";
            addNote(result, note);
            if (shorter)
                addNote(result, format!("Log %s: before it waited the program read it up to #%s: what it got then "
                    ~ "covers no record from there on")(id, opened.firstTo));
        }
        bool[uint] listedSaid; // a log listed twice: noted once
        foreach (ref listed; _listedLoading)
        {
            const read = find(listed.info.id); // read while loading too: its own note says how far
            if ((read is null || read.loading.isNull) && !(listed.info.id.toInt in listedSaid))
            {
                listedSaid[listed.info.id.toInt] = true;
                addNote(result, format!"Log %s: its attachments listed %s"(listed.info.id.toInt, howFar(listed.info))
                    ~ (willLoad(listed.info) ? "; log.waitLoaded() first to list all of them" : ""));
            }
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
        JSONValue[] loading;
        foreach (ref read; whileLoading)
            loading ~= JSONValue(cast(long) read.info.id.toInt);
        if (loading.length && result.structured.type == JSONType.object)
            result.structured["whileLoading"] = loading;
        if (answered)
            foreach (ref opened; _opened)
            {
                markRenumbered(result, opened.info);
                _logs.renumberedSaid(opened.info);
            }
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
            if (opened.held)
                watched.records ~= opened.lease.records;
        atomicStore(_watched, cast(shared) watched);
    }

    //! @brief Lets its leases go; again: nothing
    void close()
    {
        letGo();
        _opened = null;
    }

    // Lets the leases go, what was read of the logs kept. Not while a scan reads them (yields)
    private void letGo()
    {
        import core.atomic : atomicStore;

        atomicStore(_watched, cast(shared Watched) null);
        foreach (ref opened; _opened)
        {
            destroy(opened.lease);
            opened.held = false;
        }
    }
}

//! @returns the records `records` (ascending, as UserTabs.anchors gives them) as intervals, adjacent ones joined,
//!   `max` intervals at most: past them, hasMore; count, all of them
package TabPart intervalsOf(const(size_t)[] records, size_t max)
{
    Interval[] intervals;
    bool hasMore;
    foreach (record; records)
        if (intervals.length && intervals[$ - 1].last + 1 == record)
            intervals[$ - 1].last = record;
        else if (intervals.length && intervals[$ - 1].last >= record)
            continue; // once
        else if (intervals.length < max)
            intervals ~= Interval(record, record);
        else
        {
            hasMore = true;
            break;
        }
    return TabPart(intervals, hasMore, records.length);
}

@("intervalsOf: records as intervals, adjacent ones joined; past the most, hasMore; all of them counted")
unittest
{
    assert(intervalsOf([2, 3, 4, 9, 11, 12], 9) == TabPart([Interval(2, 4), Interval(9, 9), Interval(11, 12)], false, 6));
    assert(intervalsOf([2, 3, 9, 11], 2) == TabPart([Interval(2, 3), Interval(9, 9)], true, 4));
    assert(intervalsOf([2, 3, 4], 1) == TabPart([Interval(2, 4)], false, 3), "joined: one interval, none more");
    assert(intervalsOf(null, 5) == TabPart.init);
}

// How far a log read while loading had got, a clause after "computed over [...]," or "read": a file by its part
// loaded; one that will load no further by why (its file lost, its load failed); a stream in its first pass has no
// size to be a part of
private string howFar(in LogInfo info)
{
    import mcp.log_texts : loadStatus, whyEnded;

    if (const why = whyEnded(info))
        return "as far as it was loaded, it will load no further: " ~ why;
    return info.state.expectsMore ? "while what the stream had at first was still being read"
        : "as far as it was loaded: " ~ loadStatus(info);
}

// Whether the log of `info` will be loaded, worth waiting for (waitLoaded) or running again for: a file whose load
// goes on; not one loaded, lost or failed (LogWaits refuses to wait for it), nor a stream in its first pass, which
// may stay in it for long
private bool willLoad(in LogInfo info)
{
    return info.state.loadGoesOn && !info.state.expectsMore;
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
    import core.time : MonoTime, msecs;
    import mcp.tools.log_waits : pollSlice;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import mcp.tool_testing : notesOf, RefusingWhenCancelled, ToolFixture;
    import std.algorithm.searching : canFind, startsWith;
    import std.conv : to;
    import std.exception : collectException;

    // What a log still loading is told past its time: asked for by the positive checks and the negative ones
    private enum runAgain = "run again";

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
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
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
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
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
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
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
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    auto e = openError(logs, 7);
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.message.canFind("no log with id 7")
        && e.error.hint.canFind("list_investigations"), e is null ? "none" : e.msg);
}

@("ScriptLogs.open: a store that didn't serve is a cancel of the engine: cancelled, stopping, busy with a hint")
unittest
{
    import core.thread : Thread;
    import core.time : Duration, msecs, seconds;
    import domain.document : Document;
    import domain.document_store : DocumentStore;
    import domain.log_document : LogDocument;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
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
        auto session = new InvestigationLogs(store, new QueueStoreThread(budget),
            (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
        const id = session.open(path, null, InvestigationId(1)).id.toInt;
        scope (exit)
            session.closeAll();
        if (refusing)
            session.refuse();
        auto logs = new ScriptLogs(session, InvestigationId(1), null, cancelled);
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
    assert(cancelled.error.message.canFind("cancelled") && !cancelled.error.message.canFind("stopping")
        && cancelled.error.hint is null, cancelled.msg);
    const stopping = refusedBy(30.seconds, () => false, true);
    assert(stopping.error.message.canFind("stopping") && stopping.error.hint is null, stopping.msg);
    const busy = refusedBy(20.msecs, () => false);
    assert(busy.error.message.canFind("busy") && busy.error.hint.canFind("again"), busy.msg);
}

@("ScriptLogs.open: a log loading is read as far as loaded; the answer says so, how to cover all of it, and whileLoading")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_loading");
    scope (exit)
        f.close();
    const id = f.openLoading(20).to!uint;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    assert(logs.open(DocumentId(id)).lease.records.length == 20, "no stop");
    assert(logs.whileLoading.length == 1 && logs.whileLoading[0].info.id == DocumentId(id)
        && !logs.whileLoading[0].info.state.loaded);
    auto result = ToolResult("answer", JSONValue(string[string].init));
    logs.mark(result, RunEnd.answered);
    const far = howFar(logs.opened[0].info);
    assert(result.text.canFind("Log " ~ id.to!string ~ ": ") && result.text.canFind("[#0, #20)") && result.text.canFind(far)
        && result.text.canFind("log.waitLoaded()"), result.text);
    assert(result.structured["whileLoading"].array.length == 1 && result.structured["whileLoading"][0].integer == id
        && notesOf(result).length == 1);
    assert(result.structured["ranges"][0]["to"].integer == 20, result.text);
}

@("ScriptLogs.mark: a failed run over a log loading says how far it read and whileLoading, no ranges; past its time, to run again")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_loading_failed");
    scope (exit)
        f.close();
    const id = f.openLoading(20).to!uint;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    logs.open(DocumentId(id));
    auto failed = ToolResult("error", JSONValue(string[string].init), true);
    logs.mark(failed, RunEnd.failed);
    const far = howFar(logs.opened[0].info);
    assert(failed.text.canFind("Log " ~ id.to!string ~ ": ") && failed.text.canFind(far), failed.text);
    assert(failed.structured["whileLoading"][0].integer == id && "ranges" !in failed.structured.object);
    assert(!failed.text.canFind(runAgain), "not past its time");
    auto late = ToolResult("error", JSONValue(string[string].init), true);
    logs.mark(late, RunEnd.timedOut);
    assert(late.text.canFind(runAgain), late.text);
}

@("ScriptLogs.mark: a stream in its first pass is said read as far as it got, not by a part of a size it has not")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_stream_first");
    scope (exit)
        f.close();
    const id = f.openStreamLoading(5).to!uint;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    logs.open(DocumentId(id));
    auto result = ToolResult("answer", JSONValue(string[string].init));
    logs.mark(result, RunEnd.answered);
    const far = howFar(logs.opened[0].info);
    assert(far.canFind("stream") && !far.canFind("%"), far);
    assert(result.text.canFind("Log " ~ id.to!string ~ ": ") && result.text.canFind("[#0, #5)") && result.text.canFind(far)
        && !result.text.canFind("%"), result.text);
    assert(result.structured["whileLoading"][0].integer == id);
    foreach (ended; [RunEnd.failed, RunEnd.timedOut])
    {
        auto failed = ToolResult("error", JSONValue(string[string].init), true);
        logs.mark(failed, ended);
        assert(failed.text.canFind("Log " ~ id.to!string ~ ": ") && failed.text.canFind(far)
            && !failed.text.canFind(runAgain), failed.text);
    }
}

@("ScriptLogs.whileLoading: a log read while loading stays so once read again after it loaded, with the records read then")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs;
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_loading_again");
    scope (exit)
        f.close();
    const id = f.openLoading(20).to!uint;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    logs.open(DocumentId(id));
    const far = howFar(logs.opened[0].info);
    const deadline = MonoTime.currTime + 3000.msecs;
    while (!f.logs.info(id).state.loaded && MonoTime.currTime < deadline)
    {
        f.store.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    assert(f.logs.info(id).state.loaded);
    auto late = ToolResult("error", JSONValue(string[string].init), true);
    logs.mark(late, RunEnd.timedOut);
    assert(late.text.canFind(far) && !late.text.canFind(runAgain), "loaded by the answer: " ~ late.text);
    logs.open(DocumentId(id)); // read again, loaded
    auto failed = ToolResult("error", JSONValue(string[string].init), true);
    logs.mark(failed, RunEnd.failed);
    assert(failed.text.canFind("Log " ~ id.to!string ~ ": ") && failed.text.canFind(far) && failed.text.canFind("then again"),
        "what whileLoading names is said: " ~ failed.text);
    assert(logs.whileLoading.length == 1 && logs.whileLoading[0].info.id == DocumentId(id)
        && logs.whileLoading[0].from == 0 && logs.whileLoading[0].to == 20 && !logs.whileLoading[0].info.state.loaded);
    auto result = ToolResult("answer", JSONValue(string[string].init));
    logs.mark(result, RunEnd.answered);
    assert(result.structured["whileLoading"][0].integer == id, result.structured.toString);
}

@("rangeText: the records computed over, and those the log has now if it has others")
unittest
{
    import std.algorithm.searching : count;
    import std.string : indexOf;

    const same = rangeText(0, 20, 0, 20);
    assert(same.canFind("[#0, #20)") && same.count("[#") == 1, same);
    // What was computed over, then what the log has
    foreach (now; [[0, 35], [7, 20]])
    {
        const text = rangeText(0, 20, now[0], now[1]);
        const computed = text.indexOf("[#0, #20)"), has = text.indexOf("[#" ~ now[0].to!string ~ ", #" ~ now[1].to!string ~ ")");
        assert(computed >= 0 && has > computed && text.count("[#") == 2, text);
    }
}

@("ScriptLogs.wait: of one log a poll at most, however soon what is waited for is there; with no time, at once")
unittest
{
    import core.time : MonoTime, seconds;

    auto f = ToolFixture.make("script_logs_pace");
    scope (exit)
        f.close();
    const id = DocumentId(f.openText(10).to!uint);
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    assert(logs.wait(id, Nullable!size_t(1), 5.seconds));
    auto at = MonoTime.currTime;
    assert(logs.wait(id, Nullable!size_t(2), 5.seconds));
    assert(MonoTime.currTime - at >= pollSlice, "a loop of waits is paced");
    at = MonoTime.currTime;
    assert(logs.wait(id, Nullable!size_t(3), Duration.zero), "no time: looked at as it is");
    assert(MonoTime.currTime - at < pollSlice);
}

@("ScriptLogs.wait: what is there is told however soon after the wait before, the places of the waits all taken")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds;
    import mcp.agent_scans : AgentScans;

    auto f = ToolFixture.make("script_logs_places");
    scope (exit)
        f.close();
    const id = DocumentId(f.openText(10).to!uint);
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null, null, null, f.scans);
    scope (exit)
        logs.close();
    shared bool done;
    shared size_t holding;
    Thread[] others; // runs of other agents, waiting
    foreach (i; 0 .. AgentScans.maxWaiting)
        others ~= new Thread({
            f.scans.run((turns) {
                f.scans.waiting({
                    atomicOp!"+="(holding, 1);
                    while (!atomicLoad(done))
                        Thread.sleep(1.msecs);
                });
            });
        }).start();
    scope (exit)
    {
        atomicStore(done, true);
        foreach (other; others)
            other.join();
    }
    while (atomicLoad(holding) < AgentScans.maxWaiting)
        Thread.sleep(1.msecs);
    f.scans.run((turns) {
        assert(logs.wait(id, Nullable!size_t(1), 5.seconds), "there already");
        assert(logs.wait(id, Nullable!size_t(2), 500.msecs), "there already, right after a wait");
    });
}

@("ScriptLogs.wait: a log read, then read anew, is closed: nothing is waited for")
unittest
{
    import core.time : seconds;
    import domain.log_document : LogDocument;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import std.exception : collectException;

    auto f = ToolFixture.make("script_logs_anew");
    scope (exit)
        f.close();
    const id = DocumentId(f.openText(10).to!uint);
    const path = f.logs.info(id.toInt).path;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    logs.open(id);
    assert(logs.wait(id, Nullable!size_t(1), 5.seconds)); // lets the lease go
    auto old = f.store.replace(id, new LogDocument(path, FormatChoice.init));
    destroy(old);
    auto e = collectException!CoreException(logs.wait(id, Nullable!size_t(1000), 1.seconds));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed, e is null ? "waited" : e.msg);
}

@("ScriptLogs.wait: a store that didn't serve is a cancel of the engine, not a closed log")
unittest
{
    import core.thread : Thread;
    import core.time : seconds;
    import domain.document : Document;
    import domain.document_store : DocumentStore;
    import domain.log_document : LogDocument;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_core.log_format : ChoiceOrigin, FormatChoice;
    import mcp.store_thread : QueueStoreThread;
    import std.exception : collectException;

    auto f = ToolFixture.make("script_logs_wait_refused");
    scope (exit)
        f.close();
    const path = f.logs.info(f.openText(3).to!uint).path;
    auto store = new DocumentStore;
    scope (exit)
        store.closeAll();
    auto session = new InvestigationLogs(store, new QueueStoreThread(30.seconds),
        (string path, FormatChoice choice, ChoiceOrigin origin) => cast(Document) new LogDocument(path, choice, origin));
    const id = session.open(path, null, InvestigationId(1)).id;
    scope (exit)
        session.closeAll();
    session.refuse(); // the session ends
    auto logs = new ScriptLogs(session, InvestigationId(1), null);
    scope (exit)
        logs.close();
    CoreException e;
    auto call = new Thread({
        e = collectException!CoreException(logs.wait(id, Nullable!size_t(1000), 1.seconds));
    });
    call.start();
    call.join();
    assert(e !is null && e.error.kind == CoreErrorKind.cancelled && e.error.message.canFind("stopping"),
        e is null ? "waited" : e.msg);
}

@("ScriptLogs.wait: a record that comes while the places of the waits are taken is told at once")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import mcp.agent_scans : AgentScans;

    auto f = ToolFixture.make("script_logs_no_place");
    scope (exit)
        f.close();
    const stream = f.openStream(10);
    const id = DocumentId(stream.to!uint);
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null, null, null, f.scans);
    scope (exit)
        logs.close();
    shared bool done;
    shared size_t holding;
    Thread[] others; // runs of other agents, waiting
    foreach (i; 0 .. AgentScans.maxWaiting)
        others ~= new Thread({
            f.scans.run((turns) {
                f.scans.waiting({
                    atomicOp!"+="(holding, 1);
                    while (!atomicLoad(done))
                        Thread.sleep(1.msecs);
                });
            });
        }).start();
    scope (exit)
    {
        atomicStore(done, true);
        foreach (other; others)
            other.join();
    }
    while (atomicLoad(holding) < AgentScans.maxWaiting)
        Thread.sleep(1.msecs);
    bool came;
    const started = MonoTime.currTime;
    auto waiting = new Thread({
        f.scans.run((turns) { came = logs.wait(id, Nullable!size_t(20), 5.seconds); });
    }).start();
    Thread.sleep(100.msecs); // past its first look
    f.growStream(stream, 10, 20);
    waiting.join();
    assert(came && MonoTime.currTime - started < 2.seconds);
}

@("ScriptLogs.loading: asked anew after a wait for the log")
unittest
{
    import core.thread : Thread;
    import core.time : msecs, seconds;

    auto f = ToolFixture.make("script_logs_asked_anew");
    scope (exit)
        f.close();
    const id = DocumentId(f.openLoading(20).to!uint);
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    assert(logs.loading(id));
    while (!f.logs.info(id.toInt).state.loaded)
    {
        f.store.dispatchEvents();
        Thread.sleep(1.msecs);
    }
    assert(logs.wait(id, Nullable!size_t.init, 5.seconds));
    assert(!logs.loading(id), "what it said before the wait is not kept");
}

@("ScriptLogs.mark: every log read is said with the records computed over, a file loaded too")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_range");
    scope (exit)
        f.close();
    const id = f.open("a.log", cast(const(ubyte)[]) "one\ntwo\n").to!uint;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    logs.open(DocumentId(id));
    auto result = ToolResult("answer", JSONValue(string[string].init));
    logs.mark(result, RunEnd.answered);
    assert(result.text.canFind("Log " ~ id.to!string ~ ": computed over records [#0, #2)"), result.text);
    assert("whileLoading" !in result.structured.object && result.structured["ranges"][0]["from"].integer == 0);
}

@("ScriptLogs.mark: a stream that goes on is said, not as read while loading")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_mark");
    scope (exit)
        f.close();
    const stream = f.openStream(5).to!uint;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    logs.open(DocumentId(stream));
    auto result = ToolResult("answer", JSONValue(string[string].init));
    logs.mark(result, RunEnd.answered);
    assert(result.text.canFind("Log " ~ stream.to!string ~ ": ") && result.text.canFind("[#0, #5)")
        && result.text.canFind("stream"), result.text);
    assert("whileLoading" !in result.structured.object, "a stream that goes on is loaded");
}

@("howFar, willLoad: a log lost or failed is said so and won't load; a stream in its first pass is no file to wait for")
unittest
{
    import domain.document : DocumentState;
    import utils.tr_text : TrText;

    LogInfo info;
    info.id = DocumentId(3);
    info.state = DocumentState(loadedBytes: 43, totalBytes: 100, records: 97);
    const going = howFar(info);
    assert(going.canFind("43%") && willLoad(info), going);
    info.state.sourceLost = true;
    const lost = howFar(info);
    assert(lost.canFind("file") && !lost.canFind("%") && !willLoad(info), lost);
    info.state.sourceLost = false;
    info.state.error = TrText("broken");
    const failed = howFar(info);
    assert(failed.canFind("broken") && !failed.canFind("%") && !willLoad(info), failed);
    info.state.error = TrText.init;
    info.state.expectsMore = true;
    const first = howFar(info);
    assert(first.canFind("stream") && !first.canFind("%") && !willLoad(info), first);
    assert(lost != failed && lost != first && failed != first);
    info.state.expectsMore = false;
    info.state.loaded = true;
    assert(!willLoad(info));
}

@("ScriptLogs.mark: past its time, a file still loading is told to run again, asked of a store that drops a cancelled caller")
unittest
{
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_timeout_stopped", new RefusingWhenCancelled);
    scope (exit)
        f.close();
    const id = f.openLoading(20).to!uint;
    bool stopped;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null, () => stopped);
    scope (exit)
        logs.close();
    logs.open(DocumentId(id));
    stopped = true; // past its time: the stop of the run is requested from now on
    auto late = ToolResult("error", JSONValue(string[string].init), true);
    logs.mark(late, RunEnd.timedOut);
    assert(late.text.canFind("Log " ~ id.to!string ~ ": ") && late.text.canFind(runAgain), late.text);
}

@("ScriptLogs.attachments: given up once stopped, before the first bytes of a file are read")
unittest
{
    import mcp.investigation_id : InvestigationId;
    import mcp.tool_testing : attachmentsLog;

    auto f = ToolFixture.make("script_logs_attachments_stop");
    scope (exit)
        f.close();
    const id = f.openComplete("a.dlt", attachmentsLog());
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    size_t batches; // of files opened to be read
    logs.beforeKinds = () { ++batches; };
    assert(logs.attachments(DocumentId(id), () => false).length == 4 && batches == 1);
    assert(logs.attachments(DocumentId(id), () => true).length == 0 && batches == 1, "the run stops: no file read");
}

@("ScriptLogs.attachments: the log read anew between two reads of the files refuses the list; a log let go is closed")
unittest
{
    import core.thread : Thread;
    import core.time : MonoTime, msecs;
    import domain.log_document : LogDocument;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_core.log_format : FormatChoice;
    import mcp.investigation_id : InvestigationId;
    import mcp.tool_testing : attachmentsLog;
    import std.algorithm.searching : canFind;
    import std.exception : collectException;

    auto f = ToolFixture.make("script_logs_attachments_anew");
    scope (exit)
        f.close();
    const id = f.openComplete("a.dlt", attachmentsLog());
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    logs.beforeKinds = {
        auto old = f.store.replace(DocumentId(id), new LogDocument(f.logs.info(id).path, FormatChoice.init));
        destroy(old);
        const deadline = MonoTime.currTime + 3000.msecs;
        while (!f.logs.info(id).state.loaded && MonoTime.currTime < deadline)
        {
            f.store.dispatchEvents();
            Thread.sleep(1.msecs);
        }
    };
    auto e = collectException!CoreException(logs.attachments(DocumentId(id), () => false));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "attachments"
        && e.msg.canFind("log " ~ id.to!string ~ " was read anew"), e is null ? "none" : e.msg);
    logs.beforeKinds = null;

    auto closed = collectException!CoreException(logs.openAttachment(DocumentId(id + 50), 0, null, () => false));
    assert(closed !is null && closed.error.kind == CoreErrorKind.logClosed, closed is null ? "none" : closed.msg);
}

@("ScriptLogs.noteOpened: a store that is busy is asked once, not for each log; what isn't known then isn't said")
unittest
{
    import mcp.store_thread : StoreThread, StoreUnavailable;
    import std.json : JSONValue;

    static final class Busy : StoreThread
    {
        bool busy;
        size_t refused;

        void run(scope void delegate() work, scope bool delegate() refused = null)
        {
            if (busy)
            {
                ++this.refused;
                throw new StoreUnavailable;
            }
            work();
        }

        void later(void delegate() nothrow work) nothrow
        {
            work();
        }
    }

    auto thread = new Busy;
    auto f = ToolFixture.make("script_logs_opened_busy", thread);
    scope (exit)
        f.close();
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    foreach (i; 0 .. 3)
        logs.openPath(f.logs.info(f.open(i.to!string ~ ".log", cast(const(ubyte)[]) "one\n")).path, null);
    thread.busy = true;
    auto result = ToolResult("stopped", JSONValue(string[string].init), true);
    logs.noteOpened(result);
    thread.busy = false;
    assert(thread.refused == 1, thread.refused.to!string);
    const opened = result.structured["opened"].array;
    assert(opened.length == 3);
    foreach (one; opened)
        assert("path" in one && "records" !in one && "loading" !in one, one.toString);
}

@("ScriptLogs.noteOpened: a log lost while loading is not said to load")
unittest
{
    import mcp.log_texts : endedText;
    import std.json : JSONValue;

    auto f = ToolFixture.make("script_logs_opened_lost");
    scope (exit)
        f.close();
    const path = f.logs.info(f.openGrowing(10).to!uint).path;
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    const id = logs.openPath(path, null).toInt; // a log of its own
    f.waitRecords(id, 10);
    auto loading = ToolResult("answer", JSONValue(string[string].init));
    logs.noteOpened(loading);
    assert(loading.text.canFind("loading") && loading.structured["opened"][0]["loading"].boolean, loading.text);

    f.loseSource(id);
    auto lost = ToolResult("answer", JSONValue(string[string].init));
    logs.noteOpened(lost);
    const one = lost.structured["opened"][0];
    assert("loading" !in one && one["status"].str == "lost" && one["records"].integer == 10, one.toString);
    assert(lost.text.canFind("10 records" ~ endedText(f.logs.info(id))) && !lost.text.canFind("loading"), lost.text);
}

@("ScriptLogs.openAttachment: a file that grew is another log, refused past the most a program opens; the same log isn't")
unittest
{
    import formats.dlt.testing_utils : buildDltMessage, VerboseArgs;

    auto f = ToolFixture.make("script_logs_attached_most");
    scope (exit)
        f.close();
    ubyte[] packet(uint n) => VerboseArgs().str("FLDA").u32(1).u32(n).raw(buildDltMessage()).str("FLDA").record();
    const parent = f.openComplete("outer.dlt", VerboseArgs().str("FLST").u32(1).str("inner.dlt")
        .u32(cast(uint) buildDltMessage().length * 3).str("today").u32(3).u32(4096).str("FLST").record() ~ packet(1));
    auto logs = new ScriptLogs(f.logs, InvestigationId(1), null);
    scope (exit)
        logs.close();
    const first = logs.openAttachment(DocumentId(parent), 0, null, () => false);
    foreach (i; 1 .. maxOpenedByProgram)
        logs.openPath(f.logs.info(f.open(i.to!string ~ ".log", cast(const(ubyte)[]) "one\n")).path, null);
    assert(logs.openAttachment(DocumentId(parent), 0, null, () => false) == first, "asked again: the same log");
    f.grow(parent, packet(2), 1);
    auto e = collectException!CoreException(logs.openAttachment(DocumentId(parent), 0, null, () => false));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.msg.canFind("at most 8 logs"),
        e is null ? "opened" : e.msg);
}
