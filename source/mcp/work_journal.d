//! WorkJournal: the journal of the calls of a server, of every session and client (docs/stories/mcp-stateless.md,
//! 5d): one CallJournal under a leaf lock, written by the observers of the calls of its sessions (LogSession) from the
//! threads of the calls and of the alarms, read by the window. It knows the clients that called too, each with the
//! time of its last call: those the page names. One per start of a server, kept by SharedWork. Its lock is a leaf:
//! nothing is called under it but `changed`, which only marks that something changed.
module mcp.work_journal;

import core.time : Duration;
import mcp.call_journal : CallArguments, CallEntry, CallJournal, CallState, InvestigationStep;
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

    //! @param taskKeep - how long the result of a task of MCP is kept once its call ended (TaskSettings.keep)
    //! @param changed - told after each change, from the thread that made it; null: none
    this(Duration taskKeep, void delegate() nothrow changed = null)
    {
        _lock = new Mutex;
        _journal = CallJournal(taskKeep);
        _changed = changed;
    }

    //! @brief A call `key` of `tool` by `client` (session.clientText; empty: one without a name) started now with
    //!   `arguments` (call_journal.callArguments); `step`, what it does to its investigation once answered
    void started(string key, string tool, string client, in CallArguments arguments, InvestigationStep step)
    {
        import std.datetime.systime : Clock;

        const now = Clock.currTime;
        update({ _journal.started(key, tool, arguments, step, now, client); _clients[client] = now; });
    }

    //! @brief The call `key` ended now as `state` (`error`: why it failed)
    void ended(string key, CallState state, string error)
    {
        import std.datetime.systime : Clock;

        const now = Clock.currTime;
        update({ _journal.ended(key, state, error, now); });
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

    private void update(scope void delegate() change)
    {
        synchronized (_lock)
            change();
        if (_changed !is null)
            _changed();
    }
}

@("WorkJournal: the calls of every client, each change told; the clients by their last call, since a time")
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.time : hours, minutes;
    import mcp.call_journal : CallTask;
    import std.datetime.systime : Clock;

    shared int told;
    auto journal = new WorkJournal(10.minutes, () nothrow { atomicOp!"+="(told, 1); });
    const before = Clock.currTime;
    journal.started("1", "run_script", "codex 0.9", CallArguments("boot"), InvestigationStep.none);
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
