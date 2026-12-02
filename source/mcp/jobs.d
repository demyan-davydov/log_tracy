//! Jobs: the work of a session going on in the background, a scan on a thread of its own,
//! known by a key, so that a call that waited long enough can answer what was found so far
//! and the same question asked again picks the work up (docs/stories/mcp.md, «Долгие
//! операции»). A call waits for a job a bounded time (await); the job's thread waits for the
//! turn of the agent scans (mcp/agent_scans), not the call. A job is cancelled when its log
//! is closed or read anew, when the session ends, when nobody asked for it for a while, or
//! when the only call waiting for it was cancelled. It stops, and goes once its call has answered,
//! when the ring of its stream needs the room of the records it holds (JobWork.yields). What it
//! holds (the lease of the records) is let go once: when it is gone, its thread ended and no call holds it.
//! Jobs knows nothing of what a job does (JobWork): the key and whether a job fits a call
//! are its caller's.
module mcp.jobs;

import core.time : Duration, MonoTime, msecs, seconds;
import mcp.agent_scans : AgentScans;
import std.format : format;
import std.parallelism : TaskPool;

//! What a job does, in the background
interface JobWork
{
    //! @brief Scans on `pool` until its end or `cancelled()`, on the job's thread
    void run(TaskPool pool, scope bool delegate() cancelled);

    //! @brief Lets go what it holds; called once, never while run() runs
    void close();

    //! @returns true if what it reads is being closed (its log closed): the job goes
    bool closing();

    //! @returns true if the ring of a stream needs the room of the records it holds
    //!   (Records.yields): it stops, and the job goes once its call has answered what it has
    bool yields();
}

//! What a call does with a job it is done with (Jobs.release)
enum Release
{
    keep, /// it answered what was found so far: the job goes on, the same call picks it up
    answered, /// it answered the job's end: the job goes
    cancelled, /// the call was cancelled: the job goes, unless another call waits for it
}

//! A job: its work on a thread of its own. Its state is read under the lock of its Jobs
final class Job
{
    private JobWork _work;
    private string _key;
    private uint _log, _generation;
    private shared bool _cancelled;
    private shared long _askedAt; // MonoTime ticks: when a call last asked for it
    private shared int _users; // the calls holding it
    private bool _ended; // its thread ended (or never will start)
    private bool _gone; // out of its Jobs: no call picks it up
    private bool _closed;
    private Throwable _failure; // what its work threw
    private string _why; // why it was cancelled, for a call waiting for it

    private this(string key, uint log, uint generation, JobWork work)
    {
        _key = key;
        _log = log;
        _generation = generation;
        _work = work;
    }

    //! @returns what it does
    JobWork work() pure nothrow @nogc
    {
        return _work;
    }

    //! @returns true once it was cancelled
    bool cancelled() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_cancelled);
    }

    //! @returns why it was cancelled: "log 3 was closed"
    string whyCancelled() const nothrow @nogc
    {
        // Cancelled by itself, idle in a scan: it was asked for at that moment (rare)
        return _why !is null ? _why : "nobody asked for it";
    }

    //! @returns what its work threw; null if nothing
    Throwable failure() nothrow @nogc
    {
        return _failure;
    }
}

//! @brief The jobs of one session. Thread-safe. Its lock is never held while a work is
//! closed or a progress told; the caller's `fits`, a work's closing() and yields() are called under it
//! (they take no lock but a leaf of their own).
final class Jobs
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;

    private AgentScans _scans;
    private Duration _idle;
    private MonoTime delegate() _now;
    private Mutex _lock;
    private Condition _changed; // a job ended
    private Job[] _jobs; // those a call can pick up
    private Job[] _running; // every job whose thread hasn't ended, gone or not
    private bool _ended; // end() was called: no job starts any more

    //! @param idle - a job nobody asked for this long is cancelled
    //! @param now - the clock of `idle`; null: MonoTime.currTime. Called from any thread, the
    //!   threads of the pool of the scans too
    this(AgentScans scans, Duration idle = 60.seconds, MonoTime delegate() now = null)
    {
        _scans = scans;
        _idle = idle;
        _now = now !is null ? now : () => MonoTime.currTime;
        _lock = new Mutex;
        _changed = new Condition(_lock);
    }

    //! @returns the job of `key` over the log `log` read at `generation` that `fits`, held by
    //!   the caller (release() it); null if none. Jobs of the log at another generation go.
    //!   `fits` is asked of a job of the key only, and a job it fits is the caller's: it may
    //!   set the job to answer the caller (a search shifts where its limit counts from)
    Job pickUp(string key, uint log, uint generation, scope bool delegate(JobWork) fits)
    {
        JobWork[] toClose;
        scope (exit)
            closeAll(toClose);
        synchronized (_lock)
        {
            sweep(log, generation, toClose);
            return fitting(key, log, fits);
        }
    }

    //! @brief Starts `work` as the job of `key`, held by the caller (release() it). If a job
    //! of the key that `fits` is there already (another call started it first), that one is
    //! given instead: the caller closes its `work`. Another job of the key goes.
    //! @throws ToolError once end() was called
    Job start(string key, uint log, uint generation, JobWork work, scope bool delegate(JobWork) fits)
    {
        import core.thread : Thread;
        import mcp.session : ToolError;

        JobWork[] toClose;
        scope (exit)
            closeAll(toClose);
        synchronized (_lock)
        {
            if (_ended)
                throw new ToolError("the session is ending: no scan starts any more");
            sweep(log, generation, toClose);
            if (auto there = fitting(key, log, fits))
                return there;
            foreach (other; _jobs.dup)
                if (other._key == key && other._log == log)
                    drop(other, "another call of the same question replaced it", &toClose);
            auto job = new Job(key, log, generation, work);
            hold(job); // asked for now: its thread must not find it idle
            auto thread = new Thread(() => runJob(job));
            thread.isDaemon = true; // end() waits for it
            thread.start(); // it ends under the lock, held here: it is counted below first
            _jobs ~= job;
            _running ~= job;
            return job;
        }
    }

    //! @brief Waits for `job` to end, at most `budget`, while `callCancelled()` is false
    //! @param progress - called about once a second while it waits, without the lock
    //! @returns true if the job ended
    bool await(Job job, Duration budget, scope bool delegate() callCancelled, scope void delegate() progress = null)
    {
        import std.algorithm.comparison : min;

        touch(job);
        scope (exit)
            touch(job);
        const started = MonoTime.currTime;
        const deadline = started + budget;
        auto nextProgress = started + progressEvery;
        while (true)
        {
            bool tell;
            synchronized (_lock)
            {
                if (job._ended)
                    return true;
                if (callCancelled())
                    return false;
                const now = MonoTime.currTime;
                if (now >= deadline)
                    return false;
                if (progress !is null && now >= nextProgress)
                {
                    tell = true;
                    nextProgress = now + progressEvery;
                }
                else
                    _changed.wait(min(waitSlice, deadline - now)); // the call's cancel isn't signalled
            }
            if (tell)
                progress();
        }
    }

    //! @brief The caller is done with `job` (see Release)
    void release(Job job, Release how)
    {
        import core.atomic : atomicOp;

        JobWork[] toClose;
        scope (exit)
            closeAll(toClose);
        touch(job);
        synchronized (_lock)
        {
            const users = atomicOp!"-="(job._users, 1);
            final switch (how)
            {
            case Release.keep:
                break;
            case Release.answered:
                if (!job._gone)
                    remove(job);
                break;
            case Release.cancelled:
                if (users == 0 && !job._gone)
                    drop(job, "its call was cancelled", &toClose);
                break;
            }
            closeIfDone(job, toClose);
        }
    }

    //! @brief Cancels the jobs of the log `log`: it was closed
    void cancelLog(uint log)
    {
        import std.format : format;

        JobWork[] toClose;
        scope (exit)
            closeAll(toClose);
        synchronized (_lock)
            foreach (job; _jobs.dup)
                if (job._log == log)
                    drop(job, format!"log %s was closed"(log), &toClose);
    }

    //! @brief Cancels the jobs whose key `which` names that no call holds now: what they hold
    //! is let go before a new one of their kind takes as much (a table of a count)
    void cancelUnheld(scope bool delegate(string key) which, string why)
    {
        import core.atomic : atomicLoad;

        JobWork[] toClose;
        scope (exit)
            closeAll(toClose);
        synchronized (_lock)
            foreach (job; _jobs.dup)
                if (atomicLoad(job._users) == 0 && which(job._key))
                    drop(job, why, &toClose);
    }

    //! @brief The session ends: cancels every job and waits for their threads; the works are
    //! closed
    void end()
    {
        JobWork[] toClose;
        synchronized (_lock)
        {
            _ended = true;
            foreach (job; _jobs.dup)
                drop(job, "the session ended", &toClose);
            while (_running.length)
                _changed.wait();
        }
        closeAll(toClose);
    }

    //! @returns the jobs a call can pick up
    size_t length()
    {
        synchronized (_lock)
            return _jobs.length;
    }

    version (unittest)
    {
        //! @returns the work of its only job: a test looks inside it
        JobWork onlyWork()
        {
            synchronized (_lock)
            {
                assert(_jobs.length == 1, "one job");
                return _jobs[0]._work;
            }
        }
    }

    // The thread of a job: its turn among the scans of agents, its work; then, ended, it
    // waits to be picked up (no longer than `idle`, nor once its records close) and ends
    private void runJob(Job job)
    {
        import core.atomic : atomicLoad, atomicStore;

        bool cancelled()
        {
            if (job.cancelled || _scans.finishing || job._work.yields)
                return true;
            if (idle(job, _now()))
                atomicStore(job._cancelled, true);
            return job.cancelled;
        }

        // Counted out whatever happens, an Error too: end() waits for it
        scope (exit)
            finishJob(job);
        Throwable failure;
        scope (failure)
            failedBadly(job);
        try
            _scans.run((TaskPool pool) { job._work.run(pool, &cancelled); }, &cancelled);
        catch (Exception e)
            failure = e;
        synchronized (_lock)
        {
            job._failure = failure;
            if (!job.cancelled && _scans.finishing)
                job._why = "the server is stopping";
            job._ended = true;
            _changed.notifyAll();
            // Ended: what it found waits for a call (a continuation of an answer cut short)
            while (!job._gone)
            {
                if (const why = whyStale(job, _now()))
                    drop(job, why, null);
                else
                    _changed.wait(waitSlice);
            }
        }
    }

    // The end of the thread of `job`: its work closed if nobody holds it, then it counts out
    private void finishJob(Job job)
    {
        bool closeNow;
        synchronized (_lock)
        {
            job._ended = true;
            closeNow = closable(job);
            if (closeNow)
                job._closed = true; // by this thread, before it counts out for end()
            else
                ended(job);
        }
        if (!closeNow)
            return;
        scope (exit)
            countOut(job);
        job._work.close();
    }

    // The work of `job` threw what isn't an Exception (an Error): said to its call. In a
    // cleanup: plain calls only (ldc for Windows breaks on a synchronized block there)
    private void failedBadly(Job job) nothrow
    {
        _lock.lock_nothrow();
        job._failure = new Exception("internal error of the server in a scan");
        _lock.unlock_nothrow();
    }

    // The thread of `job` is done; in a cleanup: plain calls only
    private void countOut(Job job) nothrow
    {
        _lock.lock_nothrow();
        ended(job);
        _lock.unlock_nothrow();
    }

    // true if `job` was asked for by nobody for longer than `idle`; any thread
    private bool idle(Job job, MonoTime now) nothrow
    {
        import core.atomic : atomicLoad;

        return atomicLoad(job._users) == 0 && now - MonoTime(atomicLoad(job._askedAt)) > _idle;
    }

    // Under the lock: the thread of `job` is done
    private void ended(Job job) nothrow
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        const at = _running.countUntil!"a is b"(job);
        if (at >= 0)
            _running = _running.remove(at);
        try
            _changed.notifyAll();
        catch (Exception)
        {
            // never: a condition signals or fails with an Error
        }
    }

    // Under the lock: why `job` goes by itself now, null if it stays
    private string whyStale(Job job, MonoTime now)
    {
        import std.format : format;

        if (job._work.closing)
            return format!"log %s can't be read any more"(job._log);
        if (job._work.yields)
            return "the stream needed the room of its records";
        return idle(job, now) ? "nobody asked for it" : null;
    }

    // Under the lock: drops the jobs gone stale: of `log` at another generation, or by
    // themselves (whyStale)
    private void sweep(uint log, uint generation, ref JobWork[] toClose)
    {
        import core.atomic : atomicLoad;
        import std.format : format;

        const now = _now();
        foreach (job; _jobs.dup)
        {
            if (job._log == log && job._generation != generation)
                drop(job, format!"log %s was read anew"(log), &toClose);
            else if (const why = whyStale(job, now))
                drop(job, why, &toClose);
        }
    }

    // Under the lock: the job of `key` over `log` that fits, held; null if none
    private Job fitting(string key, uint log, scope bool delegate(JobWork) fits)
    {
        foreach (job; _jobs)
            if (job._key == key && job._log == log && !job.cancelled && fits(job._work))
            {
                hold(job);
                return job;
            }
        return null;
    }

    private void hold(Job job)
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(job._users, 1);
        touch(job);
    }

    private void touch(Job job)
    {
        import core.atomic : atomicStore;

        atomicStore(job._askedAt, _now().ticks);
    }

    // Under the lock: cancels `job` and takes it out; `toClose` gets its work if it is to be
    // closed now (null: its own thread, about to end, closes it)
    private void drop(Job job, string why, JobWork[]* toClose)
    {
        import core.atomic : atomicStore;

        if (job._why is null)
            job._why = why;
        atomicStore(job._cancelled, true);
        remove(job);
        _changed.notifyAll(); // its thread, waiting to be picked up, ends
        if (toClose !is null)
            closeIfDone(job, *toClose);
    }

    // Under the lock: no call picks `job` up any more
    private void remove(Job job)
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        job._gone = true;
        const at = _jobs.countUntil!"a is b"(job);
        if (at >= 0)
            _jobs = _jobs.remove(at);
    }

    // Under the lock: `job` is to be closed now if it is gone, ended and held by none
    private void closeIfDone(Job job, ref JobWork[] toClose)
    {
        if (!closable(job))
            return;
        job._closed = true;
        toClose ~= job._work;
    }

    private bool closable(Job job)
    {
        import core.atomic : atomicLoad;

        return job._gone && job._ended && !job._closed && atomicLoad(job._users) == 0;
    }

    // Closes works without the lock: a lease let go may take the store's locks
    private static void closeAll(JobWork[] works)
    {
        foreach (work; works)
            work.close();
    }
}

// How often a call waiting for a job looks whether it was cancelled
private enum waitSlice = 100.msecs;

// How often a call waiting for a job tells its progress
private enum progressEvery = 1.seconds;

version (unittest)
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;

    // A work the test runs: it ends once let go or cancelled
    private final class TestWork : JobWork
    {
        shared bool go, sawCancel, ran, isClosing, isAsked, fails;
        shared int closes;

        void run(TaskPool pool, scope bool delegate() cancelled)
        {
            import core.thread : Thread;

            atomicStore(ran, true);
            if (atomicLoad(fails))
                throw new Error("a bug of the work");
            while (!atomicLoad(go))
            {
                if (cancelled())
                    return atomicStore(sawCancel, true);
                Thread.sleep(1.msecs);
            }
        }

        void close()
        {
            atomicOp!"+="(closes, 1);
        }

        bool closing()
        {
            return atomicLoad(isClosing);
        }

        bool yields()
        {
            return atomicLoad(isAsked);
        }
    }

    // Waits (up to 3 s) until `condition`
    private bool eventually(scope bool delegate() condition)
    {
        import core.thread : Thread;

        const deadline = MonoTime.currTime + 3.seconds;
        while (!condition())
        {
            if (MonoTime.currTime >= deadline)
                return false;
            Thread.sleep(1.msecs);
        }
        return true;
    }

    // Runs `call` on a thread of its own: true if it returned within 3 s (a hang fails the test, not the run)
    private bool returns(void delegate() call)
    {
        import core.thread : Thread;

        shared bool done;
        auto thread = new Thread({
            call();
            atomicStore(done, true);
        });
        thread.isDaemon = true;
        thread.start();
        return eventually(() => atomicLoad(done));
    }

    private bool any(JobWork work)
    {
        return true;
    }

    private bool never()
    {
        return false;
    }
}

@("Jobs: a call waits up to its budget, the job goes on, and the same key picks it up")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    auto work = new TestWork;
    auto job = jobs.start("k", 3, 1, work, toDelegate(&any));
    assert(job !is null && job.work is work);
    assert(!jobs.await(job, 30.msecs, toDelegate(&never)), "not ended within the budget");
    jobs.release(job, Release.keep);
    assert(jobs.length == 1);

    assert(jobs.pickUp("k", 3, 1, (JobWork w) => false) is null, "one that doesn't fit");
    assert(jobs.pickUp("other", 3, 1, toDelegate(&any)) is null);
    auto again = jobs.pickUp("k", 3, 1, toDelegate(&any));
    assert(again is job);
    atomicStore(work.go, true);
    assert(jobs.await(again, 3.seconds, toDelegate(&never)));
    assert(atomicLoad(work.closes) == 0, "held by the call");
    jobs.release(again, Release.answered);
    assert(jobs.length == 0);
    assert(eventually(() => atomicLoad(work.closes) == 1));
    assert(!work.sawCancel);
}

@("Jobs: a work asked for its room stops, also while it waits for its turn, and is closed once no call holds it")
unittest
{
    import mcp.tool_testing : TurnHeld;
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    scope (exit)
        jobs.end();
    auto running = new TestWork;
    auto job = jobs.start("k", 3, 1, running, toDelegate(&any));
    assert(eventually(() => atomicLoad(running.ran)));
    atomicStore(running.isAsked, true);
    assert(jobs.await(job, 3.seconds, toDelegate(&never)) && atomicLoad(running.sawCancel));
    assert(atomicLoad(running.closes) == 0, "held by the call: it answers what was found");
    jobs.release(job, Release.keep);
    assert(eventually(() => atomicLoad(running.closes) == 1 && jobs.length == 0), "kept by its call, it goes all the same");

    auto turn = new TurnHeld(scans);
    auto waiting = new TestWork;
    job = jobs.start("k", 3, 1, waiting, toDelegate(&any));
    jobs.release(job, Release.keep);
    atomicStore(waiting.isAsked, true);
    const closed = eventually(() => atomicLoad(waiting.closes) == 1);
    turn.release();
    assert(closed && !atomicLoad(waiting.ran));
}

@("Jobs: a job ended, waiting to be asked for again, lets its records go once their room is needed")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    scope (exit)
        jobs.end();
    auto work = new TestWork;
    atomicStore(work.go, true);
    auto job = jobs.start("k", 3, 1, work, toDelegate(&any));
    assert(jobs.await(job, 3.seconds, toDelegate(&never)));
    jobs.release(job, Release.keep);
    assert(jobs.length == 1 && atomicLoad(work.closes) == 0);
    atomicStore(work.isAsked, true);
    assert(eventually(() => atomicLoad(work.closes) == 1 && jobs.length == 0));
}

@("Jobs: a call cancelled while it waits returns at once")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    auto work = new TestWork;
    auto job = jobs.start("k", 3, 1, work, toDelegate(&any));
    const started = MonoTime.currTime;
    assert(!jobs.await(job, 10.seconds, () => true));
    assert(MonoTime.currTime - started < 1.seconds);
    jobs.release(job, Release.cancelled);
    assert(eventually(() => atomicLoad(work.sawCancel) && atomicLoad(work.closes) == 1));
    assert(jobs.length == 0);
}

@("Jobs: a cancelled call cancels its job only if no other call holds it")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    auto work = new TestWork;
    auto first = jobs.start("k", 3, 1, work, toDelegate(&any));
    auto second = jobs.pickUp("k", 3, 1, toDelegate(&any));
    jobs.release(first, Release.cancelled);
    assert(!first.cancelled && jobs.length == 1, "the other call still waits for it");
    jobs.release(second, Release.cancelled);
    assert(eventually(() => atomicLoad(work.sawCancel) && atomicLoad(work.closes) == 1));
    assert(jobs.length == 0);
}

@("Jobs: a job of the key started first is given to the second start; one that doesn't fit is replaced")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    auto first = new TestWork, second = new TestWork, third = new TestWork;
    auto a = jobs.start("k", 3, 1, first, toDelegate(&any));
    auto b = jobs.start("k", 3, 1, second, toDelegate(&any));
    assert(b is a && b.work is first, "the first one: the caller closes its own");
    jobs.release(a, Release.keep);
    jobs.release(b, Release.keep);
    auto c = jobs.start("k", 3, 1, third, (JobWork w) => false);
    assert(c.work is third && jobs.length == 1);
    assert(eventually(() => atomicLoad(first.sawCancel) || !atomicLoad(first.ran)));
    assert(eventually(() => atomicLoad(first.closes) == 1), "the replaced one goes");
    jobs.release(c, Release.keep);
    jobs.end();
}

@("Jobs: a job goes when its log is closed or read anew, when it reads what is closing, and at the end")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);

    auto closed = new TestWork;
    jobs.release(jobs.start("k", 3, 1, closed, toDelegate(&any)), Release.keep);
    jobs.cancelLog(3);
    assert(eventually(() => atomicLoad(closed.closes) == 1) && jobs.length == 0, "log closed");
    assert(atomicLoad(closed.sawCancel) || !atomicLoad(closed.ran));

    auto anew = new TestWork;
    jobs.release(jobs.start("k", 4, 1, anew, toDelegate(&any)), Release.keep);
    assert(jobs.pickUp("k", 4, 2, toDelegate(&any)) is null);
    assert(eventually(() => atomicLoad(anew.closes) == 1) && jobs.length == 0, "log read anew");

    auto closing = new TestWork;
    jobs.release(jobs.start("k", 5, 1, closing, toDelegate(&any)), Release.keep);
    atomicStore(closing.isClosing, true);
    assert(jobs.pickUp("other", 6, 1, toDelegate(&any)) is null);
    assert(eventually(() => atomicLoad(closing.closes) == 1) && jobs.length == 0, "its records closing");

    auto one = new TestWork, two = new TestWork;
    jobs.release(jobs.start("a", 7, 1, one, toDelegate(&any)), Release.keep);
    jobs.release(jobs.start("b", 7, 1, two, toDelegate(&any)), Release.keep);
    jobs.end();
    assert(atomicLoad(one.closes) == 1 && atomicLoad(two.closes) == 1 && jobs.length == 0, "the end waits");
}

@("Jobs: a job nobody asked for a while is cancelled")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    shared long clock = MonoTime.currTime.ticks;
    auto jobs = new Jobs(scans, 60.seconds, () => MonoTime(atomicLoad(clock)));
    auto work = new TestWork;
    auto job = jobs.start("k", 3, 1, work, toDelegate(&any));
    assert(eventually(() => atomicLoad(work.ran)));
    atomicOp!"+="(clock, 61.seconds.total!"hnsecs" * MonoTime.ticksPerSecond / 10_000_000);
    import core.thread : Thread;

    Thread.sleep(20.msecs);
    assert(!atomicLoad(work.sawCancel), "a call holds it: it is being asked for");
    jobs.release(job, Release.keep); // asked for now
    Thread.sleep(20.msecs);
    assert(!atomicLoad(work.sawCancel));
    atomicOp!"+="(clock, 61.seconds.total!"hnsecs" * MonoTime.ticksPerSecond / 10_000_000);
    assert(eventually(() => atomicLoad(work.sawCancel)), "nobody asks: it cancels itself");
    assert(jobs.pickUp("other", 3, 1, toDelegate(&any)) is null); // looks at the jobs
    assert(eventually(() => atomicLoad(work.closes) == 1) && jobs.length == 0);
}

@("Jobs: a job waiting for the turn of the scans leaves the queue once cancelled")
unittest
{
    import core.thread : Thread;
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    shared bool holding, release;
    auto holder = new Thread({
        scans.run((TaskPool pool) {
            atomicStore(holding, true);
            while (!atomicLoad(release))
                Thread.sleep(1.msecs);
        });
    });
    holder.start();
    assert(eventually(() => atomicLoad(holding)));
    auto jobs = new Jobs(scans);
    auto work = new TestWork;
    jobs.release(jobs.start("k", 3, 1, work, toDelegate(&any)), Release.keep);
    jobs.cancelLog(3);
    const closed = eventually(() => atomicLoad(work.closes) == 1);
    atomicStore(release, true);
    holder.join();
    assert(closed, "its work let go while another scan still ran");
    assert(!atomicLoad(work.ran));
}

@("Jobs: a work that throws an Error still ends its job: end doesn't wait forever")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    auto work = new TestWork;
    atomicStore(work.fails, true);
    auto job = jobs.start("k", 3, 1, work, toDelegate(&any));
    assert(jobs.await(job, 3.seconds, toDelegate(&never)), "ended");
    assert(job.failure !is null);
    jobs.release(job, Release.answered);
    assert(returns(() => jobs.end()));
    assert(atomicLoad(work.closes) == 1);
}

@("Jobs: once ended, a job is refused")
unittest
{
    import mcp.session : ToolError;
    import std.exception : assertThrown;
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    jobs.end();
    auto work = new TestWork;
    assertThrown!ToolError(jobs.start("k", 3, 1, work, toDelegate(&any)));
    assert(!atomicLoad(work.ran) && jobs.length == 0);
}

@("Jobs: an ended job nobody picks up goes by itself after a while, or once its records close")
unittest
{
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    shared long clock = MonoTime.currTime.ticks;
    auto jobs = new Jobs(scans, 60.seconds, () => MonoTime(atomicLoad(clock)));
    scope (exit)
        jobs.end();
    auto idle = new TestWork, closing = new TestWork;
    atomicStore(idle.go, true);
    atomicStore(closing.go, true);
    auto a = jobs.start("a", 3, 1, idle, toDelegate(&any));
    auto b = jobs.start("b", 4, 1, closing, toDelegate(&any));
    assert(jobs.await(a, 3.seconds, toDelegate(&never)) && jobs.await(b, 3.seconds, toDelegate(&never)));
    jobs.release(a, Release.keep); // its answer was cut: a continuation may pick it up
    jobs.release(b, Release.keep);
    atomicStore(closing.isClosing, true); // the window closed the log
    assert(eventually(() => atomicLoad(closing.closes) == 1), "its records closing: it goes, nobody asking");
    assert(atomicLoad(idle.closes) == 0 && jobs.length == 1, "the other one waits to be picked up");
    atomicOp!"+="(clock, 61.seconds.total!"hnsecs" * MonoTime.ticksPerSecond / 10_000_000);
    assert(eventually(() => atomicLoad(idle.closes) == 1), "nobody asked for it: it goes, nobody asking");
    assert(jobs.length == 0);
}

@("Jobs: cancelUnheld drops the jobs it is asked of that no call holds")
unittest
{
    import std.algorithm.searching : startsWith;
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    scope (exit)
        jobs.end();
    auto loose = new TestWork, held = new TestWork, other = new TestWork;
    auto a = jobs.start("count a", 3, 1, loose, toDelegate(&any));
    jobs.release(a, Release.keep);
    auto b = jobs.start("count b", 3, 1, held, toDelegate(&any));
    auto c = jobs.start("search c", 3, 1, other, toDelegate(&any));
    jobs.release(c, Release.keep);
    jobs.cancelUnheld((string key) => key.startsWith("count "), "another count started");
    assert(jobs.length == 2, "the one held and the one of another kind stay");
    assert(a.cancelled && eventually(() => atomicLoad(loose.closes) == 1), "it may never have had its turn");
    assert(!b.cancelled && !c.cancelled);
    jobs.release(b, Release.keep);
}

@("Jobs: a job of the same key that doesn't fit is replaced; no job starts once the session ends")
unittest
{
    import mcp.session : ToolError;
    import std.exception : collectException;
    import std.functional : toDelegate;

    auto scans = new AgentScans(1);
    scope (exit)
        scans.finish();
    auto jobs = new Jobs(scans);
    auto first = jobs.start("count a", 3, 1, new TestWork, toDelegate(&any));
    jobs.release(first, Release.keep);
    auto second = jobs.start("count a", 3, 1, new TestWork, (JobWork w) => false);
    assert(first.cancelled && first.whyCancelled == "another call of the same question replaced it");
    jobs.release(second, Release.keep);
    jobs.end();
    auto e = collectException!ToolError(jobs.start("count b", 3, 1, new TestWork, toDelegate(&any)));
    assert(e !is null && e.msg == "the session is ending: no scan starts any more");
}
