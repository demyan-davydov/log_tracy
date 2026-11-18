//! AgentScans: the threads the scans of AI agents run on, apart from the shared pool the
//! window indexes and filters on, and their turn: one scan at a time of every session, so an
//! agent never slows the window down much (docs/stories/mcp.md, «Потоки: правила»). Made once
//! by whoever makes the sessions and given to the tools that scan; finished at the exit,
//! once the sessions have stopped: it cancels the scan running and refuses the others. While
//! a scan runs, the program runs at full speed (utils/full_speed): the system doesn't slow it
//! down for being in the background. Its settings change without a restart (reconfigure): the
//! next scan runs as they say.
module mcp.agent_scans;

import core.sync.mutex : Mutex;
import core.time : msecs;
import std.parallelism : TaskPool;

//! How many threads the pool of agent scans has
enum AgentThreads : ubyte
{
    half, /// about half the cores
    max, /// all of them
    count, /// AgentPool.count
}

//! The settings of the pool of agent scans (the MCP section of the settings)
struct AgentPool
{
    AgentThreads threads;
    size_t count; /// the threads when `threads` is AgentThreads.count: 1 to the cores
    bool lowPriority = true; /// the lowest priority: the window's scans go first
    bool fullSpeed = true; /// the system doesn't slow the program down while a scan runs

    //! @returns the threads of the pool on a machine of `cores` cores
    size_t threadCount(size_t cores) const pure nothrow @nogc @safe
    {
        import std.algorithm.comparison : max;

        if (threads == AgentThreads.max)
            return max(1, cores);
        if (threads == AgentThreads.count && count >= 1 && count <= cores)
            return count;
        return max(1, cores / 2);
    }
}

//! @brief The pool of agent scans (of the lowest priority unless the settings say) and their turn.
//! Thread-safe.
final class AgentScans
{
    import utils.full_speed : Holders;

    import core.sync.condition : Condition;

    private TaskPool _pool;
    private Mutex _lock;
    private Condition _free; // signalled when the scan running ends
    private bool _busy; // a scan runs
    private shared bool _finishing; // set before the turn is taken: the scan running sees it at once
    private bool _finished;
    private Holders _fullSpeed;
    private bool _keepFullSpeed;
    private AgentPool _settings; // as the pool and _keepFullSpeed are now
    private AgentPool _asked; // by reconfigure: taken with the next turn

    //! @param threads - the threads of the pool; 0: about half the cores
    //! @param fullSpeed - the holders of the program at full speed a scan joins
    //!   (utils/full_speed); null: the program's own, over the system
    this(size_t threads = 0, Holders fullSpeed = null)
    {
        this(AgentPool(threads ? AgentThreads.count : AgentThreads.half, threads), fullSpeed);
    }

    //! @param settings - how many threads, of which priority, at full speed or not
    //! @param fullSpeed - see above
    this(AgentPool settings, Holders fullSpeed = null)
    {
        import core.thread : Thread;
        import std.parallelism : totalCPUs;

        _pool = newPool(settings);
        _lock = new Mutex;
        _free = new Condition(_lock);
        _fullSpeed = fullSpeed;
        _keepFullSpeed = settings.fullSpeed;
        _settings = _asked = settings;
    }

    //! @brief The next scan runs as `settings` say; the one running keeps its own
    void reconfigure(AgentPool settings)
    {
        synchronized (_lock)
            _asked = settings;
    }

    //! @brief Runs `scan` on the calling thread with the pool to scan on, when no other scan
    //! of any session runs (in no promised order). The scan stops early once finishing() is
    //! true: it is part of its `cancelled`
    //! @param cancelled - checked while it waits for its turn: once true it leaves the queue
    //!   without running `scan`; null: never
    //! @returns true if `scan` ran; false if it left the queue cancelled
    //! @throws ToolError once finishing: no scan runs any more
    bool run(scope void delegate(TaskPool pool) scan, scope bool delegate() cancelled = null)
    {
        if (!takeTurn(cancelled))
            return false;
        scope (exit)
            giveTurn();
        import utils.full_speed : FullSpeed;

        // The window is in the background while the user talks to the agent: macOS would
        // slow the scan down 6-8 times (App Nap)
        if (!_keepFullSpeed)
        {
            scan(_pool);
            return true;
        }
        auto speed = FullSpeed.hold("an AI agent reads a log", _fullSpeed);
        scan(_pool);
        return true;
    }

    //! @returns true once finish() was called: a scan running stops, no other starts
    bool finishing() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_finishing);
    }

    //! @brief Cancels the scan running (finishing()), waits for it to end and stops the
    //! threads; a scan asked for after it is refused
    void finish()
    {
        import core.atomic : atomicStore;

        atomicStore(_finishing, true);
        synchronized (_lock)
        {
            while (_busy)
                _free.wait();
            if (_finished)
                return;
            _finished = true;
        }
        _pool.finish(true);
    }

    // Waits for the turn: false if cancelled first
    private bool takeTurn(scope bool delegate() cancelled)
    {
        AgentPool settings;
        refuseIfFinishing();
        synchronized (_lock)
        {
            while (_busy)
            {
                if (cancelled !is null && cancelled())
                    return false;
                _free.wait(waitSlice); // a waiter's cancel isn't signalled: it is looked at this often
                refuseIfFinishing();
            }
            refuseIfFinishing();
            _busy = true;
            if (_asked == _settings)
                return true;
            settings = _asked;
        }
        // The turn is ours: no scan uses the pool now, it can be replaced
        applySettings(settings);
        return true;
    }

    // The pool and the full speed as `settings` say; with the turn taken
    private void applySettings(AgentPool settings)
    {
        import core.thread : Thread;
        import std.parallelism : totalCPUs;

        if (settings.threadCount(totalCPUs) != _pool.size)
        {
            auto old = _pool;
            _pool = newPool(settings);
            old.finish(true); // idle: nothing to wait for
        }
        else
            _pool.priority = settings.lowPriority ? Thread.PRIORITY_MIN : Thread.PRIORITY_DEFAULT;
        _keepFullSpeed = settings.fullSpeed;
        _settings = settings;
    }

    private void giveTurn()
    {
        synchronized (_lock)
        {
            _busy = false;
            _free.notifyAll();
        }
    }

    private void refuseIfFinishing() const
    {
        import mcp.session : ToolError;

        if (finishing)
            throw new ToolError("the server is stopping: no scan runs any more");
    }
}

// A pool of agent scans as `settings` say
private TaskPool newPool(in AgentPool settings)
{
    import core.thread : Thread;
    import std.parallelism : totalCPUs;

    auto pool = new TaskPool(settings.threadCount(totalCPUs));
    pool.isDaemon = true; // a scan never keeps the program from exiting
    // The window's scans first: at the usual priority an agent's count slowed the filters
    // of the window 1.4-1.6 times, at the lowest not at all, and alone it is as fast
    // (docs/performance.md). Linux gives no lower priority without privileges: no change there
    if (settings.lowPriority)
        pool.priority = Thread.PRIORITY_MIN;
    return pool;
}

// How often a scan waiting for its turn looks whether it was cancelled
private enum waitSlice = 20.msecs;

@("AgentScans: one scan at a time, on its own pool; none once finished")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import std.exception : collectException;

    auto scans = new AgentScans(2);
    shared int running, most;
    void scanOnce()
    {
        scans.run((TaskPool pool) {
            assert(pool !is null && pool.size == 2);
            const now = atomicOp!"+="(running, 1);
            if (now > atomicLoad(most))
                atomicStore(most, now); // the scans take turns: no other writes it now
            Thread.sleep(5.msecs);
            atomicOp!"-="(running, 1);
        });
    }

    auto threads = [new Thread(&scanOnce), new Thread(&scanOnce), new Thread(&scanOnce)];
    foreach (t; threads)
        t.start();
    foreach (t; threads)
        t.join();
    assert(atomicLoad(most) == 1, "the scans took turns");

    scans.finish();
    scans.finish(); // twice is fine
    assert(scans.finishing && collectException(scans.run((TaskPool pool) {})) !is null);
}

@("AgentScans: finish cancels the scan running and waits for it")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;

    auto scans = new AgentScans(1);
    shared bool started, stoppedByCancel;
    auto scanning = new Thread({
        scans.run((TaskPool pool) {
            atomicStore(started, true);
            while (!scans.finishing) // a scan checks its cancel as it goes
                Thread.sleep(1.msecs);
            atomicStore(stoppedByCancel, true);
        });
    });
    scanning.start();
    while (!atomicLoad(started))
        Thread.sleep(1.msecs);
    scans.finish(); // would wait forever if the scan weren't cancelled
    assert(atomicLoad(stoppedByCancel), "it waited for the scan to end");
    scanning.join();
}

@("AgentScans: a scan waiting for its turn leaves the queue once cancelled")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    shared bool holding, release, waiterCancelled, waiterLeft, waiterRan;
    auto holder = new Thread({
        scans.run((TaskPool pool) {
            atomicStore(holding, true);
            while (!atomicLoad(release))
                Thread.sleep(1.msecs);
        });
    });
    holder.start();
    while (!atomicLoad(holding))
        Thread.sleep(1.msecs);
    auto waiter = new Thread({
        const ran = scans.run((TaskPool pool) { atomicStore(waiterRan, true); }, () => atomicLoad(waiterCancelled));
        assert(!ran);
        atomicStore(waiterLeft, true);
    });
    waiter.start();
    Thread.sleep(20.msecs);
    assert(!atomicLoad(waiterLeft), "it waits for its turn");
    atomicStore(waiterCancelled, true);
    foreach (_; 0 .. 1000) // while the holder still runs
        if (!atomicLoad(waiterLeft))
            Thread.sleep(1.msecs);
    const left = atomicLoad(waiterLeft);
    atomicStore(release, true);
    holder.join();
    waiter.join();
    assert(left, "it left the queue while the other scan ran");
    assert(!atomicLoad(waiterRan));
}

@("AgentScans: its threads are of the lowest priority: the window's scans go first")
unittest
{
    import core.thread : Thread;

    auto scans = new AgentScans(2);
    scope (exit)
        scans.finish();
    int priority = -1;
    scans.run((TaskPool pool) { priority = pool.priority; });
    assert(priority == Thread.PRIORITY_MIN);
}

@("AgentScans: the program runs at full speed while a scan runs, not while it waits for its turn")
unittest
{
    import utils.full_speed : Holders;

    string[] marks;
    auto holders = new Holders((string why) nothrow { marks ~= "begin"; }, () nothrow { marks ~= "end"; });
    auto scans = new AgentScans(1, holders);
    scope (exit)
        scans.finish();
    string[] during;
    scans.run((TaskPool pool) { during = marks.dup; });
    assert(during == ["begin"], "held while it scans: the system doesn't slow it down in the background");
    assert(marks == ["begin", "end"], "given back after");
}

@("AgentPool: half the cores by default, all of them, or a number of them; a bad number is half")
unittest
{
    AgentPool pool;
    assert(pool.threadCount(8) == 4 && pool.threadCount(1) == 1, "half, one at least");
    pool.threads = AgentThreads.max;
    assert(pool.threadCount(8) == 8);
    pool.threads = AgentThreads.count;
    pool.count = 3;
    assert(pool.threadCount(8) == 3);
    pool.count = 0;
    assert(pool.threadCount(8) == 4, "none: half");
    pool.count = 9;
    assert(pool.threadCount(8) == 4, "more than the cores: half");
}

@("AgentScans: the pool of the usual priority when the settings say")
unittest
{
    import core.thread : Thread;

    AgentPool settings;
    settings.lowPriority = false;
    auto scans = new AgentScans(settings);
    scope (exit)
        scans.finish();
    int priority = -1;
    scans.run((TaskPool pool) { priority = pool.priority; });
    assert(priority == Thread.PRIORITY_DEFAULT, "the usual one");
}

@("AgentScans: no full speed when the settings say")
unittest
{
    import utils.full_speed : Holders;

    string[] marks;
    auto holders = new Holders((string why) nothrow { marks ~= "begin"; }, () nothrow { marks ~= "end"; });
    AgentPool settings;
    settings.fullSpeed = false;
    auto scans = new AgentScans(settings, holders);
    scope (exit)
        scans.finish();
    bool ran;
    scans.run((TaskPool pool) { ran = true; });
    assert(ran && marks.length == 0, "the system may slow it down");
}

@("AgentScans: reconfigured, the next scan runs as the new settings say; the one running keeps its own")
unittest
{
    import core.thread : Thread;
    import utils.full_speed : Holders;

    string[] marks;
    auto holders = new Holders((string why) nothrow { marks ~= "begin"; }, () nothrow { marks ~= "end"; });
    auto scans = new AgentScans(AgentPool(AgentThreads.count, 1), holders);
    scope (exit)
        scans.finish();
    AgentPool changed;
    changed.threads = AgentThreads.count;
    changed.count = 2;
    changed.lowPriority = false;
    changed.fullSpeed = false;
    size_t during, after;
    int priority = -1;
    scans.run((TaskPool pool) {
        scans.reconfigure(changed); // while a scan runs: for the next one
        during = pool.size;
    });
    assert(during == 1, "the scan running keeps its pool");
    marks = null;
    scans.run((TaskPool pool) {
        after = pool.size;
        priority = pool.priority;
    });
    assert(after == 2, "the next one: the new number of threads");
    assert(priority == Thread.PRIORITY_DEFAULT, "the new priority");
    assert(marks.length == 0, "no full speed now");

    changed.lowPriority = true; // the same threads: the pool kept, its priority changed
    scans.reconfigure(changed);
    TaskPool now;
    scans.run((TaskPool pool) { now = pool; priority = pool.priority; });
    assert(now.size == 2 && priority == Thread.PRIORITY_MIN, "the lowest again");
}
