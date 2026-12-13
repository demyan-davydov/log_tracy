//! Reads and writes of a blocking socket that a signal doesn't end: one broken by it (EINTR) is
//! done again. The GC of D stops the threads by signals, and on macOS a read may end with EINTR
//! then, SA_RESTART or not (as in mcp/line_connection). Also whether the peer closed the
//! connection, without waiting and without taking anything from it (peerClosed).
module utils.socket_io;

import std.socket : Socket;

//! @returns what Socket.receive gives: bytes read, 0 at the end, Socket.ERROR for an error
//!   (a timeout too) but a signal's
ptrdiff_t receiveThroughSignals(Socket socket, scope void[] buffer)
{
    for (;;)
    {
        const got = socket.receive(buffer);
        if (got != Socket.ERROR || !brokenBySignal())
            return got;
    }
}

//! @brief Sends all of `bytes`
//! @returns false if the other side is gone
bool sendAllThroughSignals(Socket socket, scope const(void)[] bytes)
{
    while (bytes.length)
    {
        const sent = socket.send(bytes);
        if (sent == Socket.ERROR && brokenBySignal())
            continue;
        if (sent <= 0)
            return false;
        bytes = bytes[sent .. $];
    }
    return true;
}

//! @returns true if the other side of `socket` closed it (or reset it): what is read is its end. Waits for nothing.
//! For a connection whose request was read whole: bytes still to read count as not closed, they are not taken
bool peerClosed(Socket socket)
{
    import core.time : Duration;
    import std.socket : SocketFlags, SocketSet;

    auto readable = new SocketSet(1);
    readable.add(socket);
    if (Socket.select(readable, null, null, Duration.zero) <= 0) // nothing to read, or a signal: open
        return false;
    ubyte[1] next;
    const got = socket.receive(next[], SocketFlags.PEEK); // readable: it doesn't wait
    return got == 0 || (got == Socket.ERROR && !brokenBySignal());
}

// Whether the error of the last call of a socket is a signal's
private bool brokenBySignal() nothrow @nogc
{
    version (Windows)
        return false;
    else
    {
        import core.stdc.errno : EINTR, errno;

        return errno == EINTR;
    }
}

@("receiveThroughSignals, sendAllThroughSignals: a signal while they wait loses nothing")
unittest
{
    version (Posix)
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.sys.posix.pthread : pthread_kill, pthread_self, pthread_t;
        import core.sys.posix.signal : sigaction, sigaction_t, SIGUSR2;
        import core.thread : Thread;
        import core.time : msecs;
        import std.socket : socketPair;

        // A handler without SA_RESTART: the call it interrupts ends with EINTR
        static extern (C) void nothing(int) nothrow @nogc
        {
        }

        sigaction_t action, before;
        action.sa_handler = &nothing;
        sigaction(SIGUSR2, &action, &before);
        scope (exit)
            sigaction(SIGUSR2, &before, null);

        // `work` on a thread signalled while it waits, then `unblock` here; its end is waited for
        void signalled(void delegate() work, void delegate() unblock)
        {
            shared pthread_t id;
            shared bool started;
            auto thread = new Thread({
                atomicStore(id, cast(shared) pthread_self());
                atomicStore(started, true);
                work();
            });
            thread.start();
            while (!atomicLoad(started))
                Thread.sleep(1.msecs);
            foreach (i; 0 .. 5)
            {
                Thread.sleep(10.msecs); // it waits now
                pthread_kill(cast(pthread_t) atomicLoad(id), SIGUSR2);
            }
            unblock();
            thread.join();
        }

        auto pair = socketPair();
        scope (exit)
            foreach (socket; pair)
                socket.close();
        char[8] buffer;
        ptrdiff_t got;
        signalled({ got = receiveThroughSignals(pair[0], buffer[]); }, { pair[1].send("ab"); });
        assert(got == 2 && buffer[0 .. 2] == "ab");

        auto much = new ubyte[](8 << 20); // more than the buffers of the pair take
        bool sent;
        size_t taken;
        signalled({ sent = sendAllThroughSignals(pair[0], much); }, {
            auto chunk = new ubyte[](1 << 16);
            while (taken < much.length)
            {
                const n = pair[1].receive(chunk);
                if (n <= 0)
                    break;
                taken += n;
            }
        });
        assert(sent && taken == much.length);
    }
}

@("peerClosed: false while the other side is open, data unread or not; true once it closed")
unittest
{
    import std.socket : socketPair;

    auto pair = socketPair();
    scope (exit)
        pair[0].close();
    assert(!peerClosed(pair[0]), "open, nothing to read");
    pair[1].send("x");
    assert(!peerClosed(pair[0]), "open, a byte to read");
    char[1] buffer;
    assert(pair[0].receive(buffer[]) == 1, "the byte is still there: peerClosed takes nothing");
    pair[1].close();
    assert(peerClosed(pair[0]));
}
