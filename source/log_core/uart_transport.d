//! UartTransport: a serial port as the Transport of a StreamSource (DLT or text of a device).
module log_core.uart_transport;

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs;
import log_core.byte_source : ByteSource;
import log_core.transport : RetryPace, Transport, TransportState;
import std.conv : to;
import std.exception : enforce;
import utils.serial_port : isSupportedBaud, SerialPort;

//! @brief A serial port, 8N1 raw bytes, opened again when it is gone (a USB adapter pulled out
//! and plugged in) or can't be opened yet. It never gives up by itself: only stop() ends it.
//! It tries to open it once per retry delay at most. Everything of the port is done by the
//! thread of read(): it waits in slices, so stop() needs no wake-up and the port is never
//! closed while a read waits on it. Opening a port is not interrupted by stop() (a driver that
//! hangs in it holds close() of the source).
final class UartTransport : Transport
{
    //! The longest a read of the port waits before it looks at stop(), and the slice of a pause
    private enum slice = 50;

    private string _port;
    private uint _baud;
    private RetryPace _pace;
    private TransportState _state;
    private SerialPort _serial; // of read() only

    //! @param port - `/dev/ttyUSB0`, `/dev/cu.usbserial-1`, `COM3`
    //! @param retryDelayMsecs - the least between the starts of two attempts to open it
    //! @throws Exception for a speed the system doesn't have
    this(string port, uint baud = 115_200, long retryDelayMsecs = 1000)
    {
        enforce(isSupportedBaud(baud), "the speed " ~ baud.to!string ~ " is not supported");
        _port = port;
        _baud = baud;
        _pace = RetryPace(retryDelayMsecs);
    }

    override size_t read(ubyte[] buffer)
    {
        while (!stopped)
        {
            if (!_serial.isOpen)
            {
                if (!waitForAttempt() || !tryOpen())
                    continue;
                _state.setLink(ByteSource.Link.online);
            }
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
    }

    private bool stopped() const nothrow @nogc
    {
        return _state.stopped;
    }

    //! Waits until an attempt may start: one retry delay after the start of the last one
    //! @return false when stop() came
    private bool waitForAttempt()
    {
        for (;;)
        {
            const left = _pace.untilNext;
            if (stopped || left <= Duration.zero)
                break;
            Thread.sleep(left < slice.msecs ? left : slice.msecs);
        }
        if (stopped)
            return false;
        _pace.started();
        return true;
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
    import core.time : seconds;
    import log_core.stream_source : pollUntil, spoolPathOf, StreamSource;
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
    auto source = new StreamSource(new UartTransport(pty.slavePath, 115_200, 20), spoolPathOf("uart_bytes"));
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
    auto source = new StreamSource(new UartTransport(pty.slavePath, 9600, 20), spoolPathOf("uart_quiet"));
    waitForLink(source, ByteSource.Link.online);

    const started = MonoTime.currTime;
    source.close();
    assert(MonoTime.currTime - started < 3.seconds, "close() waited for the port");
    assert(source.state.ended);
}

version (Posix)
@("UartTransport: a port that is not there is shown as retrying, close() breaks the pause")
unittest
{
    auto source = new StreamSource(new UartTransport("/dev/log_tracy_no_such_port", 9600, 20),
        spoolPathOf("uart_missing"));
    Thread.sleep(60.msecs);
    assert(source.state.link == ByteSource.Link.retrying && source.state.expectsMore);

    const started = MonoTime.currTime;
    source.close();
    assert(MonoTime.currTime - started < 3.seconds, "close() waited for the pause");
}

version (Posix)
@("UartTransport: a device that hung up is a link being tried again, what was read stays")
unittest
{
    auto pty = Pty.make();
    auto source = new StreamSource(new UartTransport(pty.slavePath, 115_200, 20), spoolPathOf("uart_gone"));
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
