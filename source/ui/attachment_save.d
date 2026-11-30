//! The save of a file sent in a log (AttachmentBytes, opened by its document) into a file of the
//! user, in the background (a BackgroundSlot of its own): the window stays live while a big file is
//! written, it can be followed and cancelled. Its bytes go to "<path>.part", which takes the place
//! of `path` once they are all there: a file saved over stays as it was if the save fails or is
//! cancelled. The file opened is closed by the save once it ended (its hold of the log goes then,
//! not by the GC). The UI thread starts it, reads its progress, cancels it and joins it. Free of
//! Sciter.
module ui.attachment_save;

import domain.attachments : AttachmentBytes;
import utils.background_slot : BackgroundSlot;
import utils.ui_text : UiText, uiText, uiTextOf;

import core.atomic : atomicLoad, atomicOp, atomicStore;
import std.stdio : File;

//! A save running or ended. Started by the constructor; join() once it ended (ended()), or
//! after cancel()
final class AttachmentSave
{
    //! How far it got: packets written of those to be written
    struct Progress
    {
        size_t written, packets;
    }

    //! How it ended: written (neither), cancelled, or failed and why
    struct Outcome
    {
        bool cancelled, failed;
        UiText failure;
    }

    immutable string path; // where it goes

    private AttachmentBytes _file; // closed by the save once it ended
    private BackgroundSlot _slot;
    private shared size_t _written; // packets
    private shared bool _ended;
    private Outcome _outcome; // set by the save before _ended, read after it

    //! Starts the save of `file` to `path`; `file` is closed once it ended
    this(string path, AttachmentBytes file)
    {
        this.path = path;
        _file = file;
        _slot = BackgroundSlot(null);
        if (!_slot.runTask(&run))
            throw new Exception("the save didn't start");
    }

    //! Read on any thread while it runs
    Progress progress() const
    {
        return Progress(atomicLoad(_written), _file.packets);
    }

    //! It wrote its file, failed or was cancelled: join() doesn't wait
    bool ended() const
    {
        return atomicLoad(_ended);
    }

    //! Stops it at the next packet: nothing is left of what it wrote
    void cancel()
    {
        _slot.cancel();
    }

    //! Waits for it to end (cancel() first not to wait for the whole file)
    void join()
    {
        _slot.shutdown();
    }

    //! How it ended: once ended()
    Outcome outcome() const
    {
        assert(ended, "it runs");
        return _outcome;
    }

    private static final class Cancelled : Exception
    {
        this()
        {
            super("cancelled");
        }
    }

    private void run(BackgroundSlot.Ctx* ctx)
    {
        import std.file : rename;

        const part = path ~ ".part";
        File file;
        bool told; // its outcome is set: written, cancelled or failed
        // Whatever ends it, an Error too (an assert, a range, the memory): nothing is left behind and
        // it ends failed, the log is let go, and the UI thread sees it ended
        scope (exit)
        {
            if (!told)
            {
                removePart(file, part);
                _outcome.failed = true;
                _outcome.failure = uiText("Can't save the file: {reason}", "reason", uiText("an internal error"));
            }
            _file.close();
            atomicStore(_ended, true);
        }
        try
        {
            file = File(part, "wb");
            _file.write((const(ubyte)[] bytes) {
                file.rawWrite(bytes);
                atomicOp!"+="(_written, 1);
            }, () => ctx.cancelled);
            if (ctx.cancelled)
                throw new Cancelled;
            file.close();
            rename(part, path);
            told = true;
        }
        catch (Exception e)
        {
            removePart(file, part);
            if (cast(Cancelled) e)
                _outcome.cancelled = true;
            else
            {
                _outcome.failed = true;
                _outcome.failure = uiText("Can't save the file: {reason}", "reason", uiTextOf(e));
            }
            told = true;
        }
    }

    //! What was written goes: the file closed, its ".part" removed
    private static void removePart(ref File file, string part) nothrow
    {
        import std.file : exists, remove;

        try
        {
            if (file.isOpen)
                file.close();
            if (exists(part))
                remove(part);
        }
        catch (Exception)
        {
        }
    }
}

version (unittest)
{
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

    //! Waits for `save` to end, 5 s at most
    private void waitEnd(AttachmentSave save)
    {
        const until = MonoTime.currTime + 5.seconds;
        while (!save.ended && MonoTime.currTime < until)
            Thread.sleep(1.msecs);
        assert(save.ended, "it ends");
        save.join();
    }

    //! A file of three packets; `gate`: the second waits for it to open, or for a cancel
    package final class FakeBytes : AttachmentBytes
    {
        shared bool gate = true, failMidway, errorMidway, closed;
        immutable(ubyte)[] content; // set: the file is these bytes, one packet, no gate
        shared size_t waiting; // the packet that waits at the gate is written

        size_t packets() const
        {
            return content !is null ? 1 : 3;
        }

        ulong size() const
        {
            return 0;
        }

        ulong write(scope void delegate(const(ubyte)[] bytes) write, scope bool delegate() cancelled)
        {
            import utils.ui_text : UiTextException;

            if (content !is null)
            {
                write(content);
                return content.length;
            }
            write([1, 2]);
            atomicStore(waiting, 1);
            while (!atomicLoad(gate) && !cancelled())
                Thread.sleep(1.msecs);
            if (cancelled())
                return 2;
            if (atomicLoad(failMidway))
                throw new UiTextException(uiText("the log is no longer available"));
            if (atomicLoad(errorMidway))
                throw new Error("a bug"); // an assert, a range, the memory
            write([3, 4]);
            write([5]);
            return 5;
        }

        void close()
        {
            atomicStore(closed, true);
        }

        //! Waits till the first packet is written and the second waits at the gate
        void waitAtGate()
        {
            const until = MonoTime.currTime + 5.seconds;
            while (atomicLoad(waiting) == 0 && MonoTime.currTime < until)
                Thread.sleep(1.msecs);
            assert(atomicLoad(waiting) == 1, "at the gate");
        }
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
    assert(!exists(path ~ ".part"));
    assert(atomicLoad(bytes.closed), "its hold of the log goes");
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
    assert(cast(const(char)[]) read(path) == "old" && !exists(path ~ ".part"));
    assert(atomicLoad(bytes.closed));
}

@("AttachmentSave: a failure is told, the bytes written are not left behind")
unittest
{
    import utils.ui_text : english;

    const dir = testDir("failure");
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");
    auto bytes = new FakeBytes;
    atomicStore(bytes.failMidway, true);
    auto save = new AttachmentSave(path, bytes);
    waitEnd(save);
    assert(save.outcome.failed && !save.outcome.cancelled);
    assert(english(save.outcome.failure) == "Can't save the file: the log is no longer available");
    assert(!exists(path) && !exists(path ~ ".part"));

    auto nowhere = new AttachmentSave(buildPath(dir, "no", "such", "b.bin"), new FakeBytes);
    waitEnd(nowhere);
    assert(nowhere.outcome.failed, "a folder that isn't there");
}

@("AttachmentSave: an Error ends it failed, not written; the bytes written are not left behind")
unittest
{
    import utils.ui_text : english;

    const dir = testDir("error");
    scope (exit)
        rmdirRecurse(dir);
    const path = buildPath(dir, "a.bin");
    auto bytes = new FakeBytes;
    atomicStore(bytes.errorMidway, true);
    auto save = new AttachmentSave(path, bytes);
    waitEnd(save);
    assert(save.outcome.failed && !save.outcome.cancelled);
    assert(english(save.outcome.failure) == "Can't save the file: an internal error");
    assert(!exists(path) && !exists(path ~ ".part"));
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
