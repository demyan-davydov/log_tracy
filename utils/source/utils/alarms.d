//! Alarms: actions run once each at their time, later, on a thread of their own (AlarmThread: one thread for all
//! the actions of an owner, made by the first one). The interface lets a test run the actions itself.
module utils.alarms;

import core.time : Duration, MonoTime;

//! Runs actions at their time, each once. Any thread
interface Alarms
{
    //! @brief Runs `action` once `delay` passed (as soon as it can past it), unless stop() came before
    //! @throws what keeps it from running actions (no thread to be had): `action` never runs then
    void after(Duration delay, void delegate() nothrow action);
    //! @brief Runs no more actions: those waiting are dropped; one running goes to its end
    void stop();
}

//! @brief Alarms of one thread: it is made by the first action and sleeps till the nearest; a daemon, so an action
//! that never ends keeps no program from exiting; stop() doesn't wait for it
final class AlarmThread : Alarms
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.thread : Thread;

    private static struct Due
    {
        MonoTime at;
        void delegate() nothrow action;
    }

    private Mutex _lock; // over the rest
    private Condition _changed; // an action added, or stop()
    private Due[] _due;
    private bool _stopped;
    private Thread _thread; // null until the first action

    this()
    {
        _lock = new Mutex;
        _changed = new Condition(_lock);
    }

    void after(Duration delay, void delegate() nothrow action)
    {
        synchronized (_lock)
        {
            if (_stopped)
                return;
            if (_thread is null)
            {
                auto thread = new Thread(&loop);
                thread.isDaemon = true;
                thread.start(); // throws if no thread is to be had: the next action tries again
                _thread = thread;
            }
            _due ~= Due(MonoTime.currTime + delay, action);
            _changed.notify();
        }
    }

    void stop()
    {
        synchronized (_lock)
        {
            _stopped = true;
            _due = null;
            _changed.notify();
        }
    }

    // The thread: runs each action at its time, outside the lock
    private void loop()
    {
        for (;;)
        {
            void delegate() nothrow action;
            synchronized (_lock)
            {
                for (;;)
                {
                    if (_stopped)
                        return;
                    if (_due.length == 0)
                    {
                        _changed.wait();
                        continue;
                    }
                    size_t nearest;
                    foreach (i, ref due; _due)
                        if (due.at < _due[nearest].at)
                            nearest = i;
                    const left = _due[nearest].at - MonoTime.currTime;
                    if (left > Duration.zero)
                    {
                        _changed.wait(left);
                        continue;
                    }
                    action = _due[nearest].action;
                    _due[nearest] = _due[$ - 1];
                    _due = _due[0 .. $ - 1];
                    break;
                }
            }
            action();
        }
    }
}

version (unittest)
{
    //! Alarms a test runs itself: fire() runs the actions waiting; `failing` makes after() throw, as AlarmThread
    //! without a thread to be had
    final class ManualAlarms : Alarms
    {
        bool failing;
        private void delegate() nothrow[] _actions;

        void after(Duration delay, void delegate() nothrow action)
        {
            if (failing)
                throw new Exception("no thread");
            synchronized (this)
                _actions ~= action;
        }

        void stop()
        {
            synchronized (this)
                _actions = null;
        }

        //! Runs the actions waiting; @returns how many
        size_t fire()
        {
            void delegate() nothrow[] actions;
            synchronized (this)
            {
                actions = _actions;
                _actions = null;
            }
            foreach (action; actions)
                action();
            return actions.length;
        }
    }
}

@("AlarmThread: runs each action once, the nearest first; none after stop")
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.thread : Thread;
    import core.time : msecs, seconds;

    auto alarms = new AlarmThread;
    shared int order; // the tens: the first action run, the ones: the second
    shared int runs;
    alarms.after(30.msecs, () nothrow {
        atomicOp!"+="(order, atomicLoad(runs) == 0 ? 20 : 2);
        atomicOp!"+="(runs, 1);
    });
    alarms.after(1.msecs, () nothrow {
        atomicOp!"+="(order, atomicLoad(runs) == 0 ? 10 : 1);
        atomicOp!"+="(runs, 1);
    });
    const deadline = MonoTime.currTime + 3.seconds;
    while (atomicLoad(runs) < 2 && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(atomicLoad(runs) == 2 && atomicLoad(order) == 12, "the nearest first, each once");

    alarms.after(20.msecs, () nothrow { atomicOp!"+="(runs, 1); });
    alarms.stop();
    alarms.after(1.msecs, () nothrow { atomicOp!"+="(runs, 1); });
    synchronized (alarms._lock)
        assert(alarms._due.length == 0, "dropped by stop(), and none added after it");
}
