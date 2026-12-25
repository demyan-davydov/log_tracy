//! UdpTransport: a local UDP port as the Transport of a StreamSource (text or DLT sent to it).
module log_core.udp_transport;

import core.time : msecs;
import log_core.byte_source : ByteSource;
import log_core.datagram_framer : DatagramFramer;
import log_core.transport : RetryPace, Transport, TransportState, waitForAttempt, wakeBackstop;
import utils.wake_signal : WakeSignal;
import std.socket : InternetAddress, Socket, SocketSet, UdpSocket;
version (unittest) import utils.test_wait : testWaitLimit;

//! @brief What a UdpTransport listens on (a group of multicast and its interface go here)
struct UdpEndpoint
{
    string bindAddress; //! a numeric IPv4 address; empty: every address of the machine
    ushort port;
}

//! @brief A local UDP port the senders send to. `online` while the port is bound: whether
//! anyone sends can't be told. A port that can't be bound (taken by another program) is tried
//! again once per retry delay; it never gives up by itself, only stop() ends it. Datagrams
//! are made into bytes by a DatagramFramer. Everything of the socket is done by the thread of
//! read(): a non-blocking socket waited on with a WakeSignal that stop() fires, so the socket is
//! never closed while a read waits on it. IPv4 only.
final class UdpTransport : Transport
{
    //! What the system is asked to keep of datagrams not read yet; it may give less
    private enum receiveBufferSize = 4 << 20;

    private UdpEndpoint _endpoint;
    private RetryPace _pace;
    private TransportState _state;
    private Socket _socket; // of read() only
    private WakeSignal _wake; // fired by stop(): wakes the waits of read()
    private SocketSet _readable; // of read() only, made once
    private DatagramFramer _framer; // of read() only

    //! @param retryDelayMsecs - the least between the starts of two attempts to bind the port
    this(UdpEndpoint endpoint, long retryDelayMsecs = 1000)
    {
        _endpoint = endpoint;
        _pace = RetryPace(retryDelayMsecs);
        _readable = new SocketSet(2);
        _wake = new WakeSignal;
    }

    override size_t read(ubyte[] buffer)
    {
        while (!stopped)
        {
            if (_framer.pending)
                return fill(buffer);
            if (_socket is null)
            {
                if (!waitForAttempt(_pace, _state, _wake) || !openSocket())
                    continue;
                _state.setLink(ByteSource.Link.online);
            }
            if (waitReadable())
                receiveOne();
        }
        dropSocket();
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

    //! Hands out what the framer has, and the datagrams already there after it while they fit:
    //! many small datagrams are one read
    //! @return more than 0
    private size_t fill(ubyte[] buffer)
    {
        size_t n = _framer.take(buffer);
        while (n < buffer.length && _socket !is null && receiveOne())
            n += _framer.take(buffer[n .. $]);
        return n;
    }

    //! One attempt to bind the port: true with `_socket` the bound socket
    private bool openSocket()
    {
        import std.socket : SocketOption, SocketOptionLevel;

        Socket socket;
        try
        {
            socket = new UdpSocket;
            socket.blocking = false;
            // Datagrams that come while the spool is being written wait in the system
            try
                socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVBUF, receiveBufferSize);
            catch (Exception)
            {
            }
            // A group of multicast is joined here, after the bind
            socket.bind(_endpoint.bindAddress.length ? new InternetAddress(_endpoint.bindAddress, _endpoint.port)
                    : new InternetAddress(_endpoint.port));
            _socket = socket;
            return true;
        }
        catch (Exception)
        {
            if (socket !is null)
                socket.close();
            return false;
        }
    }

    //! Waits for a datagram, or stop()
    //! @return true if one may be there
    private bool waitReadable()
    {
        try
        {
            _readable.reset();
            _readable.add(_socket);
            try
                _readable.add(_wake.socket);
            catch (Exception) // no signal to wait on: stop() is looked at after the backstop
            {
            }
            // -1: a signal broke the wait (EINTR)
            return Socket.select(_readable, null, null, wakeBackstop) > 0 && _readable.isSet(_socket);
        }
        catch (Exception)
        {
            lose();
            return false;
        }
    }

    //! Receives the datagram that is there into the framer
    //! @return true if one was taken (an empty one too); false when there is none, or the
    //! socket broke (then it is gone and tried again)
    private bool receiveOne()
    {
        const got = _socket.receive(_framer.receiveBuffer());
        if (got != Socket.ERROR)
        {
            _framer.received(got); // 0: an empty datagram, not the end
            return true;
        }
        if (!passingError())
            lose();
        return false;
    }

    //! The socket is broken: closed, to be bound again
    private void lose()
    {
        dropSocket();
        _state.setLink(ByteSource.Link.retrying);
    }

    private void dropSocket()
    {
        if (_socket is null)
            return;
        _socket.close();
        _socket = null;
    }
}

//! Whether the error of the last receive leaves the socket as it was: none was there, a
//! signal broke it, a datagram too long (cut), a port unreachable told of an earlier send
private bool passingError() nothrow @nogc
{
    import std.socket : wouldHaveBlocked;

    if (wouldHaveBlocked())
        return true;
    version (Windows)
    {
        import core.sys.windows.winsock2 : WSAECONNRESET, WSAEINTR, WSAEMSGSIZE, WSAGetLastError;

        const error = WSAGetLastError();
        return error == WSAEMSGSIZE || error == WSAEINTR || error == WSAECONNRESET;
    }
    else
    {
        import core.stdc.errno : EINTR, errno;

        return errno == EINTR;
    }
}

version (unittest)
{
    import core.thread : Thread;
    import core.time : MonoTime;
    import log_core.stream_source : pollUntil, StreamSource;

    // A port of the loopback no socket has now (the system's choice, let go at once). A test of another process may
    // get it meanwhile: the transport tries again till it is let go, so wait for the link before sending
    private ushort freeUdpPort()
    {
        auto probe = new UdpSocket;
        scope (exit)
            probe.close();
        probe.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        return (cast(InternetAddress) probe.localAddress).port;
    }

    private void sendTo(ushort port, string datagram)
    {
        auto sender = new UdpSocket;
        scope (exit)
            sender.close();
        sender.sendTo(datagram, new InternetAddress("127.0.0.1", port));
    }

    // The tests listen on the loopback: a firewall asks nothing of a program that binds it
    private StreamSource listenOn(ushort port)
    {
        return new StreamSource(new UdpTransport(UdpEndpoint("127.0.0.1", port), 20));
    }

    private void waitForLink(StreamSource source, ByteSource.Link link)
    {
        const deadline = MonoTime.currTime + testWaitLimit;
        while (source.state.link != link)
        {
            assert(MonoTime.currTime < deadline, "the link doesn't come");
            Thread.sleep(2.msecs);
        }
    }
}

@("UdpTransport: the datagrams sent to the port are lines of the stream, the link is online")
unittest
{
    const port = freeUdpPort();
    auto source = listenOn(port);
    scope (exit)
        source.close();

    waitForLink(source, ByteSource.Link.online);
    sendTo(port, "one");
    sendTo(port, "two\n");
    pollUntil(source, 8);
    assert(cast(const(char)[]) source.data == "one\ntwo\n");
    assert(source.state.expectsMore);
}

@("UdpTransport: an empty datagram doesn't end the stream")
unittest
{
    const port = freeUdpPort();
    auto source = listenOn(port);
    scope (exit)
        source.close();

    waitForLink(source, ByteSource.Link.online);
    sendTo(port, "");
    sendTo(port, "a");
    pollUntil(source, 2);
    assert(cast(const(char)[]) source.data == "a\n");
    assert(source.state.expectsMore && source.state.link == ByteSource.Link.online);
}

@("UdpTransport: a port another socket holds is tried again, bound once it is let go")
unittest
{
    auto holder = new UdpSocket;
    holder.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    const port = (cast(InternetAddress) holder.localAddress).port;
    auto source = listenOn(port);
    scope (exit)
        source.close();

    Thread.sleep(60.msecs);
    assert(source.state.link == ByteSource.Link.retrying && source.state.expectsMore);
    holder.close();
    waitForLink(source, ByteSource.Link.online);
    sendTo(port, "came");
    pollUntil(source, 5);
    assert(cast(const(char)[]) source.data == "came\n");
}

@("UdpTransport: close() breaks the wait on a quiet port")
unittest
{
    auto source = listenOn(freeUdpPort());
    waitForLink(source, ByteSource.Link.online);

    source.close();
    // A thread its transport didn't wake is left after SpoolWriter.stopWait, the spool still open
    assert(!source.spoolOpen, "stop() wakes the wait: no slice is waited out");
    assert(source.state.ended);
}

@("UdpTransport: a retry delay of nothing is a millisecond")
unittest
{
    assert(new UdpTransport(UdpEndpoint("", 3490), 0)._pace.delay >= 1.msecs);
}
