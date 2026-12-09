//! A tree of record sets (log_algebra/record_node) run on the records of a log: bound to the reading of the log and
//! to its columns (bind), then scanned for the numbers it holds (scanNode: all of them, or the first or last few) or
//! counted (countNode), without the numbers of a step in between. The numbers are cut into blocks (domain/index/
//! block_loop's frame, utils/parallel_scan's turns), and in each block the tree is a chain of cursors over the numbers
//! of the block that hand them out a batch at a time (BatchCursor), so a limit stops the scan after the block that
//! reached it and a set leads the records a filter looks at. A record is decoded once for the chain of a block: a
//! one-record cache (BlockContext) is shared by its filters. A `where` of a `where` is bound as one filter, so a
//! chain decodes once however long it is.
//! A set asked for by a program is run by runNode: what it computes is kept for the run (TreeCache), a node more
//! than one node was built on is computed once for them all, a tree of no filter is told by its numbers alone, no
//! record read and no turn taken.
//! The cursors read through Records only, from the threads of the pool: the caller keeps the log open until it returns.
module log_algebra.node_scan;

import domain.index.block_loop : scanBlockLength, ScanProgress, stopCheckRecords;
import domain.index.record_store : Records;
import log_algebra.computed_records : ComputedRecords, heldBy;
import log_algebra.log_ref : LogReading;
import log_algebra.log_source : Direction, noLimit;
import log_algebra.numbers : NumberCursor, RecordNumbers;
import log_algebra.predicate : compile, Predicate;
import log_algebra.record_node : NodeKind, readingOf, RecordNode;
import log_core.log_filter : LogFilter;
import log_core.log_format : ColumnInfo;
import log_core.log_message : LogMessage;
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

    // `cancelled`, or what never is
    private bool delegate() cancel() const
    {
        import std.functional : toDelegate;

        return cancelled !is null ? cast(bool delegate()) cancelled : toDelegate(&never);
    }
}

private bool never() => false;

//! A tree bound to a reading of its log and the columns of the log: the filters compiled, the numbers cut to the
//! reading. Read-only once made: its blocks use it from many threads at once
final class BoundNode
{
    NodeKind kind;
    LogReading reading; //!< of the tree: of the log now, cut by its frozen sets (every node has it)
    RecordNumbers numbers; //!< numbers
    LogFilter!wchar filter; //!< where
    BoundNode[] sources;
    ulong from; //!< range
    ulong to; //!< range
    bool filtered; //!< some node of the tree has a filter: its records have to be read
    size_t lo, hi; //!< the numbers of the tree are in [lo, hi): a set of a few numbers is run over their stretch only
}

//! The sets a run has computed of the nodes of its trees, so that none is computed twice. Of one reading of each
//! log: an evaluation's. Not thread-safe: the thread of the run alone
final class TreeCache
{
    private ComputedRecords[const(RecordNode)] _sets;
    private bool[const(RecordNode)] _cut; // asked for a part of: computed whole when asked again
    private size_t _bytes;

    //! @returns the bytes of the sets kept
    size_t bytes() const pure nothrow @nogc => _bytes;

    //! @returns the set of `node`, all of it, if one was computed; null if none
    const(ComputedRecords)* of(const RecordNode node) const => node in _sets;

    private void keep(const RecordNode node, ComputedRecords set)
    {
        if (node in _sets)
            return;
        _sets[node] = set;
        _bytes += set.bytes;
    }
}

//! @brief Binds `node` to `current`, the reading of its log now, and to its columns (readingOf: the reading the tree
//! is run by). The tree has no slice (runNode runs those)
//! @throws CoreException: badArgument for a tree of another log than `current`'s or a predicate the log can't take;
//!   logClosed for a log read anew since the tree was built; both named by `where`
BoundNode bind(const RecordNode node, in LogReading current, const(ColumnInfo)[] columns, string where)
{
    auto binder = Binder(readingOf(node, current, where), columns, where);
    return binder.bound(node, true);
}

//! @brief Computes the set of `node` read by `current`: all of it, or the first `limit` records (`forward`) or the
//! last (`backward`). A node of the tree built on more than once and a slice are computed first, each once for the
//! run (`cache`, in which the whole set of `node` is kept too); a node asked for a part of twice is computed whole
//! @param found - the records, of the reading the tree is run by (readingOf)
//! @return false if the scan stopped before it was done, as scanNode
//! @throws CoreException: as bind
bool runNode(ref NodeScanEnv env, const RecordNode node, in LogReading current, const(ColumnInfo)[] columns,
    TreeCache cache, size_t limit, Direction direction, string where, out ComputedRecords found)
{
    import std.exception : assumeUnique;

    const reading = readingOf(node, current, where);
    const backward = direction == Direction.backward;
    if (auto known = node in cache._sets)
    {
        found = ComputedRecords(reading, positions(heldBy(known.numbers, reading), 0, limit, backward));
        return true;
    }
    auto binder = Binder(reading, columns, where, cache, &env, current);
    const root = binder.bound(node, true);
    if (binder.stopped)
        return false;
    const whole = limit == noLimit || node.shared_ || (node in cache._cut) !is null;
    RecordNumbers numbers;
    bool complete = true;
    if (!root.filtered)
        numbers = numbersOf(root);
    else
    {
        uint[] scanned;
        if (!scanNode(env, root, whole ? noLimit : limit, direction, scanned))
            return false;
        complete = whole || scanned.length < limit;
        numbers = RecordNumbers.ofSorted(assumeUnique(scanned));
    }
    if (!complete)
        cache._cut[node] = true;
    else if (!node.isLeaf)
        cache.keep(node, ComputedRecords(reading, numbers));
    found = ComputedRecords(reading, positions(numbers, 0, limit, backward));
    return true;
}

//! @brief Counts the records of `node` read by `current`, as runNode finds them, no number of its own kept
//! @param reading - the reading the tree is run by
//! @return false if the count stopped before it was done
bool countRun(ref NodeScanEnv env, const RecordNode node, in LogReading current, const(ColumnInfo)[] columns,
    TreeCache cache, string where, out size_t count, out LogReading reading)
{
    reading = readingOf(node, current, where);
    if (auto known = node in cache._sets)
    {
        count = heldBy(known.numbers, reading).length;
        return true;
    }
    auto binder = Binder(reading, columns, where, cache, &env, current);
    const root = binder.bound(node, true);
    if (binder.stopped)
        return false;
    if (!root.filtered)
    {
        count = numbersOf(root).length;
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

// The numbers of a tree of no filter, told by its sets: no record is read
private RecordNumbers numbersOf(const BoundNode node) pure nothrow
{
    import N = log_algebra.numbers;

    final switch (node.kind)
    {
    case NodeKind.all:
        return ComputedRecords.allBelow(node.reading, node.reading.snapshot).numbers;
    case NodeKind.numbers:
        return node.numbers;
    case NodeKind.range:
        return numbersOf(node.sources[0]).cut(node.from, node.to);
    case NodeKind.and:
        return N.intersect(numbersOf(node.sources[0]), numbersOf(node.sources[1]));
    case NodeKind.or:
        return N.unite(numbersOf(node.sources[0]), numbersOf(node.sources[1]));
    case NodeKind.minus:
        return N.subtract(numbersOf(node.sources[0]), numbersOf(node.sources[1]));
    case NodeKind.where:
    case NodeKind.slice:
        assert(false, "a filter reads records; a slice is not bound");
    }
}

// Binds the nodes of a tree to one reading, each once. With a cache, what is computed apart (a slice, a node built
// on more than once) is run first (runNode) and stands in the bound tree as its numbers
private struct Binder
{
    LogReading reading;
    const(ColumnInfo)[] columns;
    string where;
    TreeCache cache; // null: nothing is computed apart
    NodeScanEnv* env;
    LogReading current;
    bool stopped; // a part computed apart stopped: the tree is not to be run
    private BoundNode[const(RecordNode)] _bound;

    BoundNode bound(const RecordNode node, bool root)
    {
        if (auto made = node in _bound)
            return *made;
        auto result = make(node, root);
        _bound[node] = result;
        return result;
    }

    // True if `node` stands apart from the tree built on it: computed already, or to be computed once
    private bool apart(const RecordNode node)
    {
        return cache !is null && ((node in cache._sets) !is null || (node.shared_ && !node.isLeaf));
    }

    private BoundNode make(const RecordNode node, bool root)
    {
        import log_algebra.core_error : internalFault;

        if (cache !is null)
        {
            if (auto known = node in cache._sets)
                return leaf(known.numbers);
        }
        if (node.kind == NodeKind.slice)
        {
            if (cache is null)
                throw internalFault(where, "a slice is run, not bound");
            const ends = node.offset > size_t.max - node.limit ? size_t.max : node.offset + node.limit;
            ComputedRecords found;
            if (node.limit != 0 && !runNode(*env, node.sources[0], current, columns, cache, ends,
                    node.backward ? Direction.backward : Direction.forward, where, found))
                stopped = true;
            return leaf(positions(found.numbers, node.offset, node.limit, node.backward));
        }
        if (!root && apart(node))
        {
            ComputedRecords found;
            if (!runNode(*env, node, current, columns, cache, noLimit, Direction.forward, where, found))
                stopped = true;
            return leaf(found.numbers);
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
            // A chain of wheres is one filter, down to the first node computed apart
            const(Predicate)[] predicates = [node.predicate];
            const(RecordNode) next(const RecordNode of) => of.sources[0];
            Rebindable!(const RecordNode) source = next(node);
            while (source.kind == NodeKind.where && !apart(source))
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
    uint[][] pieces; // forward: ascending; backward: the last block first
    size_t held;
    bool waitCancelled() => env.records.givesUp(env.cancel);
    const ended = parallelScan!uint(length, scanBlockLength,
        (size_t lo, size_t hi, uint[] room, ScanStop stop) {
            // The positions [lo, hi) from the start, or from the end
            const from = backward ? length - hi : lo, to = backward ? length - lo : hi;
            return blockNumbers(env, root, cast(uint)(first + from), cast(uint)(first + to), room, stop);
        },
        (size_t done, const(uint)[] block) {
            if (env.records.givesUp(env.cancel)) // the block may have given up: nothing of it is taken
                return false;
            const room = limit - held;
            const piece = block.length <= room ? block : backward ? block[$ - room .. $] : block[0 .. room];
            if (piece.length)
                pieces ~= piece.dup;
            held += piece.length;
            return held < limit;
        }, env.pool, Portions(env.turns, &waitCancelled));
    if (!ended && held < limit)
        return false;
    if (backward)
        foreach_reverse (piece; pieces)
            found ~= piece;
    else
        foreach (piece; pieces)
            found ~= piece;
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
    return parallelFold!size_t(length, scanBlockLength,
        (size_t lo, size_t hi, ScanStop stop) {
            uint[stopCheckRecords] room;
            return blockNumbers(env, root, cast(uint)(first + lo), cast(uint)(first + hi), room[], stop, true);
        },
        (size_t done, ref size_t block) {
            count += block;
            return !env.records.givesUp(env.cancel);
        }, env.pool, Portions(env.turns, &waitCancelled));
}

// The numbers of the tree in [lo, hi), ascending, put in the start of `room` (room for them all, or for a batch when
// they are only counted) and how many: the cursors of the tree are drained a batch at a time. At each batch the block
// gives up if the scan has stopped (a cancel, the records lost, a stopped scan): nothing it found is delivered then
private size_t blockNumbers(ref NodeScanEnv env, const BoundNode root, uint lo, uint hi, uint[] room, ScanStop stop,
    bool onlyCount = false)
{
    auto block = BlockContext(env.records, env.cancel);
    auto cursor = cursorOf(root, &block, lo, hi);
    size_t n, total;
    for (;;)
    {
        if (env.records.givesUp(env.cancel) || stop())
            break;
        auto batch = onlyCount ? room : room[n .. n + (room.length - n < stopCheckRecords ? room.length - n
                    : stopCheckRecords)];
        const got = cursor.fill(batch);
        if (!onlyCount)
            n += got;
        total += got;
        // A room full: every number of the block is in it, nothing is left
        if (got < batch.length || batch.length == 0 || (!onlyCount && n == room.length))
        {
            if (env.progress !is null)
                env.progress.add(hi - lo);
            break;
        }
    }
    if (env.decodes !is null)
    {
        import core.atomic : atomicOp;

        atomicOp!"+="(*env.decodes, block.decodes);
    }
    return onlyCount ? total : n;
}

// The records of a block (a stretch of numbers a thread scans): the record decoded last, which the filters of the
// chain share, and how many were decoded
private struct BlockContext
{
    Records records;
    LogMessage!wchar message;
    uint decoded = uint.max;
    bool decodedOk;
    size_t decodes;
    bool delegate() cancelled;
    bool stopped; // the block gave up: nothing it found is delivered, its filters match no more

    @disable this(this);

    this(Records records, bool delegate() cancelled)
    {
        this.records = records;
        this.cancelled = cancelled;
    }

    // The message of the record `n`, decoded if it is not the one in the slot; false if it can't be decoded
    bool decode(uint n)
    {
        if (stopped)
            return false;
        if (decoded != n)
        {
            if (decodes % stopCheckRecords == stopCheckRecords - 1 && records.givesUp(cancelled))
            {
                stopped = true;
                return false;
            }
            decoded = n;
            decodedOk = records.decode(n, message);
            ++decodes;
        }
        return decodedOk;
    }
}

// A cursor over the numbers of a tree in a block: a call hands out a batch, not a number
private interface BatchCursor
{
    // Puts the next numbers in `room`, ascending; returns how many: fewer than `room.length` only at the end
    size_t fill(uint[] room);

    // The next numbers are those from `n` on (it never goes back)
    void skipTo(uint n);
}

// The cursor of the tree over the numbers [lo, hi)
private BatchCursor cursorOf(const BoundNode node, BlockContext* block, uint lo, uint hi)
{
    final switch (node.kind)
    {
    case NodeKind.slice:
        assert(false, "bound trees have no slice");
    case NodeKind.all:
        return new RangeCursor(lo, hi);
    case NodeKind.numbers:
        return new NumbersCursor(node.numbers, lo, hi);
    case NodeKind.where:
        return new WhereCursor(cursorOf(node.sources[0], block, lo, hi), block, node.filter);
    case NodeKind.range:
        // The numbers of its source over its part of the block
        const from = node.from < lo ? lo : node.from < hi ? cast(uint) node.from : hi;
        const to = node.to < hi ? cast(uint) node.to : hi;
        return cursorOf(node.sources[0], block, from, to < from ? from : to);
    case NodeKind.and:
        return new AndCursor(cursorOf(node.sources[0], block, lo, hi), cursorOf(node.sources[1], block, lo, hi));
    case NodeKind.or:
        return new OrCursor(cursorOf(node.sources[0], block, lo, hi), cursorOf(node.sources[1], block, lo, hi));
    case NodeKind.minus:
        return new MinusCursor(cursorOf(node.sources[0], block, lo, hi), cursorOf(node.sources[1], block, lo, hi));
    }
}

private final class RangeCursor : BatchCursor
{
    private uint _at, _end;

    this(uint lo, uint hi)
    {
        _at = lo;
        _end = hi;
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length && _at < _end)
            room[n++] = _at++;
        return n;
    }

    override void skipTo(uint n)
    {
        if (n > _at)
            _at = n < _end ? n : _end;
    }
}

private final class NumbersCursor : BatchCursor
{
    private NumberCursor _cursor;
    private uint _end;

    this(RecordNumbers numbers, uint lo, uint hi)
    {
        _cursor = numbers.cursor;
        _cursor.advance(lo);
        _end = hi;
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length && !_cursor.empty && _cursor.front < _end)
        {
            room[n++] = _cursor.front;
            _cursor.popFront();
        }
        return n;
    }

    override void skipTo(uint n)
    {
        _cursor.advance(n);
    }
}

// The numbers of its source that a filter matches
private final class WhereCursor : BatchCursor
{
    private BatchCursor _source;
    private BlockContext* _block;
    private const(LogFilter!wchar) _filter;
    private uint[candidates] _candidates;

    private enum candidates = 256;

    this(BatchCursor source, BlockContext* block, const(LogFilter!wchar) filter)
    {
        _source = source;
        _block = block;
        _filter = filter;
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length)
        {
            const want = room.length - n < candidates ? room.length - n : candidates;
            const got = _source.fill(_candidates[0 .. want]);
            foreach (candidate; _candidates[0 .. got])
                if (_block.decode(candidate) && _filter.matches(_block.message))
                    room[n++] = candidate;
            if (got < want || _block.stopped)
                break;
        }
        return n;
    }

    override void skipTo(uint n)
    {
        _source.skipTo(n);
    }
}

// A cursor of a tree read a number at a time, from a batch it keeps (`empty`, `front`, `popFront` are a few
// instructions, no virtual call). After a skip the first batch is small, so what was read ahead of a skip that wastes it
// is not much: the batch doubles to its size while the reads go on
private struct Buffered
{
    private enum size = 64, first = 8;

    private BatchCursor _source;
    private uint[size] _buffer;
    private size_t _at, _length, _want;

    @disable this(this);

    this(BatchCursor source)
    {
        _source = source;
        _want = first;
        refill();
    }

    bool empty() const => _at >= _length;
    uint front() const => _buffer[_at];

    void popFront()
    {
        if (++_at >= _length)
            refill();
    }

    // To the first number at or after `n`
    void skipTo(uint n)
    {
        while (_at < _length && _buffer[_at] < n)
            ++_at;
        if (_at < _length)
            return;
        _source.skipTo(n);
        _want = first;
        refill();
    }

    private void refill()
    {
        _length = _source.fill(_buffer[0 .. _want]);
        _at = 0;
        if (_want < size)
            _want *= 2;
    }
}

// The numbers both sources have: each leaps to the other's number
private final class AndCursor : BatchCursor
{
    private Buffered _a, _b;

    this(BatchCursor a, BatchCursor b)
    {
        _a = Buffered(a);
        _b = Buffered(b);
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length && !_a.empty && !_b.empty)
        {
            const x = _a.front, y = _b.front;
            if (x == y)
            {
                room[n++] = x;
                _a.popFront();
                _b.popFront();
            }
            else if (x < y)
                _a.skipTo(y);
            else
                _b.skipTo(x);
        }
        return n;
    }

    override void skipTo(uint n)
    {
        _a.skipTo(n);
        _b.skipTo(n);
    }
}

// The numbers of either source, once each
private final class OrCursor : BatchCursor
{
    private Buffered _a, _b;

    this(BatchCursor a, BatchCursor b)
    {
        _a = Buffered(a);
        _b = Buffered(b);
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length && (!_a.empty || !_b.empty))
        {
            if (_b.empty || (!_a.empty && _a.front < _b.front))
            {
                room[n++] = _a.front;
                _a.popFront();
            }
            else
            {
                const y = _b.front;
                room[n++] = y;
                _b.popFront();
                if (!_a.empty && _a.front == y)
                    _a.popFront();
            }
        }
        return n;
    }

    override void skipTo(uint n)
    {
        _a.skipTo(n);
        _b.skipTo(n);
    }
}

// The numbers of the first source the second doesn't have: the second leaps to each number of the first
private final class MinusCursor : BatchCursor
{
    private Buffered _a, _b;

    this(BatchCursor a, BatchCursor b)
    {
        _a = Buffered(a);
        _b = Buffered(b);
    }

    override size_t fill(uint[] room)
    {
        size_t n;
        while (n < room.length && !_a.empty)
        {
            const x = _a.front;
            _b.skipTo(x);
            if (_b.empty || _b.front != x)
                room[n++] = x;
            _a.popFront();
        }
        return n;
    }

    override void skipTo(uint n)
    {
        _a.skipTo(n);
    }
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

    private immutable log1 = LogRef(DocumentId(1), 1);

    private Predicate has(string text)
    {
        return Predicate.matching(null, PortableRegex.parse(text, ""));
    }

    // The tree evaluated the plain way: a set of numbers at a time, every record decoded for each `where`
    private uint[] naive(const RecordNode node, Records records, in LogReading reading)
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
    private struct Env
    {
        TaskPool pool;
        NodeScanEnv env;
        shared size_t* decodes; // on the heap: the env is moved after it is made
        bool* stop;
        ScanProgress progress;

        @disable this(this);

        this(Records records)
        {
            decodes = new shared size_t;
            stop = new bool;
            pool = new TaskPool(2);
            auto flag = stop;
            progress = new ScanProgress;
            env = NodeScanEnv(records, () => *flag, pool, progress);
            env.decodes = decodes;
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

    enum bigLog = 3 * scanBlockLength + 777; // four blocks, the last one short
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
    const sparse = RecordNode.intersect(RecordNode.of(ComputedRecords(reading, RecordNumbers.of(few))),
        RecordNode.where(everything, has("line")));
    assert(env.count(sparse, reading) == 20);
    assert(*env.decodes < bigLog / 10, "the set leads, the filter looks at its neighbours only: " ~ (*env.decodes).to!string);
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

@("scanNode: random trees of wheres, sets, and, or, minus, slices: the plain evaluation's records, counted, limited")
unittest
{
    import std.random : Mt19937, uniform;

    auto records = storeOf(bigLog).records;
    auto env = Env(records);
    const reading = LogReading(log1, records.length);
    auto rng = Mt19937(20_261_209);
    auto everything = RecordNode.all(log1);
    const words = ["seven", "line 1", "line 2", "3", "14", "9 seven"];

    RecordNode leaf()
    {
        final switch (uniform(0, 4, rng))
        {
        case 0:
            return RecordNode.of(ComputedRecords(reading, RecordNumbers.of(
                    iota(0, 6).map!(_ => cast(uint) uniform(0, bigLog, rng)).array.sort.uniq.array)));
        case 1:
            const from = cast(uint) uniform(0, bigLog - 2000, rng);
            return RecordNode.of(ComputedRecords(reading, RecordNumbers.ofRuns([Run(from, from + uniform(0, 1500, rng))])));
        case 2, 3:
            return everything;
        }
    }

    RecordNode tree(int depth)
    {
        if (depth == 0)
            return leaf();
        final switch (uniform(0, 6, rng))
        {
        case 0:
            return RecordNode.where(tree(depth - 1), has(words[uniform(0, words.length, rng)]));
        case 1:
            return RecordNode.intersect(tree(depth - 1), tree(depth - 1));
        case 2:
            return RecordNode.unite(tree(depth - 1), tree(depth - 1));
        case 3:
            return RecordNode.subtract(tree(depth - 1), tree(depth - 1));
        case 4:
            return RecordNode.where(RecordNode.where(tree(depth - 1), has(words[uniform(0, words.length, rng)])),
                has(words[uniform(0, words.length, rng)]));
        case 5:
            return leaf();
        }
    }

    foreach (round; 0 .. 40)
    {
        const node = tree(uniform(1, 4, rng));
        const expected = naive(node, records, reading);
        assert(env.scan(node, reading) == expected, "tree " ~ round.to!string);
        assert(env.count(node, reading) == expected.length, "count of tree " ~ round.to!string);
        const limit = cast(size_t) uniform(0, 30, rng);
        const n = limit < expected.length ? limit : expected.length;
        assert(env.scan(node, reading, limit, Direction.forward) == expected[0 .. n], "first of tree " ~ round.to!string);
        assert(env.scan(node, reading, limit, Direction.backward) == expected[$ - n .. $], "last of tree " ~ round.to!string);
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

    private size_t countOf(ref Env env, const RecordNode node, in LogReading reading, TreeCache cache = null)
    {
        size_t counted;
        LogReading of;
        assert(countRun(env.env, node, reading, env.env.records.columns, cache is null ? new TreeCache : cache,
                "test", counted, of));
        return counted;
    }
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
    auto cache = new TreeCache;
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
