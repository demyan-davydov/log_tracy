//! StoreAccess: the store's thread (mcp/store_thread) as the calls of an MCP server, of every client, use it: a work run there for a
//! call (run) or, as a hold is let go for good, later if the thread can't now (runOrLater); a call it didn't serve is
//! a tool error that says why (StoreRefused: the app busy past the budget, the call cancelled, the server stopping).
//! The server stops by refuse: every call waiting for the thread, and every later one, is refused at once (the thread
//! that stops the server may be the store's: it couldn't run them while it waits for them). One object of the logs
//! (mcp/logs) and the tabs (mcp/user_tabs) of a server, made apart from both. Thread-safe.
module mcp.store_access;

import mcp.tool_error : ToolError;
import mcp.store_thread : StoreThread, StoreUnavailable;

//! Why the store's thread didn't serve a call of the server (StoreRefused)
enum StoreRefusal
{
    busy, /// the app was busy past the budget of the work: another try may work
    stopping, /// the server stops
    cancelled, /// the call itself was cancelled while it waited
}

//! The store's thread didn't serve a call of the server: the work was never done
final class StoreRefused : ToolError
{
    StoreRefusal why;

    this(StoreRefusal why, string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
        this.why = why;
    }
}

//! @brief The store's thread for the calls of a server. Thread-safe
final class StoreAccess
{
    private StoreThread _thread;
    private shared bool _refused; // the server stops: calls waiting for the store's thread are refused

    this(StoreThread thread)
    {
        _thread = thread;
    }

    //! @brief The server stops: every call waiting for the store's thread, and every later one, is refused at once
    void refuse() nothrow @nogc
    {
        import core.atomic : atomicStore;

        atomicStore(_refused, true);
    }

    //! @brief Runs `work` on the store's thread for a call, and waits for it
    //! @param cancelled - of the call, checked while it waits; null: never
    //! @throws StoreRefused if the thread didn't run it: the app busy, the call cancelled, the server stopping
    void run(scope void delegate() work, scope bool delegate() cancelled = null)
    {
        import core.atomic : atomicLoad;

        try
            _thread.run(work, () => atomicLoad(_refused) || (cancelled !is null && cancelled()));
        catch (StoreUnavailable)
        {
            if (atomicLoad(_refused))
                throw new StoreRefused(StoreRefusal.stopping, "the server is stopping: the call was cancelled");
            if (cancelled !is null && cancelled())
                throw new StoreRefused(StoreRefusal.cancelled, "the call was cancelled");
            throw new StoreRefused(StoreRefusal.busy, "the app is busy and didn't answer in time: try again in a moment");
        }
    }

    //! @brief Runs `work` on the store's thread now, or later if it is busy or stopping (StoreThread.later): what lets
    //! a hold go for good. It waits for the thread as run does, up to its budget, and leaves the work to later after
    //! that: it never fails, it may wait
    void runOrLater(void delegate() nothrow work)
    {
        import core.atomic : atomicLoad;

        try
            _thread.run({ work(); }, () => atomicLoad(_refused));
        catch (StoreUnavailable)
            _thread.later(work);
    }
}

@("StoreAccess: a work runs on the thread; one not run is refused as the server stopping, cancelled or busy")
unittest
{
    import std.exception : collectException;

    // A store's thread that runs a work unless it is refused, and is busy once told
    static final class Thread : StoreThread
    {
        bool busy;

        void run(scope void delegate() work, scope bool delegate() refused = null)
        {
            if (busy || (refused !is null && refused()))
                throw new StoreUnavailable("not run");
            work();
        }

        void later(void delegate() nothrow work) nothrow
        {
        }
    }

    auto thread = new Thread;
    auto served = new StoreAccess(thread);
    bool ran;
    served.run({ ran = true; });
    assert(ran);
    assert(collectException!StoreRefused(served.run({}, () => true)).why == StoreRefusal.cancelled);
    thread.busy = true;
    assert(collectException!StoreRefused(served.run({})).why == StoreRefusal.busy);
    served.refuse();
    assert(collectException!StoreRefused(served.run({})).why == StoreRefusal.stopping);
}
