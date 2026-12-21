//! Transport: where the bytes of a stream (UART, TCP, UDP) come from, for a StreamSource.
module log_core.transport;

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import log_core.byte_source : ByteSource;
import utils.wake_signal : WakeSignal;

//! @brief Where the bytes of a stream come from: a connection that may drop and be tried
//! again. It reconnects by itself; the source only reads. Called from the thread of the
//! source, link() and stop() from any thread.
interface Transport
{
    //! Waits for bytes and takes up to buffer.length of them. While the connection is gone and
    //! being tried again it goes on waiting (link() tells it).
    //! @return how many bytes, more than 0; 0 only when the transport is closed for good: no byte
    //! will come, whether it was stopped or its connection can't be had again
    size_t read(ubyte[] buffer);

    //! The connection now
    ByteSource.Link link() const nothrow @nogc;

    //! Makes a read that waits return 0, and every one after it. Idempotent. It must break
    //! every wait of the transport at once: a connection being made, a connection being tried
    //! again, a read of a port (a WakeSignal fired with the waits on it, or a shutdown of the
    //! socket). close() of the source waits for the thread of the transport (SpoolWriter.stopWait
    //! at most: a thread that doesn't end by then is left, a resolver or the open of a device that
    //! can't be interrupted, to be written in the transport). It doesn't release the handle of the
    //! port or the socket while a read waits on it: the transport does that itself once its read
    //! has returned 0. So who reads it no more calls stop() and reads it to that 0, after a read
    //! that threw too (SpoolWriter): the transport must bear a read after one that threw
    void stop() nothrow;
}

//! @brief What every transport keeps: that it was asked to stop, and the link it tells. Of any
//! thread
struct TransportState
{
    private shared bool _stopped;
    private shared int _link = cast(int) ByteSource.Link.retrying;

    //! stop() was called
    bool stopped() const nothrow @nogc
    {
        return atomicLoad(_stopped);
    }

    //! The transport is asked to stop: the link is gone
    void stop() nothrow @nogc
    {
        atomicStore(_stopped, true);
        atomicStore(_link, cast(int) ByteSource.Link.disconnected);
    }

    ByteSource.Link link() const nothrow @nogc
    {
        return cast(ByteSource.Link) atomicLoad(_link);
    }

    //! The link of a connection made or lost; not once the transport was asked to stop
    void setLink(ByteSource.Link link) nothrow @nogc
    {
        if (!stopped)
            atomicStore(_link, cast(int) link);
    }

    //! The transport ends: read() returns 0
    void finish() nothrow @nogc
    {
        atomicStore(_link, cast(int) ByteSource.Link.disconnected);
    }
}

//! @brief The rate of attempts to connect again: one per delay at most, counted from the start
//! of the last one, whatever ended it. Of one thread (the one that reads)
struct RetryPace
{
    Duration delay;
    private MonoTime _last; // MonoTime.init before the first attempt

    //! @param delayMsecs - at least a millisecond: an attempt that fails at once is not a loop
    this(long delayMsecs)
    {
        delay = (delayMsecs > 1 ? delayMsecs : 1).msecs;
    }

    //! How long until an attempt may start: nothing before the first one
    Duration untilNext() const nothrow @nogc
    {
        if (_last == MonoTime.init)
            return Duration.zero;
        const left = _last + delay - MonoTime.currTime;
        return left > Duration.zero ? left : Duration.zero;
    }

    //! An attempt starts now
    void started() nothrow @nogc
    {
        _last = MonoTime.currTime;
    }
}

//! The longest a wait on the WakeSignal of a transport lasts before it looks at stop() itself: a
//! backstop for a fire whose byte didn't go (a trial value; a fire wakes a wait at once)
enum Duration wakeBackstop = 1.seconds;

//! Waits until an attempt may start by `pace`, on `wake` (what stop() of the transport fires),
//! and counts the attempt as started
//! @return false when stop() came
bool waitForAttempt(ref RetryPace pace, ref const TransportState state, WakeSignal wake)
{
    for (;;)
    {
        const left = pace.untilNext;
        if (state.stopped || left <= Duration.zero)
            break;
        try
            wake.wait(left < wakeBackstop ? left : wakeBackstop);
        catch (Exception) // the signal can't be waited on: slept, in short steps
            Thread.sleep(left < 10.msecs ? left : 10.msecs);
    }
    if (state.stopped)
        return false;
    pace.started();
    return true;
}

@("TransportState: the link is told until the transport is asked to stop, then it is gone for good")
unittest
{
    TransportState state;
    assert(state.link == ByteSource.Link.retrying && !state.stopped);
    state.setLink(ByteSource.Link.online);
    assert(state.link == ByteSource.Link.online);
    state.stop();
    assert(state.stopped && state.link == ByteSource.Link.disconnected);
    state.setLink(ByteSource.Link.online);
    assert(state.link == ByteSource.Link.disconnected, "a connection made after stop() is not told");

    TransportState ended;
    ended.setLink(ByteSource.Link.online);
    ended.finish();
    assert(ended.link == ByteSource.Link.disconnected);
}

@("RetryPace: the first attempt at once, the next ones one delay after the start of the last")
unittest
{
    auto pace = RetryPace(200);
    assert(pace.untilNext == Duration.zero, "the first attempt waits for nothing");
    pace.started();
    const left = pace.untilNext;
    assert(left > Duration.zero && left <= 200.msecs);
}

@("waitForAttempt: the first attempt at once, the next after the delay, none once stopped")
unittest
{
    import utils.wake_signal : WakeSignal;

    auto pace = RetryPace(30);
    TransportState state;
    auto wake = new WakeSignal;
    scope (exit)
        wake.close();
    assert(waitForAttempt(pace, state, wake));
    const started = MonoTime.currTime;
    assert(waitForAttempt(pace, state, wake));
    assert(MonoTime.currTime - started >= 25.msecs, "the second attempt waits for the delay");
    state.stop();
    assert(!waitForAttempt(pace, state, wake));
}

@("waitForAttempt: stop() and its signal from another thread end a long pause at once")
unittest
{
    import core.time : seconds;
    import utils.wake_signal : WakeSignal;

    auto pace = RetryPace(10_000);
    TransportState state;
    auto wake = new WakeSignal;
    scope (exit)
        wake.close();
    assert(waitForAttempt(pace, state, wake));
    auto stopping = new Thread({
        Thread.sleep(20.msecs);
        state.stop();
        wake.fire();
    });
    stopping.start();
    const started = MonoTime.currTime;
    assert(!waitForAttempt(pace, state, wake));
    assert(MonoTime.currTime - started < 1.seconds, "woken, not slept through the delay");
    stopping.join();
}

@("RetryPace: a delay of nothing or less is a millisecond")
unittest
{
    assert(RetryPace(0).delay == 1.msecs);
    assert(RetryPace(-5).delay == 1.msecs);
    assert(RetryPace(30).delay == 30.msecs);
}
