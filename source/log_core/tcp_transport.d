//! TcpTransport: a TCP connection as the Transport of a StreamSource (DLT from a device, text).
module log_core.tcp_transport;

import core.atomic : atomicLoad, atomicStore;
import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.time : Duration, MonoTime, msecs, seconds;
import log_core.byte_source : ByteSource;
import log_core.transport : Transport;
import std.socket : Address, getAddress, Socket, SocketOption, SocketOptionLevel, SocketSet, SocketShutdown,
    SocketType;

//! @brief A client of a TCP server that connects again when the connection is gone. It never
//! gives up by itself: only stop() ends it. It tries once per retry delay at most, whatever
//! ended the last connection. What a lost connection cut stays cut: the bytes of the new one go
//! on after it (the format finds the next record).
final class TcpTransport : Transport
{
    //! The longest an attempt waits for one address, and the slice it waits in between looks
    //! at stop()
    private enum connectTimeout = 5.seconds;
    private enum slice = 100.msecs;

    //! Where to connect
    private struct Endpoint
    {
        string host;
        ushort port;
    }

    private Endpoint _endpoint;
    private Duration _retryDelay;
    private Mutex _mutex; // guards _socket and is what the pause of a retry waits on
    private Condition _wake;
    private Socket _socket; // the connection now: made by read(), shut down by stop()
    private MonoTime _lastAttempt; // of read(); MonoTime.init before the first one
    private shared bool _stopped;
    private shared int _link = cast(int) ByteSource.Link.retrying;

    //! @param host - a name or an address; resolved at every attempt (a resolver that is slow
    //! is waited for: stop() can't break it, an address is not resolved at all)
    //! @param retryDelayMsecs - the least between the starts of two attempts
    this(string host, ushort port, long retryDelayMsecs = 1000)
    {
        _endpoint = Endpoint(host, port);
        _retryDelay = retryDelayMsecs.msecs;
        _mutex = new Mutex;
        _wake = new Condition(_mutex);
    }

    override size_t read(ubyte[] buffer)
    {
        while (!stopped)
        {
            if (_socket is null)
            {
                if (!waitForAttempt())
                    break;
                if (!connect())
                    continue;
                atomicStore(_link, cast(int) ByteSource.Link.online);
            }
            // Waits in the system: stop() shuts the connection down, and this returns
            const n = _socket.receive(buffer);
            if (n > 0 && n != Socket.ERROR)
                return n;
            // Closed by the server, or broken
            dropConnection();
            if (!stopped)
                atomicStore(_link, cast(int) ByteSource.Link.retrying);
        }
        dropConnection();
        atomicStore(_link, cast(int) ByteSource.Link.disconnected);
        return 0;
    }

    override ByteSource.Link link() const nothrow @nogc
    {
        return cast(ByteSource.Link) atomicLoad(_link);
    }

    override void stop() nothrow
    {
        atomicStore(_stopped, true);
        atomicStore(_link, cast(int) ByteSource.Link.disconnected);
        try
        {
            synchronized (_mutex)
            {
                _wake.notifyAll();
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
        return atomicLoad(_stopped);
    }

    //! Waits until an attempt may start: one retry delay after the start of the last one
    //! @return false when stop() came
    private bool waitForAttempt()
    {
        synchronized (_mutex)
        {
            if (_lastAttempt != MonoTime.init)
            {
                for (;;)
                {
                    const left = _lastAttempt + _retryDelay - MonoTime.currTime;
                    if (stopped || left <= Duration.zero)
                        break;
                    _wake.wait(left);
                }
            }
            if (stopped)
                return false;
            _lastAttempt = MonoTime.currTime;
        }
        return true;
    }

    //! One attempt, through the addresses of the host in turn: true with `_socket` the
    //! connection. It waits in slices to look at stop(): a connection of the system is not
    //! interrupted otherwise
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
            auto writable = new SocketSet;
            auto failed = new SocketSet;
            while (!stopped && MonoTime.currTime < deadline)
            {
                writable.reset();
                failed.reset();
                writable.add(socket);
                failed.add(socket);
                if (Socket.select(null, writable, failed, slice) > 0)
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
    import log_core.stream_source : pollUntil, spoolPathOf, StreamSource;
    import std.socket : InternetAddress, TcpSocket;

    //! A server on the loopback to talk to, on a port the system gave
    private final class LocalServer
    {
        TcpSocket listener;

        this()
        {
            listener = new TcpSocket;
            listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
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

    private void send(Socket client, string text)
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
    auto source = new StreamSource(transport, spoolPathOf("tcp_bytes"));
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
    auto source = new StreamSource(transport, spoolPathOf("tcp_reconnect"));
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
    // A port that was free a moment ago: refused
    auto server = new LocalServer;
    const port = server.port;
    server.close();

    auto transport = new TcpTransport("127.0.0.1", port, 20);
    auto source = new StreamSource(transport, spoolPathOf("tcp_refused"));
    const started = MonoTime.currTime;
    assert(source.state.link == ByteSource.Link.retrying && source.state.expectsMore);
    source.close();
    assert(MonoTime.currTime - started < 3.seconds, "close() waited for the transport");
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
    auto source = new StreamSource(transport, spoolPathOf("tcp_silent"));
    auto client = server.accept();
    scope (exit)
        client.close();
    const deadline = MonoTime.currTime + 5.seconds;
    while (source.state.link != ByteSource.Link.online)
    {
        assert(MonoTime.currTime < deadline, "the link isn't online");
        Thread.sleep(2.msecs);
    }

    const started = MonoTime.currTime;
    source.close();
    assert(MonoTime.currTime - started < 3.seconds, "close() waited for the read");
}

@("TcpTransport: the chunks of one connection are read one after another, without a new connection")
unittest
{
    auto server = new LocalServer;
    scope (exit)
        server.close();
    auto transport = new TcpTransport("127.0.0.1", server.port, 20);
    auto source = new StreamSource(transport, spoolPathOf("tcp_chunks"));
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
    auto source = new StreamSource(transport, spoolPathOf("tcp_storm"));
    scope (exit)
        source.close();

    // Every client is closed as it comes: for 500 ms, at one attempt per 100 ms, a few come
    const count = server.accepted(500.msecs, true);
    assert(count >= 2, "the transport doesn't try again");
    assert(count <= 8, "the retry delay is not kept");
}
