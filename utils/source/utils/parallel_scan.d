//! Scans a range of positions on a task pool in blocks and delivers what each
//! block found (parallelScan) or folded into (parallelFold) in the order of the
//! blocks, as a sequential scan would. A scan may run in portions (Portions): it
//! takes the pool for a turn of ScanTurns at a time, drains the blocks in flight
//! when its portion ends and gives the turn back, so scans sharing one pool take
//! turns and none waits for the end of another.
module utils.parallel_scan;

import core.time : Duration, MonoTime;
import std.parallelism : TaskPool, taskPool;

//! @brief Who gives a scan the turns to run in: the scans of AI agents take turns, a portion each (mcp/agent_scans).
//! Called on the thread of the scan, never from two scans' portions nested.
interface ScanTurns
{
    //! @brief Waits for the turn
    //! @param cancelled - looked at while it waits
    //! @returns the pool to scan this portion on; null if `cancelled` became true first
    TaskPool take(scope bool delegate() cancelled);

    //! @brief Gives the turn back, always after a take that gave a pool
    void give() nothrow;

    //! @returns how long a portion runs, from its take: once it is over, the scan gives the turn back after the
    //!   block it delivers and takes it again for the rest
    Duration portion() const nothrow @nogc;
}

//! The turns of a scan and what stops its wait for them: none, no turns, the scan runs on the pool it was given
struct Portions
{
    ScanTurns turns;
    bool delegate() cancelled; //!< called while waiting for a turn; null: never
}

//! Tells a block whether the scan it belongs to has stopped: what the block
//! finds from then on is never delivered, so it may give up at once
struct ScanStop
{
    private const(shared(bool))* _stopped;

    @disable this(); // only parallelScan makes one

    private this(const(shared(bool))* stopped) pure nothrow @nogc
    {
        _stopped = stopped;
    }

    bool opCall() const nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(*_stopped);
    }
}

//! @brief Scans [0, length) in blocks of `blockLength` positions on `pool`.
//! `scan(lo, hi, found, stop)` runs concurrently for different blocks: it
//! writes what it finds in [lo, hi), at most a result per position, to the
//! start of `found` (room for `hi - lo` results), returns how many it wrote
//! and must only read shared state. The room is taken once for the whole
//! scan, so collecting a result costs a store, not an append. A long block
//! checks `stop()` now and then: true once `deliver` stopped the scan or a
//! block or `deliver` failed. `deliver(done, found)` runs on the calling thread, one block
//! at a time in the order of the blocks, as soon as the block and the ones
//! before it are scanned; `done` is the end of the block, and `found` is
//! valid during the call only: its memory is reused for a later block. It
//! returns false to stop the scan: no block after it is delivered then, and
//! the blocks no thread has started are dropped.
//! A few blocks per thread are in flight, no more than the scan has: a
//! delivered block makes room for the next one, so results held don't grow
//! with `length` past them, and no thread waits for another while there are
//! blocks left.
//! @param portions - the turns the scan runs in: it takes a turn, scans until the time of a portion is over, gives
//!   the turn back after the block that passed it and takes it again for the rest, `pool` unused: the turn gives the
//!   pool. A wait for a turn that `portions.cancelled` ends stops the scan, as `deliver` returning false does. No
//!   turns: the scan runs on `pool` in one go
//! @return false if `deliver` stopped the scan, or the wait for a turn was cancelled
bool parallelScan(T)(size_t length, size_t blockLength,
    scope size_t delegate(size_t lo, size_t hi, T[] found, ScanStop stop) scan,
    scope bool delegate(size_t done, const(T)[] found) deliver,
    TaskPool pool = null, Portions portions = Portions.init)
{
    if (portions.turns is null)
        return scanWhole!T(length, blockLength, scan, deliver, pool);
    bool refused; // by `deliver`: the scan is over, not cut
    return portioned(length, portions, refused,
        (size_t from, TaskPool onPool, scope bool delegate(size_t done) timeUp) =>
            scanWhole!T(length - from, blockLength,
                (size_t lo, size_t hi, T[] found, ScanStop stop) => scan(from + lo, from + hi, found, stop),
                (size_t done, const(T)[] found) {
                    refused = !deliver(from + done, found);
                    return !refused;
                }, onPool, (size_t done) => timeUp(from + done)));
}

// parallelScan on `pool`, no turns
private bool scanWhole(T)(size_t length, size_t blockLength,
    scope size_t delegate(size_t lo, size_t hi, T[] found, ScanStop stop) scan,
    scope bool delegate(size_t done, const(T)[] found) deliver,
    TaskPool pool, scope bool delegate(size_t done) drain = null)
{
    import core.memory : GC;
    import std.algorithm.comparison : min;
    import std.array : uninitializedArray;

    assert(blockLength > 0);
    if (pool is null)
        pool = taskPool;

    const inFlight = inFlightOn(pool, length, blockLength);
    // The room of a slot, reused by its blocks: of the longest block, a scan shorter
    // than a block needs less. Nothing reads what a block didn't write: no need to clear it
    const slotLength = min(blockLength, length);
    auto room = uninitializedArray!(T[])(inFlight * slotLength);
    // After the blocks: none uses the room once scanBlocks returns, and it may be megabytes
    scope (exit)
        GC.free(GC.addrOf(room.ptr)); // of its block: a big array begins past the start of it, and free() of that does nothing

    return scanBlocks!size_t(length, blockLength, inFlight,
        (size_t slot, size_t lo, size_t hi, ScanStop stop) {
            auto slotRoom = room[slot * slotLength .. slot * slotLength + (hi - lo)];
            const n = scan(lo, hi, slotRoom, stop);
            assert(n <= slotRoom.length, "more results than positions");
            return n;
        },
        (size_t done, size_t slot, ref size_t n) => deliver(done, room[slot * slotLength .. slot * slotLength + n]),
        pool, drain);
}

//! @brief Folds [0, length) in blocks of `blockLength` positions on `pool`: each block
//! into an accumulator of its own, merged on the calling thread in the order of the
//! blocks, as a sequential fold would see them (the first and the last of something stay
//! so). `fold(lo, hi, stop)` runs concurrently for different blocks, must only read
//! shared state, except the caller's memory of its own positions [lo, hi), which it may
//! write, and returns what the block folded into; a long block checks `stop()` now
//! and then, as for parallelScan. `merge(done, folded)` runs on the calling thread, one
//! block at a time in their order, as soon as the block and the ones before it are
//! folded; `done` is the end of the block. It may take what `folded` holds (it is the
//! block's own). It returns false to stop the fold: no block after it is merged then.
//! The caller's memory a block writes: `merge(done, folded)` sees what the blocks up to
//! `done` wrote; what a block not merged wrote is undefined; once parallelFold returns
//! (complete, stopped or failed) no block writes.
//! The blocks in flight are as for parallelScan: what is held is an accumulator per block
//! in flight, whatever `length`. The accumulator of a block that is not merged (the fold
//! stopped or failed) is dropped, overwritten by A.init, and every accumulator left is
//! destroyed before it returns: an A holding memory of its own frees it in its destructor.
//! A may be non-copyable: accumulators are only moved.
//! @param portions - as for parallelScan
//! @return false if `merge` stopped the fold, or the wait for a turn was cancelled
bool parallelFold(A)(size_t length, size_t blockLength,
    scope A delegate(size_t lo, size_t hi, ScanStop stop) fold,
    scope bool delegate(size_t done, ref A folded) merge,
    TaskPool pool = null, Portions portions = Portions.init)
{
    if (portions.turns is null)
        return foldWhole!A(length, blockLength, fold, merge, pool);
    bool refused; // by `merge`: the fold is over, not cut
    return portioned(length, portions, refused,
        (size_t from, TaskPool onPool, scope bool delegate(size_t done) timeUp) =>
            foldWhole!A(length - from, blockLength,
                (size_t lo, size_t hi, ScanStop stop) => fold(from + lo, from + hi, stop),
                (size_t done, ref A folded) {
                    refused = !merge(from + done, folded);
                    return !refused;
                }, onPool, (size_t done) => timeUp(from + done)));
}

// parallelFold on `pool`, no turns
private bool foldWhole(A)(size_t length, size_t blockLength,
    scope A delegate(size_t lo, size_t hi, ScanStop stop) fold,
    scope bool delegate(size_t done, ref A folded) merge,
    TaskPool pool, scope bool delegate(size_t done) drain = null)
{
    assert(blockLength > 0);
    if (pool is null)
        pool = taskPool;
    return scanBlocks!A(length, blockLength, inFlightOn(pool, length, blockLength),
        (size_t slot, size_t lo, size_t hi, ScanStop stop) => fold(lo, hi, stop),
        (size_t done, size_t slot, ref A folded) => merge(done, folded),
        pool, drain);
}

// The end of a portion of `portion` begun at `start`: MonoTime.max (never) for one that would run past it. `start +
// portion` alone overflows for a long portion: at 1e9 ticks a second Duration.max is -100 ticks
private MonoTime deadlineOf(MonoTime start, Duration portion) pure nothrow @nogc
{
    // the time left to the clock's end, converted down to hnsecs, overflows nothing
    return portion >= MonoTime.max - start ? MonoTime.max : start + portion;
}

@("deadlineOf: a portion longer than the clock can count never ends, a short one ends after its time")
unittest
{
    import core.time : msecs;

    const start = MonoTime.currTime;
    assert(deadlineOf(start, Duration.max) == MonoTime.max);
    assert(deadlineOf(MonoTime.max - 10.msecs, 20.msecs) == MonoTime.max);
    assert(deadlineOf(start, 20.msecs) == start + 20.msecs);
    assert(deadlineOf(start, Duration.zero) == start);
}

// A scan of [0, length) in portions: each one takes a turn (`portions.turns`), runs `once` from where the one before
// ended on the pool of the turn, and gives the turn back, the portion's time over or not. `once(from, pool, timeUp)`
// scans [from, length), calling timeUp(end) after each block it delivered (`end` is the end of the block in [0, length)).
// Once it says true, no block is started any more: the ones in flight are delivered, so none is scanned twice (a
// portion runs over its time by about the blocks in flight), and `once` returns having delivered up to the last of
// them. The scan is over when the consumer stopped it itself (`refused`), or reached the end, or a turn was refused
// (the wait was cancelled); only a portion that ran out of time begins another
private bool portioned(size_t length, Portions portions, ref const bool refused,
    scope bool delegate(size_t from, TaskPool pool, scope bool delegate(size_t done) timeUp) once)
{
    bool never() => false;
    scope bool delegate() cancelled = portions.cancelled !is null ? portions.cancelled : &never;
    size_t from = 0;
    while (from < length)
    {
        auto pool = portions.turns.take(cancelled);
        if (pool is null)
            return false;
        bool cut;
        size_t reached = from;
        bool whole;
        {
            scope (exit)
                portions.turns.give();
            const deadline = deadlineOf(MonoTime.currTime, portions.turns.portion);
            whole = once(from, pool, (size_t done) {
                reached = done;
                // Not at the end: the scan is complete then, and its caller has nothing left to wait for
                if (done < length && MonoTime.currTime >= deadline)
                    cut = true;
                return cut;
            });
        }
        if (whole || !cut || refused)
            return whole;
        from = reached;
    }
    return true;
}

//! Blocks in flight for each thread
private enum blocksPerThread = 4;

//! The blocks in flight on `pool`: several per thread, so a slow block doesn't leave the
//! others idle; the calling thread works too. No more than the blocks of [0, length):
//! a short scan holds the room and the results of its own blocks only
private size_t inFlightOn(TaskPool pool, size_t length, size_t blockLength)
{
    import std.algorithm.comparison : max, min;

    return max(1, min((pool.size + 1) * blocksPerThread, blockCountOf(length, blockLength)));
}

//! The blocks of `blockLength` positions [0, length) is cut into, the last one maybe shorter
private size_t blockCountOf(size_t length, size_t blockLength)
{
    return (length + blockLength - 1) / blockLength;
}

//! @brief Scans [0, length) in blocks on `pool`, `inFlight` of them at most at a time,
//! each in a slot (< inFlight) a later block reuses once it is delivered. `scan(slot, lo,
//! hi, stop)` gives the result of a block, `deliver(done, slot, result)` takes it on the
//! calling thread in the order of the blocks: see parallelScan.
//! @param drain - asked after each block delivered, short of the last: true starts no more blocks, and the ones in
//!   flight are delivered all the same (it is asked after each of them too), then it returns false with the scan not
//!   complete
//! @return false if `deliver` stopped the scan, or it drained
private bool scanBlocks(R)(size_t length, size_t blockLength, size_t inFlight,
    scope R delegate(size_t slot, size_t lo, size_t hi, ScanStop stop) scan,
    scope bool delegate(size_t done, size_t slot, ref R result) deliver,
    TaskPool pool, scope bool delegate(size_t done) drain = null)
{
    import core.atomic : atomicStore;
    import std.algorithm.comparison : min;
    import std.parallelism : task;

    const blockCount = blockCountOf(length, blockLength);
    auto results = new R[inFlight]; // what the last block of each slot gave
    // Destroyed once the blocks are done (that scope (exit) below runs first): one holding
    // memory of its own the GC doesn't see frees it now, not when the GC gets to the array
    scope (exit)
        foreach (ref result; results)
            destroy(result);
    // What a block threw, rethrown on delivery. A task must not throw: an
    // Error of a task run by yieldForce on the waiting thread leaves the task
    // in progress for good (std.parallelism catches only Exception there)
    auto failure = new Throwable[inFlight];

    // Set once the scan stops or fails: a block no thread has started yet is
    // dropped, a block being scanned may give up (ScanStop)
    shared bool stopped = false;
    const stop = ScanStop(&stopped);

    void scanBlock(size_t block)
    {
        import core.atomic : atomicLoad;

        const slot = block % inFlight;
        failure[slot] = null;
        if (atomicLoad(stopped))
            return;
        results[slot] = R.init;
        const lo = block * blockLength, hi = min(lo + blockLength, length);
        try
            results[slot] = scan(slot, lo, hi, stop);
        catch (Throwable e)
            failure[slot] = e;
    }

    auto scanBlockDg = &scanBlock;
    alias BlockTask = typeof(task(scanBlockDg, size_t.init));
    auto tasks = new BlockTask[inFlight];
    size_t submitted = 0, delivered = 0;

    void submit()
    {
        auto t = task(scanBlockDg, submitted);
        tasks[submitted % inFlight] = t;
        pool.put(t);
        ++submitted;
    }

    // The tasks use this frame: they must be done before it is left, even by
    // a stop or a failure. Blocks no thread has started are dropped then.
    scope (exit)
    {
        // First, so the blocks being scanned give up (ScanStop) after a stop or
        // a failure; nothing is left to scan when the scan is complete
        atomicStore(stopped, true);
        foreach (block; delivered .. submitted)
            tasks[block % inFlight].yieldForce(); // doesn't throw: scanBlock catches
    }

    while (submitted < min(inFlight, blockCount))
        submit();

    bool draining;
    while (delivered < blockCount)
    {
        if (draining && delivered == submitted)
            return false; // what was in flight is delivered
        const slot = delivered % inFlight;
        tasks[slot].yieldForce(); // runs it here if no worker took it
        if (failure[slot] !is null)
            throw failure[slot];
        const done = min((delivered + 1) * blockLength, length);
        const keepOn = deliver(done, slot, results[slot]);
        ++delivered;
        if (!keepOn)
            return false;
        // Asked after every block, even draining: whoever drains counts how far the blocks delivered went
        if (drain !is null && delivered < blockCount && drain(done))
            draining = true;
        if (!draining && submitted < blockCount)
            submit(); // into the slot just delivered
    }
    return true;
}

version (unittest)
{
    import std.algorithm : filter;
    import std.array : array;
    import std.range : iota;
}

@("parallelScan: delivers what the blocks found in their order")
unittest
{
    foreach (length; [0, 1, 99, 100, 101, 12_345])
    {
        size_t[] all;
        size_t lastDone = 0;
        const completed = parallelScan!size_t(length, 100,
            (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
                size_t n = 0;
                foreach (i; lo .. hi)
                    if (i % 3 == 0)
                        found[n++] = i;
                return n;
            },
            (size_t done, const(size_t)[] found) {
                assert(done > lastDone, "blocks are delivered in order");
                assert(done == length || done % 100 == 0, "done is the end of a block");
                lastDone = done;
                all ~= found;
                return true;
            });
        assert(completed);
        assert(lastDone == length);
        assert(all == iota(length).filter!(i => i % 3 == 0).array);
    }
}

@("parallelScan: a block is given room for a result per position, and only what it wrote is delivered")
unittest
{
    size_t[] all;
    parallelScan!size_t(995, 10,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
            assert(found.length == hi - lo);
            found[] = size_t.max; // left over: not delivered
            found[0] = lo;
            return 1;
        },
        (size_t done, const(size_t)[] found) { all ~= found; return true; });
    assert(all == iota(0, 1000, 10).array);
}

@("parallelScan: the room taken is of the blocks of the scan, not of all the blocks a pool could hold")
unittest
{
    import core.memory : GC;

    auto pool = new TaskPool(4); // 20 blocks in flight
    scope (exit)
        pool.finish(true);

    // The bytes of the memory the blocks were given room in
    size_t roomTaken(size_t length, size_t blockLength)
    {
        size_t bytes;
        parallelScan!size_t(length, blockLength,
            (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
                if (lo == 0)
                    bytes = GC.sizeOf(GC.addrOf(found.ptr));
                return 0;
            },
            (size_t done, const(size_t)[] found) => true, pool);
        return bytes;
    }

    // The GC rounds a size up, to twice it at most
    assert(roomTaken(30, 10) <= 2 * 30 * size_t.sizeof, "3 blocks: room for 3");
    assert(roomTaken(5, 100) <= 2 * 5 * size_t.sizeof, "a block shorter than blockLength: room for its positions");
}

@("parallelScan: the room of the blocks goes at the end of the scan, not by a collection")
unittest
{
    import core.memory : GC;

    enum blocks = 4, blockLength = 16_384;
    size_t hidden; // the address turned over: the collector doesn't take it for a reference
    parallelScan!uint(blocks * blockLength, blockLength,
        (size_t lo, size_t hi, uint[] found, ScanStop stop) { found[0] = cast(uint) lo; return size_t(1); },
        (size_t done, const(uint)[] found) {
            if (done == blockLength)
            {
                hidden = ~cast(size_t) found.ptr;
                assert(GC.addrOf(cast(void*) ~hidden) !is null, "in a block of the GC");
            }
            return true;
        });
    assert(GC.addrOf(cast(void*) ~hidden) is null, "freed");
}

@("parallelScan: deliver returning false stops the scan")
unittest
{
    import core.atomic : atomicOp, atomicLoad;

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    shared size_t scanned = 0;
    size_t delivered = 0;
    const completed = parallelScan!size_t(1_000_000, 10,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) { atomicOp!"+="(scanned, 1); return 0; },
        (size_t done, const(size_t)[] found) { return ++delivered < 3; }, pool);
    assert(!completed);
    assert(delivered == 3, "nothing is delivered after a stop");
    assert(inFlightOn(pool, 1_000_000, 10) < 1_000_000 / 10, "not every block at once");
    assert(atomicLoad(scanned) <= delivered + inFlightOn(pool, 1_000_000, 10),
        "the blocks after the stop, but those in flight, are not scanned");
}

@("parallelScan: an exception of a block reaches the caller")
unittest
{
    import std.exception : assertThrown;

    assertThrown!Exception(parallelScan!size_t(1000, 10,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
            if (lo == 500)
                throw new Exception("unreadable");
            return 0;
        },
        (size_t done, const(size_t)[] found) => true));
}

@("parallelScan: blocks run on several threads")
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import core.sync.mutex : Mutex;

    auto pool = new TaskPool(4);
    scope (exit)
        pool.finish(true);

    auto mutex = new Mutex();
    bool[Thread] threads;
    parallelScan!size_t(16, 1,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
            synchronized (mutex)
                threads[Thread.getThis()] = true;
            Thread.sleep(5.msecs);
            return 0;
        },
        (size_t done, const(size_t)[] found) => true, pool);
    assert(threads.length > 1);
}

version (unittest)
{
    //! Waits until `done` is true; a deadline keeps a broken scan from hanging
    //! the tests
    //! @return false if it never was
    private bool waitUntil(scope bool delegate() done)
    {
        import core.thread : Thread;
        import core.time : msecs, MonoTime;

        const deadline = MonoTime.currTime + 10_000.msecs;
        while (!done() && MonoTime.currTime < deadline)
            Thread.sleep(1.msecs);
        return done();
    }
}

@("parallelScan: a block is delivered once the blocks before it are, not after its window")
unittest
{
    import core.atomic : atomicLoad, atomicStore;

    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);

    shared bool firstDelivered = false;
    bool waitedInVain = false;
    parallelScan!size_t(4, 1,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
            if (lo != 1)
                return 0;
            // The window of block 0 holds block 1 too: block 1 waits for block 0 to be delivered
            waitedInVain = !waitUntil(() => atomicLoad(firstDelivered));
            return 0;
        },
        (size_t done, const(size_t)[] found) {
            if (done == 1)
                atomicStore(firstDelivered, true);
            return true;
        }, pool);
    assert(!waitedInVain);
}

@("parallelScan: blocks waiting for a thread are dropped once the scan stops")
unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;

    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);

    shared size_t scanned = 0;
    shared bool missedStop = false, anotherStarted = false;
    const completed = parallelScan!size_t(1000, 1,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
            atomicOp!"+="(scanned, 1);
            if (lo == 0)
            {
                waitUntil(() => atomicLoad(anotherStarted)); // the stop finds a block being scanned
                return 0;
            }
            atomicStore(anotherStarted, true);
            // Holds its thread until the stop: no thread can take a block
            // after the one it started
            if (!waitUntil(() => stop()))
                atomicStore(missedStop, true);
            return 0;
        },
        (size_t done, const(size_t)[] found) => false, pool);
    assert(!completed);
    assert(atomicLoad(anotherStarted));
    assert(!atomicLoad(missedStop), "a block being scanned isn't told of the stop");
    // Block 0 and a block for each worker at most; 12 blocks were in flight
    assert(atomicLoad(scanned) <= 1 + pool.size);
}

@("parallelScan: a failure of deliver stops the blocks being scanned")
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import std.exception : assertThrown;

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    shared bool missedStop = false, anotherStarted = false;
    assertThrown!Exception(parallelScan!size_t(1000, 1,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
            if (lo == 0)
            {
                waitUntil(() => atomicLoad(anotherStarted)); // the failure finds a block being scanned
                return 0;
            }
            atomicStore(anotherStarted, true);
            if (!waitUntil(() => stop()))
                atomicStore(missedStop, true);
            return 0;
        },
        (size_t done, const(size_t)[] found) {
            if (done > 0)
                throw new Exception("the index can't grow");
            return true;
        }, pool));
    assert(atomicLoad(anotherStarted));
    assert(!atomicLoad(missedStop), "a block goes on after deliver failed");
}

@("parallelScan: no block is left running when a block fails with an Error")
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.exception : AssertError;
    import core.thread : Thread;
    import core.time : msecs;

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    shared int running = 0;
    bool failed = false;
    try
        parallelScan!size_t(100, 1,
            (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
                if (lo == 0)
                {
                    Thread.sleep(5.msecs); // the others have started
                    throw new AssertError("broken");
                }
                atomicOp!"+="(running, 1);
                Thread.sleep(30.msecs);
                atomicOp!"-="(running, 1);
                return 0;
            },
            (size_t done, const(size_t)[] found) => true, pool);
    catch (AssertError)
        failed = true;
    assert(failed);
    assert(atomicLoad(running) == 0, "a block still uses the frame of the scan");
}

@("parallelFold: each block folds into its own accumulator, merged in the order of the blocks")
unittest
{
    static struct Span
    {
        size_t first = size_t.max, last, count; // of the multiples of 3
    }

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    foreach (length; [0, 1, 99, 100, 101, 12_345])
    {
        Span all;
        size_t lastDone = 0;
        const completed = parallelFold!Span(length, 100,
            (size_t lo, size_t hi, ScanStop stop) {
                Span span;
                foreach (i; lo .. hi)
                    if (i % 3 == 0)
                    {
                        if (span.count++ == 0)
                            span.first = i;
                        span.last = i;
                    }
                return span;
            },
            (size_t done, ref Span folded) {
                assert(done > lastDone && (done == length || done % 100 == 0), "merged in order");
                lastDone = done;
                if (folded.count == 0)
                    return true;
                if (all.count == 0)
                    all.first = folded.first;
                all.last = folded.last;
                all.count += folded.count;
                return true;
            }, pool);
        assert(completed && lastDone == length);
        assert(all.count == (length + 2) / 3);
        if (length > 0)
            assert(all.first == 0 && all.last == (length - 1) / 3 * 3, "the first and the last stay so");
    }
}

@("parallelFold: merge returning false stops the fold")
unittest
{
    size_t merged = 0;
    const completed = parallelFold!size_t(1_000_000, 10,
        (size_t lo, size_t hi, ScanStop stop) => hi - lo,
        (size_t done, ref size_t folded) => ++merged < 3);
    assert(!completed && merged == 3);
}

version (unittest)
{
    // Accumulators holding memory of their own, alive: each one made frees it in its destructor
    private shared int heldAccumulators;

    private struct Held
    {
        bool holds;

        @disable this(this); // as a table of its own memory: moved, never copied

        static Held make()
        {
            import core.atomic : atomicOp;

            Held held;
            held.holds = true;
            atomicOp!"+="(heldAccumulators, 1);
            return held;
        }

        ~this()
        {
            import core.atomic : atomicOp;

            if (holds)
                atomicOp!"-="(heldAccumulators, 1);
        }
    }
}

@("parallelFold: every accumulator is destroyed once the fold returns, complete, stopped or failed")
unittest
{
    import core.atomic : atomicLoad;

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    foreach (end; ["complete", "stopped", "failed"])
    {
        size_t merged;
        try
            parallelFold!Held(10_000, 100, (size_t lo, size_t hi, ScanStop stop) => Held.make(),
                (size_t done, ref Held folded) {
                    if (end == "failed" && ++merged == 5)
                        throw new Exception("broken");
                    return end != "stopped" || ++merged < 5;
                }, pool);
        catch (Exception)
            assert(end == "failed");
        assert(atomicLoad(heldAccumulators) == 0, "an accumulator left to the GC: " ~ end);
    }
}

@("parallelFold: blocks write the caller's memory at their positions, the merge sees it to done, none writes after")
unittest
{
    import core.atomic : atomicLoad, atomicOp;
    import core.thread : Thread;
    import core.time : msecs;

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    foreach (end; ["complete", "stopped", "failed"])
    {
        enum length = 2_000;
        auto written = new uint[length]; // of the caller: each block writes its own positions
        shared int running = 0;
        size_t merged;
        bool sawAll = true;
        try
            parallelFold!size_t(length, 100,
                (size_t lo, size_t hi, ScanStop stop) {
                    atomicOp!"+="(running, 1);
                    foreach (i; lo .. hi)
                        written[i] = cast(uint) i + 1;
                    Thread.sleep(1.msecs); // the later blocks are still writing when the fold ends
                    atomicOp!"-="(running, 1);
                    return hi - lo;
                },
                (size_t done, ref size_t folded) {
                    foreach (i; 0 .. done)
                        sawAll &= written[i] == i + 1;
                    if (end == "failed" && ++merged == 5)
                        throw new Exception("broken");
                    return end != "stopped" || ++merged < 5;
                }, pool);
        catch (Exception)
            assert(end == "failed");
        assert(sawAll, "the merge sees what the blocks up to done wrote: " ~ end);
        assert(atomicLoad(running) == 0, "a block still writes after the fold returned: " ~ end);
    }
}

version (unittest)
{
    import core.time : msecs;
    import utils.test_scan_turns : CountedTurns;
}

@("parallelScan: in portions it delivers what it does whole, in order, a turn a portion")
unittest
{
    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    foreach (length; [0, 1, 99, 100, 101, 12_345])
        foreach (slice; [Duration.zero, 1000.msecs])
        {
            auto turns = new CountedTurns(pool, slice);
            size_t[] all;
            size_t lastDone = 0;
            const completed = parallelScan!size_t(length, 100,
                (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
                    size_t n = 0;
                    foreach (i; lo .. hi)
                        if (i % 3 == 0)
                            found[n++] = i;
                    return n;
                },
                (size_t done, const(size_t)[] found) {
                    assert(done > lastDone && (done == length || done % 100 == 0), "in order, ends of blocks");
                    lastDone = done;
                    all ~= found;
                    return true;
                }, null, Portions(turns));
            assert(completed && lastDone == length);
            assert(all == iota(length).filter!(i => i % 3 == 0).array, "the same records as a scan whole");
            assert(turns.takes == turns.gives && !turns.held, "every turn given back");
            const blocks = (length + 99) / 100;
            const inFlight = inFlightOn(pool, length, 100);
            // A portion of no time delivers the blocks in flight, a long one is the scan
            assert(turns.takes == (length == 0 ? 0 : slice == Duration.zero ? (blocks + inFlight - 1) / inFlight : 1),
                "a portion of no time is the blocks in flight, a long one is the scan");
        }
}

@("parallelScan: a portion ends by its time, after the block that passed it")
unittest
{
    import core.time : Duration;

    auto pool = new TaskPool(1);
    scope (exit)
        pool.finish(true);

    size_t takesBy(Duration portion)
    {
        auto turns = new CountedTurns(pool, portion);
        size_t count;
        parallelScan!size_t(40, 1, (size_t lo, size_t hi, size_t[] found, ScanStop stop) => size_t(0),
            (size_t done, const(size_t)[] found) { ++count; return true; }, null, Portions(turns));
        assert(count == 40, "every block delivered once, none twice");
        assert(turns.gives == turns.takes);
        return turns.takes;
    }

    // No clock read for the test's sake: a portion over at once ends after its first block, one never over doesn't
    const atOnce = takesBy(Duration.zero);
    assert(atOnce >= 2 && atOnce <= 40, "cut after a block that passed the time, each portion a block at least");
    assert(takesBy(Duration.max) == 1, "the time not passed: one portion");
}

@("parallelScan: a portion cut gives up no block done or under way: each block is scanned once")
unittest
{
    import core.atomic : atomicOp, atomicLoad;
    import core.thread : Thread;

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    enum blocks = 60;
    foreach (slice; [Duration.zero, 3.msecs])
    {
        auto turns = new CountedTurns(pool, slice);
        shared size_t[blocks] scans;
        size_t delivered;
        const completed = parallelScan!size_t(blocks, 1,
            (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
                atomicOp!"+="(scans[lo], 1);
                Thread.sleep(1.msecs);
                return 0;
            },
            (size_t done, const(size_t)[] found) { ++delivered; return true; }, null, Portions(turns));
        assert(completed && delivered == blocks);
        foreach (block; 0 .. blocks)
            assert(atomicLoad(scans[block]) == 1, "a block was scanned again after a cut");
        assert(turns.takes > 1 && turns.takes == turns.gives, "it was cut");
    }
}

@("parallelFold: a portion cut gives up no block done or under way: each block is folded once")
unittest
{
    import core.atomic : atomicOp, atomicLoad;
    import core.thread : Thread;

    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    enum blocks = 60;
    auto turns = new CountedTurns(pool, Duration.zero);
    shared size_t[blocks] folds;
    size_t merged;
    const completed = parallelFold!size_t(blocks, 1,
        (size_t lo, size_t hi, ScanStop stop) {
            atomicOp!"+="(folds[lo], 1);
            Thread.sleep(1.msecs);
            return size_t(0);
        },
        (size_t done, ref size_t part) { ++merged; return true; }, null, Portions(turns));
    assert(completed && merged == blocks);
    foreach (block; 0 .. blocks)
        assert(atomicLoad(folds[block]) == 1, "a block was folded again after a cut");
    assert(turns.takes > 1 && turns.takes == turns.gives);
}

@("parallelScan: deliver returning false ends the scan in its portion, the turn given back")
unittest
{
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);

    auto turns = new CountedTurns(pool, Duration.zero);
    size_t delivered;
    const completed = parallelScan!size_t(1000, 10,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) => 0,
        (size_t done, const(size_t)[] found) => ++delivered < 3, null, Portions(turns));
    assert(!completed);
    assert(delivered == 3);
    assert(turns.takes == 1 && turns.gives == 1, "no portion after the stop: it came in the first, drained");
}

@("parallelScan: a turn refused, because the wait was cancelled, ends the scan with what came before")
unittest
{
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);

    auto turns = new CountedTurns(pool, Duration.zero);
    turns.refuseFrom = 2;
    size_t lastDone;
    const completed = parallelScan!size_t(1000, 10,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) => 0,
        (size_t done, const(size_t)[] found) { lastDone = done; return true; }, null, Portions(turns));
    assert(!completed);
    assert(lastDone == 2 * inFlightOn(pool, 1000, 10) * 10,
        "two portions of the blocks in flight, the third never had its turn");
    assert(turns.takes == 2 && turns.gives == 2);
}

@("parallelScan: the turn is given back when a block fails")
unittest
{
    import std.exception : assertThrown;

    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);

    auto turns = new CountedTurns(pool, Duration.zero);
    assertThrown!Exception(parallelScan!size_t(100, 10,
        (size_t lo, size_t hi, size_t[] found, ScanStop stop) {
            if (lo == 30)
                throw new Exception("unreadable");
            return 0;
        },
        (size_t done, const(size_t)[] found) => true, null, Portions(turns)));
    assert(turns.takes == turns.gives && !turns.held);
}

@("parallelScan: the cancel it is given is what a wait for a turn looks at")
unittest
{
    static final class Waiting : ScanTurns
    {
        bool delegate() asked;

        override TaskPool take(scope bool delegate() cancelled)
        {
            asked = cast(bool delegate()) cancelled;
            return null;
        }

        override void give() nothrow
        {
        }

        override Duration portion() const nothrow @nogc => Duration.zero;
    }

    auto turns = new Waiting;
    bool seen;
    bool cancel()
    {
        seen = true;
        return true;
    }

    parallelScan!size_t(10, 1, (size_t lo, size_t hi, size_t[] found, ScanStop stop) => 0,
        (size_t done, const(size_t)[] found) => true, null, Portions(turns, &cancel));
    assert(turns.asked !is null && turns.asked());
    assert(seen);
}

@("parallelFold: in portions it merges what it does whole, in order, a turn a portion")
unittest
{
    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish(true);

    foreach (length; [0, 1, 99, 100, 101, 12_345])
        foreach (slice; [Duration.zero, 1000.msecs])
        {
            auto turns = new CountedTurns(pool, slice);
            size_t sum, lastDone = 0;
            const completed = parallelFold!size_t(length, 100,
                (size_t lo, size_t hi, ScanStop stop) {
                    size_t part;
                    foreach (i; lo .. hi)
                        part += i;
                    return part;
                },
                (size_t done, ref size_t part) {
                    assert(done > lastDone, "in order");
                    lastDone = done;
                    sum += part;
                    return true;
                }, null, Portions(turns));
            assert(completed && lastDone == length);
            assert(sum == length * (length - 1) / 2, "the same sum as a fold whole");
            assert(turns.takes == turns.gives && !turns.held);
            const blocks = (length + 99) / 100;
            const inFlight = inFlightOn(pool, length, 100);
            assert(turns.takes == (length == 0 ? 0 : slice == Duration.zero ? (blocks + inFlight - 1) / inFlight : 1));
        }
}

@("parallelFold: merge returning false ends the fold in its portion, the turn given back")
unittest
{
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);

    auto turns = new CountedTurns(pool, Duration.zero);
    size_t merged;
    const completed = parallelFold!size_t(1000, 10,
        (size_t lo, size_t hi, ScanStop stop) => size_t(0),
        (size_t done, ref size_t part) => ++merged < 3, null, Portions(turns));
    assert(!completed);
    assert(merged == 3 && turns.takes == 1 && turns.gives == 1);
}
