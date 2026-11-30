//! StreamSource: the bytes of a stream (UART, TCP, UDP) spooled to a file and read as a growing file.
module log_core.stream_source;

import core.atomic : atomicLoad, atomicStore, cas, MemoryOrder;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import log_core.byte_source : ByteSource, PolledSource, RingSource;
import log_core.transport : Transport;
import std.algorithm : min;
import utils.anon_file : AnonFile, AnonFileException;
import utils.mapped_file : FileHandle, Growth, MappedFile;
import utils.ui_text : UiTextException, uiText;

//! How the bytes are written into the spool: AnonFile.writeAt (a test gives one that fails)
package alias SpoolWrite = void delegate(ref AnonFile file, ulong offset, const(ubyte)[] bytes);

//! @brief The folder the spools are made in (AnonFile), a place on a disk: a stream has no end
//! and no size limit, and the temp folder of some Linux systems is memory (tmpfs). The temp folder
//! of the user (macOS and Windows have it on a disk, one for each user); on Linux `/var/tmp`, which
//! is meant for the big and the long-lived and is a disk, unless TMPDIR names a folder
private string spoolFolder()
{
    import std.file : exists, isDir, tempDir;
    import std.process : environment;

    bool linux;
    version (linux)
        linux = true;
    return spoolFolderOf(linux, environment.get("TMPDIR", ""), f => exists(f) && isDir(f), tempDir());
}

//! spoolFolder() of a system: @param systemTemp - what the system calls its temp folder
private string spoolFolderOf(bool linux, string tmpdir, scope bool delegate(string) isFolder, string systemTemp)
{
    if (!linux || (tmpdir.length && isFolder(tmpdir)))
        return systemTemp; // a TMPDIR that is a folder is what the system tells
    return isFolder("/var/tmp") ? "/var/tmp" : systemTemp;
}

//! @brief The head of a spool given back to the disk: how far its holder released it (ask, the
//! holder's thread), how far the thread that writes the spool gave it back (giveBack, between its
//! writes: it alone touches the file), and whether the file system refused to make holes
package struct SpoolHoles
{
    //! What giveBack did
    enum Given
    {
        nothing, // nothing asked since, or refused already
        given, // the disk of the head asked for is given back
        refused, // the file system makes no holes: told once, the spool keeps every byte from now on
    }

    private shared size_t _asked; // the bytes before it are read by nobody
    private size_t _given; // ...and those before it have given their disk back
    private bool _refused;

    //! The bytes before `offset` are read by nobody any more. One thread: the holder's
    void ask(size_t offset) nothrow @nogc
    {
        if (offset > atomicLoad!(MemoryOrder.raw)(_asked))
            atomicStore!(MemoryOrder.rel)(_asked, offset);
    }

    //! Gives back what was asked since, by `release` (AnonFile.release: false if the file system
    //! makes no holes). The writing thread
    Given giveBack(scope bool delegate(ulong upTo) release)
    {
        const to = atomicLoad!(MemoryOrder.acq)(_asked);
        if (to <= _given || _refused)
            return Given.nothing;
        if (!release(to))
        {
            _refused = true;
            return Given.refused;
        }
        _given = to;
        return Given.given;
    }
}

@("SpoolHoles: gives back what was asked since, once; a refusal is told once and ends it")
unittest
{
    SpoolHoles holes;
    ulong[] released;
    bool refuse;
    bool release(ulong upTo)
    {
        if (refuse)
            return false;
        released ~= upTo;
        return true;
    }

    assert(holes.giveBack(&release) == SpoolHoles.Given.nothing, "nothing asked");
    holes.ask(100);
    holes.ask(50); // a head never goes back
    assert(holes.giveBack(&release) == SpoolHoles.Given.given && released == [100]);
    assert(holes.giveBack(&release) == SpoolHoles.Given.nothing && released == [100], "given already");

    holes.ask(200);
    refuse = true;
    assert(holes.giveBack(&release) == SpoolHoles.Given.refused);
    holes.ask(300);
    refuse = false;
    assert(holes.giveBack(&release) == SpoolHoles.Given.nothing, "refused once: not asked again");
    assert(released == [100]);
}

//! @brief The thread that takes the bytes of a transport into the spool file: all the state of
//! the writing side of a StreamSource, which the reader sees only through written() and done().
//! The spool is an AnonFile: no name, gone with the last handle of it
final class SpoolWriter
{
    //! What the thread takes from the transport at once
    private enum size_t chunkSize = 64 << 10;
    //! The longest stop() waits for the thread: past it the thread is left (a trial value, above
    //! the slice a transport may wait out on Windows)
    enum stopWait = 200.msecs;

    //! The life of the thread, and so who closes the spool: stop() once the thread has ended, the
    //! thread itself if stop() left it. Changed by a cas only, so each is decided once
    private enum Life : int
    {
        running, // the thread runs (or is to): neither has closed it yet
        ended, // the thread has ended: done, stop() closes the spool
        left, // stop() didn't wait for it: the thread closes the spool as it ends
        leftEnded, // ...and it has: done, the spool closed
    }

    private Transport _transport;
    private AnonFile _file; // written by the thread only
    private Thread _thread;
    private shared size_t _written; // the bytes in the spool file, counted by the thread
    private shared int _life = Life.running; // done once ended or leftEnded: _written is final then
    private shared bool _failed; // the thread ended because the spool can't be written
    private SpoolWrite _write; // null: AnonFile.writeAt
    private SpoolHoles _holes; // the head released, given back to the disk by the thread

    //! @param folder - where the spool is made
    //! @throws Exception if the spool can't be made
    this(Transport transport, string folder)
    {
        this(transport, folder, null);
    }

    //! ditto, with how the spool is written (tests)
    package this(Transport transport, string folder, SpoolWrite write)
    {
        _transport = transport;
        _write = write;
        _file.create(folder);
    }

    //! The handle of the spool, for the reader to map it (MappedFile.of makes its own copy)
    FileHandle handle()
    {
        return _file.handle;
    }

    //! Starts the thread. Once
    void start()
    {
        _thread = new Thread(&run);
        _thread.isDaemon = true;
        _thread.start();
    }

    //! The bytes in the file: it holds at least so many
    size_t written() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(_written);
    }

    //! The thread is finished, whatever ended it: written() is final. Read it before written()
    bool done() const nothrow @nogc
    {
        const life = atomicLoad!(MemoryOrder.acq)(_life);
        return life == Life.ended || life == Life.leftEnded;
    }

    //! The thread ended because the spool can't be written (not because the transport did).
    //! Final once done()
    bool failed() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(_failed);
    }

    //! @brief The bytes of the spool before `offset` are read by nobody any more: the thread gives
    //! their disk back between its writes and once more as it ends (AnonFile.release), it alone
    //! touches the file; a head released after it ended keeps its disk till the spool is closed.
    //! One thread: the holder's
    void releaseTo(size_t offset) nothrow @nogc
    {
        _holes.ask(offset);
    }

    //! Stops the transport: the thread ends as when its connection closed, the file stays (stop()
    //! lets it go). Idempotent
    void stopTaking() nothrow
    {
        _transport.stop();
    }

    //! @brief Stops the transport, waits for the thread and lets go of the file: it has no more
    //! bytes to come (a mapping of it keeps the file). A thread that doesn't end within stopWait
    //! (a resolver, the open of a device: what stop() of a transport can't break) is left: it
    //! closes the file itself as it ends, and it may write once more before (the file is still
    //! open then, its descriptor no other file's). Idempotent
    void stop() nothrow
    {
        _transport.stop();
        if (_thread is null)
        {
            _file.close(); // never started
            return;
        }
        const life = atomicLoad(_life);
        if (life == Life.left || life == Life.leftEnded)
            return; // left by an earlier stop(): not waited for again
        // A thread woken by its transport ends at once: yielded to first, not slept through a tick
        // of the system's timer (about 15 ms on Windows); a slow one is slept for
        const started = MonoTime.currTime;
        for (MonoTime now = started; !done && now - started < stopWait; now = MonoTime.currTime)
        {
            if (now - started < 2.msecs)
                Thread.yield();
            else
                Thread.sleep(1.msecs);
        }
        if (cas(&_life, cast(int) Life.running, cast(int) Life.left))
            return; // it runs still: left, it closes the file
        try
            _thread.join(false);
        catch (Throwable)
        {
        }
        _file.close();
    }

    //! Whether the spool is open still: until stop(), or until a thread stop() left ends (tests)
    package bool spoolOpen() const nothrow @nogc
    {
        return _file.isOpen;
    }

    //! The thread: the bytes of the transport into the spool, until it is closed for good. A
    //! spool that can't be written ends the stream too, told by failed()
    private void run()
    {
        // Whatever ends the thread, the stream is ended: nobody would tell it otherwise. A thread
        // that stop() left closes the file
        scope (exit)
        {
            letTransportGo(); // before done: a stream told ended holds no port
            if (!cas(&_life, cast(int) Life.running, cast(int) Life.ended))
            {
                _file.close(); // left: its own to close, before it is done
                atomicStore!(MemoryOrder.rel)(_life, cast(int) Life.leftEnded);
            }
        }
        try
        {
            auto buffer = new ubyte[chunkSize];
            for (;;)
            {
                const n = _transport.read(buffer);
                if (n == 0)
                    break;
                if (!writeSpool(buffer[0 .. n]))
                {
                    atomicStore!(MemoryOrder.rel)(_failed, true); // before done
                    break;
                }
                atomicStore!(MemoryOrder.rel)(_written, _written + n);
                releaseHead();
            }
            releaseHead(); // a stream that ended (stopTaking) gives back what was released before
        }
        catch (Throwable)
        {
        }
    }

    //! @brief Stops the transport and reads it to its end: it lets go of its port or socket in a
    //! read that returns 0 (Transport.stop), and a writer that ends by itself (a spool that can't
    //! be written, a read that threw) reads it no more. The writing thread
    private void letTransportGo() nothrow
    {
        _transport.stop();
        try
        {
            ubyte[1] rest;
            while (_transport.read(rest[]) != 0)
            {
            }
        }
        catch (Throwable)
        {
        }
    }

    //! Gives back the disk of the bytes released since (releaseTo): by this thread only, which
    //! alone touches the file (one handle on Windows, closed by it when left)
    private void releaseHead()
    {
        import utils.app_log : appLog;

        if (_holes.giveBack(upTo => _file.release(upTo)) == SpoolHoles.Given.refused)
            appLog("the file system of the spool of a stream makes no holes: it keeps every byte");
    }

    //! Writes the bytes after those written: the mapping sees them at once
    //! @return false if the spool can't take them (a full disk)
    private bool writeSpool(const(ubyte)[] bytes)
    {
        try
        {
            if (_write !is null)
                _write(_file, _written, bytes);
            else
                _file.writeAt(_written, bytes);
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }
}

//! @brief A stream read as a growing file: a SpoolWriter takes the bytes of the transport into a
//! spool file on disk, and the reader sees the file through the same mapping as FileSource. A
//! stream is never read from the memory of the thread: what the reader took stays where it is.
//! The source has no timers: its holder polls it (PolledSource) and stops it (close()). It keeps
//! about spoolLimit bytes (RingSource): the head its holder releases gives its disk back.
final class StreamSource : ByteSource, PolledSource, RingSource
{
    override bool isStream() const pure nothrow @nogc => true;

    //! The bytes of a stream kept on the disk (RingSource.limit), for now not a setting
    enum size_t spoolLimit = 1UL << 30;
    //! The addresses reserved for the mapping of the spool: what a stream can take in its life
    //! (the head released is not given back to them), less if the system has fewer to give
    enum size_t spoolRoom = 1UL << 40;

    private Transport _transport;
    private SpoolWriter _writer;
    private MappedFile _file; // the spool as the reader sees it: polled from one thread
    // release(): where the live bytes begin. Written on the UI thread, read by state() on the
    // threads of the readers that hold the log (RecordHold, a lease) too: atomic
    private shared size_t _head;
    private size_t _tailAtClose; // what state() tells after close(): the tail never gets smaller
    private bool _shut;
    private bool _stalled; // the mapping can never follow the spool (it has no room to grow)
    private bool _truncated;

    //! @param folder - where the spool is made (a file nobody can find by a name); none: the folder
    //! of the spools (spoolFolder)
    //! @throws UiTextException if the spool can't be made
    this(Transport transport, string folder = null)
    {
        this(transport, folder, null);
    }

    //! ditto, with how the spool is written and the room of its mapping (tests; 0: spoolRoom)
    package this(Transport transport, string folder, SpoolWrite write, size_t room = 0)
    {
        _transport = transport;
        try
        {
            _writer = new SpoolWriter(transport, folder.length ? folder : spoolFolder(), write);
            scope (failure)
                _writer.stop();
            _file = MappedFile.of(_writer.handle, room ? room : spoolRoom);
            _writer.start();
        }
        catch (AnonFileException e)
            throw new UiTextException(uiText("can't make a temporary file of a stream in {folder}: {reason}",
                "folder", e.folder, "reason", e.reason));
        catch (Exception e)
            throw new UiTextException(uiText("can't make the temporary file of a stream: {reason}", "reason", e.msg));
        // The mapping got no room to grow into (an address space limit): it would take nothing in
        if (_file.room == 0)
        {
            _writer.stop();
            _file.close();
            throw new UiTextException(uiText("not enough address space to follow a stream (a limit of the system)"));
        }
    }

    ~this()
    {
        // The thread holds its writer while it runs: this runs once it is done. The spool has no
        // name, it goes with its last handle: this mapping's, and the writer's (its finalizer, or
        // the end of the program)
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
            return withHead(State(_tailAtClose, Flow.ended, Link.disconnected));
        // The bytes counted only: the file may hold more (a write that failed halfway), and
        // the mapping may have taken them in before the thread counted them
        const tail = min(mapped, written);
        // Ended only with the last bytes taken in: a reader that took the state lets a record cut
        // by its end out, so it must have every byte. A mapping that can never follow the spool
        // won't: it stopped taking bytes (poll), what it has is all the reader gets
        const ended = done && (mapped >= written || _stalled);
        // A spool that failed is told once the stream is ended: before, the mapping takes in
        // what was written
        if (ended && _writer.failed)
            return withHead(State.spoolLost(tail));
        auto state = State(tail, ended ? Flow.ended : Flow.expectsMore,
            done ? Link.disconnected : _transport.link, _file.lost);
        state.received = written; // what no poll has taken yet too
        return withHead(state);
    }

    private State withHead(State state) const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        state.head = atomicLoad(_head);
        return state;
    }

    override size_t limit() const nothrow @nogc
    {
        return spoolLimit;
    }

    //! The head is told at once; the memory of it goes now (Windows: MappedFile.dropHead), its disk
    //! with the next write of the thread
    override void release(size_t head) nothrow @nogc
    {
        import core.atomic : atomicLoad, atomicStore;

        if (head <= atomicLoad(_head) || _shut)
            return;
        assert(head <= _file.data.length, "released past the bytes the reader has");
        atomicStore(_head, head);
        _file.dropHead(head);
        _writer.releaseTo(head);
    }

    override void stopTaking() nothrow
    {
        _writer.stopTaking();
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
            // never there, is for good: the stream ends with what it has (a limit of its life,
            // spoolRoom), the thread no longer writes what nobody would read
            if (!_stalled && (_file.room == 0 || _file.data.length >= _file.room))
            {
                _stalled = true;
                stopTaking();
            }
        }
    }

    override bool truncated() const nothrow @nogc
    {
        return _truncated;
    }

    //! SpoolWriter.spoolOpen: still true after close() when it left the thread (tests of a transport)
    package bool spoolOpen() const nothrow @nogc
    {
        return _writer.spoolOpen;
    }

    //! Stops the transport and the thread and releases the bytes: the spool goes with them. Idempotent.
    //! It waits for the thread: it is called by the holder once no pass reads data() (what it
    //! gave is gone), and never from a finalizer. Without it the thread and the spool stay
    override void close() nothrow
    {
        import core.memory : GC;

        // A collection can't wait for a thread: the source is leaked, its spool is gone with the
        // program. A holder closes its source itself
        if (_shut || GC.inFinalizer)
            return;
        _tailAtClose = state().tail;
        _shut = true;
        _writer.stop();
        _file.close(); // the file is gone with the last handle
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
        shared bool released; // a read returned 0: a transport lets its port go there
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
                {
                    _broken = false; // broken once: what it is read after lets it go
                    throw new Error("the transport broke");
                }
                if (_queue.length == 0)
                {
                    atomicStore(released, true);
                    return 0;
                }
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
    auto source = new StreamSource(transport);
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

@("StreamSource.state: the bytes spooled are told as received before a poll takes them")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();

    transport.feed("one\n");
    const deadline = MonoTime.currTime + 5.seconds;
    while (source.state.received < 4)
    {
        assert(MonoTime.currTime < deadline, "the bytes that came are not told");
        Thread.sleep(1.msecs);
    }
    assert(source.state.tail == 0 && source.data.length == 0, "not polled");
}

@("StreamSource.state: a connection being tried again keeps what was read and expects more")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport);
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
    auto source = new StreamSource(transport);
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

@("StreamSource.close: stops a transport that waits, and no spool is left in its folder")
unittest
{
    import std.file : rmdirRecurse;
    import utils.anon_file : entriesOf, testFolder;

    const folder = testFolder("stream_close");
    scope (exit)
        rmdirRecurse(folder);
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport, folder);
    scope (exit)
        source.close(); // idempotent: a failed assert below doesn't leave the thread
    transport.feed("one\n");
    pollUntil(source, 4);
    version (Posix)
        assert(entriesOf(folder) == 0, "the spool has no name");

    source.close();
    assert(source.data.length == 0, "data() is empty after close");
    assert(source.state.ended, "closed: no byte will come, though the mapping is gone");
    assert(source.state.tail == 4, "the tail never gets smaller, a closed source keeps the last one");
    assert(entriesOf(folder) == 0, "the spool is the source's: it goes with it");
    source.close(); // idempotent
}

@("StreamSource.state: a transport that fails with an Error ends the stream")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport);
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

version (unittest)
{
    //! The bytes the disk gives the spool of `source` (Posix: its blocks); 0 elsewhere
    ulong spoolDiskBytes(StreamSource source)
    {
        version (Posix)
        {
            import core.sys.posix.sys.stat : fstat, stat_t;

            stat_t st;
            assert(fstat(source._writer.handle, &st) == 0);
            return cast(ulong) st.st_blocks * 512;
        }
        else
            return 0;
    }
}

@("StreamSource.release: the head is told at once, the writer gives its disk back, the rest stays")
unittest
{
    import std.array : replicate;

    auto transport = new FakeTransport;
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();
    assert(source.limit == StreamSource.spoolLimit && source.limit == 1UL << 30);

    enum size_t mib = 1 << 20;
    transport.feed("a".replicate(3 * mib));
    pollUntil(source, 3 * mib);
    assert(source.state.head == 0, "nothing released yet");

    source.release(2 * mib + 5);
    assert(source.state.head == 2 * mib + 5, "told at once: nobody reads below it from now on");
    source.release(mib);
    assert(source.state.head == 2 * mib + 5, "the head never goes back");

    // The writer makes the hole between its writes
    transport.feed("x");
    pollUntil(source, 3 * mib + 1);
    version (Posix)
    {
        const deadline = MonoTime.currTime + 5.seconds;
        while (spoolDiskBytes(source) > 3 * mib + 1 - 2 * mib + 64 * 1024)
        {
            assert(MonoTime.currTime < deadline, "the head kept its disk");
            transport.feed("y");
            Thread.sleep(1.msecs);
        }
    }
    const data = source.data;
    foreach (b; data[2 * mib + 5 .. 3 * mib])
        assert(b == 'a', "what follows the head stays");
    assert(data[3 * mib] == 'x');
}

@("StreamSource.stopTaking: the stream ends with what it has, readable, as a connection closed")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();
    transport.feed("one\n");
    pollUntil(source, 4);

    source.stopTaking();
    waitUntilEnded(source);
    const state = source.state;
    assert(state.tail == 4 && state.link == ByteSource.Link.disconnected && !state.unreadable);
    assert(!state.spoolFailed, "its spool didn't fail");
    assert(cast(const(char)[]) source.data == "one\n", "what it took stays readable");
    source.stopTaking(); // idempotent
}

@("StreamSource: a mapping that has no room left ends the stream with what it maps, not unreadable")
unittest
{
    import std.array : replicate;

    enum size_t room = 64 << 10;
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport, null, null, room);
    scope (exit)
        source.close();
    assert(source._file.room == room);
    transport.feed("a".replicate(2 * room));
    waitUntilEnded(source);
    const state = source.state;
    assert(state.tail == room, "what the mapping took");
    assert(!state.unreadable && state.link == ByteSource.Link.disconnected, "the stream ended, its bytes are readable");
    assert(source._writer.done, "it takes no more bytes into the spool");
}

@("SpoolWriter: the bytes it spooled are counted, it is done once the transport ends, the file has them")
unittest
{
    import std.file : rmdirRecurse;
    import utils.anon_file : testFolder;

    const folder = testFolder("writer");
    scope (exit)
        rmdirRecurse(folder);
    auto transport = new FakeTransport;
    auto writer = new SpoolWriter(transport, folder);
    writer.start();
    scope (exit)
        writer.stop();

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
    auto mapped = MappedFile.of(writer.handle);
    assert(cast(const(char)[]) mapped.data == "one\n");
    writer.stop();
    assert(cast(const(char)[]) mapped.data == "one\n", "a mapping keeps the file");
}

@("spoolFolderOf: on Linux the disk folder unless TMPDIR names a folder, elsewhere the temp folder of the system")
unittest
{
    bool there(string folder)
    {
        return folder == "/var/tmp" || folder == "/home/u/tmp";
    }

    assert(spoolFolderOf(true, "", &there, "/tmp") == "/var/tmp", "no TMPDIR: the disk, not /tmp");
    assert(spoolFolderOf(true, "/home/u/tmp", &there, "/home/u/tmp") == "/home/u/tmp", "TMPDIR is the user's");
    assert(spoolFolderOf(true, "/home/u/gone", &there, "/tmp") == "/var/tmp", "a TMPDIR that is no folder");
    assert(spoolFolderOf(true, "", f => false, "/tmp") == "/tmp", "no /var/tmp");
    assert(spoolFolderOf(false, "", &there, "/var/folders/x/T") == "/var/folders/x/T", "macOS, Windows");
}

@("StreamSource: a spool that can't be made is refused with a text for the user")
unittest
{
    import std.exception : collectException;
    import utils.ui_text : UiTextException;

    import std.algorithm : canFind, startsWith;

    auto transport = new FakeTransport;
    const e = collectException(new StreamSource(transport, "/log_tracy/no/such/folder"));
    assert(cast(const UiTextException) e !is null, e is null ? "nothing thrown" : e.msg);
    assert(e.msg.startsWith("can't make a temporary file of a stream in /log_tracy/no/such/folder: "), e.msg);
    assert(!e.msg.canFind("Can't make"), "the reason is the system's, not a sentence of its own: " ~ e.msg);
}

version (unittest)
{
    // A spool whose writes fail, as on a full disk
    private void failingWrite(ref AnonFile file, ulong offset, const(ubyte)[] bytes)
    {
        throw new Exception("No space left on device");
    }

    private void waitUntilEnded(StreamSource source)
    {
        const deadline = MonoTime.currTime + 5.seconds;
        while (!source.state.ended)
        {
            assert(MonoTime.currTime < deadline, "the stream didn't end");
            source.poll();
            Thread.sleep(1.msecs);
        }
    }
}

@("SpoolWriter: a spool that can't be written ends the thread as failed, a transport that breaks doesn't")
unittest
{
    import std.file : rmdirRecurse;
    import utils.anon_file : testFolder;

    const folder = testFolder("writer_failed");
    scope (exit)
        rmdirRecurse(folder);
    auto transport = new FakeTransport;
    auto writer = new SpoolWriter(transport, folder, (ref AnonFile f, ulong o, const(ubyte)[] b) => failingWrite(f, o, b));
    writer.start();
    scope (exit)
        writer.stop();
    transport.feed("one\n");
    const deadline = MonoTime.currTime + 5.seconds;
    while (!writer.done)
    {
        assert(MonoTime.currTime < deadline, "the writer didn't end");
        Thread.sleep(1.msecs);
    }
    assert(writer.failed && writer.written == 0);

    auto broken = new FakeTransport;
    auto other = new SpoolWriter(broken, folder);
    other.start();
    scope (exit)
        other.stop();
    broken.breakDown();
    while (!other.done)
    {
        assert(MonoTime.currTime < deadline, "the writer didn't end");
        Thread.sleep(1.msecs);
    }
    assert(!other.failed, "an error of the transport is no failure of the spool");
}

@("SpoolWriter: the transport lets go of its port once the writer takes no more of it, whatever ended it")
unittest
{
    import std.file : rmdirRecurse;
    import utils.anon_file : testFolder;

    const folder = testFolder("writer_released");
    scope (exit)
        rmdirRecurse(folder);
    auto full = new FakeTransport;
    auto broken = new FakeTransport;
    auto failing = new SpoolWriter(full, folder, (ref AnonFile f, ulong o, const(ubyte)[] b) => failingWrite(f, o, b));
    auto breaking = new SpoolWriter(broken, folder);
    failing.start();
    breaking.start();
    scope (exit)
    {
        failing.stop();
        breaking.stop();
    }
    full.feed("one\n");
    broken.breakDown();
    const deadline = MonoTime.currTime + 5.seconds;
    while (!failing.done || !breaking.done)
    {
        assert(MonoTime.currTime < deadline, "the writers didn't end");
        Thread.sleep(1.msecs);
    }
    assert(atomicLoad(full.released), "a spool that can't be written");
    assert(atomicLoad(broken.released), "a read that threw");
}

@("StreamSource.state: a spool that can't be written ends the stream as spoolFailed")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport, null,
        (ref AnonFile f, ulong o, const(ubyte)[] b) => failingWrite(f, o, b));
    scope (exit)
        source.close();
    transport.feed("one\n");
    waitUntilEnded(source);
    const state = source.state;
    assert(state.spoolFailed && state.link == ByteSource.Link.disconnected);
}

@("StreamSource.state: a stream ended by its transport is not spoolFailed")
unittest
{
    auto transport = new FakeTransport;
    auto source = new StreamSource(transport);
    scope (exit)
        source.close();
    transport.feed("one\n");
    pollUntil(source, 4);
    transport.end();
    waitUntilEnded(source);
    assert(!source.state.spoolFailed);
}

version (unittest)
{
    //! A transport whose read stop() can't break (a resolver, the open of a device that hangs):
    //! it ends when the test lets it
    final class DeafTransport : Transport
    {
        import core.atomic : atomicLoad, atomicStore;

        private shared bool _let;

        override size_t read(ubyte[] buffer)
        {
            while (!atomicLoad(_let))
                Thread.sleep(1.msecs);
            return 0;
        }

        override ByteSource.Link link() const nothrow @nogc
        {
            return ByteSource.Link.retrying;
        }

        override void stop() nothrow
        {
        }

        void let()
        {
            atomicStore(_let, true);
        }
    }
}

@("SpoolWriter.stop: a thread that doesn't end in time is left, and it closes the spool itself once it ends")
unittest
{
    import std.file : rmdirRecurse;
    import utils.anon_file : testFolder;

    const folder = testFolder("deaf");
    scope (exit)
        rmdirRecurse(folder);
    auto transport = new DeafTransport;
    auto writer = new SpoolWriter(transport, folder);
    writer.start();

    const started = MonoTime.currTime;
    writer.stop();
    const took = MonoTime.currTime - started;
    assert(took >= SpoolWriter.stopWait && took < 2.seconds, "waited stopWait, not for the thread");
    assert(writer.spoolOpen, "the thread may still write: the spool stays its own");
    assert(!writer.done);
    const again = MonoTime.currTime;
    writer.stop(); // idempotent
    assert(MonoTime.currTime - again < SpoolWriter.stopWait, "a thread left once is not waited for again");

    transport.let();
    const deadline = MonoTime.currTime + 5.seconds;
    while (!writer.done)
    {
        assert(MonoTime.currTime < deadline, "the thread didn't end");
        Thread.sleep(1.msecs);
    }
    assert(!writer.spoolOpen, "done once it closed the spool");
}

@("SpoolWriter.stop: a thread that ends in time is joined and the spool closed at once")
unittest
{
    import std.file : rmdirRecurse;
    import utils.anon_file : testFolder;

    const folder = testFolder("prompt");
    scope (exit)
        rmdirRecurse(folder);
    auto writer = new SpoolWriter(new FakeTransport, folder);
    writer.start();
    const started = MonoTime.currTime;
    writer.stop();
    assert(MonoTime.currTime - started < SpoolWriter.stopWait, "no wait for a thread that ended");
    assert(writer.done && !writer.spoolOpen);
    writer.stop();
}
