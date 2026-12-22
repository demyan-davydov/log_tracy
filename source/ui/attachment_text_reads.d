//! The reads of the text of files sent in the logs (ui/attachment_text_read), at most one wanted for
//! each document: a new one gives the one before up (cancelled, never told), and so does the tab of
//! its document closing or its log opened anew. What the script is told: the end of each read wanted
//! (onAttachmentText: `{read}` and the text apart, or `{read, error}`). Polled by the session on the UI
//! thread. Free of Sciter.
module ui.attachment_text_reads;

import domain.attachments : AttachmentBytes;
import domain.document_id : DocumentId;
import ui.attachment_text_read : AttachmentTextRead;
import utils.tr_text : TrText;

//! The end of a read, for the script: onAttachmentText(docId, json[, text]). The text goes apart from
//! the JSON, in UTF-16 as it was made: the UI thread neither converts nor escapes it, the script doesn't
//! parse it
struct TextNews
{
    DocumentId docId;
    string json; // {read} or {read, error}
    wstring text; // the whole text of the file, safe for the DOM: if hasText
    bool hasText; // read: the text is told (an empty file too)
}

//! The reads of the application
final class AttachmentTextReads
{
    private AttachmentTextRead[DocumentId] _wanted; // the one read of each document whose end is told
    private AttachmentTextRead[] _given; // given up, joined once they ended
    private ulong _serial; // of the read started last

    //! @brief Starts reading `file` for the document `docId`: the read of it before is given up
    //! @returns the number of the read, that its news carries
    ulong start(DocumentId docId, AttachmentBytes file)
    {
        giveUp(docId);
        // A read that doesn't start (its thread refused) would never let the log go: the ring of a
        // stream would cut no further
        scope (failure)
            file.close();
        auto read = new AttachmentTextRead(++_serial, file);
        _wanted[docId] = read;
        return read.serial;
    }

    //! The read of the document, if any, is given up: cancelled, its end never told
    void giveUp(DocumentId docId)
    {
        auto read = _wanted.get(docId, null);
        if (read is null)
            return;
        _wanted.remove(docId);
        read.cancel();
        _given ~= read;
    }

    //! @brief What the script is to be told now: the end of each read wanted that ended; the reads
    //! given up that ended are joined
    //! @param translate - a failure in the language of the interface
    TextNews[] take(scope string delegate(TrText) translate)
    {
        import std.algorithm : remove;
        import std.json : JSONValue;

        foreach (ref read; _given)
            if (read.ended)
                drop(read);
        _given = _given.remove!(read => read is null);

        TextNews[] news;
        DocumentId[] ended;
        foreach (docId, read; _wanted)
        {
            if (!read.ended)
                continue;
            ended ~= docId;
            const outcome = read.outcome;
            if (outcome.failed)
                news ~= TextNews(docId, JSONValue([
                    "read": JSONValue(read.serial),
                    "error": JSONValue(translate(outcome.failure)),
                ]).toString());
            else if (!outcome.cancelled)
                news ~= TextNews(docId, JSONValue(["read": read.serial]).toString(), read.text, true);
        }
        foreach (docId; ended)
        {
            drop(_wanted[docId]);
            _wanted.remove(docId);
        }
        return news;
    }

    version (unittest)
    {
        //! A read runs: wanted or given up and not joined yet
        bool busy() const
        {
            return _wanted.length || _given.length;
        }
    }

    //! The application ends: every read is cancelled and waited for
    void stop()
    {
        foreach (read; _wanted.byValue)
            read.cancel();
        foreach (read; _given)
            read.cancel();
        foreach (read; _wanted.byValue)
            drop(read);
        foreach (read; _given)
            drop(read);
        _wanted = null;
        _given = null;
    }

    //! A read that ended or was cancelled is joined and goes now, not by the GC (whose finalizer must
    //! not join a thread); its slot in `_given` is null after
    private void drop(ref AttachmentTextRead read)
    {
        read.join();
        destroy(read);
        read = null;
    }
}

version (unittest)
{
    import ui.attachment_job : FakeBytes;
    import utils.tr_text : english;
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;
    import std.json : parseJSON;

    //! The news till no read runs (5 s at most), a failure put by `translate` (english if none)
    private TextNews[] newsTillIdle(AttachmentTextReads reads, string delegate(TrText) translate = null)
    {
        if (translate is null)
            translate = (TrText t) => english(t);
        TextNews[] all;
        const until = MonoTime.currTime + 5.seconds;
        do
        {
            all ~= reads.take(translate);
            Thread.sleep(1.msecs);
        }
        while (reads.busy && MonoTime.currTime < until);
        return all;
    }

    private FakeBytes textBytes(string text)
    {
        auto bytes = new FakeBytes;
        bytes.content = cast(immutable(ubyte)[]) text;
        return bytes;
    }
}

@("AttachmentTextReads: the end of a read is told once, with its document and its number; the text apart, in UTF-16")
unittest
{
    auto reads = new AttachmentTextReads;
    const doc = DocumentId(3);
    const read = reads.start(doc, textBytes("abc"));
    assert(read != 0);
    const news = newsTillIdle(reads);
    assert(news.length == 1 && news[0].docId == doc);
    assert(parseJSON(news[0].json).object.keys == ["read"] && parseJSON(news[0].json)["read"].integer == read,
        "the JSON carries no text: the script parses only it");
    assert(news[0].hasText && news[0].text == "abc"w);
    assert(reads.take((TrText t) => english(t)).length == 0, "told once");

    reads.start(doc, textBytes(""));
    const empty = newsTillIdle(reads);
    assert(empty.length == 1 && empty[0].hasText && empty[0].text.length == 0, "an empty file has its text too");
}

@("AttachmentTextReads: a new read of a document gives the one before up, never told; another document's goes on")
unittest
{
    auto reads = new AttachmentTextReads;
    auto slow = new FakeBytes;
    atomicStore(slow.gate, false);
    const first = reads.start(DocumentId(1), slow);
    slow.waitAtGate();
    const other = reads.start(DocumentId(2), textBytes("other"));
    const second = reads.start(DocumentId(1), textBytes("second"));
    assert(first != second && second != other);
    const news = newsTillIdle(reads);
    assert(news.length == 2, "the read given up is not told");
    foreach (n; news)
    {
        const told = parseJSON(n.json);
        if (n.docId == DocumentId(1))
            assert(told["read"].integer == second && n.text == "second"w);
        else
            assert(told["read"].integer == other && n.text == "other"w);
    }
    assert(atomicLoad(slow.closed), "the read given up let its log go");
}

@("AttachmentTextReads: a failure is told in the language of the interface")
unittest
{
    import utils.tr_text : marked;

    auto reads = new AttachmentTextReads;
    auto failing = new FakeBytes;
    atomicStore(failing.failMidway, true);
    const read = reads.start(DocumentId(1), failing);
    const news = newsTillIdle(reads, (TrText t) => marked(t)); // the language of the interface
    assert(news.length == 1);
    const told = parseJSON(news[0].json);
    assert(told["read"].integer == read && told["error"].str == "«the log is no longer available»", news[0].json);
    assert(!news[0].hasText);
}

@("AttachmentTextReads: a read given up (its tab closed) is not told; stop cancels and waits for every read")
unittest
{
    auto reads = new AttachmentTextReads;
    auto slow = new FakeBytes;
    atomicStore(slow.gate, false);
    reads.start(DocumentId(1), slow);
    slow.waitAtGate();
    reads.giveUp(DocumentId(1));
    assert(newsTillIdle(reads).length == 0 && atomicLoad(slow.closed));

    auto stuck = new FakeBytes;
    atomicStore(stuck.gate, false);
    reads.start(DocumentId(2), stuck);
    stuck.waitAtGate();
    reads.stop(); // the gate stays shut: its cancel ends it
    assert(!reads.busy && atomicLoad(stuck.closed));
}
