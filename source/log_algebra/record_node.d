//! A set of records of one log described, not computed: a tree of nodes the engine runs when a value is asked for
//! (log_algebra/node_scan). A leaf is every record of a reading of the log, or a set of numbers computed;
//! `where`, `intersect`, `unite` and `subtract` join nodes. A node holds what a script said, nothing of a lease, a
//! compiled filter or a time: those are bound when the tree is run (node_scan.bind), so a tree kept can be run again
//! on a later reading of its log (docs/stories/lazy-engine.md, stages 5 and 6). The builders keep the tree
//! simple: `where` of a `where` is one `where` of both predicates joined, and the readings of the leaves are
//! shared at once as the operations over computed sets do (log_ref.sharedReading), so a set of another log or
//! of a log read anew is an error where the operation is written, not where the tree is run.
module log_algebra.record_node;

import log_algebra.caveats : Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading, sharedReading;
import log_algebra.numbers : RecordNumbers;
import log_algebra.predicate : Predicate, PredicateKind;

//! What a node is
enum NodeKind
{
    all, //!< every record of its reading
    numbers, //!< the numbers of a computed set
    where, //!< the records of its source that its predicate matches
    and, //!< the records of both sources
    or, //!< the records of either source
    minus, //!< the records of the first source not in the second
    slice, //!< `limit` records of its source from its position `offset`: a barrier, run before the tree (LogSource)
}

//! A set of records of one log, described. Immutable: a node is shared by every tree built on it
final class RecordNode
{
    immutable NodeKind kind;
    //! The reading the tree shares: of this node and what is under it, as sharedReading over the readings of its leaves
    immutable LogReading reading;
    immutable RecordNumbers numbers; //!< numbers: the set (what its reading doesn't hold is cut when it is run)
    immutable Caveats caveats; //!< a leaf: the caveats of its set, as it was computed (caveatsOf)
    immutable Predicate predicate; //!< where
    immutable size_t offset; //!< slice: the position of the first record
    immutable size_t limit; //!< slice: how many records at most
    const(RecordNode)[] sources; //!< where: its source; and, or, minus: the two, in the order written

    private this(NodeKind kind, in LogReading reading, in RecordNumbers numbers, in Caveats caveats,
        in Predicate predicate, const(RecordNode)[] sources, size_t offset = 0, size_t limit = 0) pure nothrow
    {
        this.offset = offset;
        this.limit = limit;
        this.kind = kind;
        this.reading = reading;
        this.numbers = numbers;
        this.caveats = caveats;
        this.predicate = predicate;
        this.sources = sources;
    }

    //! @returns every record of the log `reading` is of, up to its snapshot (marked if the head of the log is gone,
    //!   as operations.all marks it)
    static RecordNode all(in LogReading reading) pure nothrow
    {
        return new RecordNode(NodeKind.all, reading, RecordNumbers.init, Caveats.headless(reading), Predicate.init,
            null);
    }

    //! @returns the records of the computed set `set`, marked as it was
    static RecordNode of(const ComputedRecords set, in Caveats caveats = Caveats.init) pure nothrow
    {
        return new RecordNode(NodeKind.numbers, set.reading, set.numbers, caveats, Predicate.init, null);
    }

    //! @returns the records of `source` that `p` matches. A `where` of a `where` is one `where` by the predicates of
    //!   both: a record is decoded once and told by both, the checks cheap first
    static RecordNode where(const RecordNode source, const Predicate p)
    {
        if (source.kind == NodeKind.where)
            return new RecordNode(NodeKind.where, source.reading, RecordNumbers.init, Caveats.init,
                Predicate.allOf(source.predicate, p), source.sources);
        return new RecordNode(NodeKind.where, source.reading, RecordNumbers.init, Caveats.init, p, [source]);
    }

    //! @returns `limit` records of `source` from its position `offset`, fewer at its end. A position is of the
    //!   records of `source`, so the records before it have to be told: the tree is run in two parts, the slice first
    //!   (LogSource.scanTree), to the position it ends at and no further
    static RecordNode slice(const RecordNode source, size_t offset, size_t limit) pure nothrow
    {
        return new RecordNode(NodeKind.slice, source.reading, RecordNumbers.init, Caveats.init, Predicate.init,
            [source], offset, limit);
    }

    //! @returns `tree` with each slice in it replaced by what `run` gives for it (leaves, the records of the slice)
    //!   and the rest as it was: the nodes above a slice are made again, the nodes with none are the same
    static const(RecordNode) withSlicesRun(const RecordNode tree, scope const(RecordNode) delegate(const RecordNode slice) run)
    {
        if (tree.kind == NodeKind.slice)
            return run(tree);
        if (tree.sources.length == 0)
            return tree;
        const(RecordNode)[] sources;
        bool changed;
        foreach (source; tree.sources)
        {
            sources ~= withSlicesRun(source, run);
            changed = changed || sources[$ - 1] !is source;
        }
        if (!changed)
            return tree;
        final switch (tree.kind)
        {
        case NodeKind.where:
            return new RecordNode(NodeKind.where, tree.reading, RecordNumbers.init, Caveats.init, tree.predicate,
                sources);
        case NodeKind.and:
        case NodeKind.or:
        case NodeKind.minus:
            return joined(tree.kind, "run", sources[0], sources[1]);
        case NodeKind.all:
        case NodeKind.numbers:
        case NodeKind.slice:
            assert(false, "a leaf or a slice has no sources to change");
        }
    }

    //! @returns the records of both `a` and `b`
    //! @throws CoreException: badArgument for sets of different logs, logClosed for different generations
    static RecordNode intersect(const RecordNode a, const RecordNode b)
    {
        return joined(NodeKind.and, "intersect", a, b);
    }

    //! @returns the records of `a` or `b`; ditto
    static RecordNode unite(const RecordNode a, const RecordNode b)
    {
        return joined(NodeKind.or, "unite", a, b);
    }

    //! @returns the records of `a` not in `b`; ditto
    static RecordNode subtract(const RecordNode a, const RecordNode b)
    {
        return joined(NodeKind.minus, "subtract", a, b);
    }

    //! @returns how many bytes of memory the tree holds: its nodes and the numbers of its leaves
    size_t bytes() const pure nothrow
    {
        size_t total = RecordNode.sizeof + numbers.bytes;
        foreach (source; sources)
            total += source.bytes;
        return total;
    }

    //! @returns the leaves of the tree, in order: where its numbers and readings are
    const(RecordNode)[] leaves() const pure nothrow
    {
        if (sources.length == 0)
            return [this];
        const(RecordNode)[] found;
        foreach (source; sources)
            found ~= source.leaves;
        return found;
    }

    private static RecordNode joined(NodeKind kind, string where, const RecordNode a,
        const RecordNode b)
    {
        return new RecordNode(kind, sharedReading(a.reading, b.reading, where), RecordNumbers.init, Caveats.init,
            Predicate.init, [a, b]);
    }
}

//! @brief The caveats of the records of `node` read by `reading` (the reading the tree is run by): what each operation
//! of the tree would have put in its result had it been run at once over computed sets (operations.where, unite,
//! intersect, subtract): the caveats of its leaves, and the logs whose records of a leaf are gone from the head of the log
//! by `reading` (Caveats.losing). A `subtract` takes nothing from the records it subtracts, but their caveats
//! @param reading - the reading the tree is run by (node_scan.bind): the leaves' readings and the log's now, shared
Caveats caveatsOf(const RecordNode node, in LogReading reading) pure nothrow
{
    final switch (node.kind)
    {
    case NodeKind.all:
    case NodeKind.numbers:
        return node.caveats;
    case NodeKind.slice:
        return caveatsOf(node.sources[0], reading); // a slice takes the caveats of its set as they are
    case NodeKind.where:
        return caveatsBy(node.sources[0], reading);
    case NodeKind.and:
    case NodeKind.or:
        return caveatsBy(node.sources[0], reading).join(caveatsBy(node.sources[1], reading));
    case NodeKind.minus:
        return caveatsBy(node.sources[0], reading).join(caveatsOf(node.sources[1], reading));
    }
}

// The caveats of what is made of the records of `node` by `reading`: its own, and its records gone by `reading`. Only
// a leaf has records gone: the result of an operation is cut to the reading it is run by
private Caveats caveatsBy(const RecordNode node, in LogReading reading) pure nothrow
{
    auto caveats = caveatsOf(node, reading);
    if (node.kind == NodeKind.all)
        caveats = caveats.join(Caveats.losing(ComputedRecords.allBelow(node.reading, node.reading.snapshot), reading));
    else if (node.kind == NodeKind.numbers)
        caveats = caveats.join(Caveats.losing(ComputedRecords(node.reading, node.numbers), reading));
    return caveats;
}

@("RecordNode.slice: the records of a source from a position, a barrier: its reading and caveats are its source's")
unittest
{
    const reading = LogReading(log1, 100);
    const source = RecordNode.where(RecordNode.all(reading), word("a"));
    const cut = RecordNode.slice(source, 2, 5);
    assert(cut.kind == NodeKind.slice && cut.sources.length == 1 && cut.sources[0] is source);
    assert(cut.offset == 2 && cut.limit == 5 && cut.reading == source.reading);
    assert(RecordNode.slice(cut, 1, 1).sources[0] is cut, "a slice of a slice is a slice of it: positions are of it");
    assert(RecordNode.all(reading).leaves.length == 1 && cut.leaves.length == 1, "a slice has the leaves of its source");
    assert(cut.bytes == 3 * RecordNode.sizeof);
}

@("RecordNode.withSlicesRun: the tree with its slices replaced by what `run` gives for them, the rest as it was")
unittest
{
    const reading = LogReading(log1, 100);
    const everything = RecordNode.all(reading);
    const cut = RecordNode.slice(RecordNode.where(everything, word("a")), 1, 2);
    const tree = RecordNode.unite(RecordNode.where(cut, word("b")), RecordNode.subtract(everything, cut));
    size_t asked;
    const run = RecordNode.withSlicesRun(tree, (const RecordNode slice) {
        ++asked;
        assert(slice is cut);
        return RecordNode.of(ComputedRecords(reading, RecordNumbers.of([4, 5])));
    });
    assert(asked == 2, "each place a slice is");
    assert(run.kind == NodeKind.or && run.sources[0].kind == NodeKind.where
        && run.sources[0].sources[0].kind == NodeKind.numbers && run.sources[1].sources[1].kind == NodeKind.numbers);
    assert(run.sources[1].sources[0] is everything, "what has no slice is the same node");
    assert(RecordNode.withSlicesRun(everything, (const RecordNode) { assert(false); return null; }) is everything);
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.log_ref : LogRef;
    import log_algebra.numbers : Run;
    import std.exception : collectException;

    private immutable log1 = LogRef(DocumentId(1), 1);

    private Predicate word(string text)
    {
        import log_core.condition_values : ModelValue;
        import log_core.rule_filter : Check;

        return Predicate.condition("payload", Check.Contains, ModelValue(text));
    }
}

@("RecordNode: leaves are every record of a reading, or the numbers of a computed set, of its reading")
unittest
{
    const reading = LogReading(log1, 100);
    const everything = RecordNode.all(reading);
    assert(everything.kind == NodeKind.all && everything.reading == reading && everything.sources.length == 0);
    const set = ComputedRecords(reading, RecordNumbers.of([3, 5, 9]));
    const some = RecordNode.of(set);
    assert(some.kind == NodeKind.numbers && some.numbers.array == [3, 5, 9] && some.reading == set.reading);
}

@("RecordNode.where: a where of a where is one where, by both predicates, of the first source")
unittest
{
    const base = RecordNode.all(LogReading(log1, 100));
    const one = RecordNode.where(base, word("a"));
    assert(one.kind == NodeKind.where && one.sources.length == 1 && one.sources[0] is base);
    const two = RecordNode.where(one, word("b"));
    assert(two.kind == NodeKind.where && two.sources.length == 1 && two.sources[0] is base,
        "the same source: nothing between the two");
    assert(two.predicate.kind == PredicateKind.and && two.predicate.children.length == 2
        && two.predicate.children[0] == word("a") && two.predicate.children[1] == word("b"));
    const three = RecordNode.where(two, word("c"));
    assert(three.sources[0] is base && three.predicate.children.length == 2
        && three.predicate.children[0].kind == PredicateKind.and, "a tree of predicates, not a loop of nodes");
}

@("RecordNode: and, or, minus of two nodes: the two sources in the order written, the reading they share")
unittest
{
    const a = RecordNode.of(ComputedRecords(LogReading(log1, 100), RecordNumbers.of([1, 2])));
    const b = RecordNode.all(LogReading(log1, 40));
    foreach (kind; [NodeKind.and, NodeKind.or, NodeKind.minus])
    {
        const joined = kind == NodeKind.and ? RecordNode.intersect(a, b)
            : kind == NodeKind.or ? RecordNode.unite(a, b) : RecordNode.subtract(a, b);
        assert(joined.kind == kind && joined.sources.length == 2 && joined.sources[0] is a && joined.sources[1] is b);
        assert(joined.reading.snapshot == 40, "the shorter of the two");
    }
    LogReading late = LogReading(log1, 100);
    late.first = 30;
    assert(RecordNode.intersect(RecordNode.all(late), b).reading.first == 30, "the later first record");
}

@("RecordNode: sets of different logs, or of a log read anew, are an error of the operation that joins them")
unittest
{
    const a = RecordNode.all(LogReading(log1, 10));
    const other = RecordNode.all(LogReading(LogRef(DocumentId(2), 1), 10));
    const anew = RecordNode.all(LogReading(LogRef(DocumentId(1), 2), 10));
    foreach (name; ["intersect", "unite", "subtract"])
    {
        auto e = collectException!CoreException(name == "intersect" ? RecordNode.intersect(a, other)
                : name == "unite" ? RecordNode.unite(a, other) : RecordNode.subtract(a, other));
        assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == name);
        e = collectException!CoreException(name == "intersect" ? RecordNode.intersect(a, anew)
                : name == "unite" ? RecordNode.unite(a, anew) : RecordNode.subtract(a, anew));
        assert(e !is null && e.error.kind == CoreErrorKind.logClosed && e.error.where == name);
    }
}

@("RecordNode.leaves, bytes: the leaves in order; the memory of the numbers of the leaves and of the nodes")
unittest
{
    const reading = LogReading(log1, 100);
    const a = RecordNode.of(ComputedRecords(reading, RecordNumbers.of([1, 2, 3])));
    const b = RecordNode.all(reading);
    const tree = RecordNode.where(RecordNode.subtract(b, a), word("x"));
    assert(tree.leaves.length == 2 && tree.leaves[0] is b && tree.leaves[1] is a);
    assert(tree.bytes == 4 * RecordNode.sizeof + 3 * uint.sizeof);
    assert(RecordNode.all(reading).bytes == RecordNode.sizeof);
}

@("caveatsOf: what the operations over computed sets put in their result, for a log whose head went")
unittest
{
    import domain.index.test_store : numberedLines, ringStore;
    import log_algebra.caveats : Caveated;
    import log_algebra.evaluation : TestEvaluation;
    import O = log_algebra.operations;

    auto store = ringStore(numberedLines(0, 12));
    store.trim(store.records.offsetOf(4));
    auto ev = TestEvaluation([DocumentId(1): store]);
    const now = ev.evaluation.of(DocumentId(1), "test").reading;
    assert(now.first == 4);
    LogReading early = now; // a set found while the head was there
    early.first = 0;
    alias Set = Caveated!ComputedRecords;
    const lost = Set(ComputedRecords(early, RecordNumbers.of([1, 5, 6])), Caveats.init);
    // Of the reading the log has now, as the operations of one evaluation give them
    const some = Set(ComputedRecords(now, RecordNumbers.of([5, 6, 9])), Caveats(null, true)); // undecided
    const other = Set(ComputedRecords(now, RecordNumbers.of([4, 5, 10])), Caveats.init);
    const everything = O.all(ev.evaluation, DocumentId(1));
    const p = word("1");

    RecordNode leaf(const Set set) => RecordNode.of(set.value, set.caveats);
    void same(const Set eager, const RecordNode node, string what)
    {
        const caveats = caveatsOf(node, sharedReading(node.reading, now, "test"));
        assert(caveats == eager.caveats, what);
    }

    const all_ = RecordNode.all(now);
    same(everything, all_, "every record: the head gone");
    same(O.where(ev.evaluation, lost, p), RecordNode.where(leaf(lost), p), "where of a set with records gone");
    same(O.where(ev.evaluation, some, p), RecordNode.where(leaf(some), p), "where of a set kept");
    same(O.where(ev.evaluation, everything, p), RecordNode.where(all_, p), "where of every record");
    same(O.unite(some, other), RecordNode.unite(leaf(some), leaf(other)), "unite");
    same(O.intersect(some, other), RecordNode.intersect(leaf(some), leaf(other)), "intersect");
    same(O.intersect(some, everything), RecordNode.intersect(leaf(some), all_), "intersect with every record");
    same(O.subtract(some, other), RecordNode.subtract(leaf(some), leaf(other)), "subtract");
    same(O.subtract(other, some), RecordNode.subtract(leaf(other), leaf(some)), "subtract: the caveats of the subtracted");
    same(O.subtract(everything, some), RecordNode.subtract(all_, leaf(some)), "subtract from every record");
    const eager = O.unite(O.where(ev.evaluation, some, p), O.subtract(other, O.where(ev.evaluation, some, p)));
    same(eager, RecordNode.unite(RecordNode.where(leaf(some), p),
            RecordNode.subtract(leaf(other), RecordNode.where(leaf(some), p))), "a tree");

    // The one place it judges more than the operations: sets of an older reading, joined alone, are judged by the
    // reading they share (the head was there for it); the tree is judged by the reading it is run by, the log's now
    const old = Set(ComputedRecords(early, RecordNumbers.of([5, 6, 9])), Caveats.init);
    const node = RecordNode.unite(leaf(lost), leaf(old));
    assert(O.unite(lost, old).caveats.empty, "the operations: the head was there for both");
    assert(caveatsOf(node, sharedReading(node.reading, now, "test")).trimmed == [DocumentId(1)],
        "the tree: it is run now, and a leaf lost records");
}
