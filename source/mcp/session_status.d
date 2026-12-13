//! SessionStatus: what the user sees of one MCP session (docs/stories/mcp.md, «MCP в окне:
//! план»): its client, when it started, how many calls run, whether and why it ended. The journal of the calls, the
//! logs and the findings are of the server, not of a session (mcp/work_journal, mcp/shared_work, LogServer.findings).
//! The session updates it as it goes, from the
//! threads of its calls; the window reads only it (SessionSummary), never the session: its own
//! locks may be held while it waits for the window's thread. Its lock is a leaf: nothing is
//! called under it but `changed`, which only marks that something changed.
module mcp.session_status;

import mcp.investigation_id : InvestigationId;
import std.datetime.systime : SysTime;

//! Why a session ended
enum SessionEnd : ubyte
{
    none, /// it goes on
    client, /// its client ended it (or the client went away)
    idle, /// no request for too long
    user, /// the user ended it
    server, /// the server stopped (or restarted)
    refused, /// its `initialize` was refused: it never began, nobody sees it
}

//! A log the investigations of a server hold, as the user sees it (SharedWork.heldLogs)
struct SessionLog
{
    uint id;
    string path; // shown: of a file sent in a log, "attachment 4 of log 3" (its file is a copy in the temp folder)
    const(InvestigationId)[] owners; // the investigations that hold it
}

//! What is seen of a session at one moment
struct SessionSummary
{
    uint number; /// from 1, in the order the sessions of a server started
    string client; /// its name, as it told in `initialize`; empty before
    string clientVersion;
    SysTime started;
    size_t calls; /// of tools, running now
    SessionEnd end;
}

//! @brief The summary of one session, kept up to date by it. Thread-safe
final class SessionStatus
{
    import core.sync.mutex : Mutex;

    private Mutex _lock;
    private SessionSummary _summary;
    private bool[string] _calls; // running, by their keys (CallObserver)
    private void delegate() nothrow _changed;

    //! @param changed - told after each change, from the thread that made it; null: none
    this(uint number, SysTime started, void delegate() nothrow changed = null)
    {
        _lock = new Mutex;
        _summary.number = number;
        _summary.started = started;
        _changed = changed;
    }

    //! @returns the summary now
    SessionSummary summary()
    {
        synchronized (_lock)
        {
            auto copy = _summary;
            copy.calls = _calls.length;
            return copy;
        }
    }

    //! @brief The client told who it is
    void client(string name, string version_)
    {
        update({ _summary.client = name; _summary.clientVersion = version_; });
    }

    //! @brief The call `key` (CallObserver) started
    void callStarted(string key)
    {
        update({ _calls[key] = true; });
    }

    //! @brief The call `key` ended
    void callEnded(string key)
    {
        synchronized (_lock)
            if (_calls.remove(key) is false)
                return;
        tell();
    }

    //! @brief It ended for `why`: the first reason told stays; no call runs any more
    void ended(SessionEnd why)
    {
        synchronized (_lock)
        {
            if (_summary.end != SessionEnd.none)
                return;
            _summary.end = why;
            _calls = null;
        }
        tell();
    }

    private void update(scope void delegate() change)
    {
        synchronized (_lock)
            change();
        tell();
    }

    private void tell() nothrow
    {
        if (_changed !is null)
            _changed();
    }
}

@("SessionStatus: the client, the calls running until they end; each change told")
unittest
{
    import std.datetime.systime : Clock;

    int told;
    auto status = new SessionStatus(3, Clock.currTime, () nothrow { ++told; });
    status.client("claude-code", "2.1");
    status.callStarted("1");
    status.callStarted("2");
    status.callEnded("7"); // no such call
    status.callEnded("1");
    const s = status.summary();
    assert(s.number == 3 && s.client == "claude-code" && s.clientVersion == "2.1");
    assert(s.calls == 1, "one still runs");
    assert(s.end == SessionEnd.none);
    assert(told == 4, "every change, not the end of no call");
}

@("SessionStatus: the first reason of its end stays; no call runs after")
unittest
{
    import std.datetime.systime : Clock;

    auto status = new SessionStatus(1, Clock.currTime);
    status.callStarted("1");
    status.ended(SessionEnd.user);
    status.ended(SessionEnd.server); // the server stopped after
    assert(status.summary.end == SessionEnd.user && status.summary.calls == 0);
}
