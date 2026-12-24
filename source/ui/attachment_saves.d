//! The save of a file sent in a log the application runs, one at a time (ui/attachment_save): of
//! which document, and what the script is told of it: its progress as it changes
//! (onAttachmentSaveProgress, {id, packets, written}), its end (onAttachmentSaved, {id, path,
//! error, cancelled, missingBytes}). Polled by the session on the UI thread. Free of Sciter.
module ui.attachment_saves;

import domain.attachments : AttachmentBytes;
import domain.document_id : DocumentId;
import ui.attachment_save : AttachmentSave;
import utils.tr_text : TrText;

//! What the script is told of the save: name(docId, json)
struct SaveNews
{
    string name;
    DocumentId docId;
    string json;
}

//! The one save of the application
final class AttachmentSaves
{
    private AttachmentSave _save; // null: none runs
    private DocumentId _docId; // of the save
    private size_t _id; // of the file in the catalog of its document
    private AttachmentSave.Progress _told; // the progress the script was told last

    //! A save runs: no other starts
    bool busy() const
    {
        return _save !is null;
    }

    //! Starts saving `file`, the file `id` of the document `docId`, to `path`: not while busy
    void start(DocumentId docId, size_t id, string path, AttachmentBytes file)
    {
        assert(!busy, "one save at a time");
        _docId = docId;
        _id = id;
        _told = AttachmentSave.Progress.init;
        // A save that doesn't start (its thread refused) would never let the log go: the ring of a
        // stream would cut no further
        scope (failure)
            file.close();
        _save = new AttachmentSave(path, file);
    }

    //! Stops the save running at its next packet: its end tells it was cancelled
    void cancel()
    {
        if (_save !is null)
            _save.cancel();
    }

    //! @brief What the script is to be told now: its end once it ended (none runs then), else its
    //! progress if it changed since it was told; nothing else
    //! @param translate - the failure in the language of the interface
    SaveNews[] take(scope string delegate(TrText) translate)
    {
        import std.format : format;
        import std.json : JSONValue;

        if (_save is null)
            return null;
        if (_save.ended)
        {
            _save.join();
            const outcome = _save.outcome;
            auto told = JSONValue([
                "id": JSONValue(_id),
                "path": JSONValue(_save.path),
                "error": JSONValue(outcome.failed ? translate(outcome.failure) : ""),
                "cancelled": JSONValue(outcome.cancelled),
                "missingBytes": JSONValue(_save.missingBytes),
            ]);
            dropSave();
            return [SaveNews("onAttachmentSaved", _docId, told.toString())];
        }
        const progress = _save.progress;
        if (progress == _told)
            return null;
        _told = progress;
        return [SaveNews("onAttachmentSaveProgress", _docId,
            format(`{"id":%s,"packets":%s,"written":%s}`, _id, progress.packets, progress.written))];
    }

    //! The save of the document `from` is of the document `to` from now on (its tab moved to it):
    //! its news go there
    void moved(DocumentId from, DocumentId to)
    {
        if (_save !is null && _docId == from)
            _docId = to;
    }

    //! The application ends: the save running is cancelled and waited for (no file half written is left)
    void stop()
    {
        if (_save is null)
            return;
        _save.cancel();
        _save.join();
        dropSave();
    }

    //! The save ended and was joined: its slot goes now, not by the GC (whose finalizer must not
    //! join a thread)
    private void dropSave()
    {
        destroy(_save);
        _save = null;
    }
}

version (unittest)
{
    import ui.attachment_job : FakeBytes;
    import ui.attachment_save : testDir;
    import utils.tr_text : english;
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;
    import std.algorithm.searching : endsWith, startsWith;
    import std.file : exists, rmdirRecurse;
    import std.json : parseJSON;
    import std.path : buildPath;

    //! The news till its end (5 s at most), a failure put by `translate` (english if none)
    private SaveNews[] newsTillEnd(AttachmentSaves saves, string delegate(TrText) translate = null)
    {
        if (translate is null)
            translate = (TrText t) => english(t);
        SaveNews[] all;
        const until = MonoTime.currTime + 5.seconds;
        while (saves.busy && MonoTime.currTime < until)
        {
            all ~= saves.take(translate);
            Thread.sleep(1.msecs);
        }
        return all;
    }
}

@("AttachmentSaves: one save at a time; its end is told once, with where it went")
unittest
{
    const dir = testDir("saves_end");
    scope (exit)
        rmdirRecurse(dir);
    auto saves = new AttachmentSaves;
    const doc = DocumentId(7);
    saves.start(doc, 3, buildPath(dir, "a.bin"), new FakeBytes);
    assert(saves.busy);
    const news = newsTillEnd(saves);
    assert(!saves.busy && news.length && news[$ - 1].name == "onAttachmentSaved" && news[$ - 1].docId == doc);
    const told = parseJSON(news[$ - 1].json);
    assert(told["id"].integer == 3 && told["path"].str == buildPath(dir, "a.bin"));
    assert(told["error"].str == "" && !told["cancelled"].boolean);
    assert(saves.take((TrText t) => english(t)).length == 0, "told once");
}

@("AttachmentSaves: the end of a save tells the bytes a file is shorter than told, once all its packets came")
unittest
{
    const dir = testDir("saves_missing");
    scope (exit)
        rmdirRecurse(dir);
    auto saves = new AttachmentSaves;
    long missingOf(ulong told, bool complete = true)
    {
        auto bytes = new FakeBytes;
        bytes.told = told;
        bytes.partial = !complete;
        saves.start(DocumentId(1), 0, buildPath(dir, "a.bin"), bytes);
        return parseJSON(newsTillEnd(saves)[$ - 1].json)["missingBytes"].integer;
    }

    assert(missingOf(5) == 0, "all of them came");
    assert(missingOf(12) == 7, "5 of 12");
    assert(missingOf(0) == 0, "its size is not known");
    assert(missingOf(12, false) == 0, "packets are to come, or are missing: not a word of its size");
}

@("AttachmentSaves: the progress is told as it changes, in packets")
unittest
{
    const dir = testDir("saves_progress");
    scope (exit)
        rmdirRecurse(dir);
    auto saves = new AttachmentSaves;
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    scope (exit)
        atomicStore(bytes.gate, true); // a failed check leaves no thread waiting at it
    saves.start(DocumentId(1), 0, buildPath(dir, "a.bin"), bytes);
    bytes.waitAtGate();
    const first = saves.take((TrText t) => english(t));
    assert(first.length == 1 && first[0].name == "onAttachmentSaveProgress" && first[0].docId == DocumentId(1));
    assert(parseJSON(first[0].json) == parseJSON(`{"id":0,"packets":3,"written":1}`), first[0].json);
    assert(saves.take((TrText t) => english(t)).length == 0, "not again while it doesn't change");
    atomicStore(bytes.gate, true);
    newsTillEnd(saves);
}

@("AttachmentSaves: a cancel and a failure are told in the language of the interface")
unittest
{
    import utils.tr_text : marked;

    const dir = testDir("saves_cancel");
    scope (exit)
        rmdirRecurse(dir);
    auto saves = new AttachmentSaves;
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    saves.start(DocumentId(1), 0, buildPath(dir, "a.bin"), bytes);
    bytes.waitAtGate();
    saves.cancel();
    auto news = newsTillEnd(saves);
    assert(parseJSON(news[$ - 1].json)["cancelled"].boolean);

    auto failing = new FakeBytes;
    atomicStore(failing.failMidway, true);
    saves.start(DocumentId(1), 0, buildPath(dir, "b.bin"), failing);
    news = newsTillEnd(saves, (TrText t) => marked(t)); // the language of the interface
    const why = parseJSON(news[$ - 1].json)["error"].str;
    enum reason = "the log is no longer available»»"; // a reason within the template
    assert(why.startsWith("«") && why.endsWith(reason) && why.length > "«".length + reason.length, why);
}

@("AttachmentSaves: stop cancels the save running and waits for it: no file is left")
unittest
{
    const dir = testDir("saves_stop");
    scope (exit)
        rmdirRecurse(dir);
    auto saves = new AttachmentSaves;
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    saves.start(DocumentId(1), 0, buildPath(dir, "a.bin"), bytes);
    bytes.waitAtGate();
    saves.stop(); // the gate stays shut: its cancel ends it
    assert(!saves.busy && !exists(buildPath(dir, "a.bin")) && atomicLoad(bytes.closed));
}

@("AttachmentSaves.moved: the news of the save go to the document its tab moved to, not of another")
unittest
{
    import ui.attachment_job : FakeBytes;

    const dir = testDir("saves_moved");
    scope (exit)
        rmdirRecurse(dir);
    auto saves = new AttachmentSaves;
    auto bytes = new FakeBytes;
    atomicStore(bytes.gate, false);
    saves.start(DocumentId(1), 0, buildPath(dir, "a.bin"), bytes);
    saves.moved(DocumentId(2), DocumentId(3));
    saves.moved(DocumentId(1), DocumentId(4));
    atomicStore(bytes.gate, true);
    const news = newsTillEnd(saves);
    assert(news.length && news[$ - 1].name == "onAttachmentSaved" && news[$ - 1].docId == DocumentId(4));
}
