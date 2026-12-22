//! The listings of the archives opened (domain/archive_members): one at a time in the background, the
//! others waiting their turn, each cancellable. What they tell, polled by the session on the UI
//! thread: how far one has got (asked), and the end of each (taken), with the paths of its files a
//! log can be opened of (an archive as a folder: utils/archive/archive_path), or why it couldn't be
//! listed. Free of Sciter.
module ui.archive_listings;

//! The end of the listing of an archive
struct ListingEnd
{
    string archive;
    string[] files; //! the paths of the files a log can be opened of, in the order of the archive
    Exception failure; //! why it couldn't be listed; null if it was, or was cancelled
    bool cancelled;
}

//! The listings of the application
final class ArchiveListings
{
    private Listing _running; // null: none runs
    private string[] _waiting; // in their order
    private ListingEnd[] _ends; // of those that ended waiting: told by the next take

    //! The archive at `archive` is listed or waits to be: it is listed once
    bool has(string archive) const
    {
        import std.algorithm : canFind;

        return (_running !is null && _running.archive == archive) || _waiting.canFind(archive);
    }

    //! @return how far the listing of `archive` has got (0..1; 0 while it waits), or NaN if it isn't
    //! listed any more: it ended (its end may not be taken yet), or never was. For a dialog that
    //! shows it while the news wait (a modal dialog holds the loop of the window)
    float progressOf(string archive) const
    {
        import std.algorithm : canFind;

        if (_running !is null && _running.archive == archive)
            return _running.ended ? float.nan : _running.done;
        return _waiting.canFind(archive) ? 0 : float.nan;
    }

    //! Lists the archive at `archive` after those before it, if it isn't already
    void start(string archive)
    {
        if (has(archive))
            return;
        _waiting ~= archive;
        startNext();
    }

    //! Stops the listing of `archive` (its end tells it was cancelled), or takes it out of the waiting
    void cancel(string archive)
    {
        import std.algorithm : countUntil, remove;

        if (_running !is null && _running.archive == archive)
            _running.cancel();
        const at = _waiting.countUntil(archive);
        if (at >= 0)
        {
            _waiting = _waiting.remove(at);
            _ends ~= ListingEnd(archive, null, null, true);
        }
    }

    //! The ends since it was taken last, in order
    void take(scope void delegate(in ListingEnd) ended)
    {
        if (_running !is null && _running.ended)
        {
            _ends ~= _running.end;
            dropRunning();
            startNext();
        }
        auto ends = _ends;
        _ends = null;
        foreach (e; ends)
            ended(e);
    }

    //! The application ends: the listing running is cancelled and waited for, none waits
    void stop()
    {
        _waiting = null;
        if (_running is null)
            return;
        _running.cancel();
        _running.join();
        dropRunning();
    }

    private void startNext()
    {
        if (_running !is null || !_waiting.length)
            return;
        const archive = _waiting[0];
        _waiting = _waiting[1 .. $];
        _running = new Listing(archive);
    }

    //! Joined: its slot goes now, not by the GC (whose finalizer must not join a thread)
    private void dropRunning()
    {
        _running.join();
        destroy(_running);
        _running = null;
    }
}

//! The listing of one archive, on a thread of its own
private final class Listing
{
    import core.atomic : atomicLoad, atomicStore;
    import utils.background_slot : BackgroundSlot;
    import utils.tr_text : TrTextException, trText;

    const string archive;
    private BackgroundSlot _slot;
    private shared bool _ended;
    private shared float _done = 0;
    private ListingEnd _end; // written by the thread before _ended
    private shared bool _cancelled; // cancel() was called: whatever the thread found, it was cancelled

    this(string archive)
    {
        this.archive = archive;
        _slot = BackgroundSlot(null);
        if (!_slot.runTask(&run))
        {
            _end = ListingEnd(archive, null, new TrTextException(trText("the listing of the archive didn't start")));
            atomicStore(_ended, true);
        }
    }

    bool ended() const
    {
        return atomicLoad(_ended);
    }

    float done() const
    {
        return atomicLoad(_done);
    }

    //! Once ended. Cancelled if cancel() came before it is taken, even after the thread was done:
    //! the user who cancelled gets no files opened
    ListingEnd end()
    {
        assert(ended);
        if (atomicLoad(_cancelled) && _end.failure is null)
            return ListingEnd(archive, null, null, true);
        return _end;
    }

    void cancel()
    {
        atomicStore(_cancelled, true);
        _slot.cancel();
    }

    void join()
    {
        _slot.shutdown();
    }

    private void run(BackgroundSlot.Ctx* ctx)
    {
        import domain.archive_members : openableMembers;
        import utils.archive.archive_path : archiveMemberPath;

        auto end = ListingEnd(archive);
        // Whatever ends it, an Error too (a range, the memory): it ends failed, and the listings after it go on
        auto internal = new TrTextException(trText("an internal error")); // made before: the memory may be what fails
        bool told; // its end is set: listed, cancelled or failed
        scope (exit)
        {
            if (!told)
                end.failure = internal;
            _end = end;
            atomicStore(_ended, true);
        }
        try
        {
            bool stopped;
            auto members = openableMembers(archive, (ulong read, ulong total) {
                atomicStore(_done, total ? cast(float) read / total : 1.0f);
                return !ctx.cancelled;
            }, stopped);
            end.cancelled = stopped;
            foreach (m; members)
                end.files ~= archiveMemberPath(archive, m);
        }
        catch (Exception e)
            end.failure = e;
        told = true;
    }
}

version (unittest)
{
    import core.thread : Thread;
    import core.time : msecs, seconds, MonoTime;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.samples : zipOf;

    //! The ends till `count` of them came (5 s at most)
    private ListingEnd[] endsOf(ArchiveListings listings, size_t count)
    {
        ListingEnd[] all;
        const until = MonoTime.currTime + 5.seconds;
        while (all.length < count && MonoTime.currTime < until)
        {
            listings.take((in ListingEnd e) { all ~= cast(ListingEnd) e; });
            Thread.sleep(1.msecs);
        }
        return all;
    }
}

@("ArchiveListings: the files of an archive, by their paths as if it were a folder")
unittest
{
    import std.algorithm : sort;
    import utils.archive.archive_path : archiveMemberPath;

    const folder = testFolder("archive_listings_files");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf(["dir/b.log", "a.log"], [cast(const(ubyte)[]) "one\n", cast(const(ubyte)[]) "two\n"]));
    auto listings = new ArchiveListings;
    scope (exit)
        listings.stop();
    listings.start(zip);
    assert(listings.has(zip));
    listings.start(zip); // listed once
    const ends = endsOf(listings, 2);
    assert(ends.length == 1, "one end");
    assert(ends[0].archive == zip && ends[0].failure is null && !ends[0].cancelled);
    assert(ends[0].files.dup.sort.release == [archiveMemberPath(zip, "a.log"), archiveMemberPath(zip, "dir/b.log")]);
    assert(!listings.has(zip), "done");
}

@("ArchiveListings.progressOf: 0..1 while it is listed or waits, NaN once it ended or never was")
unittest
{
    import std.math : isNaN;

    const folder = testFolder("archive_listings_progress");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip"), later = buildPath(folder, "later.zip");
    write(zip, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]));
    write(later, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]));
    auto listings = new ArchiveListings;
    scope (exit)
        listings.stop();
    assert(isNaN(listings.progressOf(zip)), "never listed");
    listings.start(zip);
    listings.start(later);
    assert(listings.progressOf(later) == 0, "waits its turn");
    const until = MonoTime.currTime + 5.seconds;
    while (!isNaN(listings.progressOf(zip)) && MonoTime.currTime < until)
    {
        assert(listings.progressOf(zip) >= 0 && listings.progressOf(zip) <= 1);
        Thread.sleep(1.msecs);
    }
    assert(isNaN(listings.progressOf(zip)), "ended, before its end is taken");
    assert(endsOf(listings, 2).length == 2);
}

@("ArchiveListings.cancel: after the listing was done but before its end is taken, it is told cancelled")
unittest
{
    import std.math : isNaN;

    const folder = testFolder("archive_listings_late_cancel");
    scope (exit)
        rmdirRecurse(folder);
    const zip = buildPath(folder, "a.zip");
    write(zip, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]));
    auto listings = new ArchiveListings;
    scope (exit)
        listings.stop();
    listings.start(zip);
    const until = MonoTime.currTime + 5.seconds;
    while (!isNaN(listings.progressOf(zip)) && MonoTime.currTime < until)
        Thread.sleep(1.msecs);
    listings.cancel(zip); // the files found, not told yet
    const ends = endsOf(listings, 1);
    assert(ends.length == 1 && ends[0].cancelled && ends[0].files.length == 0);
}

@("ArchiveListings: one after another; a damaged one fails, a waiting one cancelled ends at once")
unittest
{
    const folder = testFolder("archive_listings_queue");
    scope (exit)
        rmdirRecurse(folder);
    const good = buildPath(folder, "good.zip"), bad = buildPath(folder, "bad.zip"), later = buildPath(folder, "later.zip");
    write(good, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]));
    write(bad, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"])[0 .. 40]);
    write(later, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]));
    auto listings = new ArchiveListings;
    scope (exit)
        listings.stop();
    listings.start(good);
    listings.start(bad);
    listings.start(later);
    listings.cancel(later);
    const ends = endsOf(listings, 3);
    assert(ends.length == 3);
    import std.algorithm : canFind, countUntil;

    const g = ends.countUntil!(e => e.archive == good), b = ends.countUntil!(e => e.archive == bad),
        l = ends.countUntil!(e => e.archive == later);
    assert(g >= 0 && b >= 0 && l >= 0);
    assert(ends[g].files.length == 1 && ends[b].failure !is null && ends[l].cancelled && !ends[l].files.length);
    assert(g < b, "in their order");
    assert(l == 0, "the one cancelled is told at once, not at its turn");
}
