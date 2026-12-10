//! A tree of record sets (log_algebra/record_node) run on the records of a log: bound to the reading of the log and
//! to its columns (bind), then scanned for the numbers it holds (scanNode: all of them, or the first or last few) or
//! counted (countNode). A `where` of a `where` is bound as one filter. The numbers are cut into blocks of
//! domain/index/block_loop's length, scanned in utils/parallel_scan's turns by a loop of their own (blockNumbers: a
//! stop or progress changed in block_loop is changed here too), so a limit stops the scan after the block that
//! reached it; the tree is planned once (log_algebra/node_plan) and each block runs the plan (log_algebra/node_block).
//! A set asked for by a program is run by runNode: what it computes is kept for the run (TreeCache). A node more than
//! one node was built on (log_algebra/node_uses.NodeUses: told by the program, or counted of the trees asked) is
//! computed once for them all, unless it reads records and the tree can have a few records
//! only, or it reads none and may have no room in the cache: then it stays in the tree. A tree of no filter is told by
//! its numbers alone, no record read, no turn taken.
//! The blocks read through Records only, from the threads of the pool: the caller keeps the log open until it returns.
module log_algebra.node_scan;

import domain.index.block_loop : scanBlockLength, ScanProgress, stopCheckRecords;
import domain.index.record_store : Records;
import log_algebra.computed_records : ComputedRecords, heldBy;
import log_algebra.log_ref : LogReading;
import log_algebra.log_source : Direction, noLimit;
import log_algebra.node_block : BlockContext, BlockRun;
import log_algebra.node_plan : BoundNode, Plan, planOf;
import log_algebra.numbers : RecordNumbers;
import log_algebra.predicate : compile, Predicate;
import log_algebra.record_node : NodeKind, readingOf, RecordNode;
import log_algebra.node_uses : NodeUses;
import log_algebra.tree_cache : TreeCache;
import log_core.log_format : ColumnInfo;
import utils.parallel_scan : Portions, ScanStop, ScanTurns;

import std.parallelism : TaskPool;
import std.typecons : Rebindable;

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
    // What each slice has taken, for one question (runNode, countRun) and the trees run apart for it
    private RecordNumbers[const(RecordNode)] _taken;

    // `cancelled`, or what never is
    private bool delegate() cancel() const
    {
        import std.functional : toDelegate;

        return cancelled !is null ? cast(bool delegate()) cancelled : toDelegate(&never);
    }
}

private bool never() => false;

//! @brief Binds `node` to `current`, the reading of its log now, and to its columns (readingOf: the reading the tree
//! is run by). The tree has no slice (runNode runs those)
//! @throws CoreException: badArgument for a tree of another log than `current`'s or a predicate the log can't take;
//!   logClosed for a log read anew since the tree was built; both named by `where`
BoundNode bind(const RecordNode node, in LogReading current, const(ColumnInfo)[] columns, string where)
{
    auto uses = new NodeUses; // of this tree alone: a chain of wheres is one filter down to a node built on twice in it
    uses.count(node);
    auto binder = Binder.alone(readingOf(node, current, where), columns, where, uses);
    return binder.bound(node, true);
}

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
        env._taken = null;
    cache.noteAsked(node);
    return computed(env, node, current, columns, cache, limit, direction, where, Asked.byCaller, found);
}

// What a set is computed for: for the caller of runNode (its whole set, if asked, is the caller's to account for:
// kept whatever its size), as the source of a slice, or as a part of a tree apart from it
private enum Asked
{
    byCaller,
    bySlice,
    apart
}

// runNode. A part computed apart that is built on Binder.tries sets of no room is not scanned: noted as one more
private bool computed(ref NodeScanEnv env, const RecordNode node, in LogReading current, const(ColumnInfo)[] columns,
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
        env._taken = null;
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

// `limit` numbers of `numbers` from the position `offset`, counted from its start or, `backward`, from its end
private RecordNumbers positions(const RecordNumbers numbers, size_t offset, size_t limit, bool backward) pure nothrow
{
    const length = numbers.length;
    if (offset >= length || limit == 0)
        return RecordNumbers.init;
    const taken = limit < length - offset ? limit : length - offset;
    if (taken == length)
        return numbers;
    const from = backward ? length - offset - taken : offset;
    return numbers.cut(numbers.at(from), ulong(numbers.at(from + taken - 1)) + 1);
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

// Binds the nodes of a tree to one reading, each once. With a cache, what is computed apart (a slice, a node built
// on more than once) is run first (runNode) and stands in the bound tree as its numbers. A shared node that reads
// records is left in the tree instead if the whole tree can have a few records only: computing it whole would read
// the log for those few. Left so for more than a few records in all, it is computed whole after all. One that reads none stays
// in the tree if its numbers may have no room in the cache
private struct Binder
{
    LogReading reading;
    const(ColumnInfo)[] columns;
    string where;
    const(NodeUses) uses; // how many nodes each node is built on: the cache's (ofCache), or of the tree bound (alone)
    TreeCache cache; // null: nothing is computed apart
    NodeScanEnv* env;
    LogReading current;
    bool stopped; // a part computed apart stopped: the tree is not to be run
    // the most sets of no room lying one on another among the parts of the tree (TreeCache.noRoomDepth)
    uint noRoomDepth;
    size_t asked = size_t.max; // the most records the tree can have (most of its root)
    private BoundNode[const(RecordNode)] _bound;
    private size_t[const(RecordNode)] _most;
    private Rebindable!(const RecordNode) _heir; // shared in the place of a union with numbers (computedApart)

    // A binder with no cache, by the uses of the tree it binds (bind): nothing computed apart
    static Binder alone(LogReading reading, const(ColumnInfo)[] columns, string where, const NodeUses uses)
    {
        return Binder(reading, columns, where, uses);
    }

    // A binder of a run (runNode, countRun): by the uses of `cache`, parts shared computed apart and kept in it
    static Binder ofCache(LogReading reading, const(ColumnInfo)[] columns, string where, TreeCache cache,
        NodeScanEnv* env, LogReading current)
    {
        return Binder(reading, columns, where, cache.uses, cache, env, current);
    }

    // Few records are this part of the log at most: those of one tree, and of all the trees a node is left in
    private enum fewOf = 16;

    // A set built on this many sets of no room, one on another, is not computed apart: each such try reads records
    // and binds everything under it, which over a long chain of them takes the square of its length
    private enum tries = 4;

    BoundNode bound(const RecordNode node, bool root)
    {
        if (auto made = node in _bound)
            return *made;
        auto result = make(node, root);
        _bound[node] = result;
        return result;
    }

    // The most records `node` can have, told without reading one: those of its set if it is computed
    size_t most(const RecordNode node)
    {
        import std.algorithm.comparison : min;

        if (auto found = node in _most)
            return *found;
        const length = reading.snapshot > reading.first ? reading.snapshot - reading.first : 0;
        size_t result = length;
        const known = cache !is null ? cache.of(node) : null;
        if (known !is null)
            result = known.numbers.length;
        else
            final switch (node.kind)
            {
            case NodeKind.all:
                break;
            case NodeKind.numbers:
                result = node.numbers.length;
                break;
            case NodeKind.where:
            case NodeKind.minus:
                result = most(node.sources[0]);
                break;
            case NodeKind.range:
                result = cast(size_t) min(ulong(most(node.sources[0])), node.to > node.from ? node.to - node.from : 0);
                break;
            case NodeKind.slice:
                result = min(node.limit, most(node.sources[0]));
                break;
            case NodeKind.and:
                result = min(most(node.sources[0]), most(node.sources[1]));
                break;
            case NodeKind.or:
                const a = most(node.sources[0]), b = most(node.sources[1]);
                result = a >= length || b >= length - a ? length : a + b;
                break;
            }
        _most[node] = result;
        return result;
    }

    // True if `node`, not computed yet, is to be computed once, apart from the tree built on it. A shared node that
    // stays in the tree is charged for the records the tree can have
    private bool computedApart(const RecordNode node)
    {
        if (cache is null || !(uses.builtOnTwice(node) || node is _heir.get) || node.isLeaf)
            return false;
        // A union with a set of numbers (a set kept and what its query finds since: saved) stays in the tree, its
        // other side shared in its place: computed whole, the numbers would be copied
        foreach (i, source; node.sources)
            if (node.kind == NodeKind.or && source.kind == NodeKind.numbers && !node.sources[1 - i].isLeaf)
            {
                _heir = node.sources[1 - i];
                return false;
            }
        if (cache.noRoomDepth(node) > 0)
        {
            builtOn(node);
            return false;
        }
        // over the records since a wait every shared node stays in the tree: computed apart, it would be computed
        // whole at every look, for the tail of it asked
        if (cache.tail)
            return false;
        // one that may be past the room stays in the tree, where it is made once (numbersOf, node_plan): computed
        // apart and not kept, each such node would be bound and made anew for every one built on it
        if (!node.reads)
            return most(node) <= cache.fits;
        const length = reading.snapshot > reading.first ? reading.snapshot - reading.first : 0;
        const leftInTree = cache.chargeAsked(node, asked, length / fewOf);
        return !leftInTree;
    }

    // Notes that the tree is built on `node`, a set of no room
    private void builtOn(const RecordNode node)
    {
        import std.algorithm.comparison : max;

        noRoomDepth = max(noRoomDepth, cache.noRoomDepth(node));
    }

    private BoundNode make(const RecordNode node, bool root)
    {
        import log_algebra.core_error : internalFault;

        if (cache !is null)
        {
            if (auto known = cache.of(node))
                return leaf(known.numbers);
        }
        if (node.kind == NodeKind.slice)
        {
            if (cache is null)
                throw internalFault(where, "a slice is run, not bound");
            // Taken once a question: with no room to keep its source, each tree run apart that has the slice would
            // run the source anew, and a chain of such slices twice as often at each step
            if (auto taken = node in env._taken)
                return leaf(*taken);
            const ends = node.offset > size_t.max - node.limit ? size_t.max : node.offset + node.limit;
            ComputedRecords found;
            const done = node.limit == 0 || computed(*env, node.sources[0], current, columns, cache, ends,
                node.backward ? Direction.backward : Direction.forward, where, Asked.bySlice, found);
            auto taken = positions(found.numbers, node.offset, node.limit, node.backward);
            if (!done)
                stopped = true;
            else // a copy of a slice: the numbers it was taken of are not kept for it
                env._taken[node] = taken.isPart ? taken.compacted : taken;
            return leaf(taken);
        }
        if (!root && computedApart(node))
        {
            const fit = cache.fits;
            ComputedRecords found;
            if (!computed(*env, node, current, columns, cache, fit == size_t.max ? noLimit : fit + 1,
                    Direction.forward, where, Asked.apart, found))
            {
                stopped = true;
                return leaf(found.numbers);
            }
            const noRoom = cache.noRoomDepth(node) > 0;
            if (!noRoom && found.numbers.length <= fit)
                return leaf(found.numbers);
            if (noRoom)
                builtOn(node);
            // past the room: left in the tree, never a part of it as the whole
        }
        auto result = new BoundNode;
        result.kind = node.kind;
        result.reading = reading;
        const(RecordNode)[] sources = node.sources;
        if (node.kind == NodeKind.numbers)
            result.numbers = node.numbers.cut(reading.first, reading.snapshot);
        else if (node.kind == NodeKind.range)
        {
            result.from = node.from;
            result.to = node.to;
        }
        else if (node.kind == NodeKind.where)
        {
            // A chain of wheres is one filter, down to the first node built on elsewhere too or computed already
            const(Predicate)[] predicates = [node.predicate];
            const(RecordNode) next(const RecordNode of) => of.sources[0];
            Rebindable!(const RecordNode) source = next(node);
            while (source.kind == NodeKind.where && !uses.builtOnTwice(source)
                && (cache is null || cache.of(source.get) is null))
            {
                predicates = source.predicate ~ predicates;
                source = next(source);
            }
            result.filter = compile(predicates.length == 1 ? predicates[0] : Predicate.allOf(predicates), columns,
                where);
            result.filtered = true;
            sources = [source.get];
        }
        foreach (source; sources)
        {
            result.sources ~= bound(source, false);
            result.filtered = result.filtered || result.sources[$ - 1].filtered;
        }
        result.span(reading);
        return result;
    }

    // The numbers `numbers` of a part computed apart, as a leaf of the tree
    private BoundNode leaf(const RecordNumbers numbers)
    {
        auto result = new BoundNode;
        result.kind = NodeKind.numbers;
        result.reading = reading;
        result.numbers = numbers.cut(reading.first, reading.snapshot);
        result.span(reading);
        return result;
    }
}

// Sets the stretch the numbers of the node are in
private void span(BoundNode node, in LogReading reading)
{
    import std.algorithm.comparison : max, min;

    final switch (node.kind)
    {
    case NodeKind.slice:
        assert(false, "bound trees have no slice");
    case NodeKind.all:
        node.lo = reading.first;
        node.hi = reading.snapshot;
        break;
    case NodeKind.numbers:
        node.lo = node.numbers.empty ? 0 : node.numbers.at(0);
        node.hi = node.numbers.empty ? 0 : ulong(node.numbers.at(node.numbers.length - 1)) + 1;
        break;
    case NodeKind.where:
    case NodeKind.minus:
        node.lo = node.sources[0].lo;
        node.hi = node.sources[0].hi;
        break;
    case NodeKind.range:
        node.lo = cast(size_t) max(ulong(node.sources[0].lo), node.from);
        node.hi = cast(size_t) min(ulong(node.sources[0].hi), node.to);
        break;
    case NodeKind.and:
        node.lo = max(node.sources[0].lo, node.sources[1].lo);
        node.hi = min(node.sources[0].hi, node.sources[1].hi);
        break;
    case NodeKind.or:
        const a = node.sources[0], b = node.sources[1];
        node.lo = a.lo >= a.hi ? b.lo : b.lo >= b.hi ? a.lo : min(a.lo, b.lo);
        node.hi = a.lo >= a.hi ? b.hi : b.lo >= b.hi ? a.hi : max(a.hi, b.hi);
        break;
    }
    if (node.hi < node.lo)
        node.hi = node.lo;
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
// they are only counted) and how many: the block is run a batch at a time. At each batch the block
// gives up if the scan has stopped (a cancel, the records lost, a stopped scan): nothing it found is delivered then
private size_t blockNumbers(ref NodeScanEnv env, in Plan plan, uint lo, uint hi, uint[] room, ScanStop stop,
    bool onlyCount = false)
{
    auto block = BlockContext(env.records, env.cancel);
    auto run = BlockRun(plan, &block, lo, hi);
    size_t n, total;
    for (;;)
    {
        if (env.records.givesUp(env.cancel) || stop())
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
            const to = node.limit < source.length - from ? from + node.limit : source.length;
            return node.backward ? source[source.length - to .. source.length - from].dup : source[from .. to].dup;
        }
    }
}

@("scanNode: the records of a tree, in order, as the plain evaluation finds them")
unittest
{
    auto store = storeOf(5000);
    auto records = store.records;
    const reading = LogReading(log1, records.length);
    auto everything = RecordNode.all(log1);
    auto sevens = RecordNode.where(everything, has("seven"));
    assert(naive(sevens, records, reading).length == 715);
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
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const tree = RecordNode.where(RecordNode.all(log1), has("seven"));
    env.scan(tree, reading, 5);
    assert(*env.decodes < 2 * scanBlockLength * 5, "the first block or two, not the log: " ~ (*env.decodes).to!string);
    *env.decodes = 0;
    env.scan(tree, reading, 5, Direction.backward);
    assert(*env.decodes < 2 * scanBlockLength * 5, "the last block or two: " ~ (*env.decodes).to!string);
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
}

@("bind: a column the log hasn't is a wrong argument of the operation; the tree of another log is an error")
unittest
{
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_core.condition_values : ModelValue;
    import log_core.rule_filter : Check;
    import std.exception : collectException;

    auto records = storeOf(10).records;
    const reading = LogReading(log1, records.length);
    const nonsense = RecordNode.where(RecordNode.all(log1),
        Predicate.condition("no such column", Check.Contains, ModelValue("x")));
    auto e = collectException!CoreException(bind(nonsense, reading, records.columns, "where"));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "where");
    e = collectException!CoreException(bind(RecordNode.all(log1), LogReading(LogRef(DocumentId(2), 1), 10),
            records.columns, "where"));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument);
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
    assert(env.scan(RecordNode.intersect(sevens, few), reading) == [14, 28]);
    assert(env.scan(RecordNode.unite(few, RecordNode.of(ComputedRecords(reading, RecordNumbers.of([40_000, 40_001])))),
            reading) == [14, 20, 28, 40_000, 40_001]);
    assert(env.scan(RecordNode.subtract(few, sevens), reading) == [20]);
    assert(env.scan(RecordNode.intersect(few, RecordNode.of(ComputedRecords(reading, RecordNumbers.of([500])))),
            reading).length == 0, "stretches apart: nothing");
    assert(env.scan(RecordNode.of(ComputedRecords(reading)), reading).length == 0, "no numbers: nothing");
}

version (unittest)
{
    import std.random : Mt19937, uniform;

    // Random trees over the records of `reading`: sets few and long, filters common and rare, ranges, and the trees
    // made before taken again (shared nodes); with `slices`, slices too
    private struct RandomTrees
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
                return RecordNode.slice(tree(depth - 1), uniform(0, 20, rng), uniform(0, 200, rng),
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
            uses.count(value);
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
    uses.count(lines);
    uses.count(sevens); // two values on both: shared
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
        RecordNode.slice(sevens, 3, 5), RecordNode.slice(sevens, 0, 4, true), RecordNode.slice(sevens, 2, 3, true),
        RecordNode.slice(sevens, 700, 100), RecordNode.slice(sevens, 700, 100, true), RecordNode.slice(set, 1, 2),
        RecordNode.where(RecordNode.slice(everything, 10, 40), has("seven")),
        RecordNode.unite(RecordNode.slice(sevens, 0, 2), RecordNode.slice(sevens, 0, 2, true)),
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
    const tree = RecordNode.slice(RecordNode.subtract(RecordNode.range(everything, 10, ulong.max), set), 2, 3);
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
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const expected = naive(sevens, records, reading);
    auto cache = new TreeCache;
    cache.allow(1000); // far fewer than its records
    assert(runOf(env, sevens, reading, cache, 1) == expected[0 .. 1]);
    assert(runOf(env, sevens, reading, cache, 2) == expected[0 .. 2]); // tried whole: past the room
    assert(cache.of(sevens) is null && cache.bytes == 0);
    // noted as past the room: not tried whole again, only the part asked is read
    assert(cache.noRoomDepth(sevens) > 0);
    assert(runOf(env, sevens, reading, cache, 3) == expected[0 .. 3]);
    assert(runOf(env, sevens, reading, cache, 3, Direction.backward) == expected[$ - 3 .. $]);
    assert(countOf(env, sevens, reading, cache) == expected.length);
    assert(runOf(env, sevens, reading, cache) == expected, "asked whole: kept whatever its size");
    assert(cache.of(sevens) !is null && cache.bytes > 1000);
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
                const taken = shape == "first" ? RecordNode.slice(RecordNode.where(s, has("seven")), 0, 1)
                    : RecordNode.slice(s, 0, 1);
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
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const few = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([0, 7, 20])));
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const first = RecordNode.slice(sevens, 0, 2);
    const tree = RecordNode.unite(RecordNode.intersect(few, first), RecordNode.subtract(few, first));
    auto cache = new TreeCache;
    assert(runOf(env, tree, reading, cache) == [0, 7, 20]);
    assert(cache.of(sevens) is null, "the slice asked for its first records once");
}

@("runNode: a shared filter asked about many records time after time is computed whole")
unittest
{
    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    const sevens = RecordNode.where(RecordNode.all(log1), has("seven"));
    const eighth = RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(0, bigLog / 8 - 1)])));
    const joined = RecordNode.intersect(eighth, sevens);
    const narrower = RecordNode.where(sevens, has("1"));
    auto cache = cacheOf(joined, narrower);
    const expected = naive(joined, records, reading).length;
    foreach (i; 0 .. 20)
        assert(countOf(env, joined, reading, cache) == expected);
    assert(cache.of(sevens) !is null, "asked about more than a quarter of the log by now");
    assert(*env.decodes <= bigLog + bigLog / 4, "no more than a quarter over one pass: " ~ (*env.decodes).to!string);

    // A filter of a shared filter is charged as well
    *env.decodes = 0;
    const both = RecordNode.intersect(eighth, narrower);
    cache = cacheOf(joined, both);
    const found = naive(both, records, reading).length;
    foreach (i; 0 .. 20)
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
