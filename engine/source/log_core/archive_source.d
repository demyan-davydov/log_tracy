//! ArchiveSource: a file of an archive (zip, tar, tar.gz, gz), unpacked by a thread of its own into
//! a temporary file and read as it is unpacked, like a growing file whose end is known to come.
module log_core.archive_source;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.thread : Thread;
import log_core.byte_source : ByteSource, PolledSource;
import utils.anon_file : AnonFile, AnonFileException;
import utils.archive.archive : ArchiveKind, archiveGone, archiveKindOf, ArchiveStopped, memberStream;
import utils.archive.mapped_volumes : MappedVolumes;
import utils.archive.stream : ArchiveSumDiffers, ByteStream;
import utils.mapped_file : MappedFile;
import utils.tr_text : TrText, TrTextException, trText;
version (unittest) import utils.test_wait : testWaitLimit;

//! How far the mapping of the file of an ArchiveSource is
private enum Mapping : int
{
    none, // not yet: the thread hasn't told the size of the file
    mapped,
    stuck, // mapped, and can't take what was written past it: the source ended with why
    failed, // it couldn't be mapped: the source ended with why
}

//! @brief A file of an archive read as it is unpacked: a thread unpacks it into a file with no name
//! (AnonFile, gone with the source, Unpacking), the reader maps that file. The thread sets the file
//! to the size the archive tells before it writes, and the first poll after that maps the file
//! whole: on Windows a mapping is a view of the file only as far as the file was long when mapped,
//! what it gains later is read into memory of the process (MappedFile.grow). data() is what is
//! written of it; zeros after. It is filling (State.filling) till the thread is done: then it ended,
//! with a failure if the file couldn't be unpacked to its end, damaged (State.damaged) if it was but its bytes aren't
//! those archived. Its holder polls it (PolledSource)
//! and closes it.
final class ArchiveSource : ByteSource, PolledSource
{
    override bool isStream() const pure nothrow @nogc => false;

    //! @param archive - the path of the archive file, of any of its volumes
    //! @param inner - of the file in it ('/' between folders); any for a gz, which has one
    //! @param folder - where the temporary file is made; none: that of the temporary files of sources
    //! (log_core.temp_folder)
    //! @throws TrTextException if the archive can't be opened, is none, or the temporary file can't be made
    this(string archive, string inner, string folder = null)
    {
        _unpacking = new Unpacking(archive, inner, folder);
        scope (failure)
            _unpacking.stop();
        _unpacking.start();
    }

    override const(ubyte)[] data() const pure nothrow @nogc
    {
        const mapping = atomicLoad!(MemoryOrder.acq)(_mapping);
        if (mapping != Mapping.mapped && mapping != Mapping.stuck)
            return null;
        const all = _data.data;
        const written = _unpacking.written;
        return all[0 .. written < all.length ? written : all.length];
    }

    override State state() const nothrow @nogc
    {
        if (_shut)
            return State(_tailAtClose, Flow.ended, Link.disconnected);
        const mapping = atomicLoad!(MemoryOrder.acq)(_mapping);
        if (mapping == Mapping.failed)
        {
            auto failed = State(0, Flow.ended, Link.online);
            failed.failure = _failure;
            return failed;
        }
        // In this order: once the thread is seen done, its count and failure are final
        const done = _unpacking.done;
        const written = _unpacking.written;
        const mapped = mapping == Mapping.mapped || mapping == Mapping.stuck ? _data.data.length : 0;
        const tail = mapped < written ? mapped : written;
        // Ended only with every byte taken in by the mapping: the reader lets the last record out.
        // Or with what it took, if it can't take more
        const stuck = mapping == Mapping.stuck;
        const ended = stuck || (done && mapped >= written);
        auto state = State(tail, ended ? Flow.ended : Flow.expectsMore, Link.online, _data.lost);
        state.received = written;
        state.filling = !ended;
        const expected = _unpacking.expected;
        state.expected = expected > written ? expected : written;
        if (ended)
        {
            state.failure = stuck ? _failure : _unpacking.failure;
            state.damaged = _unpacking.damaged;
        }
        return state;
    }

    //! Maps the file once the thread told its size, then takes the bytes it has unpacked since the
    //! last poll (past that size, if the archive told it too small)
    override void poll()
    {
        if (_shut)
            return;
        final switch (atomicLoad(_mapping)) // this thread is its only writer
        {
        case Mapping.none:
            if (_unpacking.sized)
                map();
            break;
        case Mapping.mapped:
            _data.grow();
            if (cantTakeRest(_unpacking.done, _data.data.length, _unpacking.written, _data.room))
            {
                _failure = trText("the file unpacked is too big to be read whole: {size} bytes", "size",
                    _unpacking.written);
                atomicStore!(MemoryOrder.rel)(_mapping, Mapping.stuck);
            }
            break;
        case Mapping.stuck:
        case Mapping.failed:
            break;
        }
    }

    //! Maps the file, published to the readers of data() when done; a failure ends the source
    //! with why, and the thread is stopped: nobody would read what it writes
    private void map()
    {
        try
        {
            _data = MappedFile.of(_unpacking.fileHandle, room);
            atomicStore!(MemoryOrder.rel)(_mapping, Mapping.mapped);
        }
        catch (Exception e)
        {
            _failure = trText("can't map the temporary file of an archive: {reason}", "reason", e.msg);
            _unpacking.stop();
            atomicStore!(MemoryOrder.rel)(_mapping, Mapping.failed);
        }
    }

    override bool truncated() const nothrow @nogc
    {
        return false; // only its thread writes the file, which never gets shorter
    }

    //! Stops the thread, waits for it and releases the bytes: the temporary file goes with them.
    //! Idempotent; called by the holder once no pass reads data(), never from a finalizer
    override void close() nothrow
    {
        import core.memory : GC;

        if (_shut || GC.inFinalizer)
            return;
        _tailAtClose = state().tail;
        _shut = true;
        _unpacking.stop();
        _data.close();
    }

    //! The addresses reserved for the mapping of the file: as for the spool of a stream, more
    //! than a file of an archive has (the system may give fewer)
    private enum size_t room = 1UL << 40;

    private Unpacking _unpacking;
    private MappedFile _data; // the file as the reader sees it, once _mapping tells it: polled from one thread
    private shared Mapping _mapping; // set after _data and _failure, by the thread that polls
    private TrText _failure; // why it couldn't be mapped, or can't take more
    private size_t _tailAtClose;
    private bool _shut;
}

//! @brief Whether a mapping of `mapped` bytes, whose `room` is that much (0: it can't grow), can't take
//! the rest of `written` bytes the thread is done writing: the archive told a size too small (a gz
//! of 4 GB or more, a forged one) and no room was reserved (a Windows without placeholders, a
//! limit of the address space) or not as much as that
private bool cantTakeRest(bool done, size_t mapped, size_t written, size_t room) pure nothrow @nogc @safe
{
    return done && mapped < written && (room == 0 || written > room);
}

//! The thread that unpacks a file of an archive into a temporary file, and what it tells of it: the
//! bytes written, the size to come, its end and why it ended early
private final class Unpacking
{
    //! What the thread unpacks and writes at once
    private enum size_t chunkSize = 1 << 20;

    //! @throws TrTextException as ArchiveSource's
    this(string archive, string inner, string folder)
    {
        import log_core.temp_folder : sourceTempFolder;

        _archive = MappedVolumes(archive);
        scope (failure)
            _archive.close();
        if (archiveKindOf(_archive.first) == ArchiveKind.none)
            throw new TrTextException(trText("{path} is not an archive", "path", archive));
        _inner = inner;
        try
            _file.create(folder.length ? folder : sourceTempFolder());
        catch (AnonFileException e)
            throw new TrTextException(trText("can't make a temporary file in {folder}: {reason}",
                "folder", e.folder, "reason", e.reason));
        catch (Exception e)
            throw new TrTextException(trText("can't make the temporary file of an archive: {reason}", "reason", e.msg));
    }

    //! Of the file it writes, for the reader to map
    auto fileHandle()
    {
        return _file.handle;
    }

    void start()
    {
        _thread = new Thread(&run);
        _thread.isDaemon = true;
        _thread.start();
    }

    //! The bytes in the file
    size_t written() const pure nothrow @nogc => atomicLoad!(MemoryOrder.acq)(_told.written);

    //! The size of the file, once the thread found it (0 before, or if the archive doesn't tell it)
    ulong expected() const nothrow @nogc
    {
        const expected = atomicLoad!(MemoryOrder.acq)(_told.expected);
        return expected == Told.notTold ? 0 : expected;
    }

    //! The thread found the file and set the temporary one to its size (if the archive told it):
    //! the file may be mapped
    bool sized() const nothrow @nogc => atomicLoad!(MemoryOrder.acq)(_told.expected) != Told.notTold;

    //! The thread is finished: written() and failure are final
    bool done() const nothrow @nogc => atomicLoad!(MemoryOrder.acq)(_told.done);

    //! Why the thread stopped before the end; empty if it didn't. Once done()
    TrText failure() const nothrow @nogc => _told.failure;

    //! The thread unpacked the file to its end, and its bytes aren't those archived (ArchiveSumDiffers). Once done()
    bool damaged() const nothrow @nogc => _told.damaged;

    //! Stops the thread (where it unpacks, or looks for the file in the archive), waits for it and
    //! closes the files. Idempotent
    void stop() nothrow
    {
        atomicStore(_stop, true);
        if (_thread !is null)
        {
            try
                _thread.join(false);
            catch (Exception)
            {
            }
            _thread = null;
        }
        _file.close();
        _archive.close();
    }

    //! What the thread tells of the file, read by the reader
    private static struct Told
    {
        enum ulong notTold = ulong.max; // `expected` before the thread found the file

        shared size_t written;
        shared ulong expected = notTold; // the size of the file; set once the file has it
        shared bool done;
        TrText failure; // written before `done`
        bool damaged; // ditto
    }

    private MappedVolumes _archive; // read by the thread while it runs, closed by it at its end
    private string _inner;
    private AnonFile _file; // written by the thread only
    private Thread _thread;
    private shared bool _stop; // stop() asks the thread to stop
    private Told _told;

    private void run()
    {
        _told.failure = failureOf({
            ulong size;
            const kind = archiveKindOf(_archive.first);
            auto stream = memberStream(_archive.set, kind, _inner, size, () => atomicLoad(_stop));
            scope (exit)
                stream.close();
            presize(size);
            atomicStore!(MemoryOrder.rel)(_told.expected, size);
            auto buffer = new ubyte[chunkSize];
            size_t written;
            while (!atomicLoad(_stop))
            {
                const n = readOrEnd(stream, buffer);
                // A read of a page of the archive whose disk is gone gives zeros: none of them is written
                if (_archive.lost)
                    break;
                if (n == 0)
                    break;
                _file.writeAt(written, buffer[0 .. n]);
                written += n;
                atomicStore!(MemoryOrder.rel)(_told.written, written);
            }
        });
        // Whatever it ended with, zeros read from the archive told it: why it ended is the disk
        if (_archive.lost)
        {
            _told.failure = archiveGone();
            _told.damaged = false;
        }
        // Nothing reads the archive any more: its volumes are let go now, not when the source is
        // closed (each takes a range of the guard against a disk gone, which all logs share).
        // stop() closes it after the thread is joined: never at once
        _archive.close();
        atomicStore!(MemoryOrder.rel)(_told.done, true);
    }

    //! The next bytes of the file, 0 at its end; one whose bytes aren't those archived ends as any other, told damaged
    private size_t readOrEnd(ByteStream stream, ubyte[] buffer)
    {
        try
            return stream.read(buffer);
        catch (ArchiveSumDiffers)
            _told.damaged = true;
        return 0;
    }

    //! @brief Sets the file to `size` (as the archive tells it, 0: not told) before it is written, in
    //! whole 64K pieces (the allocation granularity of Windows): a mapping made then is all of it a
    //! view of the file (MappedFile.of), none read at once into memory of its own, which wouldn't
    //! show what is written later. A size refused (a file system without holes, the disk full)
    //! leaves the file empty: it grows as it is written, as one of a size not told
    private void presize(ulong size) nothrow
    {
        enum ulong piece = 1 << 16;
        if (size == 0)
            return;
        try
            _file.setSize((size + piece - 1) & ~(piece - 1));
        catch (Exception)
        {
            try
                _file.setSize(0);
            catch (Exception)
            {
            }
        }
    }
}

//! @brief Runs what the thread of Unpacking does. An `Error` ends it as an exception does, logged:
//! the thread must go on to tell the source it is done, or the log would load for ever
//! @return why it failed; empty if it ended well, or was stopped (closed: nobody reads it any more)
private TrText failureOf(scope void delegate() unpack) nothrow
{
    import utils.fatal : logError;

    try
        unpack();
    catch (ArchiveStopped)
    {
    }
    catch (TrTextException e)
        return e.text;
    catch (Exception e)
        return trText("can't unpack the file: {reason}", "reason", e.msg);
    catch (Throwable e)
    {
        logError("an error ended", "the thread that unpacks a file of an archive", e);
        return trText("an internal error");
    }
    return TrText.init;
}

@("failureOf: why the unpacking ended, by an Error too; none if it was stopped or ended well")
unittest
{
    import utils.fatal : fatalsOf;

    assert(failureOf({ }).empty);
    assert(failureOf({ throw new ArchiveStopped; }).empty);
    assert(failureOf({ throw new TrTextException(trText("why")); }).text == "why");
    assert(!failureOf({ throw new Exception("disk"); }).empty);
    const logged = fatalsOf({ assert(!failureOf({ throw new Error("a bug"); }).empty); });
    assert(logged.length == 1);
}

version (unittest)
{
    import core.time : msecs, MonoTime;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.samples : textOf, zipOf;

    // Polls till the source ended
    private void pollToEnd(ArchiveSource source)
    {
        const deadline = MonoTime.currTime + testWaitLimit;
        while (!source.state.ended)
        {
            assert(MonoTime.currTime < deadline, "the source didn't end");
            source.poll();
            Thread.sleep(1.msecs);
        }
    }
}

@("ArchiveSource: a file of a zip is filling, then ended with its bytes, its size expected")
unittest
{
    const folder = testFolder("archive_source_zip");
    scope (exit)
        rmdirRecurse(folder);
    const content = textOf(3_000_000);
    const path = buildPath(folder, "a.zip");
    write(path, zipOf("dir/a.log", content));
    auto source = new ArchiveSource(path, "dir/a.log", folder);
    scope (exit)
        source.close();
    assert(!source.isStream);
    const first = source.state;
    assert(first.filling || first.ended, "filling till it ended");
    pollToEnd(source);
    const last = source.state;
    assert(!last.filling && last.ended && last.failure.empty && !last.damaged);
    assert(last.tail == content.length && last.expected == content.length);
    assert(source.data == content);
}

@("ArchiveSource: a file of a tar.gz of volumes, whichever volume is named")
unittest
{
    import std.format : format;
    import utils.archive.samples : cutEvery, gzipped, tarEnd, tarMember;

    const folder = testFolder("archive_source_volumes");
    scope (exit)
        rmdirRecurse(folder);
    const content = textOf(300_000);
    const parts = cutEvery(gzipped(tarMember("a.log", content) ~ tarEnd()), 2000);
    assert(parts.length > 2);
    foreach (i, part; parts)
        write(buildPath(folder, "a.tar.gz." ~ format("%03d", i + 1)), part);
    auto source = new ArchiveSource(buildPath(folder, "a.tar.gz.002"), "a.log", folder);
    scope (exit)
        source.close();
    pollToEnd(source);
    assert(source.state.failure.empty, source.state.failure.text);
    assert(source.data == content);
    assert(source._unpacking._archive.set.count == 0, "the volumes let go once unpacked, not when closed");
}

@("ArchiveSource: no bytes till polled, then the whole file mapped at once, sized as told in whole 64K pieces")
unittest
{
    const folder = testFolder("archive_source_sized");
    scope (exit)
        rmdirRecurse(folder);
    const content = textOf(5_000_000);
    const path = buildPath(folder, "a.zip");
    write(path, zipOf("a.log", content));
    auto source = new ArchiveSource(path, "a.log", folder);
    scope (exit)
        source.close();
    assert(source.data.length == 0 && source.state.tail == 0, "mapped by a poll only");
    const deadline = MonoTime.currTime + testWaitLimit;
    while (atomicLoad(source._mapping) == Mapping.none)
    {
        assert(MonoTime.currTime < deadline, "never mapped");
        source.poll();
        Thread.sleep(1.msecs);
    }
    // The size set before a byte is written: the mapping is the whole file as soon as it is made
    const mapped = source._data.data.length;
    assert(mapped >= content.length && mapped % (1 << 16) == 0, "the size told, in whole 64K pieces");
    assert(source.data.length <= source._unpacking.written, "never past what is written: zeros there");
    pollToEnd(source);
    assert(source.data == content && source.state.tail == content.length);
}

@("ArchiveSource: a size told wrong by the archive, bigger or smaller: the bytes of the file as they are")
unittest
{
    import std.algorithm : countUntil;
    import std.bitmanip : nativeToLittleEndian;

    const folder = testFolder("archive_source_lie");
    scope (exit)
        rmdirRecurse(folder);
    const content = textOf(300_000);
    foreach (told; [content.length + 200_000, content.length / 3, uint.max])
    {
        auto zip = zipOf("a.log", content);
        const at = zip.countUntil(cast(const(ubyte)[]) "PK\x01\x02"); // the central directory
        zip[at + 24 .. at + 28] = nativeToLittleEndian(cast(uint) told);
        const path = buildPath(folder, "a.zip");
        write(path, zip);
        auto source = new ArchiveSource(path, "a.log", folder);
        scope (exit)
            source.close();
        pollToEnd(source);
        const last = source.state;
        assert(last.failure.empty && last.tail == content.length);
        assert(source.data == content);
    }
}

version (Posix)
@("Unpacking: the disk of the archive gone, it ends with why, the zeros read not taken for its bytes")
unittest
{
    import core.sys.posix.unistd : truncate;
    import std.string : toStringz;
    import utils.archive.archive : archiveGone;
    import utils.archive.samples : zipOf;

    const folder = testFolder("archive_source_gone");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.zip");
    write(path, zipOf(["a.log"], [textOf(3_000_000)], false)); // stored: the zeros would be copied as they are
    auto unpacking = new Unpacking(path, "a.log", folder);
    scope (exit)
        unpacking.stop();
    // The pages of the mapping past the end of a truncated file fault, as those of a disk pulled out
    assert(truncate(path.toStringz, 0) == 0);
    unpacking.start();
    const deadline = MonoTime.currTime + testWaitLimit;
    while (!unpacking.done)
    {
        assert(MonoTime.currTime < deadline, "it didn't end");
        Thread.sleep(1.msecs);
    }
    assert(unpacking.failure == archiveGone(), unpacking.failure.text);
    assert(unpacking.written == 0, "none of the zeros written");
}

@("cantTakeRest: done, short of what was written, and no room for it")
unittest
{
    assert(cantTakeRest(true, 100, 200, 0), "no room: the mapping doesn't grow");
    assert(cantTakeRest(true, 100, 200, 150), "more than its room");
    assert(!cantTakeRest(true, 100, 200, 1000), "it grows by the next polls");
    assert(!cantTakeRest(false, 100, 200, 0), "the thread writes still");
    assert(!cantTakeRest(true, 200, 200, 0), "all taken");
}

@("ArchiveSource: a file of a gz by the path of the gz")
unittest
{
    import utils.archive.samples : gzipped;

    const folder = testFolder("archive_source_gz");
    scope (exit)
        rmdirRecurse(folder);
    const content = textOf(100_000);
    const gz = gzipped(content);
    const path = buildPath(folder, "trace.log.gz");
    write(path, gz);
    auto source = new ArchiveSource(path, "", folder);
    scope (exit)
        source.close();
    pollToEnd(source);
    assert(source.data == content);
}

@("ArchiveSource: no such file in the archive, or a damaged one: it ended with why")
unittest
{
    const folder = testFolder("archive_source_failed");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.zip");
    write(path, zipOf("a.log", textOf(10)));
    auto missing = new ArchiveSource(path, "b.log", folder);
    scope (exit)
        missing.close();
    pollToEnd(missing);
    assert(!missing.state.failure.empty && missing.state.tail == 0);

    auto bytes = zipOf("a.log", textOf(200_000));
    bytes[60 .. 200] = 0xFF; // the deflated bytes
    const damaged = buildPath(folder, "damaged.zip");
    write(damaged, bytes);
    auto bad = new ArchiveSource(damaged, "a.log", folder);
    scope (exit)
        bad.close();
    pollToEnd(bad);
    assert(!bad.state.failure.empty, "the failure told");
}

@("ArchiveSource: a file whose bytes aren't those archived ends with all of them, damaged, no failure")
unittest
{
    import std.algorithm : countUntil;

    const folder = testFolder("archive_source_sum");
    scope (exit)
        rmdirRecurse(folder);
    auto content = textOf(200_000).dup;
    auto zip = zipOf(["a.log"], [content], false); // stored
    const at = cast(size_t) zip.countUntil(content[0 .. 100]) + 150_000;
    zip[at] ^= 1;
    content[150_000] ^= 1;
    const path = buildPath(folder, "a.zip");
    write(path, zip);
    auto source = new ArchiveSource(path, "a.log", folder);
    scope (exit)
        source.close();
    pollToEnd(source);
    const last = source.state;
    assert(last.damaged && last.failure.empty, last.failure.text);
    assert(source.data == content, "every byte there");
}

@("ArchiveSource: a gz whose sum differs ends with all of its bytes, damaged, no failure; one cut in its trailer fails")
unittest
{
    import utils.archive.samples : gzipped, withWrongSum;

    const folder = testFolder("archive_source_gz_sum");
    scope (exit)
        rmdirRecurse(folder);
    const content = textOf(200_000);
    const gz = withWrongSum(gzipped(content));
    foreach (cut; [0, 2])
    {
        const path = buildPath(folder, cut ? "cut.log.gz" : "a.log.gz");
        write(path, gz[0 .. $ - cut]);
        auto source = new ArchiveSource(path, "", folder);
        scope (exit)
            source.close();
        pollToEnd(source);
        const last = source.state;
        assert(last.failure.empty == (cut == 0), last.failure.text);
        assert(last.damaged == (cut == 0));
        assert(cut || source.data == content, "every byte there");
    }
}

@("ArchiveSource: not an archive, or no file at all: it can't be made")
unittest
{
    import std.exception : assertThrown;

    const folder = testFolder("archive_source_none");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.log");
    write(path, textOf(100));
    assertThrown!TrTextException(new ArchiveSource(path, "x", folder));
    assertThrown(new ArchiveSource(buildPath(folder, "none.zip"), "x", folder));
}

@("ArchiveSource: closed while it unpacks, the thread stops and the data is gone")
unittest
{
    const folder = testFolder("archive_source_closed");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.zip");
    write(path, zipOf("a.log", textOf(20_000_000)));
    auto source = new ArchiveSource(path, "a.log", folder);
    scope (exit)
        source.close();
    const deadline = MonoTime.currTime + testWaitLimit;
    while (source.data.length == 0)
    {
        assert(MonoTime.currTime < deadline, "no bytes");
        source.poll();
        Thread.sleep(1.msecs);
    }
    assert(source._unpacking._thread !is null);
    source.close();
    source.close(); // idempotent
    assert(source._unpacking._thread is null, "the thread joined");
    assert(source.data.length == 0 && source.state.ended);
}
