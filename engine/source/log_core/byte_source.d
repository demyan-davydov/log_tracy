//! ByteSource: where the bytes of a log come from.
module log_core.byte_source;

import utils.mapped_file : Growth, MappedFile;
import utils.rewrite_watch : RewriteWatch;
import utils.tr_text : TrText;

//! Where the bytes of a log come from: a file, growing or not, or a stream spooled to
//! disk. Records are addressed by their offset in data().
interface ByteSource
{
    //! All bytes available so far. The slice stays valid until close(). A
    //! source that isn't ended may give more later: a longer slice with
    //! the same bytes at the same place, so what was read stays readable, but for the
    //! head a source that keeps only some of its bytes let go (RingSource, State.head).
    const(ubyte)[] data() const pure nothrow @nogc;

    //! The connection to the source: where the bytes come from, not whether they can be read
    enum Link
    {
        online, //! the bytes are read from it (a port that listens: it is bound)
        retrying, //! it is gone, a new connection is being tried: more bytes may come
        disconnected, //! it is gone for good: what was read is all there is, whether more bytes
        //! are on their way is told by flow (a stream that was closed is ended; a stream a
        //! person disconnected by hand may stay idle)
    }

    //! Whether bytes are on their way
    enum Flow
    {
        //! None are expected, the source may still give more when it is polled: a file. A record
        //! cut by its end waits where it is
        idle,
        //! A stream that is connected or being reconnected, or a file being made (State.filling):
        //! the record cut by the end waits
        expectsMore,
        //! No byte will ever come: a record cut by the end of the data is let out (LogFormat.
        //! scanRecords, final_), the open messages of parts are closed
        ended,
    }

    //! What a source tells of itself, taken together
    struct State
    {
        //! Where its bytes end: data()[0 .. tail] is what a reader of this state takes. It never
        //! gets smaller (a file made shorter, or written anew, is opened anew, PolledSource.truncated)
        size_t tail;
        //! The bytes that came to it, taken or not: past `tail` for a source that spools what
        //! comes and takes it when polled, `tail` for any other. Never smaller than `tail`; it
        //! tells only that bytes come, none past `tail` is read
        size_t received;
        //! Where its live bytes begin: data()[0 .. head] is gone (RingSource.release) and is read
        //! by nobody. It never gets smaller; 0 for a source that keeps every byte
        size_t head;
        Flow flow;
        Link link;
        //! The bytes can't be read any more (the disk of the file was removed): data() reads as
        //! zeros. Not the same as a connection gone: what a stream gave stays readable
        bool unreadable;
        //! The bytes that came can't be kept (a stream's spool can't be written: the disk is full):
        //! the source ended because of it, not because its connection did. See spoolLost
        bool spoolFailed;
        //! A file being made whose end is to come (a file of an archive being unpacked), not a
        //! stream: its load is over only once it ended, and goes as far as `expected` tells
        bool filling;
        //! The bytes a source that is filling will have, as far as it is known (not less than
        //! `tail`); 0 if not known
        ulong expected;
        //! Why it ended before its bytes were all there (a file of an archive that can't be
        //! unpacked): its load fails with it. Empty if it didn't
        TrText failure;
        //! It ended with all its bytes, but they aren't those written once (the checksum of a file of an archive
        //! differs): it is read as any other, some of its records may be wrong. No failure
        bool damaged;

        //! A stream ended because its spool can't be written: what it has is `tail`
        static State spoolLost(size_t tail) pure nothrow @nogc @safe
        {
            auto state = State(tail, Flow.ended, Link.disconnected);
            state.spoolFailed = true;
            return state;
        }

        //! @param flow - retrying only while bytes are expected
        this(size_t tail, Flow flow, Link link, bool unreadable = false) pure nothrow @nogc @safe
        {
            assert(link != Link.retrying || flow == Flow.expectsMore, "retrying means bytes are expected");
            this.tail = tail;
            received = tail;
            this.flow = flow;
            this.link = link;
            this.unreadable = unreadable;
        }

        //! Bytes are on their way
        bool expectsMore() const pure nothrow @nogc @safe
        {
            return flow == Flow.expectsMore;
        }

        //! No byte will ever come
        bool ended() const pure nothrow @nogc @safe
        {
            return flow == Flow.ended;
        }
    }

    //! Whether it is a stream (UART, TCP, UDP), not a file: its bytes can't be had again, and
    //! what is told of it and what ends it say a stream. The same for its whole life
    bool isStream() const pure nothrow @nogc;

    //! The source as it is now. The bytes of data() that are not past `tail` are the ones this
    //! state tells of: a reader takes data()[0 .. tail], so that bytes that came in between
    //! are not taken for the end of the source. data() is never shorter than a `tail` given
    //! (a source that spools to disk publishes its bytes before it tells of them). An
    //! implementer reads its flow before its tail: a source that ended meanwhile is then
    //! never told ended with the tail of before, which would let a record cut by that end out
    State state() const nothrow @nogc;

    //! Releases the bytes. Idempotent; data() is empty afterwards, and a slice taken before is
    //! gone: the holder closes a source once no pass reads it. A stream stops its thread here
    //! (it waits for it), so it isn't called from a finalizer.
    void close() nothrow;
}

//! @brief A source that learns of its new bytes when asked: a file being written. Its
//! holder polls it now and then, from one thread, while nothing reads its state() or scans
//! its data (data() may be read meanwhile: it only gets longer)
interface PolledSource
{
    //! Takes the bytes written since the last poll
    void poll();

    //! The source is not the one its data was read from: it got shorter (a file truncated: rotated
    //! by copying it and emptying it), or was written anew in place, no shorter. Its data can't be
    //! trusted: its holder opens it anew
    bool truncated() const nothrow @nogc;
}

//! @brief A source whose bytes can be read into a buffer of the reader's own, not only through data(): a
//! file. A reader that goes through the whole of a big file takes its bytes so at the speed of the disk,
//! where the pages of data() fault in one by one (the split into records, domain/index/scan_window)
interface ReadableSource
{
    //! @brief Reads the bytes [offset, offset + into.length) of data() into `into`. A source with no state
    //! to move: any thread, at any time
    //! @return the bytes put: as many as `into` holds, fewer where data() ends. A medium that is gone
    //! reads zeros and loses the source (ByteSource.State.unreadable), as a read of data() does
    size_t readAt(size_t offset, scope ubyte[] into) nothrow @nogc;

    //! Reads asked by several threads go on at once. False: each waits for those before it, so a reader on many threads
    //! is better off with data()
    bool readsInParallel() const pure nothrow @nogc;
}

//! The live bytes of `data` (ByteSource.data): from `head` (State.head), the only ones a reader
//! may read; none if the head is past them (a holder that let the source go has no data)
const(ubyte)[] liveBytes(return scope const(ubyte)[] data, size_t head) pure nothrow @nogc @safe
{
    return data[head < data.length ? head : data.length .. $];
}

//! The live bytes of `source` taken so far: data()[head .. tail] of its state, none once it is
//! closed. The state is asked first: data() is never shorter than a tail given
const(ubyte)[] liveBytes(const ByteSource source) nothrow @nogc
{
    const state = source.state;
    const data = source.data;
    return liveBytes(data[0 .. state.tail < data.length ? state.tail : data.length], state.head);
}

@("liveBytes: of a source from its head to its tail, none once it holds no bytes but keeps its tail")
unittest
{
    static final class Closed : ByteSource
    {
        override const(ubyte)[] data() const pure nothrow @nogc => null;
        override bool isStream() const pure nothrow @nogc => true;
        override State state() const nothrow @nogc => State(10, Flow.ended, Link.disconnected);
        override void close() nothrow @nogc {}
    }

    // Bytes from 0 to 10, its head gone, its tail before their end
    static final class Ring : ByteSource
    {
        override const(ubyte)[] data() const pure nothrow @nogc
        {
            static immutable ubyte[10] bytes = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];
            return bytes[];
        }

        override bool isStream() const pure nothrow @nogc => true;

        override State state() const nothrow @nogc
        {
            auto state = State(7, Flow.expectsMore, Link.online);
            state.head = 3;
            return state;
        }

        override void close() nothrow @nogc {}
    }

    assert(liveBytes(new Ring) == [3, 4, 5, 6]);
    assert(liveBytes(new Closed).length == 0);
}

@("liveBytes: from the head, none past the bytes")
unittest
{
    const ubyte[] data = [1, 2, 3];
    assert(liveBytes(data, 0) == data && liveBytes(data, 2) == [3]);
    assert(liveBytes(data, 5).length == 0);
}

//! @brief A source that keeps only the last of its bytes, about limit() of them (a stream's spool):
//! its holder tells it where the bytes no reader needs end (the start of a record, or any place
//! among bytes of none: the source knows no records), and it gives their room back. Called by the
//! holder that polls it, on its thread
interface RingSource
{
    //! The bytes it keeps: its holder releases the head once it has more. 0: it keeps every byte
    size_t limit() const nothrow @nogc;

    //! @brief Nobody reads the bytes before `head` from now on: state().head tells it at once, their
    //! room is given back later (their disk by the thread that writes them, at its next write or
    //! as it ends; a head released after it ended keeps its disk till close()). A head before the
    //! last one is ignored; `head` is not past the tail of a state.
    //! Every reader of data() must stop at the head first, whoever holds the source (another
    //! holder of a SharedSource too, one that takes no more as well: SharedSource.followPoint):
    //! a read below it gives zeros on Posix, and on Windows, where the memory of the head is let
    //! go, it is a fault nobody catches
    void release(size_t head) nothrow @nogc;

    //! @brief Takes no more bytes and keeps what it has: the stream ends as if its connection had
    //! closed (disconnected, then ended), its bytes stay readable. For a limit of what a log
    //! can hold reached, or a holder that can't follow it any more: a part of the contract of a
    //! source that keeps only some of its bytes, not of the ring itself. Idempotent
    void stopTaking() nothrow;
}

//! @brief A file mapped into memory, which grows as the file is written (PolledSource).
//! It is not expected to grow and never ends: a record cut by its end waits for its rest
final class FileSource : ByteSource, PolledSource, ReadableSource
{
    override bool isStream() const pure nothrow @nogc => false;

    private MappedFile _file;
    private RewriteWatch _watch;
    private bool _truncated;

    //! @throws Exception if the file can't be opened
    this(string path)
    {
        _file = MappedFile(path);
        _watch.start(_file);
    }

    ~this()
    {
        _file.close();
    }

    override const(ubyte)[] data() const pure nothrow @nogc
    {
        return _file.data;
    }

    override State state() const nothrow @nogc
    {
        const lost = _file.lost;
        return State(_file.data.length, Flow.idle, lost ? Link.disconnected : Link.online, lost);
    }

    override void poll()
    {
        if (_file.grow() == Growth.shrank || _watch.rewritten(_file))
            _truncated = true;
    }

    override bool truncated() const nothrow @nogc
    {
        return _truncated;
    }

    override void close() nothrow @nogc
    {
        _file.close();
    }

    override size_t readAt(size_t offset, scope ubyte[] into) nothrow @nogc
    {
        return _file.readAt(offset, into);
    }

    override bool readsInParallel() const pure nothrow @nogc
    {
        // The file is opened for synchronous reads on Windows: the system does them one by one, whatever thread asks, so
        // the threads of a scan would wait for each other, and poll() for them
        version (Windows)
            return false;
        else
            return true;
    }
}

@("FileSource.readAt: the bytes of data() read into a buffer, past the tail nothing, a lost file zeros")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "byte_source_read_at.txt");
    write(path, "one\ntwo\n");
    scope (exit)
        remove(path);

    auto source = new FileSource(path);
    scope (exit)
        source.close();
    auto readable = cast(ReadableSource) source;
    assert(readable !is null, "a file is read by `readAt`");
    ubyte[16] buffer;
    assert(readable.readAt(0, buffer[]) == 8 && buffer[0 .. 8] == source.data);
    assert(readable.readAt(4, buffer[0 .. 2]) == 2 && buffer[0 .. 2] == cast(const(ubyte)[]) "tw");
    assert(readable.readAt(8, buffer[]) == 0);
}

@("FileSource.state: it is not expected to grow and never ends, its tail follows the file")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.stdio : File;

    import std.conv : to;
    import std.process : thisProcessID;
    const path = buildPath(tempDir(), "byte_source_state_tail_" ~ thisProcessID.to!string ~ ".txt");
    write(path, "one\n");
    scope (exit)
        remove(path);

    auto source = new FileSource(path);
    scope (exit)
        source.close();
    auto state = source.state;
    assert(state.tail == 4 && state.flow == ByteSource.Flow.idle && state.link == ByteSource.Link.online);
    assert(!state.expectsMore && !state.ended && !state.unreadable);

    File(path, "ab").rawWrite("two\n");
    assert(source.state.tail == 4, "not before it is polled");
    source.poll();
    state = source.state;
    assert(state.tail == 8 && source.data.length == 8);
    assert(!state.expectsMore && !state.ended, "written again: a file is never waited for");
    assert(!source.truncated);
}

@("FileSource.poll: a file made shorter is truncated")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.stdio : File;

    const path = buildPath(tempDir(), "byte_source_truncated.txt");
    write(path, "one\ntwo\n");
    scope (exit)
        remove(path);

    auto source = new FileSource(path);
    scope (exit)
        source.close();
    // Emptied, as a rotation by copying does; not by std.file.write, which opens it shared
    // with no one and Windows refuses while it is open here
    File(path, "wb");
    source.poll();
    assert(source.truncated);
}

@("FileSource.poll: a file written anew in place, longer than it was, is truncated too")
unittest
{
    import std.array : replicate;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import std.stdio : File;
    import utils.anon_file : testFolder;

    const folder = testFolder("byte_source_rewritten");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.log");
    write(path, "an old line\n".replicate(100));
    auto source = new FileSource(path);
    scope (exit)
        source.close();
    File(path, "r+b").rawWrite("a new longer line\n".replicate(100));
    source.poll();
    assert(source.truncated);
}

version (Posix)
@("FileSource.state: a file whose storage is gone is disconnected")
unittest
{
    import core.sys.posix.unistd : truncate;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.string : toStringz;

    import std.conv : to;
    import std.process : thisProcessID;
    const path = buildPath(tempDir(), "byte_source_state_lost_" ~ thisProcessID.to!string ~ ".bin");
    auto content = new ubyte[](1024 * 1024);
    content[] = 0xAB;
    write(path, content);
    scope (exit)
        remove(path);

    auto source = new FileSource(path);
    scope (exit)
        source.close();
    assert(source.state.link == ByteSource.Link.online);
    assert(truncate(path.toStringz, 0) == 0);
    const value = (cast(const(ubyte)*) source.data.ptr)[content.length / 2]; // the fault is the loss
    assert(value == 0);
    assert(source.state.link == ByteSource.Link.disconnected && source.state.unreadable);
}

@("FileSource: maps the content of a file")
unittest
{
    import std.file : write, remove, tempDir;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "byte_source_test.bin");
    write(path, cast(const(ubyte)[]) "content");
    scope (exit)
        remove(path);

    auto source = new FileSource(path);
    assert(source.data == cast(const(ubyte)[]) "content");
    assert(source.state.link == ByteSource.Link.online);

    source.close();
    assert(source.data.length == 0);
    source.close(); // idempotent
}

@("ByteSource.State.spoolLost: an ended source whose spool failed, disconnected, readable")
unittest
{
    const state = ByteSource.State.spoolLost(7);
    assert(state.tail == 7 && state.ended && state.spoolFailed && !state.unreadable);
    assert(state.link == ByteSource.Link.disconnected);
    assert(!ByteSource.State(7, ByteSource.Flow.ended, ByteSource.Link.disconnected).spoolFailed);
}

@("ByteSource.State: the flow tells expectsMore and ended, a connection gone is not unreadable")
unittest
{
    alias State = ByteSource.State;
    alias Flow = ByteSource.Flow;
    alias Link = ByteSource.Link;

    const idle = State(10, Flow.idle, Link.online);
    assert(!idle.expectsMore && !idle.ended && !idle.unreadable);
    const coming = State(10, Flow.expectsMore, Link.retrying);
    assert(coming.expectsMore && !coming.ended);
    const closed = State(10, Flow.ended, Link.disconnected);
    assert(!closed.expectsMore && closed.ended && !closed.unreadable, "what a closed stream gave is readable");
    assert(State(10, Flow.idle, Link.disconnected, true).unreadable);
}

@("ByteSource.State: retrying is only possible while bytes are expected")
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    alias State = ByteSource.State;
    assertThrown!AssertError(State(0, ByteSource.Flow.idle, ByteSource.Link.retrying));
    assertThrown!AssertError(State(0, ByteSource.Flow.ended, ByteSource.Link.retrying));
}
