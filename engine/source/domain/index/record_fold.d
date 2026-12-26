//! foldRecords: the records of a range of positions decoded in parallel blocks
//! (utils/parallel_scan) and folded, each block into an accumulator of its own, the
//! accumulators merged in the order of the blocks: a count by a value, the first and the
//! last record of a group, without decoding the range again on one thread; foldRecordsAt
//! tells the fold the position of each record too, for a caller that writes something at each
//! position (the group of each record of a set: log_algebra/leased_log). It reads the
//! records through Records only, from the threads of the pool, so the caller keeps them
//! open until it returns (a lease, or the holder's own scan).
module domain.index.record_fold;

import domain.index.match_scan : ScanProgress, scanBlockLength, stopCheckRecords;
import domain.index.record_store : Records;
import log_core.log_message : LogMessage;
import utils.parallel_scan : Portions, ScanTurns;

import std.parallelism : TaskPool;

//! @brief Folds the records of the positions [from, to) in parallel blocks: each block
//! into an accumulator of its own (A.init), merged block by block in order. A block gives
//! up at its next check when `cancelled()` is true or the records are lost, closing or
//! asked for (Records.givesUp): the fold stops then, and no block is merged from then on (nor one
//! that read records of a lost file as zeros).
//! @param records - the records the positions are of: read from many threads at once
//! @param messageAt - the record of a position; called from many threads at once, so it
//!   may only read what doesn't change while the fold runs
//! @param fold - `fold(acc, record, msg)` adds the record `record`, decoded into `msg`, to
//!   the accumulator of its block; called from many threads at once, for the records of a
//!   block in order. A record that can't be decoded is skipped
//! @param cancelled - called from many threads at once; once true, it stays true
//! @param merge - `merge(done, acc)` on the calling thread: the accumulator of the
//!   positions before `done` not merged yet, the block's own: it may take what the accumulator
//!   holds (leaving it what a destructor may free); false stops the fold. It may
//!   throw: the fold stops and the exception comes out of foldRecords. An accumulator
//!   not merged is dropped (utils/parallel_scan.parallelFold): one holding memory of its
//!   own frees it in its destructor
//! @param pool - the threads the blocks run on; null: the shared task pool (see
//!   scanMatches)
//! @param progress - counts the positions of the blocks folded, in any order, ahead of what
//!   is merged (scanMatches); null: none
//! @param turns - the fold runs in portions (scanMatches); null: one go on `pool`
//! @param needsPayload - `fold` reads the payload of the messages (LogMessage.needsPayload)
//! @return false if the fold stopped before `to`: `merge` or a block gave up (the caller
//!   tells a cancel from a lost file by Records.lost)
bool foldRecords(A)(Records records, size_t from, size_t to, scope size_t delegate(size_t position) messageAt,
    scope void delegate(ref A acc, size_t record, ref const(LogMessage!wchar) msg) fold,
    scope bool delegate() cancelled, scope bool delegate(size_t done, ref A acc) merge, TaskPool pool = null,
    ScanProgress progress = null, ScanTurns turns = null, bool needsPayload = true)
{
    return foldRecordsAt!A(records, from, to, messageAt,
        (ref A acc, size_t position, size_t record, ref const(LogMessage!wchar) msg) { fold(acc, record, msg); },
        cancelled, merge, pool, progress, turns, needsPayload);
}

//! @brief Folds the records of the positions [from, to) as foldRecords does, `fold(acc, position, record, msg)`
//! told the position of each too (absolute, in [from, to)): a block may write the caller's memory of its own
//! positions, which the merge of the block and of those after it sees (utils/parallel_scan.parallelFold). The
//! `done` of `merge` is absolute too: the part of a block is [the `done` before, `done`), from `from` on
bool foldRecordsAt(A)(Records records, size_t from, size_t to, scope size_t delegate(size_t position) messageAt,
    scope void delegate(ref A acc, size_t position, size_t record, ref const(LogMessage!wchar) msg) fold,
    scope bool delegate() cancelled, scope bool delegate(size_t done, ref A acc) merge, TaskPool pool = null,
    ScanProgress progress = null, ScanTurns turns = null, bool needsPayload = true)
{
    import domain.index.block_loop : eachDecoded;
    import utils.parallel_scan : parallelFold, ScanStop;

    assert(from <= to);
    bool waitCancelled() => records.givesUp(cancelled);
    return parallelFold!A(to - from, scanBlockLength,
        (size_t lo, size_t hi, ScanStop stop) {
            A acc;
            // A stop: this block is never merged (givesUp is checked again before)
            eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) {
                fold(acc, position, record, msg);
            })(records, from, lo, hi, (size_t first, size_t[] into) {
                foreach (i, ref record; into)
                    record = messageAt(first + i);
            }, cancelled, stop, progress, needsPayload);
            return acc;
        },
        (size_t done, ref A acc) => !records.givesUp(cancelled) && merge(from + done, acc), pool,
        Portions(turns, &waitCancelled));
}

version (unittest)
{
    import domain.index.test_store : storeOf;

    //! Of the lines that have "seven": how many, the first and the last
    private struct Sevens
    {
        size_t count, first, last;

        void add(size_t record)
        {
            if (count++ == 0)
                first = record;
            last = record;
        }

        void add(ref const Sevens other)
        {
            if (other.count == 0)
                return;
            if (count == 0)
                first = other.first;
            last = other.last;
            count += other.count;
        }
    }

    private bool hasSeven(ref const(LogMessage!wchar) msg)
    {
        import std.algorithm.searching : canFind;

        return msg.payloadText.canFind("seven"w);
    }
}

@("foldRecords: the records of a range folded over many blocks, merged in order")
unittest
{
    import std.algorithm : filter;
    import std.array : array;
    import std.range : iota;

    enum lines = 5 * scanBlockLength + 123;
    auto records = storeOf(lines).records;
    const from = 2, to = lines - 10;
    Sevens all;
    size_t lastDone = from;
    const completed = foldRecords!Sevens(records, from, to, (size_t p) => p,
        (ref Sevens acc, size_t record, ref const(LogMessage!wchar) msg) {
            if (hasSeven(msg))
                acc.add(record);
        },
        () => false,
        (size_t done, ref Sevens acc) {
            assert(done > lastDone && done <= to, "merged in order, up to the end of the range");
            lastDone = done;
            all.add(acc);
            return true;
        });
    const expected = iota(from, to).filter!(i => i % 7 == 0).array;
    assert(completed && lastDone == to);
    assert(all.count == expected.length && all.first == expected[0] && all.last == expected[$ - 1]);
}

@("foldRecordsAt: the fold is told the position of each record, absolute; a block may write at its own positions")
unittest
{
    enum lines = 3 * scanBlockLength + 5;
    auto records = storeOf(lines).records;
    const from = 3, to = lines - 2;
    auto recordAt = new uint[to]; // of the caller: each block writes the record of its positions
    size_t lastDone = from;
    bool sawAll = true;
    const completed = foldRecordsAt!size_t(records, from, to, (size_t p) => to - 1 - p + from,
        (ref size_t acc, size_t position, size_t record, ref const(LogMessage!wchar) msg) {
            recordAt[position] = cast(uint) record;
            ++acc;
        },
        () => false,
        (size_t done, ref size_t acc) {
            foreach (p; lastDone .. done)
                sawAll &= recordAt[p] == to - 1 - p + from;
            lastDone = done;
            return true;
        });
    assert(completed && lastDone == to);
    assert(sawAll, "the record of each position at that position, seen by the merge of its block");
}

@("foldRecordsAt: a record that can't be decoded is not folded, its position left as the caller wrote it")
unittest
{
    import domain.index.test_store : unreadableStoreOf;

    enum lines = 2 * scanBlockLength + 7;
    auto records = unreadableStoreOf(lines).records;
    auto folded = new bool[lines];
    size_t count;
    const completed = foldRecordsAt!size_t(records, 0, lines, (size_t p) => p,
        (ref size_t acc, size_t position, size_t record, ref const(LogMessage!wchar) msg) {
            folded[position] = true;
            ++acc;
        },
        () => false, (size_t done, ref size_t acc) { count += acc; return true; });
    assert(completed);
    foreach (p, f; folded)
        assert(f == (p % 10 != 3), "the unreadable ones, of a number ending in 3, not folded");
    assert(count == lines - (lines + 6) / 10);
}

@("foldRecords: the progress counts the blocks folded to their end in any order, before the first is merged")
unittest
{
    import core.time : MonoTime, seconds;
    import std.parallelism : TaskPool;

    enum blocks = 6;
    auto records = storeOf(blocks * scanBlockLength + 5).records;
    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);
    auto progress = new ScanProgress;
    size_t seenAtFirst = size_t.max;
    const completed = foldRecords!size_t(records, 0, records.length, (size_t p) {
            if (p == 0) // the first block waits until later ones are folded
            {
                const until = MonoTime.currTime + 10.seconds;
                while (progress.positions < 2 * scanBlockLength && MonoTime.currTime < until)
                {
                }
            }
            return p;
        },
        (ref size_t acc, size_t record, ref const(LogMessage!wchar) msg) { ++acc; },
        () => false,
        (size_t done, ref size_t acc) {
            if (seenAtFirst == size_t.max)
                seenAtFirst = progress.positions;
            return true;
        }, pool, progress);
    assert(completed);
    assert(seenAtFirst >= 3 * scanBlockLength, "the later blocks counted while the first was folded");
    assert(progress.positions == records.length, "every position once");
}

@("foldRecords: a merge that returns false stops the fold")
unittest
{
    auto records = storeOf(3 * scanBlockLength).records;
    size_t merged;
    const completed = foldRecords!size_t(records, 0, records.length, (size_t p) => p,
        (ref size_t acc, size_t record, ref const(LogMessage!wchar) msg) { ++acc; },
        () => false, (size_t done, ref size_t acc) => ++merged < 2);
    assert(!completed && merged == 2);
}

@("foldRecords: a cancel stops the fold, the block cut short is not merged")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;

    enum blocks = 8;
    auto records = storeOf(blocks * scanBlockLength).records;
    shared bool cancel;
    shared size_t folded;
    size_t merged;
    const completed = foldRecords!size_t(records, 0, records.length, (size_t p) => p,
        (ref size_t acc, size_t record, ref const(LogMessage!wchar) msg) {
            ++acc;
            if (atomicOp!"+="(folded, 1) == 1)
                atomicStore(cancel, true); // cancelled by the first record folded
        },
        () => atomicLoad(cancel),
        (size_t done, ref size_t acc) { merged += acc; return true; });
    assert(!completed, "a fold cancelled is not complete");
    assert(merged % scanBlockLength == 0, "only whole blocks are merged");
    assert(atomicLoad(folded) < blocks * stopCheckRecords * 2, "a block went on after the cancel");
}

@("foldRecords: leased records whose holder is closing stop the fold")
unittest
{
    import core.atomic : atomicOp;

    auto store = storeOf(4 * scanBlockLength);
    auto lease = store.lease();
    shared size_t folded;
    const completed = foldRecords!size_t(lease.records, 0, lease.records.length, (size_t p) => p,
        (ref size_t acc, size_t record, ref const(LogMessage!wchar) msg) {
            if (atomicOp!"+="(folded, 1) == 1)
                store.markClosing(); // the document is closed meanwhile
        },
        () => false, (size_t done, ref size_t acc) => true);
    assert(!completed);
}

@("foldRecords: the blocks run on the pool given")
unittest
{
    import core.atomic : atomicLoad, atomicStore;

    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    auto records = storeOf(8 * scanBlockLength).records;
    shared bool onPool;
    foldRecords!size_t(records, 0, records.length, (size_t p) => p,
        (ref size_t acc, size_t record, ref const(LogMessage!wchar) msg) {
            if (pool.workerIndex > 0)
                atomicStore(onPool, true);
        },
        () => false, (size_t done, ref size_t acc) => true, pool);
    assert(atomicLoad(onPool), "no block ran on a thread of the pool");
}

@("foldRecords: in portions it folds what it does whole, a turn a portion, the blocks on the pool of the turn")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.time : Duration, msecs;
    import utils.test_scan_turns : CountedTurns;

    enum lines = 5 * scanBlockLength + 123;
    auto records = storeOf(lines).records;
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);

    size_t sum(Duration slice, CountedTurns turns)
    {
        size_t total;
        shared bool onPool;
        const completed = foldRecords!size_t(records, 2, lines - 10, (size_t p) => p,
            (ref size_t acc, size_t record, ref const(LogMessage!wchar) msg) {
                acc += record;
                if (turns !is null && pool.workerIndex > 0)
                    atomicStore(onPool, true);
            }, () => false, (size_t done, ref size_t acc) { total += acc; return true; }, null, null, turns);
        assert(completed);
        assert(turns is null || atomicLoad(onPool), "no block ran on the pool a turn gave");
        return total;
    }

    const whole = sum(Duration.zero, null);
    foreach (slice; [Duration.zero, 1000.msecs])
    {
        auto turns = new CountedTurns(pool, slice);
        assert(sum(slice, turns) == whole, "the same fold as a fold whole");
        assert(turns.takes >= 1 && turns.takes == turns.gives && !turns.held);
    }
}

@("foldRecords: a wait for a turn is cancelled by the cancel of the fold")
unittest
{
    import core.time : Duration;
    import utils.test_scan_turns : CountedTurns;

    auto records = storeOf(2 * scanBlockLength).records;
    auto turns = new CountedTurns(null, Duration.zero);
    turns.honorCancel = true;
    size_t merged;
    const completed = foldRecords!size_t(records, 0, records.length, (size_t p) => p,
        (ref size_t acc, size_t record, ref const(LogMessage!wchar) msg) { ++acc; },
        () => true, (size_t done, ref size_t acc) { ++merged; return true; }, null, null, turns);
    assert(!completed && merged == 0 && turns.takes == 0);
}
