//! httpCall: a request of HTTP/1.1 to a server of this machine (127.0.0.1) and its response,
//! one a connection (the server closes it after the response, as utils/http_server does): a
//! response of JSON or other content whole; one of events (text/event-stream) given event by
//! event as it comes. Without TLS, keep-alive or chunked bodies.
module utils.http_client;

import std.socket : Socket;
version (unittest) import utils.test_wait : testWaitLimit, waitUntil;

//! A response
struct HttpResponse
{
    int status;
    string[string] headers; /// by name in lower case
    string content; /// the body; empty for a response of events (they went to `event`)

    //! @returns the value of the header `name` (in lower case); null if it wasn't sent
    string header(string name) const pure nothrow @safe
    {
        const value = name in headers;
        return value ? *value : null;
    }
}

//! @brief Sends a request to `port` of 127.0.0.1 and reads its response
//! @param headers - name and value of each; Host, Content-Length and Connection are added
//! @param event - takes the data of each event of a response of events, as it comes (its
//!   `data:` lines joined by "\n"); null: they are dropped
//! @param opened - takes, once connected, what closes the connection from another thread: the call then ends with
//!   an HttpClientException, and the server sees its client gone. Called after the call ended, it does nothing.
//!   null: none
//! @throws HttpClientException if nobody answers on the port or the response is cut or
//!   malformed
HttpResponse httpCall(ushort port, string method, string path, const string[2][] headers,
    const(char)[] content, scope void delegate(const(char)[] data) event = null,
    scope void delegate(void delegate() nothrow abort) opened = null)
{
    import std.conv : ConvException, to;
    import std.format : format;
    import std.socket : InternetAddress, SocketException, SocketShutdown, TcpSocket;
    import std.string : indexOf, strip, toLower;

    TcpSocket socket;
    try
        socket = new TcpSocket(new InternetAddress("127.0.0.1", port));
    catch (SocketException e)
        throw new HttpClientException(format!"nobody answers on port %s: %s"(port, e.msg));
    auto connection = new Connection(socket);
    scope (exit)
        connection.close();
    if (opened !is null)
        opened(&connection.abort);

    auto head = format!"%s %s HTTP/1.1\r\nHost: 127.0.0.1:%s\r\nConnection: close\r\nContent-Length: %s\r\n"(
        method, path, port, content.length);
    foreach (header; headers)
        head ~= header[0] ~ ": " ~ header[1] ~ "\r\n";
    sendAll(socket, head ~ "\r\n");
    sendAll(socket, content);

    // The head
    char[] buffer;
    ptrdiff_t end;
    while ((end = buffer.indexOf("\r\n\r\n")) < 0)
        if (!receiveMore(socket, buffer))
            throw new HttpClientException("the response ended before its head");
    HttpResponse response;
    auto lines = buffer[0 .. end].idup;
    buffer = buffer[end + 4 .. $];
    const statusEnd = lines.indexOf("\r\n");
    const statusLine = statusEnd < 0 ? lines : lines[0 .. statusEnd];
    const parts = statusLine.indexOf(' ');
    try
    {
        if (parts < 0 || !statusLine.startsWithHttp)
            throw new ConvException("no status");
        auto rest = statusLine[parts + 1 .. $];
        const space = rest.indexOf(' ');
        response.status = (space < 0 ? rest : rest[0 .. space]).to!int;
    }
    catch (ConvException)
        throw new HttpClientException("not a status line of HTTP: " ~ statusLine);
    if (statusEnd >= 0)
        foreach (line; lineSplit(lines[statusEnd + 2 .. $]))
        {
            const colon = line.indexOf(':');
            if (colon > 0)
                response.headers[line[0 .. colon].strip.toLower] = line[colon + 1 .. $].strip;
        }

    if (response.header("content-type") == "text/event-stream")
    {
        // Events until the server closes the connection: each ends with an empty line
        for (;;)
        {
            ptrdiff_t eventEnd;
            while ((eventEnd = buffer.indexOf("\n\n")) >= 0)
            {
                const data = eventData(buffer[0 .. eventEnd]);
                buffer = buffer[eventEnd + 2 .. $];
                if (event !is null && data !is null)
                    event(data);
            }
            if (!receiveMore(socket, buffer))
                return response;
        }
    }
    const length = response.header("content-length");
    if (length is null)
    {
        while (receiveMore(socket, buffer))
        {
        }
    }
    else
    {
        size_t expected;
        try
            expected = length.to!size_t;
        catch (ConvException)
            throw new HttpClientException("a Content-Length that is no number: " ~ length);
        while (buffer.length < expected)
            if (!receiveMore(socket, buffer))
                throw new HttpClientException("the response ended before its body");
        buffer = buffer[0 .. expected];
    }
    response.content = buffer.idup;
    return response;
}

// The socket of a call and its end, apart from the call: an abort from another thread never reaches a socket closed
// meanwhile (its descriptor may be another's by then)
private final class Connection
{
    import core.sync.mutex : Mutex;

    private Socket _socket;
    private Mutex _lock;
    private bool _closed;

    this(Socket socket)
    {
        _socket = socket;
        _lock = new Mutex;
    }

    // The call reads its end: a read waiting gets the end at once
    void abort() nothrow
    {
        import std.socket : SocketShutdown;

        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        if (!_closed)
            _socket.shutdown(SocketShutdown.BOTH); // nothrow: an error is the end anyway
    }

    void close() nothrow
    {
        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        _closed = true;
        _socket.close();
    }
}

private bool startsWithHttp(const(char)[] line) pure nothrow @safe
{
    return line.length >= 5 && line[0 .. 5] == "HTTP/";
}

private auto lineSplit(string text)
{
    import std.algorithm.iteration : splitter;

    return text.splitter("\r\n");
}

// The data of an event: its `data:` lines joined by "\n"; null if it has none
private const(char)[] eventData(const(char)[] text)
{
    import std.algorithm.iteration : splitter;
    import std.string : chomp;

    const(char)[] data;
    bool any;
    foreach (line; text.splitter('\n'))
    {
        const plain = line.chomp("\r");
        if (plain.length >= 5 && plain[0 .. 5] == "data:")
        {
            auto value = plain[5 .. $];
            if (value.length && value[0] == ' ')
                value = value[1 .. $];
            data = any ? data ~ "\n" ~ value : value.dup;
            any = true;
        }
    }
    return any ? data : null;
}

private void sendAll(Socket socket, const(char)[] bytes)
{
    import utils.socket_io : sendAllThroughSignals;

    if (!sendAllThroughSignals(socket, bytes))
        throw new HttpClientException("the request couldn't be sent");
}

// Appends what the socket gives to `buffer`; false once the server closed the connection
private bool receiveMore(Socket socket, ref char[] buffer)
{
    import utils.socket_io : receiveThroughSignals;

    char[4096] chunk;
    const got = receiveThroughSignals(socket, chunk[]);
    if (got < 0)
        throw new HttpClientException("the response couldn't be read");
    if (got == 0)
        return false;
    buffer ~= chunk[0 .. got];
    return true;
}

//! The server couldn't be reached, or its response couldn't be read
class HttpClientException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

version (unittest)
{
    import utils.http_message : HttpReply, HttpRequest;
    import utils.http_server : HttpServer;

    // A server of `handler` on a free port, started
    private HttpServer serving(void delegate(ref const HttpRequest request, HttpReply reply) handler)
    {
        auto server = new HttpServer(0, handler);
        server.start();
        return server;
    }
}

@("httpCall: the request reaches the server; its response comes whole, the headers by name in lower case")
unittest
{
    string method, path, content, auth;
    auto server = serving((ref const HttpRequest request, HttpReply reply) {
        method = request.method;
        path = request.path;
        content = request.content;
        auth = request.header("authorization");
        reply.respond(200, [["Content-Type", "application/json"], ["Mcp-Session-Id", "s1"]], `{"ok": true}`);
    });
    scope (exit)
        server.stop();
    const response = httpCall(server.port, "POST", "/mcp", [["Authorization", "Bearer t"]], `{"a": 1}`);
    assert(response.status == 200 && response.content == `{"ok": true}`, response.content);
    assert(response.header("mcp-session-id") == "s1" && response.header("content-type") == "application/json");
    assert(method == "POST" && path == "/mcp" && content == `{"a": 1}` && auth == "Bearer t");

    const deleted = httpCall(server.port, "DELETE", "/mcp", null, null);
    assert(deleted.status == 200 && method == "DELETE" && content == "");
}

@("httpCall: a response of events is given event by event, as it comes")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs;

    shared bool firstTaken, takenThen;
    auto server = serving((ref const HttpRequest request, HttpReply reply) {
        reply.startEvents(null);
        reply.event(`{"progress": 1}`);
        // The second comes only once the client has the first: it isn't read at the end
        const deadline = MonoTime.currTime + testWaitLimit;
        while (!atomicLoad(firstTaken) && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        atomicStore(takenThen, atomicLoad(firstTaken));
        reply.event("{\"answer\":\n2}");
    });
    scope (exit)
        server.stop();
    string[] events;
    const response = httpCall(server.port, "POST", "/mcp", null, "{}", (const(char)[] data) {
        events ~= data.idup;
        atomicStore(firstTaken, true);
    });
    assert(response.status == 200 && response.header("content-type") == "text/event-stream");
    assert(events == [`{"progress": 1}`, "{\"answer\":\n2}"], events[0]);
    assert(atomicLoad(takenThen), "the first event reached the client before the response ended");
}

@("httpCall: nobody on the port is an HttpClientException")
unittest
{
    import std.exception : collectException;
    import std.socket : InternetAddress, TcpSocket;

    // Held, not listened at: a port let go may be given to a test of another process
    auto silent = new TcpSocket;
    scope (exit)
        silent.close();
    silent.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    const port = (cast(InternetAddress) silent.localAddress).port;
    assert(collectException!HttpClientException(httpCall(port, "POST", "/mcp", null, "{}")) !is null);
}

@("httpCall: aborted from another thread, the call ends with an HttpClientException and the server sees its client gone")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : MonoTime, msecs;
    import std.exception : collectException;

    shared bool reached, sawGone, served;
    auto server = serving((ref const HttpRequest request, HttpReply reply) {
        atomicStore(reached, true);
        const deadline = MonoTime.currTime + testWaitLimit;
        while (!reply.clientGone() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        atomicStore(sawGone, reply.clientGone());
        atomicStore(served, true);
    });
    scope (exit)
        server.stop();
    void delegate() nothrow abort;
    shared bool opened;
    HttpClientException failed;
    auto call = new Thread({
        failed = collectException!HttpClientException(httpCall(server.port, "POST", "/mcp", null, "{}", null,
            (void delegate() nothrow given) { abort = given; atomicStore(opened, true); }));
    });
    call.start();
    waitUntil(() => atomicLoad(reached), "the request sent"); // the call waits for its response
    assert(atomicLoad(opened));
    abort();
    call.join();
    assert(failed !is null, "the call ended without a response");
    waitUntil(() => atomicLoad(served), "the end of the request");
    assert(atomicLoad(sawGone));
    abort(); // after the call: nothing
}
