//! A tree of record sets (log_algebra/record_node) run on the records of a log: bound to the reading of the log and
//! to its columns (log_algebra/node_bind), then scanned for the numbers it holds (scanNode: all of them, or the first or last few) or
//! counted (countNode). A `where` of a `where` is bound as one filter. The numbers are cut into blocks of
//! domain/index/block_loop's length, scanned in utils/parallel_scan's turns by a loop of their own (blockNumbers: a
//! progress changed in block_loop is changed here too, and so is the stop, asked here before each batch; what is asked,
//! and the rest of the places it is asked in, are in log_algebra/node_block), so a limit stops the scan after the block
//! that reached it; the tree is planned once (log_algebra/node_plan) and each block runs the plan (log_algebra/node_block).
//! A set asked for by a program is run by runNode: what it computes is kept for the run (TreeCache). A node more than
//! one node was built on (log_algebra/node_uses.NodeUses: told by the program, or counted of the trees asked) is
//! computed once for them all (computed), unless the binding leaves it in the tree (node_bind Binder). A tree of no filter is told by
//! its numbers alone, no record read, no turn taken.
//! The blocks read through Records only, from the threads of the pool: the caller keeps the log open until it returns.
module log_algebra.node_scan;

import domain.index.block_loop : scanBlockLength, ScanProgress, stopCheckRecords;
import domain.index.record_store : Records;
import log_algebra.computed_records : ComputedRecords, heldBy;
import log_algebra.log_ref : LogReading;
import log_algebra.log_source : Direction, noLimit;
import log_algebra.node_bind : Binder;
import log_algebra.node_block : BlockContext, BlockRun;
import log_algebra.node_plan : BoundNode, Plan, planOf;
import log_algebra.numbers : positions, RecordNumbers;
import log_algebra.record_node : NodeKind, RecordNode;
import log_algebra.node_reading : readingOf;
import log_algebra.tree_cache : TreeCache;
import log_core.log_format : ColumnInfo;
import utils.parallel_scan : Portions, ScanStop, ScanTurns;

import std.parallelism : TaskPool;

//! What a tree is run on: the records, how its blocks stop and where they run
struct NodeScanEnv
{
    Records records; //!< read from many threads at once
    bool delegate() cancelled; //!< called from many threads at once; once true, it stays true; null: never
    TaskPool pool; //!< the blocks run on it; null: the shared task pool
    ScanProgress progress; //!< counts the positions of the blocks done; null: none
    ScanTurns turns; //!< the run goes in portions (utils/parallel_scan); null: in one go on `pool`
    shared(size_t)* decodes; //!< counts the records decoded, for a test; null: none
    shared(size_t)* checks; //!< counts the filters run on records, for a test; null: none
    size_t* joins; //!< counts the sets made of others in a tree of no filter, for a test; null: none
    //! the numbers each slice took, for one question and the trees run apart for it (runNode, countRun clear it):
    //! Binder (node_bind) takes each slice once a question and reads it from here after
    package RecordNumbers[const(RecordNode)] sliceTaken;

    // `cancelled`, or what never is
    private bool delegate() cancel() const
    {
        import std.functional : toDelegate;

        return cancelled !is null ? cast(bool delegate()) cancelled : toDelegate(&never);
    }
}

private bool never() => false;

//! @brief Computes the set of `node` read by `current`: all of it, or the first `limit` records (`forward`) or the
//! last (`backward`). A node built on more than once (TreeCache.uses: of the program, or of the trees the cache was
//! asked about, this one counted now) and a slice are computed first, each once for the run (`cache`, in which the
//! whole set of `node` is kept too); a node asked for a part of twice is computed whole.
//! A set past the room of the cache (TreeCache.allow) is not kept and is read for what is asked of it, but for the
//! whole set of `node` asked for (`limit` of noLimit), which is kept whatever its size
//! @param found - the records, of the reading the tree is run by (readingOf)
//! @return false if the scan stopped before it was done, as scanNode
//! @throws CoreException: as bind
bool runNode(ref NodeScanEnv env, const RecordNode node, in LogReading current, const(ColumnInfo)[] columns,
    TreeCache cache, size_t limit, Direction direction, string where, out ComputedRecords found)
{
    scope (exit)
        env.sliceTaken = null;
    cache.noteAsked(node);
    return computed(env, node, current, columns, cache, limit, direction, where, Asked.byCaller, found);
}

// What a set is computed for: for the caller of runNode (its whole set, if asked, is the caller's to account for:
// kept whatever its size), as the source of a slice, or as a part of a tree apart from it
package enum Asked
{
    byCaller,
    bySlice,
    apart
}

//! @brief Computes the set of `node` read by `current`, as runNode says, for `asked`: the caller of runNode, the source
//! of a slice, or a part of a tree computed apart (node_bind's Binder calls it then). The tree is bound first (Binder),
//! its parts computed apart run before it; a part apart built on Binder.tries sets of no room one on another is not
//! scanned: noted as of no room, one deeper, it returns true with `found` empty (the caller leaves it in its tree)
//! @param found - the records asked: all, or the first `limit` (`forward`) or the last (`backward`), of the reading
//!   the tree is run by
//! @return false if it stopped before it was done (a cancel, the records lost or asked for back, a part apart
//!   stopped): `found` is no answer then
package bool computed(ref NodeScanEnv env, const RecordNode node, in LogReading current, const(ColumnInfo)[] columns,
    TreeCache cache, size_t limit, Direction direction, string where, Asked asked, out ComputedRecords found)
{
    import std.algorithm.comparison : max;
    import std.exception : assumeUnique;

    const reading = readingOf(node, current, where);
    const backward = direction == Direction.backward;
    if (auto known = cache.of(node))
    {
        found = ComputedRecords(reading, positions(heldBy(known.numbers, reading), 0, limit, backward));
        return true;
    }
    auto binder = Binder.ofCache(reading, columns, where, cache, &env, current);
    binder.asked = binder.most(node);
    const root = binder.bound(node, true);
    if (binder.stopped)
        return false;
    if (asked == Asked.apart && root.filtered && binder.noRoomDepth >= Binder.tries)
    {
        cache.noteNoRoom(node, binder.noRoomDepth + 1);
        return true;
    }
    const whole = limit == noLimit
        || cache.wantsWhole(node);
    size_t most = limit; // the records the scan stops at
    if (whole && limit != noLimit)
    {
        // all of it, for the cache: no further than tells it has no room
        const fit = cache.fits;
        most = fit == size_t.max ? noLimit : max(limit, fit + 1);
    }
    RecordNumbers numbers;
    bool complete = true;
    if (!root.filtered)
    {
        if (!numbersOf(env, root, numbers))
            return false;
    }
    else
    {
        uint[] scanned;
        if (!scanNode(env, root, most, direction, scanned))
            return false;
        complete = most == noLimit || scanned.length < most;
        numbers = RecordNumbers.ofSorted(assumeUnique(scanned));
    }
    if (!complete && whole)
        cache.noteNoRoom(node, binder.noRoomDepth + 1);
    else if (!complete)
        cache.noteCut(node);
    else if (!node.isLeaf && !cache.keep(node, ComputedRecords(reading, numbers),
            asked == Asked.byCaller && limit == noLimit))
        cache.noteNoRoom(node, binder.noRoomDepth + 1);
    found = ComputedRecords(reading, positions(numbers, 0, limit, backward));
    return true;
}

//! @brief Counts the records of `node` read by `current`, as runNode finds them, no number of its own kept
//! @param reading - the reading the tree is run by
//! @return false if the count stopped before it was done
bool countRun(ref NodeScanEnv env, const RecordNode node, in LogReading current, const(ColumnInfo)[] columns,
    TreeCache cache, string where, out size_t count, out LogReading reading)
{
    cache.noteAsked(node);
    reading = readingOf(node, current, where);
    if (auto known = cache.of(node))
    {
        count = heldBy(known.numbers, reading).length;
        return true;
    }
    scope (exit)
        env.sliceTaken = null;
    auto binder = Binder.ofCache(reading, columns, where, cache, &env, current);
    binder.asked = binder.most(node);
    const root = binder.bound(node, true);
    if (binder.stopped)
        return false;
    if (!root.filtered)
    {
        RecordNumbers numbers;
        if (!numbersOf(env, root, numbers))
            return false;
        count = numbers.length;
        return true;
    }
    return countNode(env, root, count);
}

// The numbers of a tree of no filter, told by its sets: no record is read. A node the tree reaches by several ways
// is made once, its numbers let go after the last use. False once stopped (a cancel, the records asked for back)
private bool numbersOf(ref NodeScanEnv env, const BoundNode root, out RecordNumbers found)
{
    import N = log_algebra.numbers;

    uint[const(BoundNode)] uses; // how many times each node is yet to be asked for
    void count(const BoundNode node)
    {
        if (++uses.require(node, 0) == 1)
            foreach (source; node.sources)
                count(source);
    }

    RecordNumbers[const(BoundNode)] kept; // of the nodes to be asked for again
    bool stopped;
    RecordNumbers of(const BoundNode node)
    {
        if (auto made = node in kept)
        {
            auto result = *made;
            if (--uses[node] == 0)
                kept.remove(node);
            return result;
        }
        stopped = stopped || env.records.givesUp(env.cancel);
        if (stopped)
            return RecordNumbers.init;
        if (env.joins !is null && node.sources.length)
            ++*env.joins;
        RecordNumbers result;
        final switch (node.kind)
        {
        case NodeKind.all:
            result = ComputedRecords.allBelow(node.reading, node.reading.snapshot).numbers;
            break;
        case NodeKind.numbers:
            result = node.numbers;
            break;
        case NodeKind.range:
            result = of(node.sources[0]).cut(node.from, node.to);
            break;
        case NodeKind.and:
            const a = of(node.sources[0]);
            result = N.intersect(a, of(node.sources[1]));
            break;
        case NodeKind.or:
            const a = of(node.sources[0]);
            result = N.unite(a, of(node.sources[1]));
            break;
        case NodeKind.minus:
            const a = of(node.sources[0]);
            result = N.subtract(a, of(node.sources[1]));
            break;
        case NodeKind.where:
        case NodeKind.slice:
            assert(false, "a filter reads records; a slice is not bound");
        }
        if (--uses[node] > 0)
            kept[node] = result;
        return result;
    }

    count(root);
    found = of(root);
    return !stopped;
}

//! @brief Scans the records of `root` for its numbers in order: all, or the first `limit` (`forward`) or the last
//! (`backward`), which stops the scan once the blocks that hold them are done
//! @param found - the numbers, ascending
//! @return false if the scan stopped before it was done (a cancel, the records lost or asked for back): `found` is
//!   not the answer then
bool scanNode(ref NodeScanEnv env, const BoundNode root, size_t limit, Direction direction, out uint[] found)
{
    import domain.index.match_scan : scanMatches;
    import utils.parallel_scan : parallelScan;

    const first = root.lo;
    const length = root.hi - root.lo;
    if (limit == 0 || length == 0)
        return true;
    const backward = direction == Direction.backward;
    const plan = planOf(root);
    uint[][] pieces; // backward: the blocks taken, the last first (forward: put in `found` at once)
    size_t held;
    bool waitCancelled() => env.records.givesUp(env.cancel);
    const ended = parallelScan!uint(length, scanBlockLength,
        (size_t lo, size_t hi, uint[] room, ScanStop stop) {
            // The positions [lo, hi) from the start, or from the end
            const from = backward ? length - hi : lo, to = backward ? length - lo : hi;
            return blockNumbers(env, plan, cast(uint)(first + from), cast(uint)(first + to), room, stop);
        },
        (size_t done, const(uint)[] block) {
            if (env.records.givesUp(env.cancel)) // the block may have given up: nothing of it is taken
                return false;
            const room = limit - held;
            const piece = block.length <= room ? block : backward ? block[$ - room .. $] : block[0 .. room];
            if (piece.length && backward)
                pieces ~= piece.dup;
            else if (piece.length)
                found ~= piece;
            held += piece.length;
            return held < limit;
        }, env.pool, Portions(env.turns, &waitCancelled));
    if (!ended && held < limit)
        return false;
    if (backward)
    {
        import std.array : uninitializedArray;

        found = uninitializedArray!(uint[])(held);
        size_t at;
        foreach_reverse (piece; pieces)
        {
            found[at .. at + piece.length] = piece[];
            at += piece.length;
        }
    }
    return true;
}

//! @brief Counts the records of `root`, no number kept
//! @return false if the count stopped before it was done: `count` is not the answer then
bool countNode(ref NodeScanEnv env, const BoundNode root, out size_t count)
{
    import utils.parallel_scan : parallelFold;

    const first = root.lo;
    const length = root.hi - root.lo;
    if (length == 0)
        return true;
    bool waitCancelled() => env.records.givesUp(env.cancel);
    const plan = planOf(root);
    return parallelFold!size_t(length, scanBlockLength,
        (size_t lo, size_t hi, ScanStop stop) {
            uint[stopCheckRecords] room;
            return blockNumbers(env, plan, cast(uint)(first + lo), cast(uint)(first + hi), room[], stop, true);
        },
        (size_t done, ref size_t block) {
            count += block;
            return !env.records.givesUp(env.cancel);
        }, env.pool, Portions(env.turns, &waitCancelled));
}

// The numbers of the tree in [lo, hi), ascending, put in the start of `room` (room for them all, or for a batch when
// they are only counted) and how many: the block is run a batch at a time. Before each batch the
// block gives up if the scan has stopped (a cancel, the records lost, a stopped scan); within a batch BlockContext gives
// up by itself (`stopped`). Nothing the block found is delivered then
private size_t blockNumbers(ref NodeScanEnv env, in Plan plan, uint lo, uint hi, uint[] room, ScanStop stop,
    bool onlyCount = false)
{
    auto block = BlockContext(env.records, env.cancel, stop);
    auto run = BlockRun(plan, &block, lo, hi);
    size_t n, total;
    for (;;)
    {
        if (block.givesUp)
            break;
        auto batch = onlyCount ? room : room[n .. n + (room.length - n < stopCheckRecords ? room.length - n
                    : stopCheckRecords)];
        const got = run.fill(batch);
        if (!onlyCount)
            n += got;
        total += got;
        // A room full: every number of the block is in it, nothing is left. A block given up is no progress
        if (got < batch.length || batch.length == 0 || (!onlyCount && n == room.length))
        {
            if (env.progress !is null && !block.stopped)
                env.progress.add(hi - lo);
            break;
        }
    }
    if (env.decodes !is null)
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(*env.decodes, block.decodes);
    }
    if (env.checks !is null)
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(*env.checks, block.checks);
    }
    return onlyCount ? total : n;
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import domain.index.record_store : Records;
    import log_algebra.node_bind : bind, Binder;
    import log_algebra.node_uses : NodeUses;
    import log_algebra.predicate : Predicate;
    import std.typecons : Rebindable;
    import domain.index.test_store : storeOf;
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers, Run;
    import log_algebra.predicate : compile, Predicate, PredicateKind;
    import log_algebra.record_node : NodeKind, RecordNode;
    import log_core.log_message : LogMessage;
    import std.conv : to;
    import std.algorithm.iteration : filter, map;
    import std.algorithm.sorting : sort;
    import std.algorithm.setops : setDifference, setIntersection;
    import std.algorithm.sorting : merge;
    import std.algorithm.iteration : uniq;
    import std.array : array;
    import std.parallelism : TaskPool;
    import std.range : iota;
    import utils.portable_regex : PortableRegex;

    package immutable log1 = LogRef(DocumentId(1), 1);

    package Predicate has(string text)
    {
        return Predicate.matching(null, PortableRegex.parse(text, ""));
    }

    // The tree evaluated the plain way: a set of numbers at a time, every record decoded for each `where`
    package uint[] naive(const RecordNode node, Records records, in LogReading reading)
    {
        final switch (node.kind)
        {
        case NodeKind.all:
            return iota(cast(uint) reading.first, cast(uint) reading.snapshot).array;
        case NodeKind.range:
            return naive(node.sources[0], records, reading).filter!(n => n >= node.from && n < node.to).array;
        case NodeKind.numbers:
            return node.numbers.cut(reading.first, reading.snapshot).array.dup;
        case NodeKind.where:
            const compiled = compile(node.predicate, records.columns);
            LogMessage!wchar msg;
            return naive(node.sources[0], records, reading).filter!((n) => records.decode(n, msg)
                    && compiled.matches(msg)).array;
        case NodeKind.and:
            return setIntersection(naive(node.sources[0], records, reading), naive(node.sources[1], records, reading))
                .array;
        case NodeKind.or:
            return merge(naive(node.sources[0], records, reading), naive(node.sources[1], records, reading)).uniq.array;
        case NodeKind.minus:
            return setDifference(naive(node.sources[0], records, reading), naive(node.sources[1], records, reading))
                .array;
        case NodeKind.slice:
            const source = naive(node.sources[0], records, reading);
            const from = node.offset < source.length ? node.offset : source.length;
            const to = node.count < source.length - from ? from + node.count : source.length;
            return node.backward ? source[source.length - to .. source.length - from].dup : source[from .. to].dup;
        }
    }
}

version (unittest)
{
    import utils.test_scan_turns : CountedTurns;
    import core.time : Duration, msecs;

    // The environment to run trees on `records` on a pool of two threads
    package struct Env
    {
        TaskPool pool;
        NodeScanEnv env;
        shared size_t* decodes; // on the heap: the env is moved after it is made
        shared size_t* checks;
        bool* stop;
        ScanProgress progress;

        @disable this(this);

        this(Records records)
        {
            decodes = new shared size_t;
            checks = new shared size_t;
            stop = new bool;
            pool = new TaskPool(2);
            auto flag = stop;
            progress = new ScanProgress;
            env = NodeScanEnv(records, () => *flag, pool, progress);
            env.decodes = decodes;
            env.checks = checks;
        }

        ~this()
        {
            pool.finish(true);
        }

        uint[] scan(const RecordNode node, in LogReading reading, size_t limit = noLimit,
            Direction direction = Direction.forward)
        {
            uint[] found;
            const done = scanNode(env, bind(node, reading, env.records.columns, "test"), limit, direction, found);
            assert(done, "the scan stopped");
            return found;
        }

        size_t count(const RecordNode node, in LogReading reading)
        {
            size_t counted;
            assert(countNode(env, bind(node, reading, env.records.columns, "test"), counted), "the count stopped");
            return counted;
        }
    }

    package enum bigLog = 3 * scanBlockLength + 777; // four blocks, the last one short

    // More blocks than a scan on the two threads of Env has in flight (12): one that stops early leaves most
    // of them unread
    private enum longLog = 32 * scanBlockLength;
}

@("scanNode: every record of the reading, from its first to its snapshot")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    LogReading reading = LogReading(log1, records.length);
    assert(env.scan(RecordNode.all(log1), reading) == iota(0, cast(uint) bigLog).array);
    reading.first = 5000;
    reading.snapshot = 40_000;
    assert(env.scan(RecordNode.all(log1), reading) == iota(5000, 40_000).array, "a ring that lost its head, a snapshot");
    assert(env.scan(RecordNode.all(log1), LogReading(log1, 0)).length == 0, "an empty log");
}

@("scanNode: a where, a numbers leaf of either form, and trees of them: the records the plain evaluation finds")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const sevens = RecordNode.where(everything, has("seven"));
    const ones = RecordNode.where(everything, has("line 1"));
    const written = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([0, 7, 8, 9, 14, 20_000, 49_999, 50_000,
            bigLog - 1])));
    const runs = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(3, 30), Run(16_380, 16_400),
            Run(32_000, 40_000)])));
    const nodes = [
        everything, sevens, ones, written, runs,
        RecordNode.where(sevens, has("line 2")), // merged into one where
        RecordNode.intersect(sevens, ones), RecordNode.intersect(written, sevens), RecordNode.intersect(sevens, runs),
        RecordNode.unite(sevens, ones), RecordNode.unite(written, runs), RecordNode.unite(sevens, runs),
        RecordNode.subtract(ones, sevens), RecordNode.subtract(everything, sevens), RecordNode.subtract(sevens, runs),
        RecordNode.subtract(runs, ones), RecordNode.subtract(written, written),
        RecordNode.where(RecordNode.unite(sevens, runs), has("1")),
        RecordNode.subtract(RecordNode.unite(ones, written), RecordNode.intersect(sevens, runs)),
    ];
    foreach (i, node; nodes)
    {
        const expected = naive(node, records, reading);
        assert(env.scan(node, reading) == expected, "the records of the tree " ~ i.to!string);
        assert(env.count(node, reading) == expected.length, "the count of the tree " ~ i.to!string);
    }
}

@("scanNode: the payload is decoded only for a tree some filter of which reads it, its records the same")
unittest
{
    import domain.index.test_store : AppLines;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;

    enum lines = 1000;
    auto format = new AppLines;
    auto records = storeOf(format, lines).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    RecordNode app(string name) => RecordNode.where(everything, Predicate.condition("app", Check.Equals, ModelValue(name)));
    const sevens = RecordNode.where(everything, has("seven"));

    // The payloads decoded for the scan of `node`, its records checked
    size_t payloads(const RecordNode node)
    {
        const expected = naive(node, records, reading);
        assert(expected.length);
        format.takePayloads();
        assert(env.scan(node, reading) == expected);
        const scanned = format.takePayloads();
        assert(env.count(node, reading) == expected.length && format.takePayloads() == scanned);
        return scanned;
    }

    foreach (node; [app("a1"), RecordNode.unite(app("a1"), app("a2")), RecordNode.subtract(everything, app("a1"))])
        assert(payloads(node) == 0);
    foreach (node; [sevens, RecordNode.intersect(app("a1"), sevens), RecordNode.unite(app("a1"), sevens),
            RecordNode.subtract(app("a1"), sevens), RecordNode.where(app("a1"), has("seven"))])
        assert(payloads(node) == lines, "a record is decoded once for all the filters: with it for them all");
}

@("scanNode: a limit takes the first records from the start, the last from the end, each in order")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const tree = RecordNode.where(RecordNode.all(log1), has("line 1"));
    const all = naive(tree, records, reading);
    foreach (limit; [size_t(0), 1, 5, 100, 20_000, all.length, all.length + 1, noLimit])
    {
        const n = limit < all.length ? limit : all.length;
        assert(env.scan(tree, reading, limit, Direction.forward) == all[0 .. n], "first " ~ limit.to!string);
        assert(env.scan(tree, reading, limit, Direction.backward) == all[$ - n .. $], "last " ~ limit.to!string);
    }
}

@("scanNode: a limit stops the scan: the blocks after the last one needed are not read")
unittest
{
    auto records = storeOf(longLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const tree = RecordNode.where(RecordNode.all(log1), has("seven"));
    env.scan(tree, reading, 5);
    assert(*env.decodes < longLog / 2, "the blocks in flight, not the log: " ~ (*env.decodes).to!string);
    *env.decodes = 0;
    env.scan(tree, reading, 5, Direction.backward);
    assert(*env.decodes < longLog / 2, "from the end too: " ~ (*env.decodes).to!string);
}

@("scanNode: the numbers a reading doesn't hold are cut: past its snapshot, before its first record")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    LogReading wide = LogReading(log1, records.length);
    const set = RecordNode.of(ComputedRecords(wide, RecordNumbers.of([1, 100, 200, 30_000, 40_000])));
    LogReading narrow = wide;
    narrow.first = 150;
    narrow.snapshot = 35_000;
    assert(env.scan(set, narrow) == [200, 30_000], "bound to a narrower reading");
    assert(env.scan(RecordNode.where(set, has("0")), narrow) == [200, 30_000]);
    assert(env.count(set, narrow) == 2);
}

@("countNode: a stop is seen after stopCheckRecords records read, whatever the filter finds of them")
unittest
{
    auto records = storeOf(bigLog).lease;
    auto env = Env(records.records);
    size_t asked;
    env.env.cancelled = () => ++asked > 1; // cancelled once the block has started; one block: one thread asks
    size_t counted;
    assert(!countNode(env.env, bind(RecordNode.where(RecordNode.all(log1), has("no such line")),
        LogReading(log1, scanBlockLength), env.env.records.columns, "test"), counted));
    assert(*env.decodes <= 2 * stopCheckRecords, (*env.decodes).to!string);
}

@("countNode: a block given up on its way is not counted in the progress of the scan")
unittest
{
    auto records = storeOf(bigLog).lease;
    auto env = Env(records.records);
    size_t asked;
    env.env.cancelled = () => ++asked > 1; // cancelled once the block has started; one block: one thread asks
    size_t counted;
    assert(!countNode(env.env, bind(RecordNode.where(RecordNode.all(log1), has("no such line")),
        LogReading(log1, scanBlockLength), env.env.records.columns, "test"), counted));
    assert(env.progress.positions == 0, env.progress.positions.to!string);
}

@("scanNode: a chain of wheres decodes a record once; a record of a set is decoded for the set's records only")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const tree = RecordNode.where(RecordNode.where(RecordNode.where(everything, has("line")), has("1")), has("seven"));
    env.count(tree, reading);
    assert(*env.decodes == bigLog, "each record once for three wheres: " ~ (*env.decodes).to!string);

    *env.decodes = 0;
    uint[] few;
    foreach (i; 0 .. 20)
        few ~= cast(uint)(i * 2500 + 3);
    const set = RecordNode.of(ComputedRecords(reading, RecordNumbers.of(few)));
    assert(env.count(RecordNode.intersect(set, RecordNode.where(everything, has("line"))), reading) == 20);
    assert(*env.decodes == 20, "the records of the set alone: " ~ (*env.decodes).to!string);

    *env.decodes = 0;
    assert(env.count(RecordNode.intersect(set, RecordNode.where(everything, has("40123"))), reading) == 0);
    assert(*env.decodes == 20, "of a filter that matches next to nothing too: " ~ (*env.decodes).to!string);
}

@("scanNode: a filter joined with a few records reads those records alone, whatever it finds of them")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([14, 20, 40_123])));
    const one = RecordNode.where(everything, has("40123")); // one record of the log
    const some = RecordNode.where(everything, has("0123")); // four
    const nodes = [
        RecordNode.intersect(one, few),
        RecordNode.intersect(few, one),
        RecordNode.subtract(few, one),
        RecordNode.intersect(RecordNode.intersect(one, some), few),
        RecordNode.intersect(few, RecordNode.unite(one, some)),
        RecordNode.intersect(few, RecordNode.subtract(some, one)),
        RecordNode.subtract(few, RecordNode.unite(one, some)),
        RecordNode.intersect(RecordNode.range(one, 15, ulong.max), few),
        RecordNode.where(RecordNode.intersect(few, one), has("line")),
        RecordNode.unite(RecordNode.intersect(one, few), RecordNode.subtract(few, some)),
    ];
    foreach (i, node; nodes)
    {
        const name = "tree " ~ i.to!string;
        const expected = naive(node, records, reading);
        *env.decodes = 0;
        assert(env.count(node, reading) == expected.length, name);
        assert(*env.decodes <= 3, name ~ ", counted: " ~ (*env.decodes).to!string);
        *env.decodes = 0;
        assert(env.scan(node, reading) == expected, name);
        assert(*env.decodes <= 3, name ~ ", scanned: " ~ (*env.decodes).to!string);
        const n = expected.length ? 1 : 0;
        assert(env.scan(node, reading, 1, Direction.forward) == expected[0 .. n], name);
        assert(env.scan(node, reading, 1, Direction.backward) == expected[$ - n .. $], name);
    }
}

@("scanNode: a filter less most of the log reads what is left")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const most = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, 39_999)])));
    const rest = RecordNode.subtract(sevens, most);
    assert(env.scan(rest, reading) == naive(rest, records, reading));
    assert(*env.decodes == bigLog - 40_000, (*env.decodes).to!string);
}

@("scanNode: of two filters joined, the one that settles more records is run first, whichever was written first")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const common = RecordNode.where(everything, has("line"));
    const rare = RecordNode.where(everything, has("40123"));
    const nodes = [
        RecordNode.intersect(common, rare), RecordNode.intersect(rare, common),
        RecordNode.unite(common, rare), RecordNode.unite(rare, common),
        RecordNode.subtract(rare, common), RecordNode.intersect(RecordNode.intersect(common, rare), common),
    ];
    foreach (i, node; nodes)
    {
        const expected = naive(node, records, reading);
        *env.checks = 0;
        assert(env.count(node, reading) == expected.length, "tree " ~ i.to!string);
        assert(*env.checks < bigLog + bigLog / 100, "tree " ~ i.to!string ~ ": " ~ (*env.checks).to!string);
    }
}

@("runNode: a shared filter joined with a few records is left in the tree however many times it is used")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([14, 20, 40_123])));
    const one = RecordNode.where(RecordNode.all(log1), has("40123"));
    Rebindable!(const RecordNode) tree = RecordNode.intersect(few, one);
    foreach (i; 0 .. 30)
        tree = RecordNode.unite(tree, RecordNode.intersect(few, one));
    assert(runOf(env, tree, reading) == [40_123]);
    assert(*env.decodes <= 3 && *env.checks <= 3, (*env.decodes).to!string ~ " " ~ (*env.checks).to!string);
}

@("scanNode: a shared filter reached both as a requirement and as an alternative is run on a record once")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const sevens = RecordNode.where(everything, has("seven"));
    const ones = RecordNode.where(everything, has("line 1"));
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([14, 21, 28])));
    const tree = RecordNode.intersect(RecordNode.intersect(few, RecordNode.unite(sevens, ones)), sevens);
    assert(runOf(env, tree, reading) == [14, 21, 28]);
    assert(*env.checks == 3, (*env.checks).to!string);
}

@("runNode: a filter over a set computed and found few leads a shared filter")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const rare = RecordNode.where(everything, has("0123"));
    const sevens = RecordNode.where(everything, has("seven"));
    const narrower = RecordNode.where(rare, has("line"));
    const one = RecordNode.intersect(sevens, narrower);
    const other = RecordNode.subtract(narrower, sevens);
    auto cache = new TreeCache;
    const kept = runOf(env, rare, reading, cache);
    *env.decodes = 0;
    assert(countOf(env, one, reading, cache) + countOf(env, other, reading, cache) == kept.length);
    assert(cache.of(sevens) is null && *env.decodes <= 3 * kept.length, (*env.decodes).to!string);
}

@("scanNode: filters joined with filters read a record once for them all")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const sevens = RecordNode.where(everything, has("seven"));
    const ones = RecordNode.where(everything, has("line 1"));
    const nodes = [
        RecordNode.intersect(sevens, ones), RecordNode.unite(sevens, ones), RecordNode.subtract(ones, sevens),
        RecordNode.where(RecordNode.unite(sevens, ones), has("2")),
        RecordNode.intersect(RecordNode.unite(sevens, ones), RecordNode.subtract(ones, sevens)),
    ];
    foreach (i, node; nodes)
    {
        *env.decodes = 0;
        assert(env.scan(node, reading) == naive(node, records, reading), "tree " ~ i.to!string);
        assert(*env.decodes <= bigLog, "tree " ~ i.to!string ~ ": " ~ (*env.decodes).to!string);
    }
}

@("scanNode: in portions, on the pool of the turns: the same records, a turn given back each time")
unittest
{
    auto records = storeOf(bigLog).records;
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    const reading = LogReading(log1, records.length);
    const tree = RecordNode.unite(RecordNode.where(RecordNode.all(log1), has("seven")),
        RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1, 2, 3]))));
    foreach (slice; [Duration.zero, 1000.msecs])
    {
        auto turns = new CountedTurns(pool, slice);
        auto env = NodeScanEnv(records, () => false, null, null, turns);
        uint[] found;
        assert(scanNode(env, bind(tree, reading, records.columns, "test"), noLimit, Direction.forward, found));
        assert(found == naive(tree, records, reading));
        size_t counted;
        assert(countNode(env, bind(tree, reading, records.columns, "test"), counted));
        assert(counted == found.length);
        assert(turns.takes == turns.gives && !turns.held && turns.takes > 0);
    }
}

@("scanNode: a cancel stops the scan and the count: they report it, no records are claimed")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const tree = RecordNode.where(RecordNode.all(log1), has("seven"));
    *env.stop = true;
    uint[] found;
    assert(!scanNode(env.env, bind(tree, reading, records.columns, "test"), noLimit, Direction.forward, found));
    size_t counted;
    assert(!countNode(env.env, bind(tree, reading, records.columns, "test"), counted));
    assert(found.length == 0 && counted == 0 && env.progress.positions == 0 && *env.decodes == 0,
        "nothing read, nothing claimed: " ~ (*env.decodes).to!string);
}

@("scanNode: the stretch of a tree is what its sets can have: a few numbers run over their blocks only")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([14, 20, 28])));
    assert(env.count(few, reading) == 3);
    assert(env.progress.positions == 15, "the stretch of the numbers: 14 to 28");
    const everything = RecordNode.all(log1);
    const sevens = RecordNode.where(everything, has("seven"));
    size_t before = env.progress.positions;
    // The positions the scans since the last ask ran over
    size_t ran()
    {
        const at = env.progress.positions, over = at - before;
        before = at;
        return over;
    }

    assert(env.scan(RecordNode.intersect(sevens, few), reading) == [14, 28]);
    assert(ran() == 15, "and: where the two can both have records");
    assert(env.scan(RecordNode.unite(few, RecordNode.of(ComputedRecords(reading, RecordNumbers.of([40_000, 40_001])))),
            reading) == [14, 20, 28, 40_000, 40_001]);
    ran(); // no filter: told by the sets, no scan
    assert(env.scan(RecordNode.unite(RecordNode.where(few, has("line")), RecordNode.where(RecordNode.of(
            ComputedRecords(reading, RecordNumbers.of([40_000, 40_001]))), has("line"))), reading)
            == [14, 20, 28, 40_000, 40_001]);
    assert(ran() == 40_002 - 14, "or: from the first of either to the last of either");
    assert(env.scan(RecordNode.subtract(few, sevens), reading) == [20]);
    assert(ran() == 15, "minus: where the first can have records");
    assert(env.scan(RecordNode.intersect(few, RecordNode.of(ComputedRecords(reading, RecordNumbers.of([500])))),
            reading).length == 0, "stretches apart: nothing");
    assert(env.scan(RecordNode.of(ComputedRecords(reading)), reading).length == 0, "no numbers: nothing");
}

version (unittest)
{
    import std.random : Mt19937, uniform;

    // Random trees over a log of `bigLog` records, no other, read by `reading` (all of it or a part): sets few and
    // long, filters common and rare, ranges, and the trees made before taken again (shared nodes); with `slices`,
    // slices too
    package struct RandomTrees
    {
        LogReading reading;
        Mt19937 rng;
        bool slices;
        const(RecordNode)[] made;

        const(RecordNode) leaf()
        {
            final switch (uniform(0, 5, rng))
            {
            case 0:
                return RecordNode.of(ComputedRecords(reading, RecordNumbers.of(
                        iota(0, 6).map!(_ => cast(uint) uniform(0, bigLog, rng)).array.sort.uniq.array)));
            case 1:
                const from = cast(uint) uniform(0, bigLog - 2000, rng);
                return RecordNode.of(ComputedRecords(reading,
                        RecordNumbers.ofRuns([Run(from, from + uniform(0, 1500, rng))])));
            case 2, 3:
                return RecordNode.all(log1);
            case 4: // many runs, as a set of records less a filter's is held
                const step = cast(uint) uniform(5, 200, rng);
                return RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns(
                        iota(0u, cast(uint)(bigLog / step)).map!(i => Run(i * step, i * step + step / 2)).array)));
            }
        }

        private Predicate word()
        {
            static immutable words = ["seven", "line 1", "line 2", "3", "14", "9 seven", "0123", "40123"];
            return has(words[uniform(0, words.length, rng)]);
        }

        const(RecordNode) tree(int depth)
        {
            if (depth == 0)
                return leaf();
            const node = grown(depth);
            made ~= node;
            return node;
        }

        private const(RecordNode) grown(int depth)
        {
            switch (uniform(0, slices ? 9 : 8, rng))
            {
            case 0:
                return RecordNode.where(tree(depth - 1), word);
            case 1:
                return RecordNode.intersect(tree(depth - 1), tree(depth - 1));
            case 2:
                return RecordNode.unite(tree(depth - 1), tree(depth - 1));
            case 3:
                return RecordNode.subtract(tree(depth - 1), tree(depth - 1));
            case 4:
                return RecordNode.where(RecordNode.where(tree(depth - 1), word), word);
            case 5:
                const from = uniform(0, bigLog, rng);
                return RecordNode.range(tree(depth - 1), from, from + uniform(0, 30_000, rng));
            case 6, 7:
                return made.length ? made[uniform(0, made.length, rng)] : leaf();
            default:
                return RecordNode.sliceByCount(tree(depth - 1), uniform(0, 20, rng), uniform(0, 200, rng),
                    uniform(0, 2, rng) == 1);
            }
        }
    }
}

@("scanNode: random trees of wheres, sets, ranges, and, or, minus: the plain evaluation's records, counted, limited")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    auto trees = RandomTrees(reading, Mt19937(20_261_209));
    foreach (round; 0 .. 60)
    {
        const node = trees.tree(uniform(1, 4, trees.rng));
        const expected = naive(node, records, reading);
        assert(env.scan(node, reading) == expected, "tree " ~ round.to!string);
        assert(env.count(node, reading) == expected.length, "count of tree " ~ round.to!string);
        const limit = cast(size_t) uniform(0, 30, trees.rng);
        const n = limit < expected.length ? limit : expected.length;
        assert(env.scan(node, reading, limit, Direction.forward) == expected[0 .. n], "first of tree " ~ round.to!string);
        assert(env.scan(node, reading, limit, Direction.backward) == expected[$ - n .. $], "last of tree " ~ round.to!string);
    }
}

@("runNode: random trees with slices and shared parts, one cache for them all: the plain evaluation's records")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    LogReading cut = LogReading(log1, 40_000);
    cut.first = 5000;
    foreach (reading; [LogReading(log1, records.length), cut])
    {
        auto trees = RandomTrees(reading, Mt19937(20_261_210), true);
        auto cache = new TreeCache;
        foreach (round; 0 .. 60)
        {
            const node = trees.tree(uniform(1, 5, trees.rng));
            const expected = naive(node, records, reading);
            const limit = cast(size_t) uniform(1, 30, trees.rng);
            const n = limit < expected.length ? limit : expected.length;
            const name = "tree " ~ round.to!string ~ " of " ~ reading.snapshot.to!string;
            assert(runOf(env, node, reading, cache, limit, Direction.forward) == expected[0 .. n], "first of " ~ name);
            assert(runOf(env, node, reading, cache, limit, Direction.backward) == expected[$ - n .. $], "last of " ~ name);
            assert(countOf(env, node, reading, cache) == expected.length, "count of " ~ name);
            assert(runOf(env, node, reading, cache) == expected, name);
        }
    }
}

version (unittest)
{
    // What runNode finds of `node`, with a cache of its own unless one is given
    private uint[] runOf(ref Env env, const RecordNode node, in LogReading reading, TreeCache cache = null,
        size_t limit = noLimit, Direction direction = Direction.forward)
    {
        ComputedRecords found;
        assert(runNode(env.env, node, reading, env.env.records.columns, cache is null ? new TreeCache : cache, limit,
                direction, "test", found));
        return found.numbers.array.dup;
    }

    // A cache over the uses a program that made `values` its values would have: a node two of them are built on is
    // shared before either is asked
    private TreeCache cacheOf(const(RecordNode)[] values...)
    {
        auto uses = new NodeUses;
        foreach (value; values)
            uses.addTree(value);
        return new TreeCache(uses);
    }

    private size_t countOf(ref Env env, const RecordNode node, in LogReading reading, TreeCache cache = null)
    {
        size_t counted;
        LogReading of;
        assert(countRun(env.env, node, reading, env.env.records.columns, cache is null ? new TreeCache : cache,
                "test", counted, of));
        return counted;
    }
}

@("runNode: over the records since a wait (TreeCache.ofTail) a shared set that reads none stays in the tree too")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const a = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1, 5, 9, 40_000])));
    const b = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([2, 6, 41_000])));
    const both = RecordNode.unite(a, b); // reads none
    const lines = RecordNode.where(both, has("line")), sevens = RecordNode.where(both, has("seven"));
    auto uses = new NodeUses;
    uses.addTree(lines);
    uses.addTree(sevens); // two values on both: shared
    auto cache = TreeCache.ofTail(uses);
    assert(runOf(env, RecordNode.range(lines, 30_000, ulong.max), reading, cache, 1) == [40_000]);
    assert(cache.of(both) is null, "computed whole at every look of a wait: the tail of it is what is asked");
}

@("runNode: ranges and slices from either end, as the plain evaluation finds them")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const sevens = RecordNode.where(everything, has("seven"));
    const set = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1, 14, 20_000, 40_000])));
    const nodes = [
        RecordNode.range(everything, 5, 20), RecordNode.range(sevens, 15_000, 20_000),
        RecordNode.range(set, 2, 40_000), RecordNode.range(sevens, 60_000, ulong.max),
        RecordNode.where(RecordNode.range(everything, 100, 30_000), has("1")),
        RecordNode.sliceByCount(sevens, 3, 5), RecordNode.sliceByCount(sevens, 0, 4, true),
        RecordNode.sliceByCount(sevens, 2, 3, true), RecordNode.sliceByCount(sevens, 700, 100),
        RecordNode.sliceByCount(sevens, 700, 100, true), RecordNode.sliceByCount(set, 1, 2),
        RecordNode.where(RecordNode.sliceByCount(everything, 10, 40), has("seven")),
        RecordNode.unite(RecordNode.sliceByCount(sevens, 0, 2), RecordNode.sliceByCount(sevens, 0, 2, true)),
    ];
    foreach (i, node; nodes)
    {
        const expected = naive(node, records, reading);
        assert(runOf(env, node, reading) == expected, "the records of the tree " ~ i.to!string);
        assert(countOf(env, node, reading) == expected.length, "the count of the tree " ~ i.to!string);
    }
}

@("runNode: a tree of no filter reads no record and takes no turn")
unittest
{
    auto records = storeOf(bigLog).records;
    auto pool = new TaskPool(2);
    scope (exit)
        pool.finish(true);
    auto turns = new CountedTurns(pool, Duration.zero);
    auto env = Env(records);
    env.env.turns = turns;
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const set = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1, 14, 20_000])));
    const tree = RecordNode.sliceByCount(RecordNode.subtract(RecordNode.range(everything, 10, ulong.max), set), 2, 3);
    assert(runOf(env, tree, reading) == [12, 13, 15]);
    assert(countOf(env, everything, reading) == bigLog);
    assert(*env.decodes == 0 && turns.takes == 0 && env.progress.positions == 0);
}

@("runNode: a node more than one node is built on is computed once for them all")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const ones = RecordNode.where(RecordNode.all(log1), has("line 1"));
    const some = RecordNode.where(ones, has("seven"));
    const others = RecordNode.where(ones, has("2"));
    auto cache = cacheOf(some, others);
    const kept = naive(ones, records, reading);
    assert(runOf(env, some, reading, cache) == naive(some, records, reading));
    assert(*env.decodes == bigLog + kept.length, "the shared one, then its records: " ~ (*env.decodes).to!string);
    assert(cache.of(ones) !is null && cache.of(some) !is null && cache.bytes > 0);
    *env.decodes = 0;
    assert(countOf(env, others, reading, cache) == naive(others, records, reading).length);
    assert(*env.decodes == kept.length, "its records alone: " ~ (*env.decodes).to!string);
    *env.decodes = 0;
    assert(runOf(env, some, reading, cache, 2) == naive(some, records, reading)[0 .. 2] && *env.decodes == 0);
}

@("runNode: a node two sides of the tree asked are built on is read once, with no uses of a program given")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const all = RecordNode.all(log1), a = RecordNode.where(all, has("line 1"));
    const tree = RecordNode.unite(RecordNode.intersect(a, RecordNode.where(all, has("seven"))),
        RecordNode.intersect(a, RecordNode.where(all, has("2"))));
    assert(runOf(env, tree, reading) == naive(tree, records, reading));
    // `a` computed once, then its records told by the others; read for each side, it would be the log twice
    assert(*env.decodes == bigLog + naive(a, records, reading).length, (*env.decodes).to!string);
}

@("runNode: a node asked for a part of twice is computed whole, and read no more")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const expected = naive(sevens, records, reading);
    auto cache = new TreeCache;
    assert(runOf(env, sevens, reading, cache, 1) == expected[0 .. 1]);
    assert(cache.of(sevens) is null, "a part of it: nothing kept");
    assert(runOf(env, sevens, reading, cache, 2) == expected[0 .. 2]);
    assert(cache.of(sevens) !is null, "asked again: all of it");
    *env.decodes = 0;
    assert(runOf(env, sevens, reading, cache, 3, Direction.backward) == expected[$ - 3 .. $] && *env.decodes == 0);
}

@("runNode: a set past the room of the cache is not kept; asked again, only the part asked is read")
unittest
{
    auto records = storeOf(longLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const expected = naive(sevens, records, reading);
    auto cache = new TreeCache;
    // short of the set, so that trying it whole reads most of the log
    const room = expected.length * uint.sizeof * 7 / 8;
    cache.allow(room);
    assert(runOf(env, sevens, reading, cache, 1) == expected[0 .. 1]);
    *env.decodes = 0;
    assert(runOf(env, sevens, reading, cache, 2) == expected[0 .. 2]); // tried whole: past the room
    assert(cache.of(sevens) is null && cache.bytes == 0);
    assert(*env.decodes > longLog / 2, "tried whole: " ~ (*env.decodes).to!string);
    // noted as past the room: not tried whole again, only the part asked is read
    assert(cache.noRoomDepth(sevens) > 0);
    *env.decodes = 0;
    assert(runOf(env, sevens, reading, cache, 3) == expected[0 .. 3]);
    assert(*env.decodes < longLog / 2, "the part asked alone: " ~ (*env.decodes).to!string);
    assert(runOf(env, sevens, reading, cache, 3, Direction.backward) == expected[$ - 3 .. $]);
    assert(countOf(env, sevens, reading, cache) == expected.length);
    assert(runOf(env, sevens, reading, cache) == expected, "asked whole: kept whatever its size");
    assert(cache.of(sevens) !is null && cache.bytes > room);
}

@("runNode: a shared set past the room of the cache stays in the tree: never a part of it for the whole")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const ones = RecordNode.where(RecordNode.all(log1), has("line 1"));
    const some = RecordNode.where(ones, has("seven"));
    const others = RecordNode.where(ones, has("2"));
    const both = RecordNode.unite(some, others);
    foreach (room; [0, 8, 100, 1000, 100_000])
    {
        auto cache = new TreeCache;
        cache.allow(room);
        assert(countOf(env, both, reading, cache) == naive(both, records, reading).length, room.to!string);
        assert(runOf(env, some, reading, cache, 5) == naive(some, records, reading)[0 .. 5], room.to!string);
        assert(countOf(env, others, reading, cache) == naive(others, records, reading).length, room.to!string);
        assert(cache.bytes <= room, "within the room: " ~ cache.bytes.to!string);
    }
}

@("countRun: a set of no filter joined with itself over and over is made once a join, with room in the cache or none")
unittest
{
    auto records = storeOf(100).records;
    auto env = Env(records);
    auto joins = new size_t;
    env.env.joins = joins;
    const reading = LogReading(log1, records.length);
    const evens = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([0u, 2, 4, 6])));
    const sixth = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([6u])));
    enum depth = 16;
    foreach (room; [size_t(0), size_t.max])
    {
        Rebindable!(const RecordNode) s = RecordNode.subtract(evens, sixth);
        foreach (i; 0 .. depth)
            s = RecordNode.unite(s, s);
        auto cache = new TreeCache;
        if (room != size_t.max)
            cache.allow(room);
        *joins = 0;
        assert(countOf(env, s, reading, cache) == 3);
        assert(*joins <= 2 * (depth + 1), (*joins).to!string);
        assert(cache.bytes <= room);
        assert(runOf(env, s, reading, cache) == [0, 2, 4]);
    }
}

@("countRun: a cancel stops the count of a set of no filter")
unittest
{
    auto records = storeOf(100).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const evens = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([0u, 2, 4])));
    const all = RecordNode.unite(evens, RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1u]))));
    *env.stop = true;
    size_t count;
    LogReading of;
    assert(!countRun(env.env, all, reading, records.columns, new TreeCache, "test", count, of));
    ComputedRecords found;
    assert(!runNode(env.env, all, reading, records.columns, new TreeCache, noLimit, Direction.forward, "test", found));
}

@("runNode: sets of no room built one on another are not each tried: little more is run than with room")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    size_t[2] runs; // of the filters, with room in the cache and without
    foreach (i, room; [size_t.max, size_t(1000)])
    {
        Rebindable!(const RecordNode) s = RecordNode.where(RecordNode.all(log1), has("line"));
        foreach (step; 0 .. 40)
            s = RecordNode.unite(RecordNode.where(s, has("seven")), RecordNode.where(s, has("line")));
        auto cache = new TreeCache;
        if (room != size_t.max)
            cache.allow(room);
        *env.checks = 0;
        assert(countOf(env, s, reading, cache) == bigLog);
        runs[i] = *env.checks;
    }
    assert(runs[1] < 2 * runs[0], runs.to!string);
}

@("runNode: a set sliced at each step of a chain, with no room, is taken once a question, not twice as often a step")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const old = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1, 2])));
    enum depth = 10;
    foreach (shape; ["slice", "difference", "first"])
    {
        size_t[2] runs; // of the filters, with room in the cache and without
        size_t[2] counted;
        uint[][2] ends;
        foreach (i, room; [size_t.max, size_t(1000)])
        {
            Rebindable!(const RecordNode) s = RecordNode.where(RecordNode.all(log1), has("line"));
            foreach (step; 0 .. depth)
            {
                const taken = shape == "first" ? RecordNode.sliceByCount(RecordNode.where(s, has("seven")), 0, 1)
                    : RecordNode.sliceByCount(s, 0, 1);
                s = RecordNode.unite(shape == "difference" ? RecordNode.subtract(s, old)
                        : RecordNode.where(s, has("line")), taken);
            }
            auto cache = new TreeCache;
            if (room != size_t.max)
                cache.allow(room);
            *env.checks = 0;
            counted[i] = countOf(env, s, reading, cache);
            runs[i] = *env.checks;
            ends[i] = runOf(env, s, reading, cache, 5, Direction.backward);
        }
        assert(counted[0] == counted[1] && ends[0] == ends[1], shape);
        // a source with no room is run again for each slice of it, over a tree of its steps: as the square of the
        // chain at most. Taken anew by each tree run apart, it was some 3 600 times the log here
        assert(runs[1] < depth * depth * bigLog, shape ~ ": " ~ runs.to!string);
    }
}

@("countRun: a set kept joined with what its query finds since: the records written since alone are read")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const before = LogReading(log1, 40_000);
    const kept = RecordNode.of(ComputedRecords(before, RecordNumbers.of(naive(sevens, records, before))));
    const tree = RecordNode.unite(kept, RecordNode.range(sevens, 40_000, ulong.max));
    assert(countOf(env, tree, reading) == naive(sevens, records, reading).length);
    assert(*env.decodes == bigLog - 40_000, (*env.decodes).to!string);
}

@("runNode: a set that fits, built on one of no room, is kept all the same")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const big = RecordNode.where(RecordNode.all(log1), has("line"));
    const other = RecordNode.where(big, has("seven")); // two are built on big
    const small = RecordNode.where(big, has("line 7777"));
    const a = RecordNode.where(small, has("seven")), b = RecordNode.where(small, has("1"));
    auto cache = cacheOf(other, a, b);
    cache.allow(1000);
    assert(countOf(env, a, reading, cache) == naive(a, records, reading).length);
    assert(cache.of(big) is null && cache.of(small) !is null);
    *env.decodes = 0;
    assert(countOf(env, b, reading, cache) == naive(b, records, reading).length);
    assert(*env.decodes <= cache.of(small).numbers.length, "its records alone: " ~ (*env.decodes).to!string);
}

@("runNode: a tree grown by itself, many times over, is run in the time of its nodes")
unittest
{
    auto records = storeOf(100).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    Rebindable!(const RecordNode) s = RecordNode.where(RecordNode.all(log1), has("seven"));
    foreach (i; 0 .. 60)
        s = RecordNode.unite(s, RecordNode.where(s, has("line")));
    assert(runOf(env, s, reading).length == 15);
    assert(countOf(env, s, reading) == 15);
}

@("runNode: a shared filter joined with a few records is not computed whole: those records are read")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([14, 20, 40_123])));
    const one = RecordNode.where(everything, has("40123"));
    const narrower = RecordNode.where(one, has("line"));
    const tree = RecordNode.unite(RecordNode.intersect(one, few), RecordNode.subtract(few, one));
    auto cache = new TreeCache;
    assert(runOf(env, tree, reading, cache) == [14, 20, 40_123]);
    assert(*env.decodes <= 3, "both uses: " ~ (*env.decodes).to!string);
    assert(cache.of(one) is null, "a part of it was looked at: nothing of it is kept");
    *env.decodes = 0;
    assert(runOf(env, RecordNode.intersect(few, narrower), reading, cache) == [40_123]);
    assert(*env.decodes <= 3, "a filter of a shared filter: " ~ (*env.decodes).to!string);
    *env.decodes = 0;
    assert(countOf(env, RecordNode.intersect(few, one), reading, cache) == 1);
    assert(*env.decodes <= 3, "counted: " ~ (*env.decodes).to!string);

    // Joined with most of the log, it is computed whole, once
    *env.decodes = 0;
    const most = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, 40_000)])));
    assert(runOf(env, RecordNode.intersect(most, one), reading, cache).length == 0);
    assert(cache.of(one) !is null && *env.decodes == bigLog, (*env.decodes).to!string);
}

@("runNode: a shared slice joined with a few records is found once: its source is not read to its end")
unittest
{
    auto records = storeOf(longLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([0, 7, 20])));
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const first = RecordNode.sliceByCount(sevens, 0, 2);
    const tree = RecordNode.unite(RecordNode.intersect(few, first), RecordNode.subtract(few, first));
    auto cache = new TreeCache;
    assert(runOf(env, tree, reading, cache) == [0, 7, 20]);
    assert(cache.of(sevens) is null, "the slice asked for its first records once");
    assert(*env.decodes < longLog / 2, "its source not read to its end: " ~ (*env.decodes).to!string);
}

@("runNode: a shared filter asked about many records time after time is computed whole")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    enum few = bigLog / Binder.fewOf; // the most a shared node left in trees is asked about in all
    enum some = few / 4; // of one question
    const part = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, some - 1)])));
    const joined = RecordNode.intersect(part, sevens);
    const narrower = RecordNode.where(sevens, has("1"));
    auto cache = cacheOf(joined, narrower);
    const expected = naive(joined, records, reading).length;
    assert(countOf(env, joined, reading, cache) == expected);
    assert(cache.of(sevens) is null, "asked about few records: left in the tree");
    foreach (i; 0 .. 8) // twice the few / some questions it takes to be asked about more than the few
        assert(countOf(env, joined, reading, cache) == expected);
    assert(cache.of(sevens) !is null, "asked about more than few records in all by now");
    assert(*env.decodes <= bigLog + few, "no more than the few over one pass: " ~ (*env.decodes).to!string);

    // A filter of a shared filter is charged as well
    *env.decodes = 0;
    const both = RecordNode.intersect(part, narrower);
    cache = cacheOf(joined, both);
    const found = naive(both, records, reading).length;
    assert(countOf(env, both, reading, cache) == found);
    assert(cache.of(sevens) is null);
    foreach (i; 0 .. 8)
        assert(countOf(env, both, reading, cache) == found);
    assert(cache.of(sevens) !is null, (*env.decodes).to!string);
}

@("runNode: a set computed already and found few leads a shared filter, whatever the filter that made it")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const everything = RecordNode.all(log1);
    const rare = RecordNode.where(everything, has("0123"));
    const sevens = RecordNode.where(everything, has("seven"));
    const one = RecordNode.intersect(sevens, rare);
    const other = RecordNode.subtract(rare, sevens);
    auto cache = new TreeCache;
    const kept = runOf(env, rare, reading, cache);
    *env.decodes = 0;
    assert(countOf(env, one, reading, cache) + countOf(env, other, reading, cache) == kept.length);
    assert(cache.of(sevens) is null && *env.decodes == 2 * kept.length, (*env.decodes).to!string);
}

@("runNode: a tree grown by itself and joined with a few records is run in the time of its nodes")
unittest
{
    auto records = storeOf(100).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([14, 20])));
    Rebindable!(const RecordNode) s = RecordNode.where(RecordNode.all(log1), has("seven"));
    foreach (i; 0 .. 60)
        s = RecordNode.unite(s, RecordNode.where(s, has("line")));
    assert(runOf(env, RecordNode.intersect(few, s), reading) == [14]);
    assert(countOf(env, RecordNode.intersect(s, few), reading) == 1);
}

@("runNode: a tree built on a shorter log finds what was written since")
unittest
{
    auto records = storeOf(100).records;
    auto env = Env(records);
    const tree = RecordNode.where(RecordNode.all(log1), has("seven"));
    LogReading early = LogReading(log1, 20);
    assert(runOf(env, tree, early) == [0, 7, 14]);
    assert(runOf(env, tree, LogReading(log1, 100)).length == 15);
}
