//! Investigations: the investigations of a server, shared by its sessions (mcp/shared_work; docs/stories/scripts.md, the
//! plan of investigations; docs/stories/mcp-stateless.md, stage 5): an investigation is a scope the model creates by a
//! name and a goal, and every program of run_script runs in one; it knows who called it last (Caller): a legacy session
//! that ends closes those it called last (closeLastCalledBy). One without a call too long is closed (closeIdle, asked by
//! the idle look of the server: lastActivity). A name closed is remembered with why and when (mcp/closed_names) till an
//! investigation is made under it again: a call naming it is told so. Its
//! fields are kept in InvestigationFields by its id, its zones of logs in a LogZones of its own, the rankings of the
//! messages its programs counted for the pages of topMessages in a MessageRankings of its own. A run holds its
//! investigation from begin to end; an investigation closed while a run of it goes on keeps its name taken until the
//! last one ends, and its fields are let go at once (the commit of that run is refused by InvestigationFields). It
//! alone closes an investigation: its logs are let go by it too (the delegate releaseLogs: InvestigationLogs.release in a
//! session), once no run of it goes on, so that the answer of a run still going reads them: by close if none goes on,
//! else by the end of the last one. So does one log an investigation lets go apart from the others (closeLog,
//! close_log: the delegate releaseLog). Letting logs go may wait for the store's thread (a busy window): Investigations
//! does it outside its lock, on the thread of close or end, and end is called where a wait may be (mcp/tools/run_script: out
//! of the queue of the scans). Thread-safe, its lock a leaf: InvestigationFields, releaseLogs, releaseLog and onWork are
//! called outside it.
module mcp.investigations;

public import mcp.closed_names : ClosedBy, ClosedName, maxClosedNames;
import mcp.closed_names : ClosedNames;
import mcp.log_info : LogInfo;
import log_algebra.message_ranks : MessageRankings;
import mcp.log_zones : LogZones;
import mcp.investigation_fields : Released, InvestigationFields;
import mcp.investigation_id : InvestigationId;
import core.time : Duration, MonoTime;
import mcp.session : Caller;
import std.datetime.systime : SysTime;

//! The bytes the rankings of messages of an investigation may weigh (MessageRankings): a ranking of a set is 12 bytes a
//! message and the numbers of the set
enum size_t rankingsBytes = 64 << 20;

//! An investigation as a run of it holds it: what the run needs; its id and name don't change while it runs
struct InvestigationRun
{
    InvestigationId id;
    string name;
    LogZones zones; //!< of the investigation, shared by its runs: a run reads them as they are now, and gives them as it saves
    MessageRankings ranks; //!< of the investigation, shared by its runs: the rankings of messages its programs counted
    private shared(bool)* _stopped; // of the investigation: the user closed it (ClosedBy.user)

    //! @returns true once the user closed its investigation: its program is to stop (userClosedText says why). Any
    //!   thread
    bool stopped() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return _stopped !is null && atomicLoad(*_stopped);
    }
}

//! @returns what a call of the investigation `name` is answered once the user closed it and stopped its program
string userClosedText(string name)
{
    import std.format : format;

    return format!"The user closed investigation %s in Log Tracy and stopped its program. %s"(quoted(name),
        userClosedAdvice);
}

// What the model is asked of an investigation the user closed
private enum userClosedAdvice = "Do not create it again or go on with its question unless the user asks you to";

//! An investigation as it is listed
struct InvestigationInfo
{
    InvestigationId id;
    string name;
    string goal;
    SysTime created;
    SysTime lastRun; //!< when its last program started (list_investigations: "last run"); SysTime.init: none yet
    Caller lastCaller; //!< of the last call that named it: create_investigation, run_script, close_log, set_investigation_result
    SysTime lastCallAt; //!< when that call came
    //! when it was last made, named by a call (create, check, noteResultCall, close_log) or a program of it ended:
    //! idle since (closeIdle), unless a program of it runs. Not lastRun, the start of its last program the model is told
    MonoTime lastActivity;
    size_t running; //!< its programs running now, as list and closing tell
}

//! The most characters of the goal of an investigation
enum size_t maxGoal = 300;

//! The most characters of the name of an investigation
enum size_t maxInvestigationName = 64;

//! What a name of an investigation may hold, as said to the model: in investigationNameFault and in the schemas that
//! take a name
enum string investigationNameChars = "letters, digits, _, spaces and - . : ( ); a letter, a digit or _ first";

//! The schema of an argument of the name of an investigation, an object of JSON as text: its description `description`
string investigationNameSchema(string description)
{
    import std.format : format;
    import std.json : JSONValue;

    return format!`{"type": "string", "maxLength": %s, "description": %s}`(maxInvestigationName,
        JSONValue(description).toString);
}

//! @returns `name` quoted as a string of JSON, for texts to the model: a name may hold spaces and ':'
//!   (investigationNameFault), so it is told from the words around it only quoted
string quoted(string name)
{
    import std.json : JSONValue;

    return JSONValue(name).toString;
}

//! @returns `names` each quoted (quoted), joined by ", "
string quotedNames(const string[] names)
{
    import std.algorithm.iteration : map;
    import std.array : join;

    return names.map!quoted.join(", ");
}

//! @returns why `name` is not a name of an investigation; null if it is one. Not a name of a field
//!   (InvestigationFields.checkName: an identifier of JS, `investigation.errors`): an investigation is named only in
//!   arguments, so it may read as words: letters, digits, _, spaces and - . : ( ), a letter, a digit or _ first, no
//!   space last (two names that look the same are one)
string investigationNameFault(string name)
{
    import std.format : format;
    import std.json : JSONValue;
    import std.range : walkLength;
    import std.uni : isAlpha, isNumber;
    import utils.utf : isUtf8;

    const fault = format!"the name %s is not allowed: %s, no space last; at most %s characters"(quoted(name),
        investigationNameChars, maxInvestigationName);
    if (!isUtf8(name)) // the loop below decodes: a name that is not UTF-8 is refused, not thrown
        return fault;
    static bool word(dchar c) => c.isAlpha || c.isNumber || c == '_';
    const length = name.walkLength;
    bool good = length >= 1 && length <= maxInvestigationName;
    size_t i;
    foreach (dchar c; name)
    {
        good = good && (i == 0 ? word(c) : word(c) || c == ' ' || c == '-' || c == '.' || c == ':' || c == '('
            || c == ')');
        ++i;
    }
    good = good && name[$ - 1] != ' ';
    return good ? null : fault;
}

//! @throws ToolError if `name` is not a name of an investigation (investigationNameFault)
void checkInvestigationName(string name)
{
    import mcp.session : ToolError;

    if (const why = investigationNameFault(name))
        throw new ToolError(why);
}

//! What Investigations.close did
struct Closed
{
    bool found; //!< false: there is no such investigation, nothing was done
    InvestigationId id; //!< the investigation's
    Released fieldsReleased; //!< how many of its fields were let go, and their bytes
    LogInfo[] logs; //!< its logs let go now; none while a run of it goes on (logsAfterRun)
    bool logsAfterRun; //!< a run of it goes on: its logs are let go as the last one ends
}

//! Lets the logs of the investigation `investigation` go (InvestigationLogs.release): called once per investigation, when it
//! is closed and no run of it goes on, outside the lock of Investigations; `name` for the texts of what happened to
//! them later. It may wait for the store's thread. @returns the logs let go
alias ReleaseLogs = LogInfo[] delegate(InvestigationId investigation, string name);

//! Lets the log `log` of the investigation `investigation` go (InvestigationLogs.releaseOne, close_log), the investigation open: called when no run of it
//! goes on, outside the lock of Investigations; `investigationName` for the texts of what happened to it later. It may
//! wait for the store's thread. A log no longer there is left alone, not an error: end lets several go in a row.
//! @returns true if no investigation holds the log any more
alias ReleaseLog = bool delegate(InvestigationId investigation, uint log, string investigationName);

//! What Investigations.closeLog did: one of four
enum LogClosing
{
    investigationNotOpen, //!< no open investigation has the id: nothing done
    afterRun, //!< a run of it goes on: the log is let go as the last one ends
    letGo, //!< its hold went now, and no investigation holds the log any more
    released, //!< its hold went now (or was gone already); the log may be there still: held by another, or by it again
}

//! @brief The investigations of a server. Thread-safe
final class Investigations
{
    import core.sync.mutex : Mutex;

    private static final class Investigation
    {
        InvestigationInfo info;
        LogZones zones;
        MessageRankings ranks;
        size_t running; // runs begun and not ended
        bool closed;
        shared bool stopped; // the user closed it: its runs stop (InvestigationRun.stopped)
        uint[] closing; // its logs close_log let go while a run went on: let go as the last one ends
    }

    private Mutex _lock;
    private InvestigationFields _fields;
    private ReleaseLogs _releaseLogs;
    private ReleaseLog _releaseLog;
    private SysTime delegate() _now;
    private Investigation[] _investigations; // in the order they were created, closed ones while a run of them goes on
    private ClosedNames _closed; // the names closed, till one is made under them again
    private uint _last; // the last id given

    //! Told the name and the goal of an investigation as a program of it starts (begin) and as it is made (create): a
    //! result there is under the name is of before (InvestigationResults.markWentOn). Outside the lock; null: none. Set
    //! before the first call
    void delegate(string name, string goal) nothrow onWork;

    //! @param fields - of the investigations: let go as an investigation is closed
    //! @param releaseLogs - lets the logs of an investigation go once it is closed and no run of it goes on: called
    //!   outside the lock, on the thread of close or end; null: the investigations hold no logs
    //! @param releaseLog - lets one log of an open investigation go (closeLog) once no run of it goes on: called
    //!   outside the lock, on the thread of closeLog or end; null: close_log is refused
    //! @param now - the time of a creation and a call; null: the clock
    this(InvestigationFields fields, ReleaseLogs releaseLogs, ReleaseLog releaseLog = null, SysTime delegate() now = null)
    {
        _lock = new Mutex;
        _fields = fields;
        _releaseLogs = releaseLogs;
        _releaseLog = releaseLog;
        _now = now;
        _closed = new ClosedNames;
    }

    //! @returns the id of the investigation `name` open now (not closed, nor closing while a run of it goes on);
    //!   InvestigationId.init if none
    InvestigationId openId(string name)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto investigation = open(name);
        return investigation is null ? InvestigationId.init : investigation.info.id;
    }

    //! @returns the id of the investigation `name`
    //! @throws ToolError if there is no such investigation, naming those there are
    InvestigationId idOf(string name)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto investigation = open(name);
        if (investigation is null)
            throw missing(name);
        return investigation.info.id;
    }

    //! @brief The investigation `investigation` lets its log `log` go (close_log): now if no run of it goes on, else as
    //!   the last one ends
    //! (end); the investigation closed after this call, while a run goes on, close lets the log go with the others. By
    //! its id, not its name: the investigation close_log checked holds the log, and an investigation closed since and
    //! made again under its name is another; an id no open investigation has is told (investigationNotOpen), not an
    //! error: to a caller that has just found the id (idOf), the investigation was closed since, and its logs go with
    //! it. Whether the investigation holds the log is not checked here
    //! @throws ToolError if no log goes alone here (no releaseLog)
    LogClosing closeLog(InvestigationId investigation, uint log, Caller caller)
    {
        import mcp.session : ToolError;
        import std.algorithm.searching : canFind;

        if (_releaseLog is null)
            throw new ToolError("no log goes apart from its investigation here: close_investigation lets them all go");
        string name;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            auto found = openById(investigation);
            if (found is null)
                return LogClosing.investigationNotOpen;
            called(found, caller);
            if (found.running > 0)
            {
                if (!found.closing.canFind(log))
                    found.closing ~= log;
                return LogClosing.afterRun;
            }
            name = found.info.name;
        }
        // Outside the lock: it may wait for the store's thread
        return _releaseLog(investigation, log, name) ? LogClosing.letGo : LogClosing.released;
    }

    //! @brief The investigation `investigation` took the log `log` (InvestigationLogs.onTaken): a close_log of it waiting for
    //!   a run of the investigation
    //! is dropped, the later take wins. Nothing for an investigation not there or a log not waiting
    void taken(InvestigationId investigation, uint log) nothrow
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        foreach (t; _investigations)
            if (t.info.id == investigation)
            {
                const at = t.closing.countUntil(log);
                if (at >= 0)
                    t.closing = t.closing.remove(at);
                return;
            }
    }

    //! @returns the store of the fields of the investigations, the one it was made over
    InvestigationFields fields() pure nothrow @nogc @safe
    {
        return _fields;
    }

    //! @returns the investigation made of `name` and `goal`, by `caller`; onWork is told: read what it changes before
    //! @throws ToolError for a name not allowed or taken, a goal empty or too long
    InvestigationInfo create(string name, string goal, Caller caller)
    {
        auto made = createLocked(name, goal, caller);
        if (onWork !is null)
            onWork(name, goal);
        return made;
    }

    // create, but for telling onWork
    private InvestigationInfo createLocked(string name, string goal, Caller caller)
    {
        import mcp.session : ToolError;
        import std.format : format;
        import std.json : JSONValue;
        import std.string : strip;

        checkInvestigationName(name);
        if (goal.strip.length == 0)
            throw new ToolError("the goal is empty: say in one sentence what the investigation is to find out");
        if (goal.length > maxGoal)
            throw new ToolError(format!"the goal is too long: %s characters, at most %s; one sentence"(goal.length,
                maxGoal));
        _lock.lock();
        scope (exit)
            _lock.unlock();
        foreach (investigation; _investigations)
            if (investigation.info.name == name)
                throw new ToolError(investigation.closed
                    ? format!"investigation %s is closing: a program of it still runs; create it once it ends, or take another name"(
                        quoted(name))
                    : format!"the name %s is taken by an investigation (its goal: %s): run programs in it, or take another name"(
                        quoted(name), investigation.info.goal));
        auto investigation = new Investigation;
        investigation.info = InvestigationInfo(InvestigationId(++_last), name, goal, now);
        investigation.info.lastCaller = caller;
        investigation.info.lastCallAt = investigation.info.created;
        investigation.info.lastActivity = MonoTime.currTime;
        _closed.forget(name);
        investigation.zones = new LogZones;
        investigation.ranks = new MessageRankings(rankingsBytes);
        _investigations ~= investigation;
        return investigation.info;
    }

    //! @brief Checks there is an investigation `name` now, before a run waits for its turn (begin checks it again), and
    //! notes the call: `caller` called it last, now; it is idle from now (lastActivity, closeIdle)
    //! @throws ToolError if there is none: the names of the investigations and how to create one
    void check(string name, Caller caller)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto investigation = open(name);
        if (investigation is null)
            throw missing(name);
        called(investigation, caller);
    }

    //! What noteResultCall says of the investigation
    static struct ResultCall
    {
        string goal;
        InvestigationId open; //!< of the investigation open; none: closed or no longer remembered
    }

    //! @brief Notes the call of `caller` that sets the result of the investigation `name`, open or closed and
    //!   remembered (closedNames), as its last one; of one open it is activity as any call (check)
    //! @param keptGoal - the goal its earlier result keeps, for an investigation no longer remembered (the server
    //!   restarted, or many closed since); null: it has no result
    //! @throws ToolError if it is not known and `keptGoal` is null: the names of the investigations and how to
    //!   create one
    ResultCall noteResultCall(string name, Caller caller, string keptGoal = null)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        if (auto investigation = open(name))
        {
            called(investigation, caller);
            return ResultCall(investigation.info.goal, investigation.info.id);
        }
        if (const closed = _closed.find(name))
        {
            _closed.noteCall(name, caller, now);
            return ResultCall(closed.goal);
        }
        if (keptGoal !is null)
            return ResultCall(keptGoal);
        throw missing(name);
    }

    //! @brief Tells onWork if the investigation open under `name` is not `was` (noteResultCall): made while the result
    //!   was being set, so the result is of the one before it, and its creation may have been told before the result
    //!   was there
    void tellIfMadeSince(string name, InvestigationId was)
    {
        string goal;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            auto investigation = open(name);
            if (investigation is null || investigation.info.id == was)
                return;
            goal = investigation.info.goal;
        }
        if (onWork !is null)
            onWork(name, goal);
    }

    // The call of `caller` that names `investigation`: the last one of it, idle from now. Under the lock
    private void called(Investigation investigation, Caller caller)
    {
        investigation.info.lastCaller = caller;
        investigation.info.lastCallAt = now;
        investigation.info.lastActivity = MonoTime.currTime;
    }

    //! @returns the investigation `name`, held by a run until end; the time of its call noted, onWork told
    //! @throws ToolError if there is no such investigation: the names of the investigations and how to create one
    InvestigationRun begin(string name)
    {
        string goal;
        auto run = beginLocked(name, goal);
        if (onWork !is null)
            onWork(name, goal);
        return run;
    }

    // begin, but for telling onWork; `goal`: of the investigation
    private InvestigationRun beginLocked(string name, out string goal)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        auto investigation = open(name);
        if (investigation is null)
            throw missing(name);
        ++investigation.running;
        investigation.info.lastRun = now;
        goal = investigation.info.goal;
        return InvestigationRun(investigation.info.id, name, investigation.zones, investigation.ranks,
            &investigation.stopped);
    }

    //! @brief Ends the run of `run` (begun by begin): the last run of an investigation closed meanwhile lets its name
    //!   and its
    //! logs go (releaseLogs); the last run of an open investigation, the logs close_log let go meanwhile (releaseLog).
    //! It may wait for that: not to be called where no wait may be (the queue of the scans)
    void end(InvestigationRun run)
    {
        import std.algorithm.mutation : remove;

        bool last;
        uint[] closing; // the logs close_log let go while a run went on, the investigation open
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            last = () {
                foreach (i, investigation; _investigations)
                    if (investigation.info.id == run.id)
                    {
                        assert(investigation.running > 0, "a run ended twice");
                        investigation.info.lastActivity = MonoTime.currTime; // idle from the end of its program
                        if (--investigation.running > 0)
                            return false;
                        if (!investigation.closed)
                        {
                            closing = investigation.closing;
                            investigation.closing = null;
                            return false;
                        }
                        _investigations = _investigations.remove(i);
                        return true;
                    }
                assert(false, "a run of no investigation");
            }();
        }
        // Outside the lock: they may wait for the store's thread
        if (last && _releaseLogs !is null)
            _releaseLogs(run.id, run.name);
        foreach (log; closing)
            _releaseLog(run.id, log, run.name);
    }

    //! @brief Closes the investigation `name`: its fields let go; its name free and its logs let go (releaseLogs) now
    //!   if no run
    //! of it goes on, else as the last one ends (end); its name remembered as closed `by` (closedNames). Closed by the
    //! user (ClosedBy.user), its programs running stop too (InvestigationRun.stopped). It may wait for letting the logs go
    //! @returns what was closed; `found` false if there is no such investigation
    Closed close(string name, ClosedBy by = ClosedBy.model)
    {
        return closeIf(name, ClosedName(name, null, by), (Investigation) => true);
    }

    //! @brief Closes the investigations without a call for `limit` till `now` (lastActivity), none of whose programs
    //!   runs (close): the idle look of the server asks it. It may wait for letting the logs go: not on the store's thread
    //! @returns what was closed
    Closed[] closeIdle(Duration limit, MonoTime now)
    {
        bool idle(Investigation investigation) => investigation.running == 0
            && now - investigation.info.lastActivity >= limit;

        string[] names;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            foreach (investigation; _investigations)
                if (!investigation.closed && idle(investigation))
                    names ~= investigation.info.name;
        }
        Closed[] closed;
        foreach (name; names) // idle still as it closes: a call may have come meanwhile
        {
            auto one = closeIf(name, ClosedName(name, null, ClosedBy.idle, SysTime.init, limit), &idle);
            if (one.found)
                closed ~= one;
        }
        return closed;
    }

    //! @returns true if the name `name` is remembered closed by the user (ClosedBy.user): one made under it again is
    //!   told so
    bool closedByUser(string name)
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _closed.byUser(name);
    }

    //! @returns the names closed remembered, the oldest first (at most maxClosedNames): forgotten as one is made
    //!   under it again
    ClosedName[] closedNames()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return _closed.list;
    }

    // close of the investigation `name` if `still` says so of it under the lock; `record` remembered of it, its goal,
    // times and last caller filled in here
    private Closed closeIf(string name, ClosedName record, scope bool delegate(Investigation) still)
    {
        import std.algorithm.mutation : remove;

        Closed closed;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            auto investigation = open(name);
            if (investigation is null || !still(investigation))
                return closed;
            record.goal = investigation.info.goal;
            record.when = now;
            record.id = investigation.info.id;
            record.lastCaller = investigation.info.lastCaller;
            record.lastCallAt = investigation.info.lastCallAt;
            _closed.remember(record);
            investigation.closed = true;
            if (record.by == ClosedBy.user)
            {
                import core.atomic : atomicStore;

                atomicStore(investigation.stopped, true);
            }
            closed.found = true;
            closed.id = investigation.info.id;
            closed.logsAfterRun = investigation.running > 0;
            if (investigation.running == 0)
                foreach (i, one; _investigations)
                    if (one is investigation)
                    {
                        _investigations = _investigations.remove(i);
                        break;
                    }
        }
        closed.fieldsReleased = _fields.release(closed.id); // outside the lock, a leaf
        if (!closed.logsAfterRun && _releaseLogs !is null)
            closed.logs = _releaseLogs(closed.id, name); // outside the lock: it may wait for the store's thread
        return closed;
    }

    //! @brief Closes the investigations whose last call came from the legacy session `session` (Caller.session), as it
    //! ends (close): one another session called since is left, its client goes on with it. It may wait for letting the
    //! logs go: not on the store's thread
    //! @returns what was closed
    Closed[] closeLastCalledBy(uint session)
    {
        assert(session != 0, "0 is no session");
        string[] names;
        {
            _lock.lock();
            scope (exit)
                _lock.unlock();
            foreach (investigation; _investigations)
                if (!investigation.closed && investigation.info.lastCaller.session == session)
                    names ~= investigation.info.name;
        }
        Closed[] closed;
        foreach (name; names) // one another session calls meanwhile is closed still: it called as it ended
        {
            auto one = close(name, ClosedBy.sessionEnded);
            if (one.found)
                closed ~= one;
        }
        return closed;
    }

    //! @returns the investigations open, in the order they were created
    InvestigationInfo[] list()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        InvestigationInfo[] found;
        foreach (investigation; _investigations)
            if (!investigation.closed)
                found ~= infoOf(investigation);
        return found;
    }

    //! @returns the investigations closed while a run of theirs goes on, in the order they were created: they hold their logs till
    //! the last run ends (close)
    InvestigationInfo[] closing()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        InvestigationInfo[] found;
        foreach (investigation; _investigations)
            if (investigation.closed) // one closed stays only while a run of it goes on (close, end)
                found ~= infoOf(investigation);
        return found;
    }

    //! @returns the names of the investigations open
    string[] names()
    {
        _lock.lock();
        scope (exit)
            _lock.unlock();
        return openNames;
    }

    // The info of `investigation` as listed, with its runs now. Under the lock
    private static InvestigationInfo infoOf(Investigation investigation)
    {
        auto info = investigation.info;
        info.running = investigation.running;
        return info;
    }

    // The investigation `name` not closed; null if none. Under the lock
    private Investigation open(string name)
    {
        foreach (investigation; _investigations)
            if (investigation.info.name == name && !investigation.closed)
                return investigation;
        return null;
    }

    // The investigation of the id `id` not closed, null if none. Under the lock
    private Investigation openById(InvestigationId id)
    {
        foreach (investigation; _investigations)
            if (investigation.info.id == id && !investigation.closed)
                return investigation;
        return null;
    }

    // The error of no investigation `name`: why, if it was closed (closedNames), else that investigations end with the
    // server; the names of the investigations and how to create one. Under the lock
    private Exception missing(string name)
    {
        import mcp.session : ToolError;
        import mcp.time_text : minutesText, wallTimeText;
        import std.format : format;

        const names = openNames;
        const others = names.length ? format!"the investigations: %s"(quotedNames(names)) : "no investigation now";
        if (const c = _closed.find(name))
        {
            if (c.by == ClosedBy.user)
                return new ToolError(format!"The user closed investigation %s in Log Tracy at %s. %s; %s"(quoted(name),
                    wallTimeText(c.when), userClosedAdvice, others));
            const why = c.by == ClosedBy.model ? "by close_investigation"
                : c.by == ClosedBy.idle ? "after " ~ minutesText(c.idle) ~ " without a call"
                : "as the MCP session that called it last ended";
            return new ToolError(format!"investigation %s was closed %s at %s: its fields and logs were let go; %s. create_investigation makes it again; list_investigations lists those there are"(
                quoted(name), why, wallTimeText(c.when), others));
        }
        return new ToolError(format!"there is no investigation %s: %s (investigations live while the MCP server runs: one made before Log Tracy or its server restarted is gone)"(
            quoted(name), names.length ? others ~ "; create another with create_investigation"
            : "no investigation yet: create one with create_investigation (a name and its goal)"));
    }

    // The names of the investigations not closed. Under the lock
    private string[] openNames()
    {
        string[] found;
        foreach (investigation; _investigations)
            if (!investigation.closed)
                found ~= investigation.info.name;
        return found;
    }

    // The time now, by the clock given
    private SysTime now()
    {
        import std.datetime.systime : Clock;

        return _now is null ? Clock.currTime : _now();
    }
}

version (unittest)
{
    import core.time : seconds;
    import log_algebra.value : Datum, EngineValue = Value, Number, Scalar;
    import log_script.script_result : ScriptResult;
    import mcp.investigation_fields : FieldsCommit, InvestigationWrite;
    import mcp.tool_testing : errorOf;
    import std.algorithm.searching : canFind;
    import std.datetime.timezone : UTC;
    import std.typecons : Nullable;

    // Investigations over fields of their own, at a time a test moves; the logs let go are noted (`released`, by the
    // name of the investigation), each investigation holding one log, its id the investigation's
    private struct Fixture
    {
        InvestigationFields fields;
        Investigations investigations;
        SysTime* time;
        string[]* released;
        string[]* closedLogs; // "investigation:log", as close_log let them go
        bool* stillHeld; // what close_log's release says: another investigation holds the log still

        static Fixture make()
        {
            import domain.document_id : DocumentId;

            Fixture f;
            f.fields = new InvestigationFields;
            auto time = new SysTime;
            *time = SysTime.fromISOExtString("2026-12-11T10:00:00Z");
            f.time = time;
            auto released = new string[][](1).ptr; // apart from the fixture, which is copied
            f.released = released;
            auto closedLogs = new string[][](1).ptr;
            f.closedLogs = closedLogs;
            auto stillHeld = new bool;
            f.stillHeld = stillHeld;
            f.investigations = new Investigations(f.fields, (InvestigationId investigation, string name) {
                *released ~= name;
                return [LogInfo(DocumentId(investigation.id))];
            }, (InvestigationId investigation, uint log, string name) {
                import std.conv : to;

                *closedLogs ~= name ~ ":" ~ log.to!string;
                return !*stillHeld;
            }, () => *time);
            return f;
        }
    }

    private FieldsCommit oneField(string name)
    {
        return FieldsCommit(null, [InvestigationWrite(name, false, ScriptResult.of(EngineValue(Datum(Scalar(Number(1))))))]);
    }
}

@("Investigations.create: an investigation of a name and a goal, listed in the order created, with the time")
unittest
{
    auto f = Fixture.make();
    const boot = f.investigations.create("boot", "why the ECU restarts after 10:40", Caller.init);
    *f.time += 5.seconds;
    const net = f.investigations.create("net", "what drops the connection", Caller.init);
    assert(boot.name == "boot" && boot.goal == "why the ECU restarts after 10:40" && boot.created == SysTime.fromISOExtString("2026-12-11T10:00:00Z"));
    assert(boot.id != net.id && boot.lastRun == SysTime.init);
    const listed = f.investigations.list;
    assert(listed.length == 2 && listed[0].name == "boot" && listed[1].name == "net" && f.investigations.names == ["boot", "net"]);
}

@("Investigations.onWork: told as an investigation is made and as a program of it starts")
unittest
{
    auto f = Fixture.make();
    string[] told;
    f.investigations.onWork = (string name, string goal) nothrow { told ~= name ~ ": " ~ goal; };
    f.investigations.create("boot", "a goal", Caller.init);
    assert(told == ["boot: a goal"]);
    f.investigations.check("boot", Caller.init);
    assert(told.length == 1, "a call is no program");
    f.investigations.end(f.investigations.begin("boot"));
    assert(told == ["boot: a goal", "boot: a goal"]);
}

@("Investigations.noteResultCall: of one open and of one closed the goal, the call noted; of none an error")
unittest
{
    import mcp.session : ClientInfo;

    auto f = Fixture.make();
    f.investigations.create("boot", "why", Caller.init);
    const caller = Caller(ClientInfo("codex", "1"), 1);
    *f.time += 5.seconds;
    assert(f.investigations.noteResultCall("boot", caller).goal == "why");
    assert(f.investigations.list[0].lastCaller == caller && f.investigations.list[0].lastCallAt == *f.time);
    f.investigations.close("boot");
    assert(f.investigations.closedNames[0].lastCaller == caller && f.investigations.closedNames[0].lastCallAt == *f.time);
    const after = Caller(ClientInfo("claude-code", "2"), 2);
    *f.time += 5.seconds;
    assert(f.investigations.noteResultCall("boot", after) == Investigations.ResultCall("why"));
    assert(f.investigations.closedNames[0].lastCaller == after && f.investigations.closedNames[0].lastCallAt == *f.time,
        "a call after the close is the last one too");
    assert(errorOf({ f.investigations.noteResultCall("net", caller); }).canFind(`no investigation "net"`));
}

@("Investigations.tellIfMadeSince: an investigation made since is told as work, the same one or none is not")
unittest
{
    auto f = Fixture.make();
    f.investigations.create("boot", "why", Caller.init);
    const was = f.investigations.noteResultCall("boot", Caller.init).open;
    string[] told;
    f.investigations.onWork = (string name, string goal) nothrow { told ~= name ~ ": " ~ goal; };
    f.investigations.tellIfMadeSince("boot", was);
    f.investigations.close("boot");
    const closed = f.investigations.noteResultCall("boot", Caller.init).open;
    f.investigations.tellIfMadeSince("boot", closed);
    assert(told.length == 0);
    f.investigations.create("boot", "another", Caller.init);
    told = null;
    f.investigations.tellIfMadeSince("boot", was);
    f.investigations.tellIfMadeSince("boot", closed);
    assert(told == ["boot: another", "boot: another"]);
}

@("Investigations.openId: the id of the investigation open under a name; none once closed or never made; the closed name keeps it")
unittest
{
    auto f = Fixture.make();
    const boot = f.investigations.create("boot", "a goal", Caller.init);
    assert(f.investigations.openId("boot") == boot.id && f.investigations.openId("net") == InvestigationId.init);
    f.investigations.close("boot");
    assert(f.investigations.openId("boot") == InvestigationId.init, "closed");
    assert(f.investigations.closedNames[0].id == boot.id, "the closed name keeps the id: its cost is found by it");
    const again = f.investigations.create("boot", "a goal", Caller.init);
    assert(f.investigations.openId("boot") == again.id && again.id != boot.id);
}

@("Investigations.closeLastCalledBy: those a legacy session called last close as it ends; one another called since stays")
unittest
{
    import mcp.session : ClientInfo;
    import std.conv : to;

    auto f = Fixture.make();
    const a = Caller(ClientInfo("codex", "1"), 1), b = Caller(ClientInfo("claude-code", "2"), 2);
    f.investigations.create("boot", "a goal", a);
    f.investigations.create("net", "a goal", a);
    f.investigations.check("net", b); // another session went on with it
    f.investigations.create("disk", "a goal", Caller(ClientInfo("claude-code", "2"))); // a stateless request: no session
    const id = f.investigations.create("can", "a goal", b).id;
    f.investigations.closeLog(id, 3, a);
    assert(f.investigations.list[1].lastCaller == b && f.investigations.list[3].lastCaller == a);

    const closed = f.investigations.closeLastCalledBy(1);
    assert(closed.length == 2 && *f.released == ["boot", "can"], f.investigations.names.to!string);
    assert(f.investigations.names == ["net", "disk"]);
    assert(f.investigations.closeLastCalledBy(1).length == 0, "nothing more of it");
}

@("Investigations.closeIdle: those without a call for the limit close; one a program of runs stays, idle from its end")
unittest
{
    import core.time : hours, minutes, MonoTime;
    import std.conv : to;

    auto f = Fixture.make();
    f.investigations.create("boot", "a goal", Caller.init);
    f.investigations.create("net", "a goal", Caller.init);
    f.investigations.create("disk", "a goal", Caller.init);
    auto run = f.investigations.begin("net");
    assert(f.investigations.closeIdle(1.hours, MonoTime.currTime + 30.minutes).length == 0, "none idle yet");
    const closed = f.investigations.closeIdle(1.hours, MonoTime.currTime + 2.hours);
    assert(closed.length == 2 && *f.released == ["boot", "disk"], f.investigations.names.to!string);
    assert(f.investigations.names == ["net"], "a program of it runs: never idle");

    f.investigations.end(run);
    assert(f.investigations.closeIdle(1.hours, MonoTime.currTime + 30.minutes).length == 0, "idle from the end");
    f.investigations.create("can", "a goal", Caller.init);
    f.investigations.check("net", Caller.init); // a call names it
    assert(f.investigations.list[0].lastActivity <= MonoTime.currTime);
    assert(f.investigations.closeIdle(1.hours, MonoTime.currTime + 2.hours).length == 2 && f.investigations.names.length == 0);
}

@("Investigations: a name closed is told why and when till it is made again, at most 100 kept; one never known names a restart")
unittest
{
    import core.time : hours, MonoTime;
    import mcp.session : ClientInfo;
    import std.conv : to;

    auto f = Fixture.make();
    f.investigations.create("boot", "a goal", Caller.init);
    f.investigations.create("net", "a goal", Caller.init);
    f.investigations.create("disk", "a goal", Caller(ClientInfo("codex", "1"), 3));
    *f.time += 60.seconds;
    f.investigations.close("boot");
    f.investigations.closeLastCalledBy(3);
    f.investigations.closeIdle(1.hours, MonoTime.currTime + 2.hours);

    string said(string name) => errorOf({ f.investigations.check(name, Caller.init); });
    assert(said("boot").canFind(`investigation "boot" was closed by close_investigation at 2026-12-11T10:01:00`)
        && said("boot").canFind("create_investigation"), said("boot"));
    assert(said("net").canFind("after 60 minutes without a call"), said("net"));
    assert(said("disk").canFind("as the MCP session that called it last ended"), said("disk"));
    assert(errorOf({ f.investigations.begin("net"); }) == said("net"), "a run is told the same");
    assert(f.investigations.closedNames.length == 3 && f.investigations.closedNames[0].by == ClosedBy.model);

    const never = said("never");
    assert(never.canFind(`there is no investigation "never"`) && never.canFind("restart"), never);

    f.investigations.create("boot", "made again", Caller.init);
    assert(f.investigations.closedNames.length == 2, "made again: forgotten");
    foreach (i; 0 .. 105)
    {
        f.investigations.create("n" ~ i.to!string, "a goal", Caller.init);
        f.investigations.close("n" ~ i.to!string);
    }
    assert(f.investigations.closedNames.length == maxClosedNames && f.investigations.closedNames[0].name == "n5",
        "the oldest forgotten first");
}

@("Investigations: closed by the user, its runs are stopped; a later call is told the user's words, a creation that the user closed it")
unittest
{
    auto f = Fixture.make();
    f.investigations.create("boot", "a goal", Caller.init);
    f.investigations.create("net", "a goal", Caller.init);
    auto run = f.investigations.begin("boot");
    auto other = f.investigations.begin("net");
    assert(!run.stopped && f.investigations.list[0].running == 1, "a program of it runs");
    const closed = f.investigations.close("boot", ClosedBy.user);
    assert(closed.found && closed.logsAfterRun && run.stopped && !other.stopped, "its runs only");
    assert(f.investigations.closing[0].name == "boot" && f.investigations.closing[0].running == 1);
    const said = errorOf({ f.investigations.check("boot", Caller.init); });
    assert(said.canFind(`The user closed investigation "boot" in Log Tracy at 2026-12-11T10:00:00`)
        && said.canFind("Do not create it again or go on with its question unless the user asks you to"), said);
    assert(f.investigations.closedByUser("boot") && !f.investigations.closedByUser("net"));
    f.investigations.end(run);
    f.investigations.end(other);
    f.investigations.create("boot", "made again", Caller.init);
    assert(!f.investigations.closedByUser("boot"), "made again: forgotten");
}

@("Investigations.create: a name not allowed or taken, a goal empty or too long, are refused")
unittest
{
    import std.array : replicate;

    auto f = Fixture.make();
    f.investigations.create("boot", "a goal", Caller.init);
    assert(errorOf({ f.investigations.create("boot", "another", Caller.init); }).canFind("taken"));
    assert(errorOf({ f.investigations.create("no/good", "a goal", Caller.init); }).canFind("name"));
    assert(errorOf({ f.investigations.create("x", "", Caller.init); }).canFind("goal"));
    assert(errorOf({ f.investigations.create("x", " \n ", Caller.init); }).canFind("goal"));
    assert(errorOf({ f.investigations.create("x", "g".replicate(maxGoal + 1), Caller.init); }).canFind("goal"));
    assert(f.investigations.names == ["boot"]);
}

@("quotedNames: each name quoted as JSON, joined by commas")
unittest
{
    assert(quoted(`log: "a" (1)`) == `"log: \"a\" (1)"`, quoted(`log: "a" (1)`));
    assert(quotedNames(["a b", "c:d"]) == `"a b", "c:d"`, quotedNames(["a b", "c:d"]));
    assert(quotedNames([]) == "");
}

@("investigationNameSchema: the limit of a name and the description given")
unittest
{
    import std.json : parseJSON;

    const schema = parseJSON(investigationNameSchema(`a "name"`));
    assert(schema["maxLength"].integer == maxInvestigationName && schema["description"].str == `a "name"`);
}

@("checkInvestigationName: letters, digits, _, spaces, - . : ( ); a letter, a digit or _ first, no space last; at most 64")
unittest
{
    import std.array : replicate;

    foreach (good; ["a", "errors", "_x", "1st", "boot-check", "v1.2", "ecu:CU7", "timeouts (CU7)",
            "find the timeouts", "ошибки", "a".replicate(maxInvestigationName)])
        checkInvestigationName(good);
    foreach (bad; ["", " a", "a ", "-a", ".a", "(a)", "a/b", "a\\b", "a\nb", "a\tb", "a,b", `a"b`,
            "a\xFF", "\xC3", "a".replicate(maxInvestigationName + 1)]) // not UTF-8 too: refused, not thrown as it decodes
        assert(errorOf({ checkInvestigationName(bad); }).canFind("name"), bad);
}

@("Investigations: an investigation name with spaces and signs is created, found and closed by it")
unittest
{
    auto f = Fixture.make();
    const made = f.investigations.create("timeouts (CU7): boot-1.2", "a goal", Caller.init);
    assert(made.name == "timeouts (CU7): boot-1.2" && f.investigations.names == ["timeouts (CU7): boot-1.2"]);
    assert(f.investigations.close("timeouts (CU7): boot-1.2").found);
}

@("Investigations.begin: the investigation held with its zones, its call noted; an investigation that is not there names the investigations")
unittest
{
    auto f = Fixture.make();
    const made = f.investigations.create("boot", "a goal", Caller.init);
    *f.time += 7.seconds;
    auto run = f.investigations.begin("boot");
    assert(run.id == made.id && run.name == "boot" && run.zones !is null);
    assert(f.investigations.begin("boot").zones is run.zones, "one zones of an investigation");
    assert(f.investigations.list[0].lastRun == made.created + 7.seconds);
    const missing = errorOf({ f.investigations.begin("bot"); });
    assert(missing.canFind(`"bot"`) && missing.canFind(`the investigations: "boot"`) && missing.canFind("create_investigation"), missing);
    auto empty = Fixture.make();
    const none = errorOf({ empty.investigations.begin("boot"); });
    assert(none.canFind("no investigation") && none.canFind("create_investigation"), none);
}

@("Investigations: the zones of one investigation are not those of another")
unittest
{
    auto f = Fixture.make();
    f.investigations.create("a", "goal a", Caller.init);
    f.investigations.create("b", "goal b", Caller.init);
    f.investigations.begin("a").zones.give("/x.log", Nullable!int(120));
    assert(f.investigations.begin("b").zones.of("/x.log").isNull && f.investigations.begin("a").zones.of("/x.log").get == 120);
}

@("Investigations: the rankings of messages of an investigation shared by its runs, not those of another")
unittest
{
    auto f = Fixture.make();
    f.investigations.create("a", "goal a", Caller.init);
    f.investigations.create("b", "goal b", Caller.init);
    const a = f.investigations.begin("a").ranks;
    assert(a !is null && f.investigations.begin("a").ranks is a && f.investigations.begin("b").ranks !is a);
}

@("Investigations.close: the fields are let go at once; the name is taken until the last run of it ends")
unittest
{
    auto f = Fixture.make();
    const made = f.investigations.create("boot", "a goal", Caller.init);
    assert(f.fields.commit(made.id, oneField("x")).ok);
    auto running = f.investigations.begin("boot");
    auto other = f.investigations.begin("boot");
    const closed = f.investigations.close("boot");
    assert(closed.found && closed.id == made.id && closed.logsAfterRun && closed.logs.length == 0, "runs go on");
    assert(f.released.length == 0, "its logs not yet");
    assert(f.fields.count == 0 && !f.fields.commit(made.id, oneField("y")).ok, "fields let go, a commit refused");
    assert(f.investigations.names.length == 0 && f.investigations.list.length == 0, "closed: not listed");
    assert(errorOf({ f.investigations.begin("boot"); }).canFind("no investigation"), "no new run of it");
    const closing = errorOf({ f.investigations.create("boot", "again", Caller.init); });
    assert(closing.canFind("closing") && closing.canFind("still runs"), closing);
    f.investigations.end(other);
    assert(f.released.length == 0, "another run goes on");
    f.investigations.end(running);
    assert(*f.released == ["boot"], "the last run of an investigation closed lets its logs go");
    const again = f.investigations.create("boot", "again", Caller.init);
    assert(again.id != made.id, "a new investigation, its fields apart");
    assert(f.fields.commit(again.id, oneField("x")).ok);
}

@("Investigations.close: an investigation that is not there is false; an investigation with no run going lets its name go at once")
unittest
{
    auto f = Fixture.make();
    assert(!f.investigations.close("boot").found);
    f.investigations.create("boot", "a goal", Caller.init);
    f.investigations.end(f.investigations.begin("boot"));
    assert(f.released.length == 0, "not closed: its logs stay");
    const closed = f.investigations.close("boot");
    assert(!closed.logsAfterRun && closed.logs.length == 1 && *f.released == ["boot"], "no run goes on: its logs go now");
    assert(!f.investigations.close("boot").found && f.released.length == 1, "closed already");
    f.investigations.create("boot", "a new goal", Caller.init);
}

@("Investigations.idOf: the id of an investigation by its name; a name no investigation has is an error naming it")
unittest
{
    auto f = Fixture.make();
    const boot = f.investigations.create("boot", "a goal", Caller.init);
    assert(f.investigations.idOf("boot") == boot.id);
    assert(errorOf({ f.investigations.idOf("bot"); }).canFind("there is no investigation \"bot\""));
}

@("Investigations.closing: an investigation closed while its run goes on, until the run ends; an open one or one closed idle is not")
unittest
{
    auto f = Fixture.make();
    f.investigations.create("boot", "a goal", Caller.init);
    f.investigations.create("idle", "a goal", Caller.init);
    f.investigations.create("net", "a goal", Caller.init);
    auto run = f.investigations.begin("boot");
    f.investigations.close("boot");
    f.investigations.close("idle");
    const closing = f.investigations.closing;
    assert(closing.length == 1 && closing[0].name == "boot", "net open, idle gone");
    f.investigations.end(run);
    assert(f.investigations.closing.length == 0, "its run ended: gone");
}

@("Investigations.closeLog: an id no open investigation has does nothing; no run going, the log let go at once (or released, held by another); a run going, once the last run ends")
unittest
{
    auto f = Fixture.make();
    const boot = f.investigations.create("boot", "a goal", Caller.init);
    const none = f.investigations.closeLog(InvestigationId(99), 3, Caller.init);
    assert(none == LogClosing.investigationNotOpen && f.closedLogs.length == 0, "an id no open investigation has");

    const now = f.investigations.closeLog(boot.id, 3, Caller.init);
    assert(now == LogClosing.letGo && *f.closedLogs == ["boot:3"]);
    *f.stillHeld = true;
    const kept = f.investigations.closeLog(boot.id, 5, Caller.init);
    assert(kept == LogClosing.released && *f.closedLogs == ["boot:3", "boot:5"], "another investigation holds it still");
    *f.stillHeld = false;
    *f.closedLogs = ["boot:3"];

    auto first = f.investigations.begin("boot");
    auto second = f.investigations.begin("boot");
    const later = f.investigations.closeLog(boot.id, 4, Caller.init);
    assert(later == LogClosing.afterRun && *f.closedLogs == ["boot:3"], "a run reads it");
    f.investigations.closeLog(boot.id, 4, Caller.init); // asked twice: let go once
    f.investigations.end(first);
    assert(*f.closedLogs == ["boot:3"], "another run goes on");
    f.investigations.end(second);
    assert(*f.closedLogs == ["boot:3", "boot:4"] && f.released.length == 0, "the last run ended: that log alone");
    f.investigations.end(f.investigations.begin("boot"));
    assert(*f.closedLogs == ["boot:3", "boot:4"], "let go once");
}

@("Investigations.closeLog: by the id of the investigation checked: one closed (told not open, not thrown) and its name taken again lets nothing of the new one go")
unittest
{
    auto f = Fixture.make();
    const old = f.investigations.create("boot", "a goal", Caller.init);
    f.investigations.close("boot");
    f.investigations.create("boot", "again", Caller.init);
    auto run = f.investigations.begin("boot"); // the new investigation's run, which may hold the log
    const closing = f.investigations.closeLog(old.id, 4, Caller.init);
    assert(closing == LogClosing.investigationNotOpen, "the investigation checked is gone: its logs go with it");
    f.investigations.end(run);
    assert(f.closedLogs.length == 0, "the new investigation keeps its logs");
}

@("Investigations.taken: a log taken again while its close_log waits for the run stays; another investigation's take changes nothing")
unittest
{
    auto f = Fixture.make();
    const boot = f.investigations.create("boot", "a goal", Caller.init);
    const net = f.investigations.create("net", "a goal", Caller.init);
    auto run = f.investigations.begin("boot");
    f.investigations.closeLog(boot.id, 4, Caller.init);
    f.investigations.closeLog(boot.id, 5, Caller.init);
    f.investigations.taken(net.id, 5); // not the investigation that closes it
    f.investigations.taken(boot.id, 4); // the run opened it again after close_log
    f.investigations.end(run);
    assert(*f.closedLogs == ["boot:5"], "the log taken again is kept");
}

@("Investigations.closeLog: an investigation closed while its log waits for its run lets all its logs go once, as close does")
unittest
{
    auto f = Fixture.make();
    const boot = f.investigations.create("boot", "a goal", Caller.init);
    auto run = f.investigations.begin("boot");
    assert(f.investigations.closeLog(boot.id, 4, Caller.init) == LogClosing.afterRun);
    f.investigations.close("boot");
    f.investigations.end(run);
    assert(*f.released == ["boot"] && f.closedLogs.length == 0, "its logs let go by the close, that one with them");
}

@("Investigations: the logs of an investigation are let go outside its lock, on the thread of close or of the last end")
unittest
{
    import core.thread : Thread;
    import domain.document_id : DocumentId;

    auto fields = new InvestigationFields;
    Investigations investigations;
    bool[] free; // whether another thread found the lock free, at each release
    investigations = new Investigations(fields, (InvestigationId investigation, string name) {
        bool got;
        auto other = new Thread({
            got = investigations._lock.tryLock(); // the lock is recursive: only another thread tells it is held
            if (got)
                investigations._lock.unlock();
        });
        other.start();
        other.join();
        free ~= got;
        return [LogInfo(DocumentId(investigation.id))];
    });
    investigations.create("a", "a goal", Caller.init);
    investigations.close("a");
    investigations.create("b", "a goal", Caller.init);
    auto run = investigations.begin("b");
    investigations.close("b");
    investigations.end(run);
    assert(free == [true, true], "by close, then by the last end");
}

@("Investigations: with no one to let logs go (null) an investigation closes all the same")
unittest
{
    auto investigations = new Investigations(new InvestigationFields, null);
    investigations.create("a", "a goal", Caller.init);
    auto run = investigations.begin("a");
    const closed = investigations.close("a");
    assert(closed.found && closed.logsAfterRun && closed.logs.length == 0);
    investigations.end(run);
    investigations.create("a", "again", Caller.init);
}
