//! WorkJournal: the journal of the calls of a server, of every session and client (docs/stories/mcp-stateless.md,
//! 5d): one CallJournal under a leaf lock, written by the observers of the calls of its sessions (LogSession) from the
//! threads of the calls and of the alarms, read by the window. It knows the clients that called too, each with the
//! time of its last call: those the page names. Each change gives it a revision unique in the process (one of no other
//! journal too): the page asks for the journal only when it changed. One per start of a server, kept by SharedWork.
//! Its lock is a leaf: nothing is called under it but `changed`, which only marks that something changed.
module mcp.work_journal;

import core.time : Duration;
import mcp.call_journal : CallArguments, CallEntry, CallJournal, CallState, ErrorPlace, InvestigationStep;
import std.datetime.systime : SysTime;

//! A client that called the server, as the page names it
struct ClientSeen
{
    string client; //!< clientText; empty: one without a name
    SysTime lastCall;
}

//! @brief The journal of the calls of a server. Thread-safe
final class WorkJournal
{
    import core.sync.mutex : Mutex;

    private Mutex _lock;
    private CallJournal _journal;
    private SysTime[string] _clients; // the time of the last call by clientText
    private void delegate() nothrow _changed;
    private ulong _revision; // under _lock

    // The last revision given to any journal of the process
    private static shared ulong lastRevision;

    //! @param taskKeep - how long the result of a task of MCP is kept once its call ended (TaskSettings.keep)
    //! @param changed - told after each change, from the thread that made it; null: none
    this(Duration taskKeep, void delegate() nothrow changed = null)
    {
        _lock = new Mutex;
        _journal = CallJournal(taskKeep);
        _changed = changed;
        _revision = nextRevision();
    }

    //! @returns the revision of the journal now: another after each change, and never that of another journal; not 0
    ulong revision()
    {
        synchronized (_lock)
            return _revision;
    }

    //! @brief A call `key` of `tool` by `client` (session.clientText; empty: one without a name) started now with
    //!   `arguments` (call_journal.callArguments); `step`, what it does to its investigation once answered
    void started(string key, string tool, string client, in CallArguments arguments, InvestigationStep step)
    {
        import std.datetime.systime : Clock;

        const now = Clock.currTime;
        update({ _journal.started(key, tool, client, arguments, step, now); _clients[client] = now; });
    }

    //! @brief The call `key` ended now as `state` (`error`: why it failed, `place`: where its script failed, if it tells)
    void ended(string key, CallState state, string error, ErrorPlace place = ErrorPlace.init)
    {
        import std.datetime.systime : Clock;

        const now = Clock.currTime;
        update({ _journal.ended(key, state, error, now, place); });
    }

    //! @brief The call `key` became a task of MCP
    void becameTask(string key)
    {
        update({ _journal.becameTask(key); });
    }

    //! @brief The client fetched the result of the task of the call `key`
    void taskFetched(string key)
    {
        update({ _journal.taskFetched(key); });
    }

    //! @brief The result of the task of the call `key` was let go before the client fetched it
    void taskDropped(string key)
    {
        update({ _journal.taskDropped(key); });
    }

    //! @returns the calls kept, the oldest first
    CallEntry[] entries()
    {
        synchronized (_lock)
            return _journal.entries;
    }

    //! @returns the clients that called since `since`, the latest call first
    ClientSeen[] clients(SysTime since)
    {
        import std.algorithm.sorting : sort;

        ClientSeen[] seen;
        synchronized (_lock)
            foreach (client, last; _clients)
                if (last >= since)
                    seen ~= ClientSeen(client, last);
        seen.sort!((a, b) => a.lastCall > b.lastCall);
        return seen;
    }

    private static ulong nextRevision()
    {
        import core.atomic : atomicOp;

        return atomicOp!"+="(lastRevision, 1);
    }

    private void update(scope void delegate() change)
    {
        synchronized (_lock)
        {
            change();
            _revision = nextRevision();
        }
        if (_changed !is null)
            _changed();
    }
}

@("WorkJournal: the calls of every client, each change told; the clients by their last call, since a time")
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.thread : Thread;
    import core.time : hours, minutes, msecs;
    import mcp.call_journal : CallTask;
    import std.datetime.systime : Clock;

    shared int told;
    auto journal = new WorkJournal(10.minutes, () nothrow { atomicOp!"+="(told, 1); });
    const before = Clock.currTime;
    journal.started("1", "run_script", "codex 0.9", CallArguments("boot"), InvestigationStep.none);
    Thread.sleep(1.msecs); // the second call later on the clock: "the latest first" is told apart
    journal.started("2", "list_tabs", "claude-code 2.1", CallArguments.init, InvestigationStep.none);
    journal.becameTask("1");
    journal.ended("1", CallState.done, null);
    journal.taskFetched("1");
    const e = journal.entries;
    assert(e.length == 2 && e[0].client == "codex 0.9" && e[1].client == "claude-code 2.1" && e[1].state == CallState.running);
    assert(e[0].task == CallTask.fetched && atomicLoad(told) == 5);
    const seen = journal.clients(before);
    assert(seen.length == 2 && seen[0].client == "claude-code 2.1" && seen[1].client == "codex 0.9", "the latest first");
    assert(journal.clients(Clock.currTime + 1.hours).length == 0, "none since then");
}

@("WorkJournal: the place of the error of a failed call is kept")
unittest
{
    import core.time : minutes;

    auto journal = new WorkJournal(10.minutes);
    journal.started("1", "run_script", "codex 0.9", CallArguments("boot"), InvestigationStep.none);
    journal.ended("1", CallState.failed, "Error at line 4, column 9: x", ErrorPlace(4, 9));
    assert(journal.entries[0].errorPlace == ErrorPlace(4, 9));
}

@("WorkJournal: a revision of its own for each change, never one of another journal: the page asks for it only when it changed")
unittest
{
    import core.time : minutes;

    auto journal = new WorkJournal(10.minutes);
    const first = journal.revision;
    journal.started("1", "list_tabs", "codex 0.9", CallArguments.init, InvestigationStep.none);
    const second = journal.revision;
    assert(second != first, "a call started");
    assert(journal.revision == second, "the same while nothing changed");
    journal.ended("1", CallState.done, null);
    assert(journal.revision != second, "a call ended");
    auto after = new WorkJournal(10.minutes); // of a server started again: empty
    assert(after.revision != first && after.revision != second && after.revision != journal.revision, "not one of the old");
    assert(after.revision != 0, "0 is no journal at all");
}
