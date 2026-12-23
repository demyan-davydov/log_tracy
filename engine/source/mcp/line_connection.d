//! The messages of an MCP connection as lines of JSON over a pair of streams, the way the
//! stdio transport frames them: readLines gives each line read to the session, LineOutput
//! (a MessageSink) writes each message as a line. Over files, not over stdin and stdout: the
//! MCP adapter gives it its copy of stdout (utils/stdio_divert), a test gives it pipes.
module mcp.line_connection;

import mcp.session : MessageSink;
import std.json : JSONValue;
import std.stdio : File;

//! @brief Reads the lines of `input` until its end and gives each to `receive`, without its
//! line end ("\n" or "\r\n"); empty lines are skipped. On one thread, in order. A read a
//! signal interrupts (EINTR: the GC of macOS suspending the thread does so) is read again:
//! the descriptor is read itself, not through the buffer of the C library, which gives up
//! there and loses what it had
//! @throws what reading `input` throws
void readLines(File input, scope void delegate(const(char)[] line) receive)
{
    import std.string : strip;

    ubyte[64 * 1024] chunk;
    char[] pending; // after the last line end
    for (;;)
    {
        const got = readSome(input, chunk[]);
        if (got == 0)
            break;
        pending ~= cast(const(char)[]) chunk[0 .. got];
        size_t start;
        foreach (i, c; pending)
            if (c == '\n')
            {
                const text = pending[start .. i].strip; // "\r" of "\r\n" too
                if (text.length)
                    receive(text);
                start = i + 1;
            }
        // What follows the last line end, moved to the front
        const rest = pending.length - start;
        foreach (i; 0 .. rest)
            pending[i] = pending[start + i];
        pending.length = rest;
        pending.assumeSafeAppend();
    }
    const last = pending.strip; // the last line needs no end
    if (last.length)
        receive(last);
}

// Reads what `input` has, at most `buffer`, waiting for some; 0 at its end
private size_t readSome(File input, ubyte[] buffer)
{
    version (Windows)
    {
        import core.sys.windows.windows : DWORD, ERROR_BROKEN_PIPE, GetLastError, ReadFile;
        import std.windows.syserror : WindowsException;

        DWORD got;
        if (!ReadFile(input.windowsHandle, buffer.ptr, cast(DWORD) buffer.length, &got, null))
        {
            if (GetLastError() == ERROR_BROKEN_PIPE)
                return 0; // the writer closed it
            throw new WindowsException(GetLastError(), "the input can't be read");
        }
        return got;
    }
    else
    {
        import core.stdc.errno : EINTR, errno;
        import core.sys.posix.unistd : read;
        import std.exception : ErrnoException;

        for (;;)
        {
            const got = read(input.fileno, buffer.ptr, buffer.length);
            if (got >= 0)
                return got;
            if (errno != EINTR)
                throw new ErrnoException("the input can't be read");
        }
    }
}

//! @brief Writes each message as a line of `output`, flushed: the messages of a session,
//! sent from any thread, one at a time. A write that fails ends the connection: `broken` is
//! called once, and the messages after it are dropped
final class LineOutput : MessageSink
{
    private File _output;
    private void delegate() nothrow _broken;
    private bool _isBroken;

    //! @param broken - called once the output can't be written any more; on the sending thread
    this(File output, void delegate() nothrow broken)
    {
        _output = output;
        _broken = broken;
    }

    void send(string message, const JSONValue request, bool answers)
    {
        bool broke;
        synchronized (this)
        {
            if (_isBroken)
                return;
            try
            {
                _output.rawWrite(message);
                _output.rawWrite("\n");
                _output.flush();
            }
            catch (Exception)
            {
                broke = _isBroken = true;
                // Closed now, its buffer dropped: else the finalizer would write it again
                // to a stream gone, at any later moment
                try
                    _output.close();
                catch (Exception)
                {
                }
            }
        }
        if (broke)
            _broken(); // apart from the lock: it may wake whoever ends the connection
    }
}

version (unittest)
{
    private string tempPath(string name)
    {
        import std.conv : to;
        import std.file : tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;

        return buildPath(tempDir, "line_connection_" ~ name ~ "_" ~ thisProcessID.to!string);
    }
}

@("readLines: each line without its end, \\r\\n too; empty lines skipped; until the end of the input")
unittest
{
    import std.process : pipe;

    auto p = pipe();
    p.writeEnd.write("{\"a\": 1}\r\n\n{\"b\": 2}\n  \n{\"c\": 3}");
    p.writeEnd.close();
    string[] lines;
    readLines(p.readEnd, (const(char)[] line) { lines ~= line.idup; });
    assert(lines == [`{"a": 1}`, `{"b": 2}`, `{"c": 3}`], "a line of spaces is empty too, the last needs no end");
}

@("readLines: a line that ends with a byte that is no UTF-8 is given as it is, the next ones too")
unittest
{
    import std.process : pipe;

    auto p = pipe();
    p.writeEnd.write("a\xFF\n\xFF\r\nb\n");
    p.writeEnd.close();
    string[] lines;
    readLines(p.readEnd, (const(char)[] line) { lines ~= line.idup; });
    assert(lines == ["a\xFF", "\xFF", "b"]);
}

@("readLines: a signal while it waits for a line loses nothing (the read ends with EINTR: the GC on macOS does so)")
unittest
{
    version (Posix)
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.sys.posix.pthread : pthread_kill, pthread_self, pthread_t;
        import core.sys.posix.signal : sigaction, sigaction_t, SIGUSR2;
        import core.thread : Thread;
        import core.time : msecs;
        import std.process : pipe;

        // A handler without SA_RESTART: the read it interrupts ends with EINTR
        static extern (C) void nothing(int) nothrow @nogc
        {
        }

        sigaction_t action, before;
        action.sa_handler = &nothing;
        sigaction(SIGUSR2, &action, &before);
        scope (exit)
            sigaction(SIGUSR2, &before, null);

        auto p = pipe();
        string[] lines;
        Exception failure;
        shared pthread_t readerThread;
        shared bool started;
        auto reader = new Thread({
            atomicStore(readerThread, cast(shared) pthread_self());
            atomicStore(started, true);
            try
                readLines(p.readEnd, (const(char)[] line) { lines ~= line.idup; });
            catch (Exception e)
                failure = e;
        });
        reader.start();
        while (!atomicLoad(started))
            Thread.sleep(1.msecs);
        foreach (i; 0 .. 5)
        {
            Thread.sleep(20.msecs); // it waits in its read now
            pthread_kill(cast(pthread_t) atomicLoad(readerThread), SIGUSR2);
        }
        p.writeEnd.writeln(`{"a": 1}`);
        p.writeEnd.close();
        reader.join();
        assert(failure is null, failure is null ? "" : failure.msg);
        assert(lines == [`{"a": 1}`], "the line after the signals");
    }
}

@("LineOutput: a line per message, whole, from several threads")
unittest
{
    import core.thread : Thread;
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : all, startsWith;
    import std.array : array;
    import std.conv : to;
    import std.file : readText, remove;
    import std.range : repeat;

    const path = tempPath("threads");
    auto file = File(path, "wb");
    scope (exit)
    {
        file.close(); // the output's copy too: Windows removes no file still open
        remove(path);
    }
    auto output = new LineOutput(file, () {});
    Thread[] threads;
    foreach (t; 0 .. 4)
        threads ~= new Thread({
            foreach (i; 0 .. 200)
                output.send(`{"jsonrpc": "2.0", "text": "` ~ 'x'.repeat(100 + i).array.to!string ~ `"}`, JSONValue(null), false);
        }).start();
    foreach (t; threads)
        t.join();
    const lines = readText(path).splitter('\n').array;
    assert(lines.length == 801 && lines[$ - 1] == "", "800 lines, each ended");
    assert(lines[0 .. $ - 1].all!(l => l.startsWith(`{"jsonrpc": "2.0", "text": "x`) && l[$ - 2 .. $] == `"}`),
        "no line mixed with another");
}

@("LineOutput: a write that fails ends the connection once, the later messages dropped")
unittest
{
    import std.process : pipe;

    version (Posix)
    {
        import core.sys.posix.signal : SIG_IGN, SIGPIPE, signal;

        auto before = signal(SIGPIPE, SIG_IGN); // as the MCP adapter does: a write fails instead
        scope (exit)
            signal(SIGPIPE, before);
    }
    auto p = pipe();
    int broken;
    auto output = new LineOutput(p.writeEnd, () nothrow { ++broken; });
    output.send(`{"id": 1}`, JSONValue(null), false);
    assert(broken == 0);
    p.readEnd.close(); // the client went away
    output.send(`{"id": 2}`, JSONValue(null), false);
    output.send(`{"id": 3}`, JSONValue(null), false);
    assert(broken == 1, "told once");
}
