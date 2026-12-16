//! BatchWait: tells when the records added after the sorted order of a log that go back in time have
//! waited long enough, or are many enough, to be merged into it (LogIndex.markBatchDue). A merge
//! replaces the rows from the first rank they go before: one a second at most, not one per record, and the
//! rarer the dearer the last one was (a clock that went back: each merge rewrites the tail after it).
module domain.batch_wait;

import core.time : Duration, MonoTime, seconds;

struct BatchWait
{
    //! Records that wait at most before they are merged (a trial value, 2026-12-16)
    enum size_t most = 65_536;
    //! How long they wait at most (a trial value, 2026-12-16)
    enum wait = 1.seconds;
    //! How many times as long as the last merge took they wait at least, however many: the merges take
    //! 1/costTimes of the time at most (a trial value, 2026-12-16)
    enum costTimes = 20;

    //! @brief Asked while no pass runs, `firstUnshown` the first record the views don't show (LogIndex.unshown),
    //! `unshown` how many they don't, `lastMerge` how long the last merge took (LogIndex.lastMergeTime). The time
    //! counts from when that first record was first seen
    //! @returns true once they waited costTimes × lastMerge, and are `most` or waited `wait`
    bool due(size_t firstUnshown, size_t unshown, Duration lastMerge, MonoTime now) pure nothrow @nogc @safe
    {
        if (unshown == 0)
        {
            _first = size_t.max;
            return false;
        }
        if (firstUnshown != _first)
        {
            _first = firstUnshown;
            _since = now;
        }
        const waited = now - _since;
        if (waited < costTimes * lastMerge)
            return false;
        return unshown >= most || waited >= wait;
    }

    //! The records that wait wait anew from the next ask (due), however long they did: after the views were held
    void restart() pure nothrow @nogc @safe
    {
        _first = size_t.max;
    }

    private size_t _first = size_t.max;
    private MonoTime _since; // when _first was first seen
}

@("BatchWait.due: once the records have waited `wait`, or are `most`; counted anew from another first record")
unittest
{
    import core.time : msecs;

    BatchWait batch;
    const start = MonoTime.currTime;
    const cheap = Duration.zero;
    assert(!batch.due(0, 0, cheap, start), "none waits");
    assert(!batch.due(100, 3, cheap, start), "just seen");
    assert(!batch.due(100, 50, cheap, start + BatchWait.wait - 1.msecs), "more of them, the same first");
    assert(batch.due(100, 50, cheap, start + BatchWait.wait));

    assert(!batch.due(150, 2, cheap, start + BatchWait.wait), "merged up to 150: counted anew");
    assert(batch.due(150, BatchWait.most, cheap, start + BatchWait.wait), "many");
    assert(!batch.due(150, 0, cheap, start + 2 * BatchWait.wait), "none left");
    assert(!batch.due(150, 1, cheap, start + 2 * BatchWait.wait), "seen anew after none");
}

@("BatchWait.restart: the records that waited wait anew from the next ask, however long they did")
unittest
{
    BatchWait batch;
    const start = MonoTime.currTime;
    assert(!batch.due(100, 5, Duration.zero, start));
    batch.restart();
    assert(!batch.due(100, 5, Duration.zero, start + BatchWait.wait), "waited, but anew from here");
    assert(batch.due(100, 5, Duration.zero, start + 2 * BatchWait.wait));
}

@("BatchWait.due: after a dear merge the records wait `costTimes` as long as it took, however many they are")
unittest
{
    import core.time : msecs;

    BatchWait batch;
    const start = MonoTime.currTime;
    const dear = 300.msecs;
    assert(!batch.due(100, BatchWait.most, dear, start));
    assert(!batch.due(100, BatchWait.most, dear, start + BatchWait.costTimes * dear - 1.msecs), "many: still");
    assert(!batch.due(100, 5, dear, start + BatchWait.wait), "a second: still");
    assert(batch.due(100, 5, dear, start + BatchWait.costTimes * dear));
}
