//! The save of a file sent in a log (AttachmentBytes, opened by its document) into a file of the
//! user, in the background (ui/attachment_job): the window stays live while a big file is written, it
//! can be followed and cancelled. It is written whole or not at all (utils/whole_file): a file saved over
//! stays as it was if the save fails or is cancelled, a link stays and the file it leads to is written, a read-only
//! file is refused, and no other file of the user is touched. The UI
//! thread starts it, reads its progress, cancels it and joins it. Free of Sciter.
module ui.attachment_save;

import domain.attachments : AttachmentBytes, missingBytesOf;
import ui.attachment_job : AttachmentJob;
import utils.tr_text : trText;

import core.atomic : atomicLoad, atomicOp;

//! A save running or ended. Started by the constructor; join() once it ended (ended()), or
//! after cancel()
final class AttachmentSave
{
    //! How far it got: packets written of those to be written
    struct Progress
    {
        size_t written, packets;
    }

    //! How it ended: written (neither), cancelled, or failed and why ("Can't save the file: ...")
    alias Outcome = AttachmentJob.Outcome;

    immutable string path; // where it goes

    private immutable size_t _packets; // of the file
    private shared size_t _written; // packets
    private ulong _missingBytes; // set by the work before the job ended, read after it
    private AttachmentJob _job;

    //! Starts the save of `file` to `path`; `file` is closed once it ended
    this(string path, AttachmentBytes file)
    {
        this.path = path;
        _packets = file.packets;
        _job = AttachmentJob(null);
        _job.start(file, &save);
    }

    //! Read on any thread while it runs
    Progress progress() const
    {
        return Progress(atomicLoad(_written), _packets);
    }

    //! It wrote its file, failed or was cancelled: join() doesn't wait
    bool ended() const
    {
        return _job.ended;
    }

    //! Stops it at the next packet: nothing is left of what it wrote
    void cancel()
    {
        _job.cancel();
    }

    //! Waits for it to end (cancel() first not to wait for the whole file)
    void join()
    {
        _job.join();
    }

    //! How it ended: once ended()
    Outcome outcome() const
    {
        auto outcome = _job.outcome;
        if (outcome.failed)
            outcome.failure = trText("Can't save the file: {reason}", "reason", outcome.failure);
        return outcome;
    }

    //! The bytes the file written is shorter than its size in the log though all its packets came (missingBytesOf): 0 for a
    //! file still coming or with packets missing (its name says so: saveName of the script), and if it failed or was
    //! cancelled. Once ended()
    ulong missingBytes() const
    {
        assert(ended, "it runs");
        return _missingBytes;
    }

    //! The work of the job: the bytes to `path`, whole or not at all, whatever ends it (a cancel, a failure, an Error)
    private bool save(AttachmentBytes file, scope bool delegate() cancelled)
    {
        import utils.whole_file : writeWhole;

        ulong length;
        try
            writeWhole(path, (scope toFile) {
                length = file.write((const(ubyte)[] packet) {
                    toFile(packet);
                    atomicOp!"+="(_written, 1);
                }, cancelled);
                if (cancelled())
                    throw new Cancelled;
            });
        catch (Cancelled)
            return false;
        _missingBytes = file.complete ? missingBytesOf(file.size, length) : 0;
        return true;
    }
}

// Stops the writing of a file (writeWhole) for a cancel
private final class Cancelled : Exception
{
    this()
    {
        super("cancelled");
    }
}

version (unittest)
{
    import ui.attachment_job : FakeBytes;
    import core.atomic : atomicStore;
    import std.file : exists, mkdirRecurse, read, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;

    package string testDir(string name)
    {
        import std.conv : to;
        import std.process : thisProcessID;

        const dir = buildPath(tempDir(), "attachment_save_" ~ name ~ "_" ~ thisProcessID.to!string);
        mkdirRecurse(dir);
        return dir;
    }

    // The names of the files in `dir`, sorted
    private string[] filesOf(string dir)
    {
        import std.algorithm.iteration : map;
        import std.algorithm.sorting : sort;
        import std.array : array;
        import std.file : dirEntries, SpanMode;
        import std.path : baseName;

        return dirEntries(dir, SpanMode.shallow).map!(e => baseName(e.name)).array.sort.release;
    }

    //! Waits for `save` to end, 5 s at most
    private void waitEnd(AttachmentSave save)
    {
        const until = MonoTime.currTime + 5.seconds;
        while (!save.ended && MonoTime.currTime < until)
            Thread.sleep(1.msecs);
        assert(save.ended, "it ends");
        save.join();
    }
}

@("AttachmentSave: the file is written in the background, beside its path and then put in its place; the file opened is closed")
unittest
{
    const dir = testDir("whole");
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");
    auto bytes = new FakeBytes;
    auto save = new AttachmentSave(path, bytes);
    waitEnd(save);
    assert(!save.outcome.failed && !save.outcome.cancelled);
    assert(save.progress == AttachmentSave.Progress(3, 3));
    assert(cast(const(ubyte)[]) read(path) == [1, 2, 3, 4, 5]);
    assert(filesOf(dir) == ["a.bin"], "nothing else is left");
    assert(atomicLoad(bytes.closed), "its hold of the log goes");
}

@("AttachmentSave: a file of the user named <path>.part is neither written nor removed")
unittest
{
    const dir = testDir("theirs");
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");
    write(path ~ ".part", "theirs");
    auto failing = new FakeBytes;
    atomicStore(failing.failMidway, true);
    waitEnd(new AttachmentSave(path, failing));
    assert(exists(path ~ ".part") && cast(const(char)[]) read(path ~ ".part") == "theirs", "kept through a failure");
    waitEnd(new AttachmentSave(path, new FakeBytes));
    assert(exists(path ~ ".part") && cast(const(char)[]) read(path ~ ".part") == "theirs", "and a save");
    assert(filesOf(dir) == ["a.bin", "a.bin.part"]);
}

@("AttachmentSave: its progress while it runs, in packets")
unittest
{
    const dir = testDir("progress");
    scope (exit)
        rmdirRecurse(dir);
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    auto save = new AttachmentSave(buildPath(dir, "a.bin"), bytes);
    bytes.waitAtGate();
    assert(save.progress == AttachmentSave.Progress(1, 3) && !save.ended);
    atomicStore(bytes.gate, true);
    waitEnd(save);
}

@("AttachmentSave: a cancel stops it at the next packet; no file is left, one saved over stays")
unittest
{
    const dir = testDir("cancel");
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");
    write(path, "old");
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    auto save = new AttachmentSave(path, bytes);
    bytes.waitAtGate();
    save.cancel(); // the gate stays shut: the cancel alone ends it
    waitEnd(save);
    assert(save.outcome.cancelled && !save.outcome.failed);
    assert(cast(const(char)[]) read(path) == "old" && filesOf(dir) == ["a.bin"]);
    assert(atomicLoad(bytes.closed));
}

@("AttachmentSave: a failure is told, the bytes written are not left behind")
unittest
{
    import std.algorithm.searching : endsWith;
    import utils.tr_text : english;

    const dir = testDir("failure");
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");
    auto bytes = new FakeBytes;
    atomicStore(bytes.failMidway, true);
    auto save = new AttachmentSave(path, bytes);
    waitEnd(save);
    assert(save.outcome.failed && !save.outcome.cancelled);
    const why = english(save.outcome.failure);
    enum reason = "the log is no longer available";
    // Something stands before the reason: that the file wasn't saved
    assert(why.endsWith(reason) && why.length > reason.length, "that the file wasn't saved, and why: " ~ why);
    assert(filesOf(dir).length == 0, "nothing is left");

    auto nowhere = new AttachmentSave(buildPath(dir, "no", "such", "b.bin"), new FakeBytes);
    waitEnd(nowhere);
    assert(nowhere.outcome.failed, "a folder that isn't there");
}

@("AttachmentSave: an Error ends it failed, not written; the bytes written are not left behind")
unittest
{
    import std.algorithm.searching : canFind, endsWith;
    import utils.tr_text : english;

    const dir = testDir("error");
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");
    auto bytes = new FakeBytes;
    atomicStore(bytes.errorMidway, true);
    auto save = new AttachmentSave(path, bytes);
    waitEnd(save);
    assert(save.outcome.failed && !save.outcome.cancelled);
    const failure = save.outcome.failure;
    assert(failure.values.length == 1, "that the file wasn't saved, and why: " ~ english(failure));
    const why = english(failure), reason = english(failure.values[0]);
    // Something stands before the reason: that the file wasn't saved
    assert(reason.canFind("internal error") && why.endsWith(reason) && why.length > reason.length
        && !why.canFind("a bug"), why);
    assert(filesOf(dir).length == 0, "nothing is left");
    assert(atomicLoad(bytes.closed), "its hold of the log goes");
}

@("AttachmentSave: join waits for it after a cancel")
unittest
{
    const dir = testDir("join");
    scope (exit)
        rmdirRecurse(dir);
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    auto save = new AttachmentSave(buildPath(dir, "a.bin"), bytes);
    bytes.waitAtGate();
    save.cancel();
    save.join();
    assert(save.ended && save.outcome.cancelled);
}
