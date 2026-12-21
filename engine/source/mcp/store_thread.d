//! The thread of the document store as the MCP core reaches it: StoreThread runs a work there
//! and waits for it, or refuses it for good (StoreUnavailable). The window gives its own (the
//! UI thread, as the debug channel reaches it); without a window it is QueueStoreThread,
//! pumped by the core's thread beside DocumentStore.dispatchEvents, which a work posted wakes
//! (pump(wait), wake: mcp/headless); DirectStoreThread is for tests (docs/stories/mcp.md,
//! «Потоки: правила»).
module mcp.store_thread;

import core.time : Duration, MonoTime;

//! @brief Runs work on the thread of the document store and waits for it. The work either
//! ran when run() returns, or it throws StoreUnavailable and the work never runs: it isn't
//! left behind to run later on a stack gone. Called on the store's thread itself, it runs
//! the work at once.
interface StoreThread
{
    //! @param refused - checked while the work waits for the store's thread: once true, the
    //!   work is dropped and StoreUnavailable thrown; null: never
    //! @throws StoreUnavailable if the store's thread didn't take the work in time (its
    //!   budget), was refused, or stops; the Exception the work threw. An Error of the work
    //!   ends the program (utils/fatal: it may leave a lock of a document held), but in
    //!   DirectStoreThread, whose work is the caller's
    void run(scope void delegate() work, scope bool delegate() refused = null);

    //! @brief Runs `work` on the store's thread some time, without waiting for it: when it has
    //! the time, however long that takes; never, once it is gone (it closes every document
    //! itself then). On the store's thread, at once
    void later(void delegate() nothrow work) nothrow;
}

//! The store's thread didn't run a work, and never will (StoreThread.run): it was busy past
//! the budget of the work, or the work was refused. Another try may be taken
class StoreUnavailable : Exception
{
    this(string msg = "the store's thread is busy", string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

//! The store's thread stops: no work of another thread runs any more, and it closes every
//! document itself
class StoreStopping : StoreUnavailable
{
    this(string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super("the store's thread stops", file, line);
    }
}

//! For tests only: the work runs on the calling thread, whatever it is. A real store lives on
//! one thread, and calls of a session come from many (QueueStoreThread)
final class DirectStoreThread : StoreThread
{
    void run(scope void delegate() work, scope bool delegate() refused = null)
    {
        work();
    }

    void later(void delegate() nothrow work) nothrow
    {
        work();
    }
}

//! @brief The store's thread without a window: the thread that makes it owns the store and
//! pumps the works other threads post (pump(), beside DocumentStore.dispatchEvents). Its
//! budget bounds how long a work waits to be taken.
final class QueueStoreThread : StoreThread
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;

    private Thread _owner;
    private Duration _budget;
    private Mutex _lock;
    private Condition _changed; // a work taken or done: for the callers of run()
    private Condition _posted; // a work posted or a wake: for the owner in pump(wait)
    private bool _woken; // wake() came: the next wait of pump(wait) ends at once
    private Item*[] _queue;
    private bool _stopped;

    private static struct Item
    {
        void delegate() work;
        bool taken, done;
        Throwable failure; // the Exception the work threw, rethrown on its caller's thread; an Error is fatal
    }

    //! @param budget - how long a work of another thread waits for pump() to take it
    this(Duration budget)
    {
        _owner = Thread.getThis;
        _budget = budget;
        _lock = new Mutex;
        _changed = new Condition(_lock);
        _posted = new Condition(_lock);
    }

    void run(scope void delegate() work, scope bool delegate() refused = null)
    {
        import core.time : msecs;

        if (Thread.getThis is _owner)
            return work();
        // The work waits here until it is done or dropped: it never outlives this frame
        auto item = new Item((() @trusted => cast(void delegate()) work)());
        const deadline = MonoTime.currTime + _budget;
        synchronized (_lock)
        {
            if (_stopped)
                throw new StoreStopping;
            _queue ~= item;
            _posted.notify();
            while (!item.done)
            {
                if (!item.taken && (_stopped || (refused !is null && refused()) || MonoTime.currTime >= deadline))
                {
                    drop(item);
                    if (_stopped)
                        throw new StoreStopping;
                    throw new StoreUnavailable;
                }
                _changed.wait(item.taken ? 100.msecs : 10.msecs);
            }
        }
        if (item.failure !is null)
            throw item.failure;
    }

    void later(void delegate() nothrow work) nothrow
    {
        if (Thread.getThis is _owner)
            return work();
        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        if (_stopped)
            return;
        _queue ~= new Item(work);
        try
            _posted.notify();
        catch (Exception) // only a broken condition of the system throws: the next pump takes it
        {
        }
    }

    //! @brief Waits for a work of another thread or a wake(), `wait` at most, then runs the
    //! works posted: the loop of the store's thread without a window. On the store's thread
    void pump(Duration wait)
    {
        synchronized (_lock)
        {
            if (_queue.length == 0 && !_woken)
                _posted.wait(wait);
            _woken = false;
        }
        pump();
    }

    //! @brief Ends a wait of pump(wait) at once, or the next one if none waits: the loop
    //! has more to do than the works (an end of its input). Any thread
    void wake()
    {
        synchronized (_lock)
        {
            _woken = true;
            _posted.notify();
        }
    }

    //! @brief Runs the works posted so far; on the store's thread
    void pump()
    {
        assert(Thread.getThis is _owner, "pumped on the store's thread");
        while (true)
        {
            Item* item;
            synchronized (_lock)
            {
                if (_queue.length == 0)
                    return;
                item = _queue[0];
                _queue = _queue[1 .. $];
                item.taken = true;
            }
            try
                item.work();
            catch (Exception e)
                item.failure = e;
            catch (Throwable e)
            {
                import utils.fatal : dieOn;

                // The work may have left a lock of a document held, which this thread would hang on
                dieOn("a work on the store's thread", e);
                item.failure = e;
            }
            synchronized (_lock)
            {
                item.done = true;
                _changed.notifyAll();
            }
        }
    }

    //! @brief Refuses the works waiting and every later one of another thread: the exit
    void stop()
    {
        synchronized (_lock)
        {
            _stopped = true;
            _changed.notifyAll();
        }
    }

    private void drop(Item* item)
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        const at = _queue.countUntil(item);
        if (at >= 0)
            _queue = _queue.remove(at);
    }
}

version (unittest)
{
    import core.thread : Thread;
}

@("QueueStoreThread: work of another thread runs on the store thread when it pumps; on it, at once")
unittest
{
    import core.atomic : atomicLoad;
    import core.thread : Thread;
    import core.time : msecs, seconds;

    auto queue = new QueueStoreThread(5.seconds);
    Thread ranOn;
    queue.run({ ranOn = Thread.getThis; });
    assert(ranOn is Thread.getThis, "on the store thread: at once");

    ranOn = null;
    shared bool returned;
    auto other = new Thread({
        queue.run({ ranOn = Thread.getThis; });
        import core.atomic : atomicStore;

        atomicStore(returned, true);
    });
    other.start();
    const deadline = MonoTime.currTime + 3.seconds;
    while (!atomicLoad(returned) && MonoTime.currTime < deadline)
    {
        queue.pump();
        Thread.sleep(1.msecs);
    }
    other.join();
    assert(ranOn is Thread.getThis, "on the store thread, not the caller's");
}

@("QueueStoreThread.later: runs at the next pump, the caller doesn't wait; on the store thread, at once")
unittest
{
    import core.time : seconds;

    auto queue = new QueueStoreThread(5.seconds);
    Thread ranOn;
    auto other = new Thread({ queue.later(() nothrow { ranOn = Thread.getThis; }); });
    other.start();
    other.join();
    assert(ranOn is null);
    queue.pump();
    assert(ranOn is Thread.getThis);
    ranOn = null;
    queue.later(() nothrow { ranOn = Thread.getThis; });
    assert(ranOn !is null);
}

@("QueueStoreThread: work refused, past its budget or after stop never runs")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds;

    shared bool ran, refusedFlag, threw;
    void runFrom(QueueStoreThread queue, bool delegate() refused)
    {
        auto other = new Thread({
            try
                queue.run({ atomicStore(ran, true); }, refused);
            catch (StoreUnavailable)
                atomicStore(threw, true);
        });
        other.start();
        other.join();
    }

    auto queue = new QueueStoreThread(5.seconds);
    auto refusing = new Thread({
        try
            queue.run({ atomicStore(ran, true); }, () => atomicLoad(refusedFlag));
        catch (StoreUnavailable)
            atomicStore(threw, true);
    });
    refusing.start();
    Thread.sleep(20.msecs);
    atomicStore(refusedFlag, true);
    refusing.join();
    queue.pump();
    assert(atomicLoad(threw) && !atomicLoad(ran), "refused while it waited");

    atomicStore(threw, false);
    runFrom(new QueueStoreThread(10.msecs), null); // nobody pumps
    assert(atomicLoad(threw) && !atomicLoad(ran), "past its budget");

    atomicStore(threw, false);
    queue.stop();
    runFrom(queue, null);
    queue.pump();
    assert(atomicLoad(threw) && !atomicLoad(ran), "after stop");
    bool inline;
    queue.run({ inline = true; });
    assert(inline, "the store thread itself still runs its work: it closes the logs at the exit");
}

@("QueueStoreThread.pump(wait): a work of another thread ends the wait at once and runs")
unittest
{
    import core.time : msecs, seconds;

    auto queue = new QueueStoreThread(5.seconds);
    bool done;
    auto poster = new Thread({
        Thread.sleep(20.msecs);
        queue.run(() { done = true; });
    });
    poster.start();
    const started = MonoTime.currTime;
    size_t pumps;
    while (!done && MonoTime.currTime - started < 3.seconds)
    {
        queue.pump(2.seconds);
        ++pumps;
    }
    poster.join();
    assert(done && MonoTime.currTime - started < 1.seconds, "woken by the work, not by the end of the wait");
    assert(pumps <= 3, "it waited for the work rather than spun"); // a spurious wake-up at most
}

@("QueueStoreThread.wake: ends a wait, the one to come too; without it the wait lasts")
unittest
{
    import core.time : msecs, seconds;

    auto queue = new QueueStoreThread(5.seconds);
    queue.wake(); // before the wait: not lost
    auto started = MonoTime.currTime;
    queue.pump(2.seconds);
    assert(MonoTime.currTime - started < 1.seconds, "a wake before the wait ends it");

    started = MonoTime.currTime;
    queue.pump(50.msecs);
    assert(MonoTime.currTime - started >= 40.msecs, "a wake ends one wait only");

    auto waker = new Thread({
        Thread.sleep(20.msecs);
        queue.wake();
    });
    waker.start();
    started = MonoTime.currTime;
    queue.pump(2.seconds);
    waker.join();
    assert(MonoTime.currTime - started < 1.seconds, "a wake from another thread ends the wait");
}

@("QueueStoreThread: an Exception of a work is thrown on its caller's thread, an Error is fatal (utils/fatal)")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : msecs, seconds;
    import std.exception : collectException;
    import utils.fatal : fatalsOf;

    auto queue = new QueueStoreThread(5.seconds);
    Throwable runOn(void delegate() work)
    {
        Throwable thrown;
        shared bool returned;
        auto other = new Thread({
            thrown = collectException!Throwable(queue.run(work));
            atomicStore(returned, true);
        });
        other.start();
        const deadline = MonoTime.currTime + 3.seconds;
        while (!atomicLoad(returned) && MonoTime.currTime < deadline)
        {
            queue.pump();
            Thread.sleep(1.msecs);
        }
        other.join();
        return thrown;
    }

    Throwable failed, broken;
    const fatals = fatalsOf({
        failed = runOn({ throw new Exception("the work failed"); });
        broken = runOn({ throw new Error("a bug"); });
    });
    assert(failed !is null && failed.msg == "the work failed");
    assert(fatals.length == 1 && fatals[0].where == "a work on the store's thread" && fatals[0].error.msg == "a bug");
    assert(broken !is null, "caught: the caller fails");
}
