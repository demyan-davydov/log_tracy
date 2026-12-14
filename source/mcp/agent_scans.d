//! AgentScans: the threads the scans of AI agents run on, apart from the shared pool the
//! window indexes and filters on, and the turns they take on it: a run (a program) scans
//! in portions, one portion of the pool at a time of every run (not of a session nor an investigation: decision 2 of
//! docs/stories/mcp-stateless.md holds by it), in the order they asked, so an
//! agent never slows the window down much and a short question doesn't wait for a long scan. At most
//! defaultMaxRuns runs are admitted at once; up to maxWaiting of those waiting for a log leave
//! their places to others meanwhile and go on at once after (waiting), so for a while that many more may run
//! (docs/stories/mcp.md, «Потоки: правила»; docs/experiments/2026-12-09-scan-queue.md). Made
//! once by whoever makes the sessions and given to the tools that scan; finished at the exit,
//! once the sessions have stopped: it cancels the runs and refuses the others. While a run is
//! admitted, the program runs at full speed (utils/full_speed): the system doesn't slow it down
//! for being in the background. Its settings change without a restart (reconfigure): the next
//! portion runs as they say.
module mcp.agent_scans;

import core.sync.mutex : Mutex;
import core.time : Duration, msecs;
import std.parallelism : TaskPool;
import utils.parallel_scan : ScanTurns;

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

//! @brief The pool of agent scans (of the lowest priority unless the settings say) and the turns the scans take on it.
//! A run (a program of `run_script`) is admitted, no more than `maxRuns`
//! at a time, and scans in portions: each takes the one turn there is (take), scans for `portion`, and gives it back
//! (give); the turn goes to those waiting in the order they asked (the scans of every run take turns, not whole
//! scans: a short question doesn't wait for a long one). The pool is the one of the turn: it changes between portions,
//! never under one. Thread-safe.
final class AgentScans : ScanTurns
{
    import utils.full_speed : Holders;

    import core.sync.condition : Condition;

    //! How long a portion of a run is: measured, docs/experiments/2026-12-09-scan-queue.md (25 and 50 ms cost the same, a
    //! short question waits about as long as the portion)
    enum Duration defaultPortion = 50.msecs;
    //! How many runs at a time: each may hold up to the memory limits of a program (ScriptSettings.limits)
    enum size_t defaultMaxRuns = 4;

    private TaskPool _pool;
    private Mutex _lock;
    private Condition _changed; // signalled when a turn is given, a wait leaves the queue or a run ends
    private bool _held; // a portion runs
    private ulong _lastId; // of the waits for a turn: a number each
    private ulong[] _queue; // the waits for a turn, in the order they began
    private size_t _active; // the runs admitted
    private size_t _waiting; // those of them that wait for a log and have left their places
    private shared bool _finishing; // set before the runs end: they see it at once
    private bool _finished;
    private Holders _fullSpeed;
    private AgentPool _settings; // as the pool is now
    private AgentPool _asked; // by reconfigure: taken with the next turn, the next run
    private Duration _portion = defaultPortion;
    private size_t _maxRuns = defaultMaxRuns;
    version (unittest) private void delegate() _beforeNewPool; // a test fails the making of a pool by it
    version (unittest) private size_t _admitting; // the runs waiting for a place (admitting)

    //! @param threads - the threads of the pool; 0: about half the cores
    //! @param fullSpeed - the holders of the program at full speed a run joins
    //!   (utils/full_speed); null: the program's own, over the system
    this(size_t threads = 0, Holders fullSpeed = null)
    {
        this(AgentPool(threads ? AgentThreads.count : AgentThreads.half, threads), fullSpeed);
    }

    //! @param settings - how many threads, of which priority, at full speed or not
    //! @param fullSpeed - see above
    this(AgentPool settings, Holders fullSpeed = null)
    {
        _pool = newPool(settings);
        _lock = new Mutex;
        _changed = new Condition(_lock);
        _fullSpeed = fullSpeed;
        _settings = _asked = settings;
    }

    //! @brief How long a portion of a run is (tests make it short or long)
    Duration portionTime() const
    {
        return _portion;
    }

    /// ditto
    void portionTime(Duration portion)
    {
        synchronized (_lock)
            _portion = portion;
    }

    //! @brief The runs at a time (tests make it small)
    size_t maxRuns() const
    {
        return _maxRuns;
    }

    /// ditto
    void maxRuns(size_t runs)
    {
        synchronized (_lock)
            _maxRuns = runs;
        synchronized (_lock)
            _changed.notifyAll();
    }

    //! @brief The next portion runs on a pool as `settings` say, the next run at full speed or not; the portion running
    //! and the runs admitted keep their own
    void reconfigure(AgentPool settings)
    {
        synchronized (_lock)
            _asked = settings;
    }

    //! @returns the priority a thread that runs a program should have (core.thread.Thread): the pool's, so the
    //!   program doesn't compete with the scans of the window while it waits for its turns
    int threadPriority()
    {
        import core.thread : Thread;

        synchronized (_lock)
            return _asked.lowPriority ? Thread.PRIORITY_MIN : Thread.PRIORITY_DEFAULT;
    }

    //! @brief Runs `scan` on the calling thread as a run: admitted when fewer than `maxRuns` run, at full speed
    //! (utils/full_speed) from then to its end. The run scans through `turns`, a portion at a time (parallel_scan,
    //! ScanResources.turns): what it does between portions keeps no turn, so no one waits for it
    //! @param cancelled - checked while it waits to be admitted: once true it leaves without running `scan`; null: never
    //! @returns true if `scan` ran; false if it left cancelled
    //! @throws ToolError once finishing: no run starts any more
    bool run(scope void delegate(ScanTurns turns) scan, scope bool delegate() cancelled = null)
    {
        if (!admit(cancelled))
            return false;
        scope (exit)
            leave();
        import utils.full_speed : FullSpeed;

        bool keepFullSpeed;
        synchronized (_lock)
            keepFullSpeed = _asked.fullSpeed;
        // The window is in the background while the user talks to the agent: macOS would
        // slow the scan down 6-8 times (App Nap)
        if (!keepFullSpeed)
        {
            scan(this);
            return true;
        }
        auto speed = FullSpeed.hold("an AI agent reads a log", _fullSpeed);
        scan(this);
        return true;
    }

    //! The most waiting runs that leave their places to others at once; the others wait in their own. So at most
    //! defaultMaxRuns + maxWaiting runs hold the memory of a program
    enum size_t maxWaiting = 2;

    //! @brief Runs `wait`, a wait of an admitted run for a log, at once. While fewer than maxWaiting have, the run
    //! leaves its place to another meanwhile. It goes on as soon as `wait` ends, whether a place is free or not:
    //! no run starts until fewer than maxRuns run again. It takes no turn
    //! @throws what `wait` throws, the place taken again
    void waiting(scope void delegate() wait)
    {
        bool left;
        synchronized (_lock)
        {
            assert(_active > _waiting, "a run waits: admitted, and not waiting already");
            if (_waiting < maxWaiting)
            {
                ++_waiting;
                left = true;
                _changed.notifyAll();
            }
        }
        scope (exit)
            if (left)
                comeBack();
        wait();
    }

    // Takes the place again after a wait that left it
    private void comeBack() nothrow
    {
        try
            synchronized (_lock)
            {
                --_waiting;
                _changed.notifyAll();
            }
        catch (Exception)
        {
        }
    }

    // For the tests, which wait for these instead of sleeping: how many wait for the turn (take), for a place (run)
    version (unittest) size_t queuedForTurn()
    {
        synchronized (_lock)
            return _queue.length;
    }

    /// ditto
    version (unittest) size_t queuedForPlace()
    {
        synchronized (_lock)
            return _admitting;
    }

    /// ditto: how many runs wait for a log, their places left (waiting): their logs let go and looked at once
    version (unittest) size_t waitingForLogs()
    {
        synchronized (_lock)
            return _waiting;
    }

    // For the tests: runs `scan` as a run that holds the turn from its start to its end, on the pool of the turn
    // (a scan of the server takes it a portion at a time). True if `scan` ran; false if it left cancelled
    version (unittest) bool runTurn(scope void delegate(TaskPool pool) scan, scope bool delegate() cancelled = null)
    {
        bool ran;
        const admitted = run((ScanTurns turns) {
            auto pool = turns.take(cancelled);
            if (pool is null)
                return;
            scope (exit)
                turns.give();
            scan(pool);
            ran = true;
        }, cancelled);
        return admitted && ran;
    }

    //! @brief Waits for the turn: it is given to those waiting in the order they asked for it, and not while a portion
    //! runs. Applies the settings asked for since the last turn (the pool changes only here, the turn being ours)
    //! @param cancelled - looked at while it waits (and finishing()); null: never
    //! @returns the pool to scan this portion on; null if the wait was cancelled, or the server is finishing
    override TaskPool take(scope bool delegate() cancelled)
    {
        AgentPool settings;
        synchronized (_lock)
        {
            const me = ++_lastId;
            _queue ~= me;
            // finishing() and a cancel are looked at before the turn is taken too: a turn given back as the server
            // finishes goes to none
            for (;;)
            {
                if (finishing || (cancelled !is null && cancelled()))
                {
                    import std.algorithm.mutation : remove;
                    import std.algorithm.searching : countUntil;

                    _queue = _queue.remove(_queue.countUntil(me));
                    _changed.notifyAll(); // the one behind may be the first now
                    return null;
                }
                if (!_held && _queue[0] == me)
                    break;
                _changed.wait(waitSlice); // a waiter's cancel isn't signalled: it is looked at this often
            }
            _queue = _queue[1 .. $];
            _held = true;
            if (_asked == _settings)
                return _pool;
            settings = _asked;
        }
        // The turn is ours: no scan uses the pool now, it can be replaced
        scope (failure)
            give(); // else nobody would ever have it again
        applySettings(settings);
        return _pool;
    }

    //! @brief Gives the turn back: the first of those waiting has it now
    override void give() nothrow
    {
        try
            synchronized (_lock)
            {
                _held = false;
                _changed.notifyAll();
            }
        catch (Exception)
        {
        }
    }

    //! @returns how long a portion is, counted from its take
    override Duration portion() const nothrow @nogc
    {
        return _portion;
    }

    //! @returns true once finish() was called: the runs stop, no other starts
    bool finishing() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_finishing);
    }

    //! @brief Cancels the runs (finishing(): their waits for a turn end, their scans stop with their cancel), waits for
    //! them to end and stops the threads; a run asked for after it is refused
    void finish()
    {
        import core.atomic : atomicStore;

        atomicStore(_finishing, true);
        synchronized (_lock)
        {
            _changed.notifyAll();
            while (_active > 0)
                _changed.wait(waitSlice);
            if (_finished)
                return;
            _finished = true;
        }
        _pool.finish(true);
    }

    // Waits for a place among the runs: false if cancelled first
    private bool admit(scope bool delegate() cancelled)
    {
        refuseIfFinishing();
        synchronized (_lock)
        {
            version (unittest)
            {
                ++_admitting;
                scope (exit)
                    --_admitting;
            }
            while (_active - _waiting >= _maxRuns)
            {
                if (cancelled !is null && cancelled())
                    return false;
                _changed.wait(waitSlice); // a waiter's cancel isn't signalled: it is looked at this often
                refuseIfFinishing();
            }
            ++_active;
        }
        return true;
    }

    version (unittest)
    {
        //! @returns the runs admitted now: a test of what runs inside the queue
        size_t admittedForTest() nothrow
        {
            try
                synchronized (_lock)
                    return _active;
            catch (Exception)
                assert(false);
        }
    }

    private void leave()
    {
        synchronized (_lock)
        {
            --_active;
            _changed.notifyAll();
        }
    }

    // The pool as `settings` say; with the turn taken
    private void applySettings(AgentPool settings)
    {
        import core.thread : Thread;
        import std.parallelism : totalCPUs;

        if (settings.threadCount(totalCPUs) != _pool.size)
        {
            auto old = _pool;
            version (unittest)
                if (_beforeNewPool !is null)
                    _beforeNewPool();
            _pool = newPool(settings);
            old.finish(true); // idle: nothing to wait for
        }
        else
            _pool.priority = settings.lowPriority ? Thread.PRIORITY_MIN : Thread.PRIORITY_DEFAULT;
        synchronized (_lock)
            _settings = settings;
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

@("AgentScans.take: a pool that can't be made gives the turn back: the next scan has it")
unittest
{
    import core.time : MonoTime, seconds;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    scans._beforeNewPool = () { throw new Exception("no threads"); };
    scans.reconfigure(AgentPool(AgentThreads.count, 2));
    string failure;
    try
        scans.take(null);
    catch (Exception e)
        failure = e.msg;
    assert(failure == "no threads", failure);

    scans._beforeNewPool = null;
    const deadline = MonoTime.currTime + 2.seconds;
    auto pool = scans.take(() => MonoTime.currTime > deadline);
    assert(pool !is null, "the turn was never given back");
    scans.give();
}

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
        scans.runTurn((TaskPool pool) {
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
    assert(scans.finishing && collectException(scans.runTurn((TaskPool pool) {})) !is null);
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
        scans.runTurn((TaskPool pool) {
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

@("AgentScans.waiting: a run waiting for a log leaves its place to another, and goes on at once when it is over")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    scans.maxRuns = 1;
    shared bool waits, over, back, done, holding, release, otherLeft, newRan;

    // true once `flag` is set; false after `time` without it
    static bool comes(ref shared bool flag, Duration time = 2.seconds)
    {
        const deadline = MonoTime.currTime + time;
        while (!atomicLoad(flag) && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return atomicLoad(flag);
    }

    auto waiter = new Thread({
        scans.run((ScanTurns turns) {
            scans.waiting({
                atomicStore(waits, true);
                comes(over);
            });
            atomicStore(back, true);
            comes(done, 10.seconds);
        });
    }).start();
    assert(comes(waits));
    auto other = new Thread({
        const until = MonoTime.currTime + 2.seconds;
        scans.run((ScanTurns turns) {
            atomicStore(holding, true);
            comes(release, 5.seconds);
            atomicStore(otherLeft, true);
        }, () => MonoTime.currTime > until);
    }).start();
    const admitted = comes(holding);
    atomicStore(over, true);
    const returned = comes(back);
    const atOnce = !atomicLoad(otherLeft);
    auto fresh = new Thread({ scans.run((ScanTurns turns) { atomicStore(newRan, true); }); }).start();
    atomicStore(release, true);
    comes(otherLeft);
    const queued = waitUntil(() => scans.queuedForPlace == 1);
    const before = atomicLoad(newRan);
    atomicStore(done, true);
    foreach (thread; [waiter, other, fresh])
        thread.join();
    assert(admitted, "the place was left to it");
    assert(returned && atOnce, "it goes on though no place is free");
    assert(queued && !before, "it holds a place again: a new run waits for it");
    assert(atomicLoad(newRan));
}

@("AgentScans.waiting: past the places of the waits a run still waits, in its own place")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    shared size_t inside;
    shared bool done;
    Thread[] waiters;
    foreach (i; 0 .. AgentScans.maxWaiting + 1)
        waiters ~= new Thread({
            scans.run((ScanTurns turns) {
                scans.waiting({
                    atomicOp!"+="(inside, 1);
                    while (!atomicLoad(done))
                        Thread.sleep(1.msecs);
                });
            });
        }).start();
    const deadline = MonoTime.currTime + 2.seconds;
    while (atomicLoad(inside) <= AgentScans.maxWaiting && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    const all = atomicLoad(inside);
    atomicStore(done, true);
    foreach (waiter; waiters)
        waiter.join();
    assert(all == AgentScans.maxWaiting + 1, "every one looks at what it waits for");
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
        scans.runTurn((TaskPool pool) {
            atomicStore(holding, true);
            while (!atomicLoad(release))
                Thread.sleep(1.msecs);
        });
    });
    holder.start();
    while (!atomicLoad(holding))
        Thread.sleep(1.msecs);
    auto waiter = new Thread({
        const ran = scans.runTurn((TaskPool pool) { atomicStore(waiterRan, true); }, () => atomicLoad(waiterCancelled));
        assert(!ran);
        atomicStore(waiterLeft, true);
    });
    waiter.start();
    assert(waitUntil(() => scans.queuedForTurn == 1));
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
    scans.runTurn((TaskPool pool) { priority = pool.priority; });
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
    scans.runTurn((TaskPool pool) { during = marks.dup; });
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
    scans.runTurn((TaskPool pool) { priority = pool.priority; });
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
    scans.runTurn((TaskPool pool) { ran = true; });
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
    scans.runTurn((TaskPool pool) {
        scans.reconfigure(changed); // while a scan runs: for the next one
        during = pool.size;
    });
    assert(during == 1, "the scan running keeps its pool");
    marks = null;
    scans.runTurn((TaskPool pool) {
        after = pool.size;
        priority = pool.priority;
    });
    assert(after == 2, "the next one: the new number of threads");
    assert(priority == Thread.PRIORITY_DEFAULT, "the new priority");
    assert(marks.length == 0, "no full speed now");

    changed.lowPriority = true; // the same threads: the pool kept, its priority changed
    scans.reconfigure(changed);
    TaskPool now;
    scans.runTurn((TaskPool pool) { now = pool; priority = pool.priority; });
    assert(now.size == 2 && priority == Thread.PRIORITY_MIN, "the lowest again");
}

version (unittest)
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;

    // Waits until `done`; a deadline keeps a broken queue from hanging the tests
    private bool waitUntil(scope bool delegate() done)
    {
        import core.time : MonoTime, seconds;

        const deadline = MonoTime.currTime + 10.seconds;
        while (!done() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return done();
    }
}

@("AgentScans.run: a short run among long ones gets its turn between their portions, never two portions at once")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    shared int inside, most;
    shared size_t longPortions;
    shared bool shortEnded;
    size_t longPortionsAtShortEnd;

    void portion(ScanTurns turns)
    {
        auto pool = turns.take(() => false);
        assert(pool !is null);
        const now = atomicOp!"+="(inside, 1);
        if (now > atomicLoad(most))
            atomicStore(most, now);
        Thread.sleep(2.msecs);
        atomicOp!"-="(inside, 1);
        turns.give();
    }

    Thread[] longs;
    foreach (_; 0 .. 2)
        longs ~= new Thread({
            scans.run((ScanTurns turns) {
                foreach (__; 0 .. 40)
                {
                    portion(turns);
                    atomicOp!"+="(longPortions, 1);
                }
            });
        });
    foreach (t; longs)
        t.start();
    waitUntil(() => atomicLoad(longPortions) > 5);
    auto shortRun = new Thread({
        scans.run((ScanTurns turns) { portion(turns); });
        longPortionsAtShortEnd = atomicLoad(longPortions);
        atomicStore(shortEnded, true);
    });
    shortRun.start();
    assert(waitUntil(() => atomicLoad(shortEnded)));
    assert(longPortionsAtShortEnd < 80, "the short run didn't wait for the long ones to end");
    foreach (t; longs)
        t.join();
    shortRun.join();
    assert(atomicLoad(most) == 1, "the portions took turns");
}

@("AgentScans.take: the turns are given in the order they were asked for, a run that takes again goes behind")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto order = new Mutex;
    import std.string : join;

    string[] taken;
    void note(string who)
    {
        synchronized (order)
            taken ~= who;
    }

    shared bool holding, given;
    auto holder = new Thread({
        scans.run((ScanTurns turns) {
            turns.take(() => false);
            atomicStore(holding, true);
            assert(waitUntil(() => scans.queuedForTurn == 3), "the others are in the queue");
            atomicStore(given, true);
            turns.give();
            turns.take(() => false); // again, at once: behind the three
            note("holder again");
            turns.give();
        });
    });
    holder.start();
    assert(waitUntil(() => atomicLoad(holding)));
    Thread[] waiting;
    Thread waiter(string name) // its own `name` for each thread
    {
        return new Thread({
            scans.run((ScanTurns turns) {
                turns.take(() => false);
                note(name);
                turns.give();
            });
        });
    }

    foreach (i, name; ["first", "second", "third"])
    {
        waiting ~= waiter(name);
        waiting[$ - 1].start();
        // each asks after the one before it; once all three are in, the holder gives the turn and the queue shrinks
        assert(waitUntil(() => scans.queuedForTurn == i + 1 || atomicLoad(given)));
    }
    holder.join();
    foreach (t; waiting)
        t.join();
    assert(taken == ["first", "second", "third", "holder again"], "in the order they asked: " ~ taken.join(","));
}

@("AgentScans.take: a wait cancelled leaves the queue; the ones after it still get their turns")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    shared bool holding, cancelled, leftEmptyHanded, secondTook;
    shared bool release;
    auto holder = new Thread({
        scans.run((ScanTurns turns) {
            turns.take(() => false);
            atomicStore(holding, true);
            waitUntil(() => atomicLoad(release));
            turns.give();
        });
    });
    holder.start();
    assert(waitUntil(() => atomicLoad(holding)));
    auto first = new Thread({
        scans.run((ScanTurns turns) {
            atomicStore(leftEmptyHanded, turns.take(() => atomicLoad(cancelled)) is null);
        });
    });
    first.start();
    assert(waitUntil(() => scans.queuedForTurn == 1));
    auto second = new Thread({
        scans.run((ScanTurns turns) {
            if (turns.take(() => false) !is null)
            {
                atomicStore(secondTook, true);
                turns.give();
            }
        });
    });
    second.start();
    assert(waitUntil(() => scans.queuedForTurn == 2));
    atomicStore(cancelled, true);
    assert(waitUntil(() => atomicLoad(leftEmptyHanded)), "the first left the queue while the holder held the turn");
    atomicStore(release, true);
    assert(waitUntil(() => atomicLoad(secondTook)), "the one behind it got its turn");
    foreach (t; [holder, first, second])
        t.join();
}

@("AgentScans.take: the pool changes between portions, not under one running")
unittest
{
    import core.thread : Thread;

    auto scans = new AgentScans(AgentPool(AgentThreads.count, 1));
    scope (exit)
        scans.finish();
    AgentPool changed;
    changed.threads = AgentThreads.count;
    changed.count = 2;
    changed.lowPriority = false;
    size_t during, next;
    int priority = -1;
    scans.run((ScanTurns turns) {
        auto pool = turns.take(() => false);
        scans.reconfigure(changed); // while a portion runs
        during = pool.size;
        turns.give();
        pool = turns.take(() => false);
        next = pool.size;
        priority = pool.priority;
        turns.give();
    });
    assert(during == 1, "the portion running keeps its pool");
    assert(next == 2 && priority == Thread.PRIORITY_DEFAULT, "the next portion: the new pool");
}

@("AgentScans.run: no more runs at a time than maxRuns; the next waits, and leaves once cancelled")
unittest
{
    auto scans = new AgentScans(1);
    scans.maxRuns = 2;
    scope (exit)
        scans.finish();
    shared int running;
    shared bool release, thirdRan, thirdCancel;
    Thread[] holders;
    foreach (_; 0 .. 2)
        holders ~= new Thread({
            scans.run((ScanTurns turns) {
                atomicOp!"+="(running, 1);
                waitUntil(() => atomicLoad(release));
            });
        });
    foreach (t; holders)
        t.start();
    assert(waitUntil(() => atomicLoad(running) == 2));
    shared bool thirdLeft;
    auto third = new Thread({
        const ran = scans.run((ScanTurns turns) { atomicStore(thirdRan, true); }, () => atomicLoad(thirdCancel));
        assert(!ran);
        atomicStore(thirdLeft, true);
    });
    third.start();
    assert(waitUntil(() => scans.queuedForPlace == 1));
    assert(!atomicLoad(thirdLeft) && !atomicLoad(thirdRan), "it waits for a place");
    atomicStore(thirdCancel, true);
    assert(waitUntil(() => atomicLoad(thirdLeft)), "it left once cancelled");
    assert(!atomicLoad(thirdRan));

    atomicStore(thirdCancel, false);
    shared bool fourthRan;
    auto fourth = new Thread({ scans.run((ScanTurns turns) { atomicStore(fourthRan, true); }); });
    fourth.start();
    assert(waitUntil(() => scans.queuedForPlace == 1));
    assert(!atomicLoad(fourthRan));
    atomicStore(release, true); // a place is free
    assert(waitUntil(() => atomicLoad(fourthRan)));
    foreach (t; holders ~ [third, fourth])
        t.join();
}

@("AgentScans.finish: a wait for a turn ends, a portion keeps going until its scan stops; nothing starts after")
unittest
{
    import std.exception : collectException;

    auto scans = new AgentScans(1);
    shared bool holding, waiterEnded;
    shared bool waiterGotNone;
    auto holder = new Thread({
        scans.run((ScanTurns turns) {
            turns.take(() => false);
            atomicStore(holding, true);
            while (!scans.finishing) // its scan stops as the server stops
                Thread.sleep(1.msecs);
            turns.give();
        });
    });
    holder.start();
    assert(waitUntil(() => atomicLoad(holding)));
    auto waiter = new Thread({
        scans.run((ScanTurns turns) { atomicStore(waiterGotNone, turns.take(() => false) is null); });
        atomicStore(waiterEnded, true);
    });
    waiter.start();
    assert(waitUntil(() => scans.queuedForTurn == 1));
    assert(!atomicLoad(waiterEnded));
    scans.finish(); // waits for both runs
    assert(atomicLoad(waiterEnded) && atomicLoad(waiterGotNone), "the wait for a turn ended with no pool");
    holder.join();
    waiter.join();
    assert(collectException(scans.run((ScanTurns turns) {})) !is null, "no run starts once finished");
}

@("AgentScans.run: the program runs at full speed from the start of the run to its end, between its portions too")
unittest
{
    import utils.full_speed : Holders;

    string[] marks;
    auto holders = new Holders((string why) nothrow { marks ~= "begin"; }, () nothrow { marks ~= "end"; });
    auto scans = new AgentScans(1, holders);
    scope (exit)
        scans.finish();
    string[] between;
    scans.run((ScanTurns turns) {
        turns.take(() => false);
        turns.give();
        between = marks.dup; // not in a portion
        turns.take(() => false);
        turns.give();
    });
    assert(between == ["begin"], "held between the portions");
    assert(marks == ["begin", "end"], "given back when the run ends");
}

@("AgentScans.run: the next run's full speed and thread priority are as the settings say")
unittest
{
    import core.thread : Thread;
    import utils.full_speed : Holders;

    string[] marks;
    auto holders = new Holders((string why) nothrow { marks ~= "begin"; }, () nothrow { marks ~= "end"; });
    auto scans = new AgentScans(AgentPool(AgentThreads.count, 1), holders);
    scope (exit)
        scans.finish();
    assert(scans.threadPriority == Thread.PRIORITY_MIN);
    AgentPool changed;
    changed.threads = AgentThreads.count;
    changed.count = 1;
    changed.lowPriority = false;
    changed.fullSpeed = false;
    scans.reconfigure(changed);
    assert(scans.threadPriority == Thread.PRIORITY_DEFAULT);
    scans.run((ScanTurns turns) {});
    assert(marks.length == 0, "no full speed now");
}

@("AgentScans.portion: the time a portion of a run is, 50 ms to begin with")
unittest
{
    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    assert(scans.portion == 50.msecs);
    assert(scans.maxRuns == 4);
}
