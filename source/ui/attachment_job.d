//! A work over a file sent in a log (AttachmentBytes, opened by its document) in the background, on a
//! BackgroundSlot of its own: the window stays live while a big file is read, and the work can be
//! cancelled. What every such work shares: it ends done, cancelled or failed (an Error too: "an
//! internal error"), the file is closed once it ended (its hold of the log goes then, not by the GC),
//! the UI thread sees it ended and joins it. Its works: the save of a file (ui/attachment_save), the
//! read of its text (ui/attachment_text_read). Free of Sciter.
module ui.attachment_job;

import domain.attachments : AttachmentBytes;
import utils.background_slot : BackgroundSlot;
import utils.tr_text : TrText;

import core.atomic : atomicLoad, atomicStore;

//! A work running or ended: a field of its owner, made in its constructor (AttachmentJob(null)), which
//! starts it once (start()), cancels it and joins it
//! (join(), or by destroying the owner: the slot's destructor joins, never the GC's finalizer). Not copied:
//! its thread has its address
struct AttachmentJob
{
    //! How it ended: done (neither), cancelled, or failed and why
    struct Outcome
    {
        bool cancelled, failed;
        TrText failure;
    }

    //! The work, on the thread of the job: reads `file`, asks `cancelled` between its steps.
    //! Returns: true if done, false if it stopped for a cancel. Throws for a failure
    alias Work = bool delegate(AttachmentBytes file, scope bool delegate() cancelled);

    private AttachmentBytes _file; // closed by the job once it ended
    private Work _work;
    private BackgroundSlot _slot;
    private shared bool _ended;
    private Outcome _outcome; // set by the job before _ended, read after it

    @disable this(this);

    //! A job not started: made in the constructor of its owner (its slot can't be made by default)
    this(typeof(null))
    {
        _slot = BackgroundSlot(null);
    }

    //! Starts `work` over `file`, once, where the job stays (its thread takes its address); `file` is
    //! closed once it ended. Throws if its thread doesn't start (the file is not closed then: the caller
    //! still owns it)
    void start(AttachmentBytes file, Work work)
    {
        assert(_file is null, "started once");
        _file = file;
        _work = work;
        if (!_slot.runTask(&run))
            throw new Exception("the work didn't start");
    }

    //! It is done, failed or was cancelled: join() doesn't wait
    bool ended() const
    {
        return atomicLoad(_ended);
    }

    //! Stops it at its next step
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

    private void run(BackgroundSlot.Ctx* ctx)
    {
        import utils.tr_text : trText, trTextOf;

        bool told; // its outcome is set: done, cancelled or failed
        // Whatever ends it, an Error too (an assert, a range, the memory): it ends failed, the log is let
        // go, and the UI thread sees it ended
        scope (exit)
        {
            if (!told)
            {
                _outcome.failed = true;
                _outcome.failure = trText("an internal error");
            }
            _file.close();
            atomicStore(_ended, true);
        }
        try
        {
            _outcome.cancelled = !_work(_file, () => ctx.cancelled);
            told = true;
        }
        catch (Exception e)
        {
            _outcome.failed = true;
            _outcome.failure = trTextOf(e);
            told = true;
        }
    }
}

version (unittest)
{
    import utils.tr_text : english;
    import core.atomic : atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;

    //! A file of three packets; `gate`: the second waits for it to open, or for a cancel. The file of the
    //! tests of every work of a job
    package final class FakeBytes : AttachmentBytes
    {
        shared bool gate = true, failMidway, errorMidway, closed;
        immutable(ubyte)[] content; // set: the file is these bytes, one packet, no gate
        ulong told; // the size its start told, 0: not known
        bool partial; // not every packet of the file is among them
        shared size_t waiting; // the packet that waits at the gate is written

        size_t packets() const
        {
            return content !is null ? 1 : 3;
        }

        ulong size() const
        {
            return told;
        }

        bool complete() const
        {
            return !partial;
        }

        ulong write(scope void delegate(const(ubyte)[] bytes) write, scope bool delegate() cancelled)
        {
            import utils.tr_text : trText, TrTextException;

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
                throw new TrTextException(trText("the log is no longer available"));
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

    //! A job of a test: on the heap, as a field of its owner would be
    private final class Owner
    {
        AttachmentJob job;
        ubyte[] read; // what its work read

        this()
        {
            job = AttachmentJob(null);
        }

        //! Reads the file in turn, stops at a cancel
        bool work(AttachmentBytes file, scope bool delegate() cancelled)
        {
            file.write((const(ubyte)[] bytes) { read ~= bytes; }, cancelled);
            return !cancelled();
        }
    }

    //! Waits for `job` to end, 5 s at most
    private void waitEnd(ref AttachmentJob job)
    {
        const until = MonoTime.currTime + 5.seconds;
        while (!job.ended && MonoTime.currTime < until)
            Thread.sleep(1.msecs);
        assert(job.ended, "it ends");
        job.join();
    }
}

@("AttachmentJob: the work runs in the background, ends done; the file opened is closed")
unittest
{
    auto owner = new Owner;
    auto bytes = new FakeBytes;
    owner.job.start(bytes, &owner.work);
    waitEnd(owner.job);
    assert(!owner.job.outcome.failed && !owner.job.outcome.cancelled);
    assert(owner.read == [1, 2, 3, 4, 5]);
    assert(atomicLoad(bytes.closed), "its hold of the log goes");
}

@("AttachmentJob: a cancel stops the work at its next step, it ends cancelled; the file is closed")
unittest
{
    auto owner = new Owner;
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    owner.job.start(bytes, &owner.work);
    bytes.waitAtGate();
    owner.job.cancel(); // the gate stays shut: the cancel alone ends it
    waitEnd(owner.job);
    assert(owner.job.outcome.cancelled && !owner.job.outcome.failed);
    assert(atomicLoad(bytes.closed));
}

@("AttachmentJob: a failure is told why; an Error ends it failed, an internal error, the file closed")
unittest
{
    import std.algorithm.searching : canFind;

    auto owner = new Owner;
    auto failing = new FakeBytes;
    atomicStore(failing.failMidway, true);
    owner.job.start(failing, &owner.work);
    waitEnd(owner.job);
    assert(owner.job.outcome.failed && !owner.job.outcome.cancelled);
    assert(english(owner.job.outcome.failure) == "the log is no longer available");

    auto broken = new Owner;
    auto bug = new FakeBytes;
    atomicStore(bug.errorMidway, true);
    broken.job.start(bug, &broken.work);
    waitEnd(broken.job);
    const why = english(broken.job.outcome.failure);
    assert(broken.job.outcome.failed && why.canFind("internal error") && !why.canFind("a bug"),
        "an internal error, not the words of the Error: " ~ why);
    assert(atomicLoad(bug.closed), "its hold of the log goes");
}

@("AttachmentJob: join waits for it after a cancel; destroying its owner joins it too")
unittest
{
    auto owner = new Owner;
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    owner.job.start(bytes, &owner.work);
    bytes.waitAtGate();
    owner.job.cancel();
    owner.job.join();
    assert(owner.job.ended && owner.job.outcome.cancelled);

    auto other = new Owner;
    auto stuck = new FakeBytes;
    atomicStore(stuck.gate, false);
    other.job.start(stuck, &other.work);
    stuck.waitAtGate();
    destroy(other); // the slot's destructor cancels and joins
    assert(atomicLoad(stuck.closed));
}
