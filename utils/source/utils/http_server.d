//! HttpServer: a small HTTP/1.1 server for the clients of this machine. It listens on
//! 127.0.0.1 only, reads one request a connection (utils/http_message) on a thread of that
//! connection and gives it to the handler, which writes the response there and may take as
//! long as it needs (a response of events stays open until the handler returns). The
//! connection is closed after its response.
module utils.http_server;

import std.socket : Socket;
import utils.http_message : HttpReply, HttpRequest;

//! Serves a request: writes its response to `reply` before it returns. On the thread of the
//! connection: several run at once. What it throws is answered 500 (HttpException: its status)
alias HttpHandler = void delegate(ref const HttpRequest request, HttpReply reply);

//! @brief The server: made listening, it serves once started, until stopped
final class HttpServer
{
    import core.thread : Thread;

    private Socket _listener;
    private ushort _port;
    private HttpHandler _handler;
    private void delegate(string line) nothrow _log;
    private Thread _accepting;
    private shared bool _stopping;

    //! @brief Listens on 127.0.0.1
    //! @param port - 0: any free one (port() tells which)
    //! @param log - takes a line on a connection that failed; null: none
    //! @throws SocketException if the port can't be listened on (taken)
    this(ushort port, HttpHandler handler, void delegate(string line) nothrow log = null)
    {
        import std.socket : InternetAddress, SocketOption, SocketOptionLevel, TcpSocket;

        _handler = handler;
        _log = log;
        _listener = new TcpSocket;
        scope (failure)
            _listener.close();
        version (Posix) // a port of a server just stopped is taken again at once
            _listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        _listener.bind(new InternetAddress("127.0.0.1", port));
        _listener.listen(64);
        _port = (cast(InternetAddress) _listener.localAddress).port;
    }

    //! @returns the port it listens on
    ushort port() const pure nothrow @nogc
    {
        return _port;
    }

    //! @brief Starts taking connections, on a thread of its own; once
    void start()
    {
        _accepting = new Thread(&accept);
        _accepting.isDaemon = true;
        _accepting.start();
    }

    //! @brief Stops taking connections and closes the port. The requests being served go on
    //! (their threads don't keep the process: whoever stops the server ends what they wait for)
    void stop()
    {
        import core.atomic : atomicStore;

        atomicStore(_stopping, true);
        if (_accepting !is null)
            _accepting.join();
        _listener.close();
    }

    private void accept()
    {
        import core.atomic : atomicLoad;
        import core.time : msecs;
        import std.socket : SocketException, SocketSet;

        auto ready = new SocketSet;
        bool failing; // said already
        while (!atomicLoad(_stopping))
        {
            // Waits a little at a time: closing a listener doesn't wake an accept everywhere
            ready.reset();
            ready.add(_listener);
            if (Socket.select(ready, null, null, 50.msecs) <= 0)
                continue;
            Socket connection;
            try
                connection = _listener.accept();
            catch (SocketException e)
            {
                // Out of file descriptors, it stays ready: tried again a little later
                if (!failing)
                    say("a connection can't be taken: " ~ e.msg);
                failing = true;
                Thread.sleep(50.msecs);
                continue;
            }
            failing = false;
            serveApart(connection);
        }
    }

    // A thread serving `connection`. A function of its own: a closure in the loop above would
    // share its variable among the iterations, and a thread started late would serve the next
    // connection instead
    private void serveApart(Socket connection)
    {
        auto thread = new Thread(() { serve(connection); });
        thread.isDaemon = true;
        thread.start();
    }

    // One connection: its request read, served, the connection closed
    private void serve(Socket connection) nothrow
    {
        import core.time : seconds;
        import std.socket : SocketOption, SocketOptionLevel, SocketShutdown;
        import utils.http_message : continueHead, HttpException, readRequest;
        import utils.socket_io : receiveThroughSignals;

        SocketReply reply;
        try
        {
            scope (exit)
                connection.close();
            connection.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, true); // an event goes at once
            connection.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 30.seconds); // a client that sends nothing
            noSigpipe(connection);
            reply = new SocketReply(connection);
            try
            {
                HttpRequest request;
                const got = readRequest((ubyte[] buffer) {
                    const n = receiveThroughSignals(connection, buffer);
                    return n <= 0 ? 0 : cast(size_t) n; // an error or a timeout: the request ended
                }, request, () { reply.sendAll(continueHead); });
                if (!got)
                    return;
                _handler(request, reply);
                if (!reply.written)
                    reply.respond(500, plain, "the request was given no response");
            }
            catch (HttpException e)
            {
                if (!reply.written)
                    reply.respond(e.status, plain, e.msg);
            }
            catch (Exception e) // a bug of the handler, or the client gone in the middle of its response
            {
                say("a request failed: " ~ e.msg);
                if (!reply.written)
                    reply.respond(500, plain, "Internal error of the server: " ~ e.msg);
            }
            connection.shutdown(SocketShutdown.BOTH);
        }
        catch (Exception e) // the client is gone
            say("a connection failed: " ~ e.msg);
    }

    private void say(string line) nothrow
    {
        if (_log !is null)
            _log(line);
    }
}

private immutable string[2][] plain = [["Content-Type", "text/plain; charset=utf-8"]];

// A write to a connection the client closed fails; it never raises SIGPIPE
private void noSigpipe(Socket connection)
{
    version (OSX)
    {
        import std.socket : SocketOption, SocketOptionLevel;

        enum SO_NOSIGPIPE = 0x1022; // of <sys/socket.h> of macOS: druntime doesn't declare it
        connection.setOption(SocketOptionLevel.SOCKET, cast(SocketOption) SO_NOSIGPIPE, true);
    }
    // Linux: std.socket sends with MSG_NOSIGNAL. Windows has no SIGPIPE
}

// The response of a connection
private final class SocketReply : HttpReply
{
    private Socket _connection;
    bool written; // a response was started

    this(Socket connection)
    {
        _connection = connection;
    }

    void respond(int status, const string[2][] headers, const(char)[] content)
    {
        import std.conv : to;
        import utils.http_message : responseHead;

        written = true;
        const string[2][] ending = [["Content-Length", content.length.to!string], ["Connection", "close"]];
        sendAll(responseHead(status, headers ~ ending));
        sendAll(content);
    }

    void startEvents(const string[2][] headers)
    {
        import utils.http_message : responseHead;

        written = true;
        const string[2][] ending = [["Content-Type", "text/event-stream"], ["Cache-Control", "no-cache"],
            ["Connection", "close"]];
        sendAll(responseHead(200, headers ~ ending));
    }

    void event(const(char)[] data)
    {
        import utils.http_message : eventText;

        sendAll(eventText(data));
    }

    bool clientGone()
    {
        import utils.socket_io : peerClosed;

        return peerClosed(_connection);
    }

    // Sends all of `text`; throws if the client is gone
    void sendAll(const(char)[] text)
    {
        import utils.socket_io : sendAllThroughSignals;

        if (!sendAllThroughSignals(_connection, text))
            throw new Exception("the client closed the connection");
    }
}

version (unittest)
{
    // Sends `request` to the server of `port` and returns all it answers until it closes
    private string exchange(ushort port, string request)
    {
        import std.socket : InternetAddress, TcpSocket;

        auto client = new TcpSocket(new InternetAddress("127.0.0.1", port));
        scope (exit)
            client.close();
        client.send(request);
        string answer;
        ubyte[1024] buffer;
        for (;;)
        {
            const n = client.receive(buffer[]);
            if (n <= 0)
                return answer;
            answer ~= cast(string) buffer[0 .. n].idup;
        }
    }
}

@("HttpServer: a request is read, served and answered whole or as events; the connection closes after it")
unittest
{
    import std.algorithm.searching : canFind, endsWith, startsWith;
    import utils.http_message : HttpException;

    auto server = new HttpServer(0, (ref const HttpRequest request, HttpReply reply) {
        if (request.path == "/events")
        {
            reply.startEvents([["Mcp-Session-Id", "s1"]]);
            reply.event("one");
            reply.event("two");
        }
        else if (request.path == "/refused")
            throw new HttpException(403, "not for you");
        else if (request.path == "/broken")
            throw new Exception("a bug");
        else if (request.path == "/silent")
        {
        }
        else
            reply.respond(200, [["Content-Type", "application/json"]], request.method ~ " " ~ request.content);
    });
    assert(server.port != 0);
    server.start();
    scope (exit)
        server.stop();

    const whole = exchange(server.port, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 5\r\n\r\nhello");
    assert(whole == "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 10\r\n"
        ~ "Connection: close\r\n\r\nPOST hello", whole);
    const events = exchange(server.port, "GET /events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    assert(events.startsWith("HTTP/1.1 200 OK\r\nMcp-Session-Id: s1\r\nContent-Type: text/event-stream\r\n"), events);
    assert(events.endsWith("\r\n\r\nevent: message\ndata: one\n\nevent: message\ndata: two\n\n"), events);

    assert(exchange(server.port, "GET /refused HTTP/1.1\r\n\r\n").startsWith("HTTP/1.1 403 Forbidden\r\n"));
    assert(exchange(server.port, "GET /refused HTTP/1.1\r\n\r\n").endsWith("\r\n\r\nnot for you"));
    assert(exchange(server.port, "GET /broken HTTP/1.1\r\n\r\n").startsWith("HTTP/1.1 500 "));
    assert(exchange(server.port, "GET /silent HTTP/1.1\r\n\r\n").startsWith("HTTP/1.1 500 "));
    assert(exchange(server.port, "POST / HTTP/1.1\r\n\r\n").startsWith("HTTP/1.1 411 "), "a request that can't be read");
    const go = exchange(server.port, "POST / HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 0\r\n\r\n");
    assert(go.startsWith("HTTP/1.1 200 OK"), "no body to wait for: no go-ahead");
}

@("HttpServer: requests are served at once, each on its connection; stopped, the port is free again")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs;
    import std.algorithm.searching : endsWith;
    import std.exception : assertThrown;
    import std.socket : InternetAddress, SocketException, TcpSocket;

    shared bool release, held;
    auto server = new HttpServer(0, (ref const HttpRequest request, HttpReply reply) {
        if (request.path == "/held")
        {
            atomicStore(held, true);
            while (!atomicLoad(release))
                Thread.sleep(1.msecs);
        }
        reply.respond(200, null, request.path);
    });
    server.start();
    const port = server.port;
    string slow;
    auto waiting = new Thread({ slow = exchange(port, "GET /held HTTP/1.1\r\n\r\n"); });
    waiting.start();
    while (!atomicLoad(held))
        Thread.sleep(1.msecs);
    assert(exchange(port, "GET /fast HTTP/1.1\r\n\r\n").endsWith("/fast"), "served while the other waits");
    atomicStore(release, true);
    waiting.join();
    assert(slow.endsWith("/held"));

    server.stop();
    assertThrown!SocketException(new TcpSocket(new InternetAddress("127.0.0.1", port)));
    auto again = new HttpServer(port, (ref const HttpRequest request, HttpReply reply) {});
    again.stop();
}

@("HttpServer: a handler sees that its client closed the connection, not before")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs, seconds;
    import std.socket : InternetAddress, TcpSocket;

    shared bool goneAtFirst = true, looked, goneLater, served;
    auto server = new HttpServer(0, (ref const HttpRequest request, HttpReply reply) {
        atomicStore(goneAtFirst, reply.clientGone());
        atomicStore(looked, true);
        const deadline = MonoTime.currTime + 3.seconds;
        while (!reply.clientGone() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        atomicStore(goneLater, reply.clientGone());
        atomicStore(served, true);
    });
    server.start();
    scope (exit)
        server.stop();
    auto client = new TcpSocket(new InternetAddress("127.0.0.1", server.port));
    client.send("POST /mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\nhi");
    const deadline = MonoTime.currTime + 5.seconds;
    while (!atomicLoad(looked) && MonoTime.currTime < deadline) // the handler looks while the client waits
        Thread.sleep(1.msecs);
    client.close();
    while (!atomicLoad(served) && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(!atomicLoad(goneAtFirst), "the client waits for its answer");
    assert(atomicLoad(goneLater), "the client went away");
}

@("HttpServer: connections taken one right after another are each served on their own")
unittest
{
    import core.time : seconds;
    import std.algorithm.searching : canFind;
    import std.conv : to;
    import std.socket : InternetAddress, SocketOption, SocketOptionLevel, TcpSocket;

    auto server = new HttpServer(0, (ref const HttpRequest request, HttpReply reply) {
        reply.respond(200, null, request.path);
    });
    scope (exit)
        server.stop();
    // Connected before the server takes any: it takes them in a row
    TcpSocket[] clients;
    foreach (i; 0 .. 8)
    {
        auto client = new TcpSocket(new InternetAddress("127.0.0.1", server.port));
        client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 3.seconds);
        clients ~= client;
    }
    server.start();
    foreach (i, client; clients)
        client.send("GET /c" ~ i.to!string ~ " HTTP/1.1\r\nHost: localhost\r\n\r\n");
    foreach (i, client; clients)
    {
        scope (exit)
            client.close();
        string answer;
        ubyte[1024] buffer;
        for (;;)
        {
            const n = client.receive(buffer[]);
            if (n <= 0)
                break;
            answer ~= cast(string) buffer[0 .. n].idup;
        }
        assert(answer.canFind("/c" ~ i.to!string), "connection " ~ i.to!string ~ " answered: " ~ answer);
    }
}

@("HttpServer: out of file descriptors, it waits and says so once; with some again, it serves")
unittest
{
    version (Posix)
    {
        import core.atomic : atomicLoad, atomicOp;
        import core.sys.posix.sys.resource : getrlimit, rlimit, RLIMIT_NOFILE, setrlimit;
        import core.thread : Thread;
        import core.time : msecs;
        import std.algorithm.searching : endsWith;
        import std.socket : InternetAddress, TcpSocket;

        shared int said;
        auto server = new HttpServer(0, (ref const HttpRequest request, HttpReply reply) {
            reply.respond(200, null, "served");
        }, (string line) nothrow { atomicOp!"+="(said, 1); });
        scope (exit)
            server.stop();
        // Several: macOS drops the connection it had no descriptor for, Linux keeps it waiting
        TcpSocket[] clients;
        foreach (i; 0 .. 3)
            clients ~= new TcpSocket(new InternetAddress("127.0.0.1", server.port));
        scope (exit)
            foreach (client; clients)
                client.close();

        rlimit before;
        getrlimit(RLIMIT_NOFILE, &before);
        auto none = before;
        none.rlim_cur = 1; // no new descriptor; the ones open go on
        setrlimit(RLIMIT_NOFILE, &none);
        {
            scope (exit)
                setrlimit(RLIMIT_NOFILE, &before);
            server.start();
            Thread.sleep(300.msecs);
        }
        assert(atomicLoad(said) == 1, "said once, not each time it tried");
        assert(exchange(server.port, "GET / HTTP/1.1\r\n\r\n").endsWith("served"));
    }
}
