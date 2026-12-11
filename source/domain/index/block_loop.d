//! The loop of a block of a parallel scan over records (utils/parallel_scan): the positions of the block one by one,
//! a check of the stop (a cancel, a lost file, a scan that stopped) every `stopCheckRecords` positions, the progress
//! counted once the block is done. What a block does with a position is the caller's: scanMatches finds the records a
//! filter matches, foldRecords and foldTimes fold them. The body is a template argument, so it is inlined in the loop:
//! the loop of a record costs what it cost when each of them wrote it out.
module domain.index.block_loop;

import domain.index.record_store : Records;
import log_core.log_message : LogMessage;
import utils.parallel_scan : ScanStop;

//! Positions a thread scans at a time: what a block finds is at most 64 KB, and a few
//! blocks per thread are held (utils/parallel_scan)
enum size_t scanBlockLength = 16 * 1024;

//! Positions a block scans between its checks of a stop (a cancel, a lost file)
enum size_t stopCheckRecords = 256;

//! How many positions of a scan were scanned so far, in any order: a block adds its own
//! once it has scanned them all (one cut short by a stop adds none). Thread-safe.
final class ScanProgress
{
    private shared size_t _positions;

    //! @returns the positions scanned so far
    size_t positions() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(_positions);
    }

    //! @brief Adds the positions of a block scanned to its end
    void add(size_t positions) nothrow @nogc
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(_positions, positions);
    }
}

//! @brief Goes over the positions `from + lo .. from + hi` of a block, calling `visit(position)` for each. At every
//! `stopCheckRecords`-th position of the block it gives up if `cancelled()` is true, the records are lost, closing or
//! asked for (Records.givesUp), or the scan has stopped (`stop`): what the block found is never delivered then, and
//! the progress is not counted. Called from many threads at once, for different blocks.
//! @param records - the records the positions are of
//! @param from - the first position of the scan; `lo` and `hi` are counted from it
//! @param progress - counts `hi - lo` once the block is done; null: none
//! @return false if the block gave up
bool eachPosition(alias visit)(Records records, size_t from, size_t lo, size_t hi, scope bool delegate() cancelled,
    ScanStop stop, ScanProgress progress)
{
    foreach (position; from + lo .. from + hi)
    {
        if ((position - from - lo) % stopCheckRecords == 0 && (records.givesUp(cancelled) || stop()))
            return false;
        visit(position);
    }
    if (progress !is null)
        progress.add(hi - lo);
    return true;
}

//! @brief eachPosition over the records of the positions (`messageAt`), each decoded into the message of the block:
//! `visit(position, record, msg)` for each that could be decoded (the position absolute, as eachPosition gives it),
//! one that couldn't is skipped
//! @param messageAt - the record of a position; called from many threads at once, so it may only read what doesn't
//!   change while the scan runs
//! @return false if the block gave up
bool eachDecoded(alias visit)(Records records, size_t from, size_t lo, size_t hi,
    scope size_t delegate(size_t position) messageAt, scope bool delegate() cancelled, ScanStop stop,
    ScanProgress progress)
{
    LogMessage!wchar msg; // a buffer per block: blocks run on several threads
    return eachPosition!((size_t position) {
        const record = messageAt(position);
        if (records.decode(record, msg))
            visit(position, record, msg);
    })(records, from, lo, hi, cancelled, stop, progress);
}

version (unittest)
{
    import domain.index.test_store : storeOf;
    import utils.parallel_scan : parallelFold;

    // `block` as the one block of a scan: it is given what only a scan makes, the stop
    private void inABlock(scope void delegate(ScanStop stop) block)
    {
        parallelFold!size_t(1, 1, (size_t lo, size_t hi, ScanStop stop) {
            block(stop);
            return size_t(0);
        }, (size_t done, ref size_t part) => true);
    }
}

@("eachPosition: every position of the block once, in order; the block counted when it is done")
unittest
{
    auto records = storeOf(10).records;
    auto progress = new ScanProgress;
    size_t[] seen;
    bool done;
    inABlock((ScanStop stop) {
        done = eachPosition!((size_t position) { seen ~= position; })(records, 3, 2, 7, () => false, stop, progress);
    });
    assert(done && seen == [5, 6, 7, 8, 9], "from + lo .. from + hi");
    assert(progress.positions == 5);
}

@("eachPosition: a cancel is seen at the next check: the block gives up, and is not counted")
unittest
{
    auto records = storeOf(5 * stopCheckRecords).records;
    auto progress = new ScanProgress;
    size_t visited;
    bool done = true;
    inABlock((ScanStop stop) {
        done = eachPosition!((size_t position) { ++visited; })(records, 0, 0, 5 * stopCheckRecords,
            () => visited >= 10, stop, progress);
    });
    assert(!done && progress.positions == 0);
    assert(visited == stopCheckRecords, "first checked at position 0, the cancel seen at the next check, 256 later");
}

@("eachDecoded: a record that can't be decoded is skipped, the others visited at their positions")
unittest
{
    import domain.index.test_store : unreadableStoreOf;

    auto records = unreadableStoreOf(30).records;
    size_t[] positions;
    bool done;
    inABlock((ScanStop stop) {
        done = eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) {
            positions ~= position;
        })(records, 0, 0, 30, (size_t p) => p, () => false, stop, null);
    });
    assert(done && positions.length == 27);
    foreach (p; positions)
        assert(p % 10 != 3, "the unreadable records 3, 13 and 23 skipped");
}

@("eachDecoded: the position and the record of each position with its message, in order")
unittest
{
    import std.algorithm.searching : canFind;

    auto records = storeOf(30).records;
    uint[] sevens;
    size_t[] positions;
    bool done;
    inABlock((ScanStop stop) {
        // The record of a position is the position counted from the end: the order the messageAt asks for
        done = eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) {
            positions ~= position;
            if (msg.payloadText.canFind("seven"w))
                sevens ~= cast(uint) record;
        })(records, 2, 1, 28, (size_t p) => 29 - p, () => false, stop, null);
    });
    assert(done);
    assert(sevens == [21, 14, 7, 0], "the lines with seven are the multiples of 7, found in the order of the positions");
    assert(positions.length == 27 && positions[0] == 3 && positions[$ - 1] == 29, "absolute: from + lo .. from + hi");
}
