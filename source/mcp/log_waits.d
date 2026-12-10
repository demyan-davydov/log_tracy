//! LogWaits: the waits of one run of a program for its logs (mcp/script_logs): until a log has some records, or is
//! loaded, no longer than a time, looked at once a poll; a wait soon after the one before of the same log looks only
//! after a poll's pause, as a part of the wait (AgentScans.waiting); and whether a log still loads, asked of the
//! session no more often than a poll. Its errors are of the engine (CoreException). The thread of the script alone.
module mcp.log_waits;

import core.time : Duration, MonoTime, msecs;
import domain.document_id : DocumentId;
import mcp.agent_scans : AgentScans;
import mcp.logs : LogInfo, SessionLogs;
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

    private SessionLogs _logs;
    private bool delegate() _cancelled;
    private AgentScans _scans; // gives the places of the waits; null: waits take none
    private Asked[uint] _askedLoading; // what loading() said last of each log
    private MonoTime[uint] _waitedAt; // when a wait for each log ended last

    //! @param cancelled - of the call: stops a wait; null: never
    //! @param scans - bounds the runs waiting at once (AgentScans.waiting); null: no bound
    this(SessionLogs logs, bool delegate() cancelled, AgentScans scans)
    {
        _logs = logs;
        _cancelled = cancelled;
        _scans = scans;
    }

    //! @returns whether the log `log` is still loading by `info`, what it is now: asked again no more often than a
    //!   poll; once loaded, not again until a wait (which forgets what was said). The errors are those of `info`
    bool loading(DocumentId log, scope LogInfo delegate() info)
    {
        const now = MonoTime.currTime;
        if (auto asked = log.toInt in _askedLoading)
            if (!asked.loading || now - asked.at < pollSlice) // loaded stays loaded; a loop asks the cache
                return asked.loading;
        const loading = !info().state.loaded;
        _askedLoading[log.toInt] = Asked(loading, now);
        return loading;
    }

    //! @brief Waits, no longer than `timeout`, until the log has `records` records, until it is loaded if
    //! `records` is null. A wait soon after the one before of the same log looks only after a poll's pause (its
    //! time, if less), as a part of the wait (AgentScans.waiting): a program waiting in a loop on a stream
    //! (waitFirst) reads it no more often
    //! @param readGeneration - the generation of the log the run read, if it read it: a log of another one now was
    //!   read anew, and is closed for the run
    //! @param reached - set once the log has `records` records, even if the wait then ends by a cancel (the caller
    //!   notes the log on every path); false while `records` is null
    //! @returns true if it did; false if the time ran out, or the log won't grow any more
    //! @throws CoreException: logClosed for a log gone or read anew since the run read it; badArgument for one that
    //!   failed to load; cancelled (the call's cancel, or the store refusing but busy, as ScriptLogs.served says it)
    bool wait(DocumentId log, Nullable!size_t records, Duration timeout, Nullable!uint readGeneration,
        out bool reached)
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
            found = look(log, records, readGeneration, reached);
        if (found.isNull && timeout > Duration.zero)
        {
            void poll()
            {
                if (paced)
                {
                    Thread.sleep(min(pollSlice, timeout));
                    if (!stopped)
                        found = look(log, records, readGeneration, reached);
                }
                while (found.isNull && !stopped)
                {
                    const left = deadline - MonoTime.currTime; // one look at the clock: a sleep is never negative
                    if (left <= Duration.zero)
                        break;
                    Thread.sleep(min(pollSlice, left));
                    if (!stopped)
                        found = look(log, records, readGeneration, reached);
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
    private Nullable!bool look(DocumentId log, Nullable!size_t records, Nullable!uint readGeneration, ref bool reached)
    {
        import log_algebra.core_error : badArgument, CoreError, CoreErrorKind, CoreException, logClosed;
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
            throw new CoreException(CoreError(CoreErrorKind.cancelled, "wait", e.msg)); // as ScriptLogs.served says it
        }
        if (!readGeneration.isNull && info.generation != readGeneration.get)
            throw logClosed("wait", "log " ~ log.toString ~ " was read anew while the program waited: what it "
                ~ "found of it no longer holds", "run the program again");
        const state = info.state;
        if (!state.loaded && state.sourceLost)
            throw badArgument("wait", "log " ~ log.toString ~ " failed to load: its source is lost");
        if (records.isNull ? state.loaded : state.records >= records.get)
        {
            if (!records.isNull)
                reached = true;
            return Nullable!bool(true);
        }
        return state.loaded && !state.expectsMore ? Nullable!bool(false) : Nullable!bool.init;
    }
}
