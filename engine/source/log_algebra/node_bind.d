//! A tree of record sets (log_algebra/record_node) bound to one reading of its log and to its columns, each node
//! once: a chain of wheres one filter, the stretch of each node told (BoundNode). With the cache of a run, what is
//! decided here is computed apart first (log_algebra/node_scan computed) and stands in the bound tree as its numbers:
//! a slice, a node built on more than once (log_algebra/node_uses), unless it reads records and the trees it is left
//! in can have a few records only, or it reads none and may have no room, or it lies on too many sets of no room.
module log_algebra.node_bind;

import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading;
import log_algebra.log_source : Direction, noLimit;
import log_algebra.node_plan : BoundNode, span;
import log_algebra.node_scan : Asked, computed, NodeScanEnv;
import log_algebra.node_uses : NodeUses;
import log_algebra.numbers : positions, RecordNumbers;
import log_algebra.predicate : compile, Predicate;
import log_algebra.record_node : NodeKind, RecordNode;
import log_algebra.node_reading : readingOf;
import log_algebra.tree_cache : TreeCache;
import log_core.log_format : ColumnInfo;
import std.typecons : Rebindable;

//! @brief Binds `node` to `current`, the reading of its log now, and to its columns (readingOf: the reading the tree
//! is run by). The tree has no slice (runNode runs those)
//! @throws CoreException: badArgument for a tree of another log than `current`'s or a predicate the log can't take;
//!   logClosed for a log read anew since the tree was built; both named by `where`
BoundNode bind(const RecordNode node, in LogReading current, const(ColumnInfo)[] columns, string where)
{
    auto uses = new NodeUses; // of this tree alone: a chain of wheres is one filter down to a node built on twice in it
    uses.addTree(node);
    auto binder = Binder.alone(readingOf(node, current, where), columns, where, uses);
    return binder.bound(node, true);
}

// Binds the nodes of a tree to one reading, each once. With a cache, what is computed apart (a slice, a node built
// on more than once) is run first (runNode) and stands in the bound tree as its numbers. A shared node that reads
// records is left in the tree instead if the whole tree can have a few records only: computing it whole would read
// the log for those few. Left so for more than a few records in all, it is computed whole after all. One that reads none stays
// in the tree if its numbers may have no room in the cache
package struct Binder
{
    LogReading reading;
    const(ColumnInfo)[] columns;
    string where;
    const(NodeUses) uses; // how many nodes each node is built on: the cache's (ofCache), or of the tree bound (alone)
    TreeCache cache; // null: nothing is computed apart
    NodeScanEnv* env; // where a part apart is run (node_scan computed), and the slices taken this question
    LogReading current; // the reading of the log now, by which a part apart is computed (`reading` is the tree's)
    // Set before bound: the most records the tree can have (most of its root): a shared node that reads records is
    // left in the tree while all the trees it is left in ask few of them. size_t.max: as many as the log has
    size_t asked = size_t.max;
    // Told by bound: a part computed apart stopped, the tree is not to be run
    bool stopped;
    // Told by bound: the most sets of no room lying one on another among the parts of the tree (TreeCache.noRoomDepth)
    uint noRoomDepth;
    private BoundNode[const(RecordNode)] _bound;
    private size_t[const(RecordNode)] _most;
    private Rebindable!(const RecordNode) _heir; // shared in the place of a union with numbers (computedApart)

    // A binder with no cache, by the uses of the tree it binds (bind): nothing computed apart
    static Binder alone(LogReading reading, const(ColumnInfo)[] columns, string where, const NodeUses uses)
    {
        return Binder(reading, columns, where, uses);
    }

    // A binder of a run (runNode, countRun): by the uses of `cache`, parts shared computed apart and kept in it, run
    // in `env` by `current`, the reading of the log now (a part apart is read as far as the log goes, not the tree)
    static Binder ofCache(LogReading reading, const(ColumnInfo)[] columns, string where, TreeCache cache,
        NodeScanEnv* env, LogReading current)
    {
        return Binder(reading, columns, where, cache.uses, cache, env, current);
    }

    // Few records are this part of the log at most: those of one tree, and of all the trees a node is left in
    package enum fewOf = 16;

    // A set built on this many sets of no room, one on another, is not computed apart: each such try reads records
    // and binds everything under it, which over a long chain of them takes the square of its length
    package enum tries = 4;

    // The tree of `node` bound, each node once. `root`: the node asked itself, never computed apart; its parts may be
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
                result = min(node.count, most(node.sources[0]));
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
            if (auto taken = node in env.sliceTaken)
                return leaf(*taken);
            const ends = node.offset > size_t.max - node.count ? size_t.max : node.offset + node.count;
            ComputedRecords found;
            const done = node.count == 0 || computed(*env, node.sources[0], current, columns, cache, ends,
                node.backward ? Direction.backward : Direction.forward, where, Asked.bySlice, found);
            auto taken = positions(found.numbers, node.offset, node.count, node.backward);
            if (!done)
                stopped = true;
            else // a copy of a slice: the numbers it was taken of are not kept for it
                env.sliceTaken[node] = taken.isPart ? taken.compacted : taken;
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

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;
    import log_algebra.node_scan : log1, storeOf;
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
