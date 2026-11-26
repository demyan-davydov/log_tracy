//! StreamSource: the bytes of a stream (UART, TCP) spooled to a file and read as a growing file.
module log_core.stream_source;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.thread : Thread;
import log_core.byte_source : ByteSource, PolledSource;
import log_core.transport : Transport;
import std.algorithm : min;
import std.conv : octal;
import std.file : fileRemove = remove;
import std.stdio : File;
import utils.mapped_file : Growth, MappedFile;

//! The spool of a stream: made anew, for its owner only and not through a link
private File openSpool(string path)
{
    version (Posix)
    {
        import core.sys.posix.fcntl : O_CREAT, O_NOFOLLOW, O_TRUNC, O_WRONLY, open;
        import std.exception : errnoEnforce;
        import std.string : toStringz;

        const fd = open(path.toStringz, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, octal!600);
        errnoEnforce(fd != -1, "Can't make the spool " ~ path);
        File spool;
        spool.fdopen(fd, "wb");
        return spool;
    }
    else
        return File(path, "wb");
}

//! @brief The thread that takes the bytes of a transport into the spool file: all the state of
//! the writing side of a StreamSource, which the reader sees only through written() and done()
final class SpoolWriter
{
    //! What the thread takes from the transport at once
    private enum size_t chunkSize = 64 << 10;

    private Transport _transport;
    private string _path;
    private File _spool; // written by the thread only
    private Thread _thread;
    private shared size_t _written; // the bytes in the spool file, counted by the thread
    private shared bool _done; // the thread is finished: _written is final

    //! @param path - the file the bytes are spooled to, made anew
    //! @throws Exception if the spool can't be made
    this(Transport transport, string path)
    {
        _transport = transport;
        _path = path;
        _spool = openSpool(path);
    }

    //! Starts the thread. Once
    void start()
    {
        _thread = new Thread(&run);
        _thread.isDaemon = true;
        _thread.start();
    }

    //! The bytes in the file, all of them flushed: the file holds at least so many
    size_t written() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(_written);
    }

    //! The thread is finished, whatever ended it: written() is final. Read it before written()
    bool done() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(_done);
    }

    //! Stops the transport, waits for the thread and closes the file: it has no more bytes to
    //! come. Idempotent
    void stop() nothrow
    {
        _transport.stop();
        try
        {
            if (_thread !is null)
                _thread.join(false);
        }
        catch (Throwable)
        {
        }
        try
            _spool.close();
        catch (Exception)
        {
        }
    }

    //! Removes the file (not while it is open or mapped on Windows). Idempotent
    void remove() nothrow
    {
        try
            fileRemove(_path);
        catch (Exception)
        {
        }
    }

    //! The thread: the bytes of the transport into the spool, until it is closed for good. A
    //! spool that can't be written ends the stream as a connection lost for good does
    private void run()
    {
        // Whatever ends the thread, the stream is ended: nobody would tell it otherwise
        scope (exit)
            atomicStore!(MemoryOrder.rel)(_done, true);
        try
        {
            auto buffer = new ubyte[chunkSize];
            for (;;)
            {
                const n = _transport.read(buffer);
                if (n == 0)
                    break;
                _spool.rawWrite(buffer[0 .. n]);
                _spool.flush(); // the mapping sees the page cache, not the buffer of stdio
                atomicStore!(MemoryOrder.rel)(_written, _written + n);
            }
        }
        catch (Throwable)
        {
        }
    }
}

//! @brief A stream read as a growing file: a SpoolWriter takes the bytes of the transport into a
//! spool file on disk, and the reader sees the file through the same mapping as FileSource. A
//! stream is never read from the memory of the thread: what the reader took stays where it is.
//! The source has no timers: its holder polls it (PolledSource) and stops it (close()).
final class StreamSource : ByteSource, PolledSource
{
    private Transport _transport;
    private SpoolWriter _writer;
    private MappedFile _file; // the spool as the reader sees it: polled from one thread
    private size_t _tailAtClose; // what state() tells after close(): the tail never gets smaller
    private bool _shut;
    private bool _stalled; // the mapping can never follow the spool (it has no room to grow)
    private bool _truncated;

    //! @param spoolPath - the file the bytes are spooled to, made anew; the source removes it
    //! on close()
    //! @throws Exception if the spool can't be made
    this(Transport transport, string spoolPath)
    {
        _transport = transport;
        _writer = new SpoolWriter(transport, spoolPath);
        scope (failure)
        {
            _writer.stop(); // closes the file first: Windows doesn't remove a file that is open
            _writer.remove();
        }
        _file = MappedFile(spoolPath);
        _writer.start();
    }

    ~this()
    {
        // The thread holds its writer while it runs: this runs once it is done. A source nobody
        // closed leaves its spool on disk, and only the mapping is released here
        _file.close();
    }

    override const(ubyte)[] data() const pure nothrow @nogc
    {
        return _file.data;
    }

    override State state() const nothrow @nogc
    {
        // In this order: once the thread is seen done, its count is final
        const done = _writer.done;
        const written = _writer.written;
        const mapped = _file.data.length;
        // A source that was closed has no bytes to wait for, and keeps the tail it had
        if (_shut)
            return State(_tailAtClose, Flow.ended, Link.disconnected);
        // The bytes counted only: the file may hold more (a write that failed halfway), and
        // the mapping may have taken them in before the thread counted them
        const tail = min(mapped, written);
        // Ended only with the last bytes taken in: a reader that took the state lets a record cut
        // by its end out, so it must have every byte. A mapping that can never follow the spool
        // won't: what it has is all the reader gets
        const ended = done && (mapped >= written || _stalled);
        return State(tail, ended ? Flow.ended : Flow.expectsMore,
            done ? Link.disconnected : _transport.link, _file.lost || _stalled);
    }

    //! Takes the bytes the thread has spooled since the last poll
    override void poll()
    {
        // What the file holds at least: counted before it is mapped
        const written = _writer.written;
        const growth = _file.grow();
        if (growth == Growth.shrank)
            _truncated = true;
        else if (growth == Growth.none && _file.data.length < written)
        {
            // The file has the bytes and the mapping doesn't take them. A failure that may pass
            // (a map that failed once) is tried again by the next poll; the room used up, or
            // never there, is for good
            if (_file.room == 0 || _file.data.length >= _file.room)
                _stalled = true;
        }
    }

    override bool truncated() const nothrow @nogc
    {
        return _truncated;
    }

    //! Stops the transport and the thread, releases the bytes and removes the spool. Idempotent.
    //! It waits for the thread: it is called by the holder once no pass reads data() (what it
    //! gave is gone), and never from a finalizer. Without it the thread and the spool stay
    override void close() nothrow
    {
        import core.memory : GC;

        // A collection can't wait for a thread: the source is leaked, its spool is cleaned at
        // the next start. A holder closes its source itself
        if (_shut || GC.inFinalizer)
            return;
        _tailAtClose = state().tail;
        _shut = true;
        _writer.stop();
        _file.close();
        _writer.remove();
    }
}

version (unittest)
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;
    import core.time : msecs, seconds, MonoTime;

    //! A transport a test drives by hand (the tests of the index use it too)
    final class FakeTransport : Transport
    {
        private Mutex _mutex;
        private Condition _wake;
        private ubyte[] _queue;
        private bool _closed;
        private bool _broken;
        private shared int _link = cast(int) ByteSource.Link.online;

        this()
        {
            _mutex = new Mutex;
            _wake = new Condition(_mutex);
        }

        override size_t read(ubyte[] buffer)
        {
            synchronized (_mutex)
            {
                while (_queue.length == 0 && !_closed && !_broken)
                    _wake.wait();
                if (_broken)
                    throw new Error("the transport broke");
                if (_queue.length == 0)
                    return 0;
                const n = min(buffer.length, _queue.length);
                buffer[0 .. n] = _queue[0 .. n];
                _queue = _queue[n .. $];
                return n;
            }
        }

        override ByteSource.Link link() const nothrow @nogc
        {
            return cast(ByteSource.Link) atomicLoad(_link);
        }

        override void stop() nothrow
        {
            end();
        }

        //! The connection brings bytes
        void feed(const(char)[] text)
        {
            synchronized (_mutex)
            {
                _queue ~= cast(const(ubyte)[]) text;
                _wake.notifyAll();
            }
        }

        //! The next read throws an Error, as a transport with a bug would
        void breakDown()
        {
            synchronized (_mutex)
            {
                _broken = true;
                _wake.notifyAll();
            }
        }

        void setLink(ByteSource.Link link)
        {
            atomicStore(_link, cast(int) link);
        }

        //! The connection is gone for good
        void end() nothrow
        {
            try
            {
                synchronized (_mutex)
                {
                    _closed = true;
                    _wake.notifyAll();
                }
            }
            catch (Exception)
            {
            }
            atomicStore(_link, cast(int) ByteSource.Link.disconnected);
        }
    }

    string spoolPathOf(string name)
    {
        import std.path : buildPath;
        import std.file : tempDir;

        import std.conv : to;
        import std.process : thisProcessID;

        // The pid: two runs of the tests at once (two worktrees) don't share a spool
        return buildPath(tempDir(), "stream_source_" ~ thisProcessID.to!string ~ "_" ~ name ~ ".spool");
    }

    //! Polls until the source has `length` bytes: the thread of the source takes its time
    void pollUntil(StreamSource source, size_t length)
    {
        const deadline = MonoTime.currTime + 5.seconds;
        while (source.state.tail < length)
        {
            assert(MonoTime.currTime < deadline, "the source didn't get its bytes");
            source.poll();
            Thread.sleep(1.msecs);
        }
    }
}

@("StreamSource: the bytes of the transport are read after a poll, the stream expects more")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport, spoolPathOf("bytes"));
    scope (exit)
        source.close();

    transport.feed("one\n");
    pollUntil(source, 4);
    auto state = source.state;
    assert(cast(const(char)[]) source.data == "one\n");
    assert(state.tail == 4 && state.expectsMore && state.link == ByteSource.Link.online);
    assert(!state.unreadable && !source.truncated);

    transport.feed("two\n");
    pollUntil(source, 8);
    assert(cast(const(char)[]) source.data == "one\ntwo\n", "the bytes of before stay in place");
    assert(source.state.tail == 8);
}

@("StreamSource.state: a connection being tried again keeps what was read and expects more")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport, spoolPathOf("retrying"));
    scope (exit)
        source.close();

    transport.feed("one\n");
    pollUntil(source, 4);
    transport.setLink(ByteSource.Link.retrying);
    auto state = source.state;
    assert(state.link == ByteSource.Link.retrying && state.expectsMore, "bytes may come");
    assert(state.tail == 4 && !state.unreadable);

    transport.setLink(ByteSource.Link.online);
    transport.feed("two\n");
    pollUntil(source, 8);
    assert(source.state.link == ByteSource.Link.online);
}

@("StreamSource.state: a stream closed for good ends, but only once its last bytes are in")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport, spoolPathOf("ended"));
    scope (exit)
        source.close();

    transport.feed("one\ntwo");
    transport.end();
    const deadline = MonoTime.currTime + 5.seconds;
    while (!source.state.ended)
    {
        const state = source.state;
        assert(state.tail <= source.data.length, "a state tells of the bytes the reader has");
        assert(MonoTime.currTime < deadline, "the stream didn't end");
        source.poll();
        Thread.sleep(1.msecs);
    }
    const state = source.state;
    assert(state.tail == 7, "ended with the last bytes in, or a cut record would be let out early");
    assert(state.link == ByteSource.Link.disconnected && !state.unreadable);
    assert(cast(const(char)[]) source.data == "one\ntwo", "what a stream gave stays readable");
}

@("StreamSource.close: stops a transport that waits and removes the spool")
unittest
{
    import std.file : exists;

    auto transport = new FakeTransport;
    const path = spoolPathOf("close");
    auto source = new StreamSource(transport, path);
    scope (exit)
        source.close(); // idempotent: a failed assert below doesn't leave the thread and the spool
    transport.feed("one\n");
    pollUntil(source, 4);
    assert(exists(path));

    source.close();
    assert(source.data.length == 0, "data() is empty after close");
    assert(source.state.ended, "closed: no byte will come, though the mapping is gone");
    assert(source.state.tail == 4, "the tail never gets smaller, a closed source keeps the last one");
    assert(!exists(path), "the spool is the source's: it goes with it");
    source.close(); // idempotent
}

@("StreamSource.state: a transport that fails with an Error ends the stream")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport, spoolPathOf("broken"));
    scope (exit)
        source.close();

    transport.feed("one\n");
    pollUntil(source, 4);
    transport.breakDown();
    const deadline = MonoTime.currTime + 5.seconds;
    while (!source.state.ended)
    {
        assert(MonoTime.currTime < deadline, "a thread dead of an Error left the stream waiting for more");
        source.poll();
        Thread.sleep(1.msecs);
    }
    assert(cast(const(char)[]) source.data == "one\n");
}

@("SpoolWriter: the bytes it spooled are counted, it is done once the transport ends, the file has them")
unittest
{
    import std.file : readText;

    auto transport = new FakeTransport;
    const path = spoolPathOf("writer");
    auto writer = new SpoolWriter(transport, path);
    writer.start();
    scope (exit)
    {
        writer.stop();
        writer.remove();
    }

    transport.feed("one\n");
    const deadline = MonoTime.currTime + 5.seconds;
    while (writer.written < 4)
    {
        assert(MonoTime.currTime < deadline, "the writer didn't take the bytes");
        Thread.sleep(1.msecs);
    }
    assert(!writer.done, "the transport is still there");

    transport.end();
    while (!writer.done)
    {
        assert(MonoTime.currTime < deadline, "the writer didn't end");
        Thread.sleep(1.msecs);
    }
    assert(writer.written == 4);
    writer.stop();
    assert(readText(path) == "one\n");
}
