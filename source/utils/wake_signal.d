//! WakeSignal: what one thread fires, once for good, to wake another out of select or poll.
module utils.wake_signal;

import core.sync.mutex : Mutex;
import core.time : Duration;
import std.socket : Socket, SocketSet, socketPair;

//! @brief A pair of connected sockets: the waiting thread waits on one of them (with the sockets or
//! the port it reads), fire() writes a byte into the other. Once fired it stays readable: a wait
//! that starts after fire() returns at once, so a fire is never missed. Fired once for good (the
//! stop of a transport), never reset. fire() and close() are of any thread
final class WakeSignal
{
    private Socket[2] _pair; // [0] is waited on, [1] is written to
    private Mutex _mutex; // fire() doesn't write into a socket close() let go of
    private bool _fired;
    private bool _closed;

    //! @throws Exception if the sockets can't be made
    this()
    {
        _pair = socketPair();
        _pair[0].blocking = false;
        _pair[1].blocking = false;
        _mutex = new Mutex;
    }

    //! Wakes every wait on it, now and from now on. Idempotent; nothing once closed
    void fire() nothrow
    {
        try
        {
            synchronized (_mutex)
            {
                if (_fired || _closed)
                    return;
                _fired = true;
                ubyte[1] one = [1];
                _pair[1].send(one[]);
            }
        }
        catch (Exception)
        {
        }
    }

    //! The socket to wait on, to add to the SocketSet of a select: readable once fired
    Socket socket()
    {
        return _pair[0];
    }

    //! The handle to wait on with poll (POSIX): readable once fired
    version (Posix) int handle() nothrow @nogc
    {
        return _pair[0].handle;
    }

    //! Waits until it is fired, `timeout` at most
    //! @return true if it was fired
    bool wait(Duration timeout)
    {
        auto set = new SocketSet(1);
        set.add(_pair[0]);
        return Socket.select(set, null, null, timeout) > 0 && set.isSet(_pair[0]);
    }

    //! Lets go of the sockets: of the thread that waited, once it doesn't. Idempotent
    void close() nothrow
    {
        try
        {
            synchronized (_mutex)
            {
                if (_closed)
                    return;
                _closed = true;
                _pair[0].close();
                _pair[1].close();
            }
        }
        catch (Exception)
        {
        }
    }
}

@("WakeSignal: a wait times out until it is fired, then returns at once, from then on too")
unittest
{
    import core.time : msecs, seconds, MonoTime;

    auto signal = new WakeSignal;
    scope (exit)
        signal.close();
    assert(!signal.wait(10.msecs));
    signal.fire();
    signal.fire(); // idempotent
    const started = MonoTime.currTime;
    assert(signal.wait(5.seconds));
    assert(signal.wait(5.seconds), "stays readable");
    assert(MonoTime.currTime - started < 1.seconds);
}

@("WakeSignal: fired from another thread, a wait that has begun returns")
unittest
{
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;

    auto signal = new WakeSignal;
    scope (exit)
        signal.close();
    auto firing = new Thread({
        Thread.sleep(20.msecs);
        signal.fire();
    });
    firing.start();
    const started = MonoTime.currTime;
    assert(signal.wait(10.seconds));
    assert(MonoTime.currTime - started < 5.seconds, "woken, not timed out");
    firing.join();
}

@("WakeSignal: fired once closed, nothing happens")
unittest
{
    auto signal = new WakeSignal;
    signal.close();
    signal.close();
    signal.fire();
}
