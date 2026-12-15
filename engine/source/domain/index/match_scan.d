//! scanMatches: the records of a range of positions that are anchored or that a filter
//! matches, scanned in parallel blocks (utils/parallel_scan) and delivered in the order of
//! the positions: their numbers, or their positions (Found). It reads the records through
//! Records only: what its caller was given, read from the threads of the pool, so the caller
//! keeps the store open until it returns.
module domain.index.match_scan;

import domain.anchors : Anchors;
import domain.index.record_store : Records;
import log_core.log_filter : LogFilter;
import log_core.log_message : LogMessage;
import utils.parallel_scan : Portions, ScanTurns;

public import domain.index.block_loop : RecordsOf, recordsArePositions, ScanProgress, scanBlockLength,
    stopCheckRecords;

import std.parallelism : TaskPool;

//! What scanMatches delivers of a record found: its number (a reader of records), or its position in the range
//! scanned (a view, whose records are shown in an order of its own: ViewIndexes keeps the ranks of them)
enum Found
{
    records, //!< the numbers of the records
    positions, //!< their positions in the range scanned: of a filter of the main view its ranks, of a search the
               //!< rows of the main view (not the positions of views.d, the rows of a view)
}

//! @brief Scans the positions [from, to) in parallel blocks for the records that are in
//! `anchors` or that `filter` matches, and delivers them block by block in order, as soon
//! as a block and the ones before it are scanned. A block gives up at its next check when
//! `cancelled()` is true, the records are lost, closing or asked for (Records.givesUp): the scan stops
//! then, and no block is delivered from then on.
//! @param records - the records the positions are of: read from many threads at once
//! @param messageAt - the record of a position; called from many threads at once, so it
//!   may only read what doesn't change while the scan runs
//! @param filter - called from many threads at once (LogFilter)
//! @param cancelled - called from many threads at once; once true, it stays true
//! @param deliver - `deliver(done, found)` on the calling thread: the records `found` in
//!   the positions before `done`, valid during the call only; false stops the scan. It may
//!   throw: the scan stops and the exception comes out of scanMatches
//! @param pool - the threads the blocks run on; null: the shared task pool. A reader that
//!   shouldn't slow the window down scans on a pool of its own
//! @param progress - counts the positions of the blocks scanned, in any order, ahead of
//!   what is delivered (a block waits for the ones before it); null: none
//! @param turns - the scan runs in portions, each on the pool of its own turn (`pool` is not used); the wait for a
//!   turn ends when `cancelled()` is true or the records give up (Records.givesUp). Null: one go on `pool`
//! @return false if the scan stopped before `to`: `deliver` or a block gave up (the
//!   caller tells a cancel from a lost file by Records.lost)
bool scanMatches(T)(Records records, size_t from, size_t to, scope size_t delegate(size_t position) messageAt,
    const(LogFilter!wchar) filter, ref const(Anchors) anchors, scope bool delegate() cancelled,
    scope bool delegate(size_t done, const(T)[] found) deliver, TaskPool pool = null, ScanProgress progress = null,
    ScanTurns turns = null)
{
    return scanMatches!T(records, from, to, (size_t first, size_t[] into) {
        foreach (i, ref record; into)
            record = messageAt(first + i);
    }, filter, anchors, cancelled, deliver, pool, progress, turns);
}

//! scanMatches with the records of the positions told a run at a time (block_loop.RecordsOf): the form above is
//! wrapped in it. `delivered` says what is delivered of a record found (Found)
bool scanMatches(T, Found delivered = Found.records)(Records records, size_t from, size_t to, scope RecordsOf recordsOf,
    const(LogFilter!wchar) filter, ref const(Anchors) anchors, scope bool delegate() cancelled,
    scope bool delegate(size_t done, const(T)[] found) deliver, TaskPool pool = null, ScanProgress progress = null,
    ScanTurns turns = null)
{
    import domain.index.block_loop : eachDecoded;
    import utils.parallel_scan : parallelScan, ScanStop;

    assert(from <= to);
    bool waitCancelled() => records.givesUp(cancelled);
    return parallelScan!T(to - from, scanBlockLength,
        (size_t lo, size_t hi, T[] matches, ScanStop stop) {
            size_t n = 0;
            // A stop: this block is never delivered (givesUp is checked again before)
            eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) {
                if (anchors.has(record) || filter.matches(msg))
                    matches[n++] = cast(T)(delivered == Found.records ? record : position);
            })(records, from, lo, hi, recordsOf, cancelled, stop, progress);
            return n;
        },
        (size_t done, const(T)[] found) => !records.givesUp(cancelled) && deliver(from + done, found), pool,
        Portions(turns, &waitCancelled));
}

version (unittest)
{
    import domain.index.test_store : storeOf;
}

@("scanMatches: the anchored and the matching records of a range, in order, over many blocks")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : filter;
    import std.array : array;
    import std.range : iota;

    enum lines = 5 * scanBlockLength + 123;
    auto records = storeOf(lines).records;
    Anchors anchors;
    anchors.set(3, true);
    const from = 2, to = lines - 10;

    uint[] all;
    size_t lastDone = from;
    const completed = scanMatches!uint(records, from, to, (size_t p) => p,
        SearchFilter.fromChips([SearchChip("seven")]), anchors, () => false,
        (size_t done, const(uint)[] found) {
            assert(done > lastDone && done <= to, "delivered in order, up to the end of the range");
            lastDone = done;
            all ~= found;
            return true;
        });
    assert(completed && lastDone == to);
    assert(all == iota(from, to).filter!(i => i % 7 == 0 || i == 3).array);
}

@("scanMatches: the records of the positions told a run at a time, found as told one by one")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : filter, map;
    import std.array : array;
    import std.range : iota;

    enum lines = 6 * scanBlockLength + 123;
    auto records = storeOf(lines).records;
    Anchors anchors;
    const to = lines / 2 - 5;
    uint[] all;
    // The record of a position is twice the position: the even records only
    const completed = scanMatches!uint(records, 1, to, (size_t first, size_t[] into) {
            foreach (i, ref record; into)
                record = 2 * (first + i);
        }, SearchFilter.fromChips([SearchChip("seven")]), anchors, () => false,
        (size_t done, const(uint)[] found) {
            all ~= found;
            return true;
        });
    assert(completed);
    assert(all == iota(1, to).map!(p => cast(uint)(2 * p)).filter!(r => r % 7 == 0).array);
}

@("scanMatches: Found.positions delivers the positions of the records found, not their numbers")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.algorithm : filter;
    import std.array : array;
    import std.range : iota;

    enum lines = 3 * scanBlockLength + 7;
    auto records = storeOf(lines).records;
    Anchors anchors;
    const to = lines / 2;
    uint[] all;
    // The record of a position is twice the position
    const completed = scanMatches!(uint, Found.positions)(records, 1, to, (size_t first, size_t[] into) {
            foreach (i, ref record; into)
                record = 2 * (first + i);
        }, SearchFilter.fromChips([SearchChip("seven")]), anchors, () => false,
        (size_t done, const(uint)[] found) {
            all ~= found;
            return true;
        });
    assert(completed);
    assert(all == iota(1u, cast(uint) to).filter!(p => 2 * p % 7 == 0).array);
}

@("scanMatches: the progress counts the blocks scanned to their end in any order, before the first is delivered")
unittest
{
    import core.time : MonoTime, seconds;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.parallelism : TaskPool;

    enum blocks = 6;
    auto records = storeOf(blocks * scanBlockLength + 5).records;
    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);
    auto progress = new ScanProgress;
    Anchors anchors;
    size_t seenAtFirst = size_t.max;
    const completed = scanMatches!uint(records, 0, records.length, (size_t p) {
            if (p == 0) // the first block waits until later ones are scanned
            {
                const until = MonoTime.currTime + 10.seconds;
                while (progress.positions < 2 * scanBlockLength && MonoTime.currTime < until)
                {
                }
            }
            return p;
        },
        SearchFilter.fromChips([SearchChip("seven")]), anchors, () => false,
        (size_t done, const(uint)[] found) {
            if (seenAtFirst == size_t.max)
                seenAtFirst = progress.positions;
            return true;
        }, pool, progress);
    assert(completed);
    assert(seenAtFirst >= 3 * scanBlockLength, "the later blocks counted while the first was scanned");
    assert(progress.positions == records.length, "every position once");
}

@("scanMatches: the progress doesn't count a block cut short by a cancel")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import log_core.search_filter : SearchChip, SearchFilter;

    enum blocks = 8;
    auto records = storeOf(blocks * scanBlockLength).records;
    Anchors anchors;
    shared bool cancel;
    shared size_t scanned;
    auto progress = new ScanProgress;
    scanMatches!uint(records, 0, records.length, (size_t p) {
            if (atomicOp!"+="(scanned, 1) == 1)
                atomicStore(cancel, true);
            return p;
        },
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => atomicLoad(cancel),
        (size_t done, const(uint)[] found) => true, null, progress);
    assert(progress.positions == 0, "the only block scanned was cut");
}

@("scanMatches: a delivery that returns false stops the scan")
unittest
{
    import log_core.search_filter : SearchChip, SearchFilter;

    auto records = storeOf(3 * scanBlockLength).records;
    Anchors anchors;
    size_t delivered;
    const completed = scanMatches!uint(records, 0, records.length, (size_t p) => p,
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => false,
        (size_t done, const(uint)[] found) => ++delivered < 2);
    assert(!completed && delivered == 2);
}

@("scanMatches: a cancel stops the blocks being scanned at their next check, not at their end")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import log_core.search_filter : SearchChip, SearchFilter;

    enum blocks = 8;
    auto records = storeOf(blocks * scanBlockLength).records;
    Anchors anchors;
    shared bool cancel;
    shared size_t scanned;
    scanMatches!uint(records, 0, records.length, (size_t p) {
            if (atomicOp!"+="(scanned, 1) == 1)
                atomicStore(cancel, true); // cancelled by the first position scanned
            return p;
        },
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => atomicLoad(cancel),
        (size_t done, const(uint)[] found) => true);
    // A block goes on to its next check at most: without the checks every block would scan
    // its whole length
    assert(atomicLoad(scanned) < blocks * stopCheckRecords * 2, "a block went on after the cancel");
}

@("scanMatches: the blocks of records that are lost give up at their next check")
unittest
{
    import core.atomic : atomicLoad;
    import domain.index.test_store : TestSource;
    import log_core.search_filter : SearchChip, SearchFilter;
    import std.array : replicate;

    auto source = new TestSource("line\n".replicate(4 * scanBlockLength));
    auto store = storeOf(source);
    Anchors anchors;
    shared size_t scanned;
    uint[] found;
    scanMatches!uint(store.records, 0, store.length, (size_t p) {
            import core.atomic : atomicOp;

            if (atomicOp!"+="(scanned, 1) == 1)
                source.lose();
            return p;
        },
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => false,
        (size_t done, const(uint)[] blockFound) { found ~= blockFound; return true; });
    // A block stops at its next check: a few checks' worth of positions per block at most
    assert(atomicLoad(scanned) < 4 * stopCheckRecords * 2, "a block of lost records went on");
    assert(found.length == 0, "a block cut short was delivered");
}

@("scanMatches: the blocks of leased records whose holder is closing give up at their next check")
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import log_core.search_filter : SearchChip, SearchFilter;

    auto store = storeOf(4 * scanBlockLength);
    auto lease = store.lease();
    Anchors anchors;
    shared size_t scanned;
    uint[] found;
    const completed = scanMatches!uint(lease.records, 0, lease.records.length, (size_t p) {
            if (atomicOp!"+="(scanned, 1) == 1)
                store.markClosing(); // the document is closed meanwhile
            return p;
        },
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => false,
        (size_t done, const(uint)[] blockFound) { found ~= blockFound; return true; });
    assert(atomicLoad(scanned) < 4 * stopCheckRecords * 2, "a block of records closing went on");
    // Closing from the first record: every block gave up before its end
    assert(!completed && found.length == 0, "a block cut short was delivered");
}

@("scanMatches: the blocks run on the pool given")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import log_core.search_filter : SearchChip, SearchFilter;

    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    auto records = storeOf(8 * scanBlockLength).records;
    Anchors anchors;
    shared bool onPool;
    scanMatches!uint(records, 0, records.length, (size_t p) {
            if (pool.workerIndex > 0)
                atomicStore(onPool, true);
            return p;
        },
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => false,
        (size_t done, const(uint)[] found) => true, pool);
    assert(atomicLoad(onPool), "no block ran on a thread of the pool");
}

@("scanMatches: in portions it finds what it does whole, a turn a portion, the blocks on the pool of the turn")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : Duration, msecs;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.test_scan_turns : CountedTurns;

    enum lines = 5 * scanBlockLength + 123;
    auto records = storeOf(lines).records;
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    Anchors anchors;
    anchors.set(3, true);
    const filter = SearchFilter.fromChips([SearchChip("seven")]);

    uint[] whole;
    scanMatches!uint(records, 2, lines - 10, (size_t p) => p, filter, anchors, () => false,
        (size_t done, const(uint)[] found) { whole ~= found; return true; });

    foreach (slice; [Duration.zero, 1000.msecs])
    {
        auto turns = new CountedTurns(pool, slice);
        uint[] found;
        shared bool onPool;
        const completed = scanMatches!uint(records, 2, lines - 10, (size_t p) {
                if (pool.workerIndex > 0)
                    atomicStore(onPool, true);
                return p;
            }, filter, anchors, () => false,
            (size_t done, const(uint)[] block) { found ~= block; return true; }, null, null, turns);
        assert(completed && found == whole, "the same records as a scan whole");
        assert(turns.takes >= 1 && turns.takes == turns.gives && !turns.held);
        assert(atomicLoad(onPool), "no block ran on the pool a turn gave");
    }
}

@("scanMatches: a wait for a turn is cancelled by the cancel of the scan, and by records that give up")
unittest
{
    import core.time : Duration;
    import log_core.search_filter : SearchChip, SearchFilter;
    import utils.test_scan_turns : CountedTurns;

    auto records = storeOf(3 * scanBlockLength).records;
    Anchors anchors;
    auto turns = new CountedTurns(null, Duration.zero);
    turns.honorCancel = true;
    size_t delivered;
    const completed = scanMatches!uint(records, 0, records.length, (size_t p) => p,
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => true,
        (size_t done, const(uint)[] found) { ++delivered; return true; }, null, null, turns);
    assert(!completed && delivered == 0 && turns.takes == 0, "nothing scanned without a turn");

    auto store = storeOf(3 * scanBlockLength);
    auto lease = store.lease();
    store.markClosing();
    const closed = scanMatches!uint(lease.records, 0, lease.records.length, (size_t p) => p,
        SearchFilter.fromChips([SearchChip("line")]), anchors, () => false,
        (size_t done, const(uint)[] found) { ++delivered; return true; }, null, null, turns);
    assert(!closed && delivered == 0 && turns.takes == 0, "records closing end the wait too");
}
