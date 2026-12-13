//! SessionStatus: what the user sees of one MCP session (docs/stories/mcp.md, «MCP в окне:
//! план»): its client, when it started, the logs it holds, how many calls run and the journal
//! of its calls, its findings, whether and why it ended. The session updates it as it goes, from the
//! threads of its calls; the window reads only it (SessionSummary), never the session: its own
//! locks may be held while it waits for the window's thread. Its lock is a leaf: nothing is
//! called under it but `changed`, which only marks that something changed.
module mcp.session_status;

import mcp.call_journal : CallArguments, CallEntry, CallJournal, CallState, InvestigationStep;
import mcp.findings : Finding;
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

//! A log a session holds
struct SessionLog
{
    uint id;
    string path; // shown: of a file sent in a log, "attachment 4 of log 3" (its file is a copy in the temp folder)
}

//! What is seen of a session at one moment
struct SessionSummary
{
    uint number; /// from 1, in the order the sessions of a server started
    string client; /// its name, as it told in `initialize`; empty before
    string clientVersion;
    SysTime started;
    const(SessionLog)[] logs; /// in the order they were opened
    size_t calls; /// of tools, running now
    const(CallEntry)[] journal; /// the last calls, the oldest first
    const(Finding)[] findings; /// in the order they were added
    SessionEnd end;
}

//! @brief The summary of one session, kept up to date by it. Thread-safe
final class SessionStatus
{
    import core.sync.mutex : Mutex;

    private Mutex _lock;
    private SessionSummary _summary;
    private bool[string] _calls; // running, by the text of the id of their request
    private CallJournal _journal;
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
            copy.journal = _journal.entries;
            return copy;
        }
    }

    //! @brief The client told who it is
    void client(string name, string version_)
    {
        update({ _summary.client = name; _summary.clientVersion = version_; });
    }

    //! @brief A call of `tool`, of the request `key`, started with `arguments` (call_journal.callArguments: its
    //!   investigation
    //! apart); `step`, what it does to its investigation once answered without an error
    void callStarted(string key, string tool, in CallArguments arguments, InvestigationStep step = InvestigationStep.none)
    {
        import std.datetime.systime : Clock;

        const now = Clock.currTime;
        update({ _calls[key] = true; _journal.started(key, tool, arguments, step, now); });
    }

    //! @brief The call of the request `key` ended as `state` (`error`: why it failed)
    void callEnded(string key, CallState state, string error)
    {
        import std.datetime.systime : Clock;

        const now = Clock.currTime;
        synchronized (_lock)
        {
            if (_calls.remove(key) is false)
                return;
            _journal.ended(key, state, error, now);
        }
        tell();
    }

    //! @brief The logs it holds now
    void logs(const(SessionLog)[] logs)
    {
        update({ _summary.logs = logs; });
    }

    //! @brief Its findings now
    void findings(const(Finding)[] findings)
    {
        update({ _summary.findings = findings; });
    }

    //! @brief It ended for `why`: the first reason told stays; no call runs any more
    void ended(SessionEnd why)
    {
        import std.datetime.systime : Clock;

        const now = Clock.currTime;
        synchronized (_lock)
        {
            if (_summary.end != SessionEnd.none)
                return;
            _summary.end = why;
            _calls = null;
            _journal.endAll(now);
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

@("SessionStatus: the client, the calls running until answered, the logs and findings; each change told")
unittest
{
    import std.datetime.systime : Clock;

    int told;
    auto status = new SessionStatus(3, Clock.currTime, () nothrow { ++told; });
    status.client("claude-code", "2.1");
    status.callStarted("1", "run_script", CallArguments("a", "limit=5", "return 1;"));
    status.callStarted("2", "run_script", CallArguments("b"));
    status.callEnded("7", CallState.done, null); // no such call
    status.callEnded("1", CallState.failed, "no file /logs/a.dlt");
    status.logs([SessionLog(5, "/logs/a.dlt")]);
    status.findings([Finding(1), Finding(2)]);
    const s = status.summary();
    assert(s.number == 3 && s.client == "claude-code" && s.clientVersion == "2.1");
    assert(s.calls == 1, "one still runs");
    assert(s.logs == [SessionLog(5, "/logs/a.dlt")] && s.findings.length == 2 && s.end == SessionEnd.none);
    assert(s.journal.length == 2 && s.journal[0].tool == "run_script" && s.journal[0].state == CallState.failed
        && s.journal[0].error == "no file /logs/a.dlt" && s.journal[0].investigation == "a" && s.journal[1].investigation == "b"
        && s.journal[0].arguments == "limit=5" && s.journal[0].code == "return 1;"
        && s.journal[1].state == CallState.running, "the journal");
    assert(told == 6, "every change, not the end of no call");
}

@("SessionStatus: the first reason of its end stays; its calls end with it")
unittest
{
    import std.datetime.systime : Clock;

    auto status = new SessionStatus(1, Clock.currTime);
    status.callStarted("1", "list_tabs", CallArguments.init);
    status.ended(SessionEnd.user);
    status.ended(SessionEnd.server); // the server stopped after
    assert(status.summary.end == SessionEnd.user && status.summary.calls == 0);
    assert(status.summary.journal[0].state == CallState.cancelled, "its calls ended with it");
}
