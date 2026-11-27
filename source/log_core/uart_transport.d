//! UartTransport: a serial port as the Transport of a StreamSource (DLT or text of a device).
module log_core.uart_transport;

import core.time : msecs;
import log_core.byte_source : ByteSource;
import log_core.transport : RetryPace, Transport, TransportState, waitForAttempt;
import std.conv : to;
import std.exception : enforce;
import utils.serial_port : isSupportedBaud, SerialPort;
import utils.wake_signal : WakeSignal;

//! @brief A serial port, 8N1 raw bytes, opened again when it is gone (a USB adapter pulled out
//! and plugged in) or can't be opened yet. It never gives up by itself: only stop() ends it.
//! It tries to open it once per retry delay at most. Everything of the port is done by the
//! thread of read(): it waits with a WakeSignal that stop() fires, so the port is never closed
//! while a read waits on it. On Windows a read of the port waits in slices instead (a read of
//! the system that a signal can't break). Opening a port is not interrupted by stop() (a driver
//! that hangs in it: close() of the source leaves the thread, SpoolWriter.stopWait).
final class UartTransport : Transport
{
    //! Windows: the longest a read of the port waits before it looks at stop()
    private enum slice = 50;

    private string _port;
    private uint _baud;
    private RetryPace _pace;
    private TransportState _state;
    private SerialPort _serial; // of read() only
    private WakeSignal _wake; // fired by stop(): wakes the pause of a retry and a read of the port

    //! @param port - `/dev/ttyUSB0`, `/dev/cu.usbserial-1`, `COM3`
    //! @param retryDelayMsecs - the least between the starts of two attempts to open it
    //! @throws Exception for a speed the system doesn't have
    this(string port, uint baud = 115_200, long retryDelayMsecs = 1000)
    {
        enforce(isSupportedBaud(baud), "the speed " ~ baud.to!string ~ " is not supported");
        _port = port;
        _baud = baud;
        _wake = new WakeSignal;
        _pace = RetryPace(retryDelayMsecs);
    }

    override size_t read(ubyte[] buffer)
    {
        while (!stopped)
        {
            if (!_serial.isOpen)
            {
                if (!waitForAttempt(_pace, _state, _wake) || !tryOpen())
                    continue;
                _state.setLink(ByteSource.Link.online);
            }
            version (Posix)
                const n = _serial.read(buffer, -1, _wake.handle);
            else
                const n = _serial.read(buffer, slice);
            if (n > 0)
                return n;
            if (n < 0) // the device is gone
            {
                _serial.close();
                _state.setLink(ByteSource.Link.retrying);
            }
        }
        _serial.close();
        _wake.close();
        _state.finish();
        return 0;
    }

    override ByteSource.Link link() const nothrow @nogc
    {
        return _state.link;
    }

    override void stop() nothrow
    {
        _state.stop();
        _wake.fire();
    }

    private bool stopped() const nothrow @nogc
    {
        return _state.stopped;
    }

    private bool tryOpen()
    {
        try
        {
            _serial.open(_port, _baud);
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }
}

version (unittest)
version (Posix)
{
    import core.thread : Thread;
    import core.time : MonoTime, seconds;
    import log_core.stream_source : pollUntil, StreamSource;
    import utils.serial_port : Pty;

    private void waitForLink(StreamSource source, ByteSource.Link link)
    {
        const deadline = MonoTime.currTime + 5.seconds;
        while (source.state.link != link)
        {
            assert(MonoTime.currTime < deadline, "the link doesn't come");
            Thread.sleep(2.msecs);
        }
    }
}

version (Posix)
@("UartTransport: the bytes of a device are read, the link is online")
unittest
{
    auto pty = Pty.make();
    auto source = new StreamSource(new UartTransport(pty.slavePath, 115_200, 20));
    scope (exit)
        source.close();

    waitForLink(source, ByteSource.Link.online);
    pty.send("one\n");
    pollUntil(source, 4);
    pty.send("two\n");
    pollUntil(source, 8);
    assert(cast(const(char)[]) source.data == "one\ntwo\n");
    assert(source.state.expectsMore);
}

version (Posix)
@("UartTransport: close() breaks the wait on a quiet port")
unittest
{
    auto pty = Pty.make();
    auto source = new StreamSource(new UartTransport(pty.slavePath, 9600, 20));
    waitForLink(source, ByteSource.Link.online);

    const started = MonoTime.currTime;
    source.close();
    assert(MonoTime.currTime - started < 25.msecs, "stop() wakes the read: no slice is waited out");
    assert(source.state.ended);
}

version (Posix)
@("UartTransport: a port that is not there is shown as retrying, close() breaks the pause")
unittest
{
    auto source = new StreamSource(new UartTransport("/dev/log_tracy_no_such_port", 9600, 10_000));
    Thread.sleep(60.msecs);
    assert(source.state.link == ByteSource.Link.retrying && source.state.expectsMore);

    const started = MonoTime.currTime;
    source.close();
    assert(MonoTime.currTime - started < 25.msecs, "stop() wakes the pause: no slice is slept out");
}

version (Posix)
@("UartTransport: a device that hung up is a link being tried again, what was read stays")
unittest
{
    auto pty = Pty.make();
    auto source = new StreamSource(new UartTransport(pty.slavePath, 115_200, 20));
    scope (exit)
        source.close();

    pty.send("one\n");
    pollUntil(source, 4);
    pty.hangUp();
    waitForLink(source, ByteSource.Link.retrying);
    assert(cast(const(char)[]) source.data == "one\n");
    assert(source.state.expectsMore, "a port that may come back is not the end");
}

@("UartTransport: a retry delay of nothing is a millisecond, a port that doesn't open is not tried in a loop")
unittest
{
    assert(new UartTransport("/dev/log_tracy_no_such_port", 9600, 0)._pace.delay >= 1.msecs);
    assert(new UartTransport("/dev/log_tracy_no_such_port", 9600, -5)._pace.delay >= 1.msecs);
}

@("UartTransport: a speed the system doesn't have is refused at once")
unittest
{
    import std.exception : collectException;

    assert(collectException(new UartTransport("/dev/log_tracy_no_such_port", 0)) !is null);
}
