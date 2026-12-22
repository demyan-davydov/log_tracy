//! TcpTransport: a TCP connection as the Transport of a StreamSource (DLT from a device, text).
module log_core.tcp_transport;

import core.sync.mutex : Mutex;
import core.time : Duration, MonoTime, msecs, seconds;
import log_core.byte_source : ByteSource;
import log_core.transport : RetryPace, Transport, TransportState, waitForAttempt, wakeBackstop;
import utils.wake_signal : WakeSignal;
import std.socket : Address, getAddress, Socket, SocketOption, SocketOptionLevel, SocketSet, SocketShutdown,
    SocketType;

//! @brief A client of a TCP server that connects again when the connection is gone. It never
//! gives up by itself: only stop() ends it. It tries once per retry delay at most, whatever
//! ended the last connection. What a lost connection cut stays cut: the bytes of the new one go
//! on after it (the format finds the next record).
final class TcpTransport : Transport
{
    //! The longest an attempt waits for one address
    private enum connectTimeout = 5.seconds;

    //! Where to connect
    private struct Endpoint
    {
        string host;
        ushort port;
    }

    private Endpoint _endpoint;
    private RetryPace _pace;
    private TransportState _state;
    private Mutex _mutex; // guards _socket
    private WakeSignal _wake; // fired by stop(): wakes the pause of a retry, a connection being made, a read
    private Socket _socket; // the connection now: made by read(), shut down by stop()
    private SocketSet _awaited; // what read() waits on, of its thread

    //! @param host - a name or an address; resolved at every attempt (stop() can't break a
    //! resolver that is slow: close() of the source leaves the thread, SpoolWriter.stopWait; an
    //! address is not resolved at all)
    //! @param retryDelayMsecs - the least between the starts of two attempts
    this(string host, ushort port, long retryDelayMsecs = 1000)
    {
        _endpoint = Endpoint(host, port);
        _pace = RetryPace(retryDelayMsecs);
        _mutex = new Mutex;
        _wake = new WakeSignal;
        _awaited = new SocketSet;
    }

    override size_t read(ubyte[] buffer)
    {
        while (!stopped)
        {
            if (_socket is null)
            {
                if (!waitForAttempt(_pace, _state, _wake))
                    break;
                if (!connect())
                    continue;
                _state.setLink(ByteSource.Link.online);
            }
            if (!waitForBytes())
                break;
            const n = _socket.receive(buffer);
            if (n > 0 && n != Socket.ERROR)
                return n;
            // Closed by the server, or broken
            dropConnection();
            _state.setLink(ByteSource.Link.retrying);
        }
        dropConnection();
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
        try
        {
            synchronized (_mutex)
            {
                if (_socket !is null)
                    _socket.shutdown(SocketShutdown.BOTH); // the read that waits on it returns
            }
        }
        catch (Exception)
        {
        }
    }

    private bool stopped() const nothrow @nogc
    {
        return _state.stopped;
    }

    //! Waits until the connection has something to tell (bytes or its end): false once stopped. Not
    //! left to receive(): on Windows shutting the socket down doesn't return one that waits
    private bool waitForBytes()
    {
        while (!stopped)
        {
            _awaited.reset();
            _awaited.add(_socket);
            try
                _awaited.add(_wake.socket);
            catch (Exception) // no signal to wait on: stop() is looked at after the backstop
            {
            }
            try
            {
                if (Socket.select(_awaited, null, null, wakeBackstop) > 0 && _awaited.isSet(_socket))
                    return true;
            }
            catch (Exception)
                return true; // receive() tells what is wrong with the connection
        }
        return false;
    }

    //! One attempt, through the addresses of the host in turn: true with `_socket` the
    //! connection. A connection being made is waited for with the signal stop() fires
    private bool connect()
    {
        try
        {
            foreach (address; getAddress(_endpoint.host, _endpoint.port))
            {
                if (stopped)
                    return false;
                if (connectTo(address))
                    return true;
            }
        }
        catch (Exception)
        {
        }
        return false;
    }

    private bool connectTo(Address address)
    {
        Socket socket;
        try
        {
            socket = new Socket(address.addressFamily, SocketType.STREAM);
            socket.blocking = false;
            socket.connect(address); // returns while it is under way
            const deadline = MonoTime.currTime + connectTimeout;
            auto woken = new SocketSet;
            auto writable = new SocketSet;
            auto failed = new SocketSet;
            while (!stopped && MonoTime.currTime < deadline)
            {
                woken.reset();
                writable.reset();
                failed.reset();
                try
                    woken.add(_wake.socket);
                catch (Exception) // no signal to wait on: stop() is looked at after the backstop
                {
                }
                writable.add(socket);
                failed.add(socket);
                const left = deadline - MonoTime.currTime;
                if (Socket.select(woken, writable, failed, left < wakeBackstop ? left : wakeBackstop) > 0
                    && (writable.isSet(socket) || failed.isSet(socket)))
                {
                    int error;
                    socket.getOption(SocketOptionLevel.SOCKET, SocketOption.ERROR, error);
                    if (error != 0 || failed.isSet(socket))
                        break;
                    socket.blocking = true;
                    synchronized (_mutex)
                    {
                        if (stopped)
                            break;
                        _socket = socket; // from here stop() shuts it down
                    }
                    return true;
                }
            }
        }
        catch (Exception)
        {
        }
        if (socket !is null)
            socket.close();
        return false;
    }

    //! Lets go of the connection (if any); the transport closes what it made
    private void dropConnection() nothrow
    {
        try
        {
            Socket socket;
            synchronized (_mutex)
            {
                socket = _socket;
                _socket = null;
            }
            if (socket !is null)
                socket.close();
        }
        catch (Exception)
        {
        }
    }
}

version (unittest)
{
    import log_core.stream_source : pollUntil, StreamSource;
    import std.socket : InternetAddress, TcpSocket;

    //! A server on the loopback to talk to, on a port the system gave (the tests of the document
    //! use it too)
    final class LocalServer
    {
        TcpSocket listener;

        this(ushort port = InternetAddress.PORT_ANY)
        {
            import std.socket : SocketOption, SocketOptionLevel;

            listener = new TcpSocket;
            // A port used a moment ago by another server of the test: taken again at once
            listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
            listener.bind(new InternetAddress("127.0.0.1", port));
            listener.listen(4);
            listener.blocking = false;
        }

        ushort port()
        {
            return (cast(InternetAddress) listener.localAddress).port;
        }

        //! The next client, or a failed assert when none comes
        Socket accept()
        {
            const deadline = MonoTime.currTime + 5.seconds;
            auto ready = new SocketSet;
            for (;;)
            {
                ready.reset();
                ready.add(listener);
                if (Socket.select(ready, null, null, 50.msecs) > 0)
                {
                    auto client = listener.accept();
                    client.blocking = true;
                    return client;
                }
                assert(MonoTime.currTime < deadline, "the transport didn't connect");
            }
        }

        //! How many clients come in `span`, each closed at once if `closeAtOnce`
        size_t accepted(Duration span, bool closeAtOnce = false)
        {
            const end = MonoTime.currTime + span;
            auto ready = new SocketSet;
            size_t count;
            while (MonoTime.currTime < end)
            {
                ready.reset();
                ready.add(listener);
                if (Socket.select(ready, null, null, 10.msecs) > 0)
                {
                    auto client = listener.accept();
                    ++count;
                    if (closeAtOnce)
                        client.close();
                }
            }
            return count;
        }

        void close()
        {
            listener.close();
        }
    }

    void send(Socket client, string text)
    {
        client.send(cast(const(ubyte)[]) text);
    }
}

@("TcpTransport: the bytes of a server are read, the link is online")
unittest
{
    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto transport = new TcpTransport("127.0.0.1", server.port, 20);
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();

    auto client = server.accept();
    scope (exit)
        client.close();
    send(client, "one\n");
    pollUntil(source, 4);
    assert(cast(const(char)[]) source.data == "one\n");
    assert(source.state.link == ByteSource.Link.online && source.state.expectsMore);
}

@("TcpTransport: a connection the server closed is made again, what was read stays")
unittest
{
    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto transport = new TcpTransport("127.0.0.1", server.port, 20);
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();

    auto first = server.accept();
    send(first, "one\n");
    first.close();
    pollUntil(source, 4);

    auto second = server.accept();
    scope (exit)
        second.close();
    send(second, "two\n");
    pollUntil(source, 8);
    assert(cast(const(char)[]) source.data == "one\ntwo\n");
    assert(source.state.expectsMore, "a stream that reconnects is not ended");
}

@("TcpTransport: a server nobody listens at is tried again, close() breaks the wait")
unittest
{
    import core.thread : Thread;

    // A port that was free a moment ago: refused
    static ushort freePort()
    {
        auto server = new LocalServer;
        scope (exit)
            server.close();
        return server.port;
    }

    const port = freePort();
    auto source = new StreamSource(new TcpTransport("127.0.0.1", port, 20));
    scope (exit)
        source.close();
    Thread.sleep(100.msecs); // past a few attempts
    assert(source.state.link == ByteSource.Link.retrying && source.state.expectsMore);
    auto late = new LocalServer(port);
    scope (exit)
        late.close();
    late.accept().close(); // a server that comes later is found: tried again

    // A pause far longer than close() waits for the thread
    auto paused = new StreamSource(new TcpTransport("127.0.0.1", freePort(), 10_000));
    Thread.sleep(100.msecs); // the first attempt refused, the next one waited for
    paused.close();
    // A thread its transport didn't wake is left after SpoolWriter.stopWait, the spool still open
    assert(!paused.spoolOpen, "stop() wakes the pause");
    assert(paused.state.ended);
}

@("TcpTransport: close() breaks a connection being made at once (where the network lets an attempt wait)")
unittest
{
    import core.thread : Thread;

    // An address nobody answers: the attempt waits for it. A network that refuses it at once (no
    // route) has no attempt to wake, and the test proves nothing there: it passes all the same
    auto source = new StreamSource(new TcpTransport("10.255.255.1", 3490, 10_000));
    Thread.sleep(30.msecs);
    source.close();
    // A thread its transport didn't wake is left after SpoolWriter.stopWait, the spool still open
    assert(!source.spoolOpen, "stop() wakes the attempt: no slice is waited out");
    assert(source.state.ended);
}

@("TcpTransport: close() breaks a read that waits on a connection with nothing to say")
unittest
{
    import core.thread : Thread;

    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto transport = new TcpTransport("127.0.0.1", server.port, 20);
    auto source = new StreamSource(transport);
    auto client = server.accept();
    scope (exit)
        client.close();
    const deadline = MonoTime.currTime + 5.seconds;
    while (source.state.link != ByteSource.Link.online)
    {
        assert(MonoTime.currTime < deadline, "the link isn't online");
        Thread.sleep(2.msecs);
    }

    source.close();
    // A thread its transport didn't wake is left after SpoolWriter.stopWait, the spool still open
    assert(!source.spoolOpen, "stop() shuts the connection down: the read returns");
}

@("TcpTransport: the chunks of one connection are read one after another, without a new connection")
unittest
{
    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto transport = new TcpTransport("127.0.0.1", server.port, 20);
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();

    auto client = server.accept();
    scope (exit)
        client.close();
    send(client, "one\n");
    pollUntil(source, 4);
    send(client, "two\n");
    pollUntil(source, 8);
    send(client, "three\n");
    pollUntil(source, 14);
    assert(cast(const(char)[]) source.data == "one\ntwo\nthree\n");
    assert(server.accepted(100.msecs) == 0, "the connection was made again between the chunks");
}

@("TcpTransport: a server that closes every connection at once is not tried in a storm")
unittest
{
    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto transport = new TcpTransport("127.0.0.1", server.port, 100);
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();

    // Every client is closed as it comes: for 500 ms, at one attempt per 100 ms, a few come
    const count = server.accepted(500.msecs, true);
    assert(count >= 2, "the transport doesn't try again");
    assert(count <= 8, "the retry delay is not kept");
}

@("TcpTransport: a retry delay of nothing is a millisecond, a server that refuses is not tried in a loop")
unittest
{
    assert(new TcpTransport("127.0.0.1", 1, 0)._pace.delay >= 1.msecs);
    assert(new TcpTransport("127.0.0.1", 1, -5)._pace.delay >= 1.msecs);
}
