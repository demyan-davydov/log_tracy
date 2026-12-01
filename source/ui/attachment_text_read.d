//! The text of a file sent in a log (AttachmentBytes, opened by its document) read in the background
//! (ui/attachment_job) as the File Info page shows it and copies it (ui/attachment_text): the window
//! stays live while a big file is read and decoded, and a read no longer wanted is cancelled. The text
//! is made there in UTF-16, as Sciter takes it: the UI thread only hands it on. The UI thread starts
//! it, cancels it and joins it. Free of Sciter.
module ui.attachment_text_read;

import domain.attachments : AttachmentBytes;
import ui.attachment_job : AttachmentJob;

//! A read running or ended. Started by the constructor; join() once it ended (ended()), or
//! after cancel()
final class AttachmentTextRead
{
    //! How it ended: read (neither: text() is its text), cancelled, or failed and why
    alias Outcome = AttachmentJob.Outcome;

    immutable ulong serial; // the number its end carries: the script takes only the read it waits for

    private wstring _text; // set by the work before it ended, read after
    private AttachmentJob _job;

    //! Starts reading `file`; `file` is closed once it ended
    this(ulong serial, AttachmentBytes file)
    {
        this.serial = serial;
        _job = AttachmentJob(null);
        _job.start(file, &read);
    }

    //! It read its file, failed or was cancelled: join() doesn't wait
    bool ended() const
    {
        return _job.ended;
    }

    //! Stops it at the next packet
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
        return _job.outcome;
    }

    //! The whole text of the file, safe for the DOM: once it ended read
    wstring text() const
    {
        assert(ended && !outcome.failed && !outcome.cancelled, "not read");
        return _text;
    }

    //! The work of the job: the bytes, then their text
    private bool read(AttachmentBytes file, scope bool delegate() cancelled)
    {
        import domain.attachments : readAttachment;
        import ui.attachment_text : attachmentText;

        const bytes = readAttachment(file, size_t.max, cancelled);
        if (cancelled())
            return false;
        _text = attachmentText(bytes);
        if (_text is null)
            _text = ""w; // an empty file: a null string may reach the script as null or undefined
        return true;
    }
}

version (unittest)
{
    import ui.attachment_job : FakeBytes;
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;

    //! Waits for `read` to end, 5 s at most
    package void waitEnd(AttachmentTextRead read)
    {
        const until = MonoTime.currTime + 5.seconds;
        while (!read.ended && MonoTime.currTime < until)
            Thread.sleep(1.msecs);
        assert(read.ended, "it ends");
        read.join();
    }
}

@("AttachmentTextRead: the whole text in the background, safe for the DOM, in UTF-16; the file opened is closed")
unittest
{
    auto bytes = new FakeBytes;
    bytes.content = cast(immutable(ubyte)[]) "a\x00b\nПривет";
    auto read = new AttachmentTextRead(7, bytes);
    waitEnd(read);
    assert(!read.outcome.failed && !read.outcome.cancelled);
    assert(read.serial == 7 && read.text == "a␀b\nПривет"w);
    assert(atomicLoad(bytes.closed), "its hold of the log goes");
}

@("AttachmentTextRead: an empty file is an empty text, not none: Sciter is given \"\", never a null string")
unittest
{
    auto bytes = new FakeBytes;
    bytes.content = cast(immutable(ubyte)[]) "";
    auto read = new AttachmentTextRead(1, bytes);
    waitEnd(read);
    assert(!read.outcome.failed && read.text.length == 0);
    assert(read.text !is null, "a null string may reach the script as null or undefined");
}

@("AttachmentTextRead: a cancel stops it at the next packet, with no text; the file opened is closed")
unittest
{
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    auto read = new AttachmentTextRead(1, bytes);
    bytes.waitAtGate();
    read.cancel(); // the gate stays shut: the cancel alone ends it
    waitEnd(read);
    assert(read.outcome.cancelled && !read.outcome.failed);
    assert(atomicLoad(bytes.closed));
}
