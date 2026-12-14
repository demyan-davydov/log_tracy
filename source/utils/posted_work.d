//! Work run on another thread through its queue (a poster: the posted callbacks of a window)
//! and waited for: a work not started within its budget, or once its caller refuses it, is
//! given up and never runs; a work started is waited for to its end. Its own thread gets no
//! say in it: the caller's thread decides, the poster only delivers. An Exception the work throws
//! is thrown on the caller's thread; an Error is fatal (utils/fatal): the work may have left a lock
//! held, which the other thread, going on, would hang on.
module utils.posted_work;

import core.time : Duration, msecs;

//! Hands `task` to the other thread, which runs it once, later, between its own events; or
//! never (the thread gone). From any thread
alias Poster = void delegate(void delegate() nothrow task);

//! @brief Posts `work` through `post` and waits for it: until it ends once started, until
//! `budget` passes or `refused()` says so while it hasn't started
//! @param refused - checked about every `poll` while the work waits to start; null: never
//! @returns true if the work ran, false if it was given up: it never runs then
//! @throws the Exception the work threw; what `post` throws (the work never runs then)
bool runPosted(scope Poster post, scope void delegate() work, Duration budget,
    scope bool delegate() refused = null, Duration poll = 10.msecs)
{
    import core.time : MonoTime;

    // The work waits here until it ends or is given up: it never outlives this frame
    auto item = new PostedItem((() @trusted => cast(void delegate()) work)());
    post(&item.run);
    const deadline = MonoTime.currTime + budget;
    for (;;)
    {
        const left = deadline - MonoTime.currTime;
        if (item.finished.wait(left < poll ? (left > Duration.zero ? left : Duration.zero) : poll))
            break;
        if ((refused !is null && refused()) || MonoTime.currTime >= deadline)
        {
            if (item.abandon())
                return false;
            item.finished.wait(); // started already: its end
            break;
        }
    }
    if (item.failure !is null)
        throw item.failure;
    return true;
}

// A work posted, run on the other thread, waited for on the caller's. On the heap: the
// poster may run it after the caller gave it up, and then it doesn't run
private final class PostedItem
{
    import core.sync.event : Event;

    private void delegate() _work;
    private shared int _state; // State
    Event finished; /// set once the work ran
    Throwable failure; /// the Exception the work threw, set before `finished`

    private enum State : int
    {
        waiting,
        running,
        abandoned,
    }

    this(void delegate() work)
    {
        _work = work;
        finished.initialize(true, false);
    }

    // On the caller's thread: true if the work won't run, false if it has started
    bool abandon()
    {
        import core.atomic : cas;

        return cas(&_state, int(State.waiting), int(State.abandoned));
    }

    // On the other thread
    void run() nothrow
    {
        import core.atomic : cas;

        if (!cas(&_state, int(State.waiting), int(State.running)))
            return; // given up: nobody waits for it, its frame may be gone
        try
            _work();
        catch (Exception e)
            failure = e;
        catch (Throwable e)
        {
            import utils.fatal : dieOn;

            dieOn("a work posted to another thread", e);
            failure = e;
        }
        finished.setIfInitialized();
    }
}

version (unittest)
{
    // A poster for tests: keeps the task; the test runs it on a thread of its own, or never
    private final class TestPoster
    {
        import core.atomic : atomicLoad, atomicStore;

        private shared bool _posted;
        private void delegate() nothrow _task;

        void post(void delegate() nothrow task)
        {
            _task = task;
            atomicStore(_posted, true);
        }

        // Waits for the task to be posted, at most a second
        void delegate() nothrow task()
        {
            import core.thread : Thread;
            import core.time : MonoTime, seconds;

            const deadline = MonoTime.currTime + 1.seconds;
            while (!atomicLoad(_posted) && MonoTime.currTime < deadline)
                Thread.sleep(1.msecs);
            assert(atomicLoad(_posted), "posted");
            return _task;
        }
    }
}

@("runPosted: the work runs on the thread that takes it, the caller waits for its end")
unittest
{
    import core.thread : Thread;
    import core.time : seconds;

    auto poster = new TestPoster;
    Thread ranOn;
    auto other = new Thread({ poster.task()(); });
    other.start();
    const ran = runPosted(&poster.post, { ranOn = Thread.getThis; }, 5.seconds);
    other.join();
    assert(ran, "ran");
    assert(ranOn is other, "on the other thread");
}

@("runPosted: a work not taken within its budget is given up and never runs")
unittest
{
    import core.time : seconds;

    auto poster = new TestPoster;
    bool workRan;
    assert(!runPosted(&poster.post, { workRan = true; }, 20.msecs), "given up");
    poster.task()(); // the other thread gets to it late
    assert(!workRan, "a work given up never runs");
}

@("runPosted: a refused work is given up at once, before its budget")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, seconds;

    auto poster = new TestPoster;
    shared bool refuse;
    bool workRan;
    auto refuser = new Thread({ Thread.sleep(30.msecs); atomicStore(refuse, true); });
    refuser.start();
    const start = MonoTime.currTime;
    assert(!runPosted(&poster.post, { workRan = true; }, 10.seconds, () => atomicLoad(refuse)));
    refuser.join();
    assert(MonoTime.currTime - start < 5.seconds, "not waited for the budget");
    poster.task()();
    assert(!workRan, "a refused work never runs");
}

@("runPosted: a work started is waited for to its end, past its budget and refused")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : seconds;

    auto poster = new TestPoster;
    shared bool started;
    bool ended;
    auto other = new Thread({ poster.task()(); });
    other.start();
    const ran = runPosted(&poster.post, {
        atomicStore(started, true);
        Thread.sleep(100.msecs); // past the budget below
        ended = true;
    }, 20.msecs, () => atomicLoad(started));
    const endedThen = ended; // before the join below, which waits for the work too
    other.join();
    assert(ran && endedThen, "waited for its end");
}

@("runPosted: what the work throws is thrown on the caller's thread")
unittest
{
    import core.thread : Thread;
    import core.time : seconds;
    import std.exception : collectExceptionMsg;

    auto poster = new TestPoster;
    auto other = new Thread({ poster.task()(); });
    other.start();
    const message = collectExceptionMsg(runPosted(&poster.post, { throw new Exception("the work failed"); }, 5.seconds));
    other.join();
    assert(message == "the work failed", message);
}

@("runPosted: an Error of the work is fatal (utils/fatal) on the thread that ran it; caught, the caller fails")
unittest
{
    import core.thread : Thread;
    import core.time : seconds;
    import std.exception : collectException;
    import utils.fatal : fatalsOf;

    auto poster = new TestPoster;
    Throwable thrown;
    const fatals = fatalsOf({
        auto other = new Thread({ poster.task()(); });
        other.start();
        thrown = collectException!Throwable(runPosted(&poster.post, { throw new Error("a bug"); }, 5.seconds));
        other.join();
    });
    assert(fatals.length == 1 && fatals[0].where == "a work posted to another thread" && fatals[0].error.msg == "a bug");
    assert(thrown !is null && thrown.msg == "a bug");
}
