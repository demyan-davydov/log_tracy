//! The loop of a block of a parallel scan over records (utils/parallel_scan): the positions of the block one by one,
//! a check of the stop (a cancel, a lost file, a scan that stopped) every `stopCheckRecords` positions, the progress
//! counted once the block is done. What a block does with a position is the caller's: scanMatches finds the records a
//! filter matches, foldRecords and foldTimes fold them. The body is a template argument, so it is inlined in the loop:
//! the loop of a record costs what it cost when each of them wrote it out.
//! Two loops: `eachPosition` over bare positions, and `eachDecoded` over the records decoded, which reads their bytes
//! ahead (read_ahead) and may stop there too. A change of the stop or the progress goes to both, and to the loop of the
//! trees of record sets (log_algebra/node_scan), which can't be eachDecoded: a record that can't be decoded is skipped
//! there, and is kept by a negated filter of a tree.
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

//! @brief The records of the positions of a scan, told a run at a time: `recordsOf(first, into)` writes the records
//! of the positions `first .. first + into.length` into `into`, a run of at most `stopCheckRecords` of them, so that
//! records cheaper read one after another (the rows of a filtered view) are. Called from many threads at once, so it
//! may only read what doesn't change while the scan runs. A record of each position one by one is wrapped in a loop
//! over the run; recordsArePositions where the positions are the records
alias RecordsOf = void delegate(size_t first, size_t[] into);

//! The RecordsOf of a scan whose positions are the records themselves (every record of a log)
RecordsOf recordsArePositions() pure nothrow @nogc @safe
{
    return (size_t first, size_t[] into) {
        foreach (i, ref record; into)
            record = first + i;
    };
}

//! @brief As eachPosition, but over the records of the positions (`recordsOf`), each decoded into the message of the block:
//! `visit(position, record, msg)` for each that could be decoded (the position absolute, as eachPosition gives it),
//! one that couldn't is skipped. The bytes of the records are read ahead of them (ReadAhead), and the block gives up
//! between two pieces of them too
//! @param needsPayload - of the messages `visit` is given (LogMessage.needsPayload)
//! @return false if the block gave up
bool eachDecoded(alias visit)(Records records, size_t from, size_t lo, size_t hi, scope RecordsOf recordsOf,
    scope bool delegate() cancelled, ScanStop stop, ScanProgress progress, bool needsPayload = true)
{
    import domain.index.read_ahead : ReadAhead;

    LogMessage!wchar msg; // a buffer per block: blocks run on several threads
    msg.needsPayload = needsPayload;
    auto ahead = ReadAhead(records);
    scope bool delegate() givesUp = () => records.givesUp(cancelled) || stop();
    size_t[stopCheckRecords] buffer = void;
    for (size_t position = from + lo; position < from + hi;)
    {
        if (givesUp())
            return false;
        const left = from + hi - position;
        auto run = buffer[0 .. left < stopCheckRecords ? left : stopCheckRecords];
        recordsOf(position, run);
        if (!ahead.before(run, left, givesUp))
            return false;
        foreach (record; run)
        {
            if (records.decode(record, msg))
                visit(position, record, msg);
            ++position;
        }
    }
    if (progress !is null)
        progress.add(hi - lo);
    return true;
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
        })(records, 0, 0, 30, recordsArePositions, () => false, stop, null);
    });
    assert(done && positions.length == 27);
    foreach (p; positions)
        assert(p % 10 != 3, "the unreadable records 3, 13 and 23 skipped");
}

@("eachDecoded: the records told a run at a time, at most stopCheckRecords of them, each position once, in order")
unittest
{
    const count = 3 * stopCheckRecords + 7;
    auto records = storeOf(count + 10).records;
    size_t[] runs, positions, seen;
    bool done;
    inABlock((ScanStop stop) {
        done = eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) {
            positions ~= position;
            seen ~= record;
        })(records, 5, 1, count, (size_t first, size_t[] into) {
            runs ~= into.length;
            foreach (i, ref record; into)
                record = count + 9 - (first + i); // counted from the end
        }, () => false, stop, null);
    });
    assert(done && positions.length == count - 1 && positions[0] == 6 && positions[$ - 1] == count + 4);
    foreach (i, p; positions)
        assert(seen[i] == count + 9 - p, "the record told for the position");
    size_t told;
    foreach (run; runs)
    {
        assert(run <= stopCheckRecords, "no more between two checks of the stop");
        told += run;
    }
    assert(told == count - 1);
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
        })(records, 2, 1, 28, (size_t first, size_t[] into) {
            foreach (i, ref record; into)
                record = 29 - (first + i);
        }, () => false, stop, null);
    });
    assert(done);
    assert(sevens == [21, 14, 7, 0], "the lines with seven are the multiples of 7, found in the order of the positions");
    assert(positions.length == 27 && positions[0] == 3 && positions[$ - 1] == 29, "absolute: from + lo .. from + hi");
}

@("eachDecoded: the bytes of the records of a block are read ahead of them")
unittest
{
    import domain.index.test_store : numberedLines, Reads;

    auto source = new Reads(cast(const(ubyte)[]) numberedLines(0, 3 * stopCheckRecords));
    auto records = storeOf(source).records;
    bool done;
    size_t readAtFirst;
    inABlock((ScanStop stop) {
        done = eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) {
            if (position == stopCheckRecords)
                readAtFirst = source.total;
        })(records, 0, stopCheckRecords, 2 * stopCheckRecords, recordsArePositions, () => false, stop, null);
    });
    assert(done && readAtFirst > 0, "before the first record is decoded");
    assert(source.total == records.offsetOf(2 * stopCheckRecords) - records.offsetOf(stopCheckRecords),
        "those of the block alone, once");
}

@("eachDecoded: a cancel while the bytes of a run are read gives the block up, none of its records decoded")
unittest
{
    import std.array : replicate;
    import domain.index.read_ahead : ReadAhead;
    import domain.index.test_store : Reads;

    // A run of them is more than a piece
    const line = "x".replicate(2 * ReadAhead.defaultPiece / stopCheckRecords) ~ "\n";
    auto source = new Reads(cast(const(ubyte)[]) line.replicate(stopCheckRecords));
    auto records = storeOf(source).records;
    auto progress = new ScanProgress;
    size_t visited;
    bool done = true;
    inABlock((ScanStop stop) {
        done = eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) { ++visited; })(records, 0, 0,
            records.length, recordsArePositions, () => source.calls > 0, stop, progress);
    });
    assert(!done && source.calls == 1 && visited == 0);
    assert(progress.positions == 0);
}

@("eachDecoded: the messages have no payload if none is needed")
unittest
{
    import domain.index.test_store : TestSource;
    import formats.dlt.format : DltFormat;
    import formats.dlt.testing_utils : VerboseArgs;

    auto records = storeOf(new TestSource(cast(string) VerboseArgs().str("hello").record().idup), new DltFormat()).records;
    foreach (needed; [true, false])
    {
        size_t seen;
        inABlock((ScanStop stop) {
            eachDecoded!((size_t position, size_t record, ref const(LogMessage!wchar) msg) {
                ++seen;
                assert((msg.payloadText.length > 0) == needed);
            })(records, 0, 0, 1, recordsArePositions, () => false, stop, null, needed);
        });
        assert(seen == 1);
    }
}
