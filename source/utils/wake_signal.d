//! WakeSignal: what one thread fires, once for good, to wake another out of select or poll.
module utils.wake_signal;

import core.atomic : atomicLoad, atomicStore;
import core.sync.mutex : Mutex;
import core.time : Duration;
import std.socket : Socket, SocketSet, socketPair;

//! @brief A pair of connected sockets: the waiting thread waits on one of them (with the sockets or
//! the port it reads), fire() writes a byte into the other. Once fired it stays readable: a wait
//! that starts after fire() returns at once, so a fire is never missed. Fired once for good (the
//! stop of a transport), never reset. The pair is made by the first wait, of the thread that
//! waits, and let go of by close() of that thread: a signal nobody waited on holds no handle.
//! fire() is of any thread
final class WakeSignal
{
    private Socket[2] _pair; // [0] is waited on, [1] is written to; null until the first wait
    private Mutex _mutex; // fire() doesn't write into a socket close() let go of
    private shared bool _fired;
    private bool _closed;

    this()
    {
        _mutex = new Mutex;
    }

    //! Wakes every wait on it, now and from now on. Idempotent; nothing once closed
    void fire() nothrow
    {
        try
        {
            synchronized (_mutex)
            {
                if (atomicLoad(_fired) || _closed)
                    return;
                atomicStore(_fired, true);
                if (_pair[1] !is null)
                    send();
            }
        }
        catch (Exception)
        {
        }
    }

    //! Whether fire() was called (a wait that can't be on it looks at this between its slices)
    bool fired() const nothrow @nogc
    {
        return atomicLoad(_fired);
    }

    //! The socket to wait on, to add to the SocketSet of a select: readable once fired. Of the
    //! thread that waits
    //! @throws Exception if the pair can't be made, or the signal is closed
    Socket socket()
    {
        synchronized (_mutex)
        {
            if (_closed)
                throw new Exception("the wake signal is closed");
            if (_pair[0] is null)
            {
                _pair = socketPair();
                _pair[0].blocking = false;
                _pair[1].blocking = false;
                if (atomicLoad(_fired))
                    send(); // fired before the first wait
            }
            return _pair[0];
        }
    }

    //! The handle to wait on with poll (POSIX): readable once fired; -1 if there can't be one
    version (Posix) int handle() nothrow
    {
        try
            return socket().handle;
        catch (Exception)
            return -1;
    }

    //! Waits until it is fired, `timeout` at most
    //! @return true if it was fired
    //! @throws Exception as socket()
    bool wait(Duration timeout)
    {
        auto set = new SocketSet(1);
        set.add(socket());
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
                if (_pair[0] !is null)
                {
                    _pair[0].close();
                    _pair[1].close();
                }
            }
        }
        catch (Exception)
        {
        }
    }

    //! Whether the pair was made (tests)
    package bool made() const nothrow @nogc
    {
        return _pair[0] !is null;
    }

    //! The byte that makes the pair readable. A byte that can't go (it never fails on a fresh
    //! pair) leaves the waits to their backstop: the slice they look at fired() by
    private void send()
    {
        ubyte[1] one = [1];
        _pair[1].send(one[]);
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
    assert(signal.fired);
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

@("WakeSignal: fired before the first wait, the wait returns at once; no wait, no sockets")
unittest
{
    import core.time : seconds, MonoTime;

    auto early = new WakeSignal;
    scope (exit)
        early.close();
    early.fire();
    assert(!early.made, "nobody waited yet");
    const started = MonoTime.currTime;
    assert(early.wait(5.seconds));
    assert(MonoTime.currTime - started < 1.seconds);

    auto unused = new WakeSignal; // a transport whose read() never ran
    unused.fire();
    unused.close();
    assert(!unused.made, "no handle held");
}

@("WakeSignal: once closed, a fire does nothing and a wait is refused")
unittest
{
    import core.time : seconds;
    import std.exception : assertThrown;

    auto signal = new WakeSignal;
    assert(!signal.wait(seconds(0)));
    signal.close();
    signal.close();
    signal.fire();
    assert(!signal.fired, "nothing once closed");
    assertThrown(signal.wait(seconds(1)));
}
