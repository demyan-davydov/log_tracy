//! A set of records of one log described, not computed: a tree of nodes the engine runs when a value is asked for
//! (log_algebra/node_scan). A leaf is every record of a log, or a set of numbers computed; `where`, `intersect`,
//! `unite` and `subtract` join nodes, `range` and `slice` cut one. A node holds what a script said, nothing of a
//! lease, a compiled filter, a time or a snapshot: those are bound when the tree is run (node_reading.readingOf,
//! node_bind.bind), so a tree can be run again on a later reading of its log and finds what was written since
//! (after a wait; docs/stories/lazy-engine.md, stages 5 and 6). Only a leaf of numbers keeps the reading it was
//! computed of: it is a set frozen, a list of records, and the rest of a tree is read as far as the log goes
//! (node_reading.readingOf). A set of another log, or of a log read anew, is an error where the operation is written, not where
//! the tree is run.
module log_algebra.record_node;

import log_algebra.caveats : Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading, LogRef, sharedReading;
import log_algebra.numbers : RecordNumbers;
import log_algebra.predicate : Predicate;

//! What a node is
enum NodeKind
{
    all, //!< every record of its log
    numbers, //!< the numbers of a computed set
    where, //!< the records of its source that its predicate matches
    and, //!< the records of both sources
    or, //!< the records of either source
    minus, //!< the records of the first source not in the second
    range, //!< the records of its source numbered [from, to)
    slice, //!< `count` records of its source from its position `offset`, from its start or its end: a barrier
}

//! A set of records of one log, described. Immutable: a node is shared by every tree built on it, and how many are
//! is told by the run that builds them (log_algebra/node_uses.NodeUses)
final class RecordNode
{
    immutable NodeKind kind;
    //! the log, and its generation, the records are of; generation 0: the log was not read when the node was built,
    //! it is of the log as it is read then
    immutable LogRef log;
    immutable LogReading frozen; //!< numbers: the reading of the set
    immutable RecordNumbers numbers; //!< numbers: the set (what the reading of the run doesn't hold is cut)
    immutable Caveats caveats; //!< numbers: of its set; range: of the records its bounds were given by
    immutable Predicate predicate; //!< where
    immutable size_t offset; //!< slice: the position of the first record, counted from the end it is taken from
    immutable size_t count; //!< slice: how many records at most
    immutable bool backward; //!< slice: positions are counted from the end
    immutable ulong from; //!< range: the first number
    immutable ulong to; //!< range: past the last number
    immutable size_t depth; //!< how deep the tree is: 1 for a leaf
    const(RecordNode)[] sources; //!< where, range, slice: its source; and, or, minus: the two, in the order written
    immutable bool reads; //!< some node of the tree is a `where`: its records have to be read
    immutable bool sliced; //!< some node of the tree is a slice: records written later move what it takes

    //! @returns the hash of the node by its identity, as Object's (== is identity too). Declared for a const node: a
    //!   map whose values are Rebindable!(const RecordNode) hashes them so; Object's, of a mutable one, made every build
    //!   warn
    override size_t toHash() const @trusted nothrow
    {
        return cast(size_t) cast(const void*) this;
    }

    private this(NodeKind kind, in LogRef log, const(RecordNode)[] sources, in Predicate predicate = Predicate.init,
        in Caveats caveats = Caveats.init, in LogReading frozen = LogReading.init,
        in RecordNumbers numbers = RecordNumbers.init, size_t offset = 0, size_t count = 0, bool backward = false,
        ulong from = 0, ulong to = 0)
    {
        import std.algorithm.comparison : max;

        this.kind = kind;
        this.log = log;
        this.sources = sources;
        this.predicate = predicate;
        this.caveats = caveats;
        this.frozen = frozen;
        this.numbers = numbers;
        this.offset = offset;
        this.count = count;
        this.backward = backward;
        this.from = from;
        this.to = to;
        size_t deepest;
        bool reading = kind == NodeKind.where, cut = kind == NodeKind.slice;
        foreach (source; sources)
        {
            cut = cut || source.sliced;
            deepest = max(deepest, source.depth);
            reading = reading || source.reads;
        }
        this.depth = deepest + 1;
        this.reads = reading;
        this.sliced = cut;
    }

    //! @returns true for a node that holds its records already or all of them: nothing to compute
    bool isLeaf() const pure nothrow @nogc => sources.length == 0;

    //! @returns every record of the log `log`, whatever it has when the tree is run
    static RecordNode all(in LogRef log)
    {
        return new RecordNode(NodeKind.all, log, null);
    }

    //! @returns the records of the computed set `set`, marked as it was
    static RecordNode of(const ComputedRecords set, in Caveats caveats = Caveats.init)
    {
        return new RecordNode(NodeKind.numbers, set.reading.log, null, Predicate.init, caveats, set.reading,
            set.numbers);
    }

    //! @returns the records of `source` that `p` matches (a chain of them is one filter when run: node_bind.bind)
    static RecordNode where(const RecordNode source, const Predicate p)
    {
        return new RecordNode(NodeKind.where, source.log, [source], p);
    }

    //! @returns the records of `source` numbered [from, to), marked by `caveats` too (of the records the bounds are of)
    static RecordNode range(const RecordNode source, ulong from, ulong to, in Caveats caveats = Caveats.init)
    {
        return new RecordNode(NodeKind.range, source.log, [source], Predicate.init, caveats, LogReading.init,
            RecordNumbers.init, 0, 0, false, from, to);
    }

    //! @returns `count` records of `source` from its position `offset`, fewer at its end; with `backward` the
    //!   positions are counted from its end (the last `count` records: offset 0). A position is of the records of
    //!   `source`, so the records before it have to be told: the tree is run in two parts, the slice first.
    //!   Named by its count: it was slice, and the ends of a slice are `from` and `to` (of an array of JS, of the
    //!   scripts' slice), so a call of one was read as the other
    static RecordNode sliceByCount(const RecordNode source, size_t offset, size_t count, bool backward = false)
    {
        return new RecordNode(NodeKind.slice, source.log, [source], Predicate.init, Caveats.init, LogReading.init,
            RecordNumbers.init, offset, count, backward);
    }

    //! @returns the records of `source` at its positions [from, to), as an array's slice: none when `to` is `from`
    //!   or before it, to its end when `to` is past it (size_t.max: to its end); a slice node as sliceByCount's
    static RecordNode slice(const RecordNode source, size_t from, size_t to)
    {
        return sliceByCount(source, from, to == size_t.max ? size_t.max : to > from ? to - from : 0);
    }

    //! @returns a tree of new nodes that holds the records of `node`, for a result kept past its run: a node
    //!   `instead` gives another for (not null) is rebuilt as that one, its nodes too, and one it gives back for itself
    //!   as any other; a set of numbers that is a slice of a bigger one (RecordNumbers.isPart) gets numbers of its
    //!   own, so the tree holds no more than its sets. A node of many places is rebuilt once
    static RecordNode rebuiltWith(const RecordNode node, scope const(RecordNode) delegate(const RecordNode) instead)
    {
        return rebuilt(node, instead, 0);
    }

    //! @returns the records of `node` numbered `from` and on: every record of a log (`all`) and the numbers of every
    //!   set in a tree rebuilt are those from `from`. A tree with no slice takes each record by that record alone, so
    //!   each of its nodes reads those alone, a node built on twice too (unlike a range of the whole, which would
    //!   compute it whole). The numbers are cut too: a record before `from` left in a set would be in the result
    //!   though what the tree takes away from it is not read there
    static RecordNode tailOf(const RecordNode node, ulong from)
    in (!node.sliced, "a slice moves with the records before it")
    {
        return rebuilt(node, null, from);
    }

    private static RecordNode rebuilt(const RecordNode node,
        scope const(RecordNode) delegate(const RecordNode) instead, ulong from)
    {
        RecordNode[const(RecordNode)] made; // a node of many places rebuilt once

        RecordNode copy(const RecordNode n)
        {
            if (instead !is null)
            {
                if (auto other = instead(n))
                    if (other !is n)
                        return copy(other);
            }
            if (auto found = n in made)
                return *found;
            const(RecordNode)[] sources;
            foreach (source; n.sources)
                sources ~= copy(source);
            const held = from > 0 ? n.numbers.cut(from, ulong.max) : n.numbers;
            const numbers = held.isPart ? held.compacted : held;
            auto one = new RecordNode(n.kind, n.log, sources, n.predicate, n.caveats, n.frozen, numbers,
                n.offset, n.count, n.backward, n.from, n.to);
            return made[n] = n.kind == NodeKind.all && from > 0 ? range(one, from, ulong.max) : one;
        }

        return copy(node);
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

    private static RecordNode joined(NodeKind kind, string where, const RecordNode a, const RecordNode b)
    {
        // the logs of the two, told apart as of values; one of no generation takes the other's
        const x = a.log.generation ? a.log : LogRef(a.log.log, b.log.generation);
        const y = b.log.generation ? b.log : LogRef(b.log.log, a.log.generation);
        sharedReading(LogReading(x), LogReading(y), where);
        return new RecordNode(kind, x, [a, b]);
    }
}

//! @returns the bytes of memory the tree of `node` holds: its nodes and the numbers of its sets, a node of many
//!   places once
size_t bytesOfTree(const RecordNode node)
{
    bool[const(RecordNode)] seen;
    size_t total;

    void add(const RecordNode n)
    {
        if (n in seen)
            return;
        seen[n] = true;
        total += __traits(classInstanceSize, RecordNode) + n.sources.length * size_t.sizeof + n.numbers.bytes;
        foreach (source; n.sources)
            add(source);
    }

    add(node);
    return total;
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.core_error : CoreErrorKind, CoreException;
    import log_algebra.node_reading : readingOf;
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

@("RecordNode.slice: positions [from, to) as a slice node from its start, none to `from` or before")
unittest
{
    const all = RecordNode.all(LogRef(DocumentId(1), 1));
    const some = RecordNode.slice(all, 2, 7);
    assert(some.kind == NodeKind.slice && some.offset == 2 && some.count == 5 && !some.backward);
    assert(RecordNode.slice(all, 5, 5).count == 0 && RecordNode.slice(all, 5, 2).count == 0);
    assert(RecordNode.slice(all, 3, size_t.max).count == size_t.max, "to its end: a count of no end, as left out");
}

@("RecordNode.rebuiltWith: a node given for itself is rebuilt as it is, not again and again")
unittest
{
    const all = RecordNode.all(LogRef(DocumentId(1), 1));
    const node = RecordNode.sliceByCount(all, 0, 3);
    const copy = RecordNode.rebuiltWith(node, (const RecordNode n) => n is node ? node : null);
    assert(copy !is node && copy.kind == NodeKind.slice && copy.count == 3);
}

@("RecordNode: leaves are every record of a log, of no snapshot, or the numbers of a computed set, of its reading")
unittest
{
    const everything = RecordNode.all(log1);
    assert(everything.kind == NodeKind.all && everything.log == log1 && everything.isLeaf && everything.depth == 1);
    const set = ComputedRecords(LogReading(log1, 100), RecordNumbers.of([3, 5, 9]));
    const some = RecordNode.of(set);
    assert(some.kind == NodeKind.numbers && some.numbers.array == [3, 5, 9] && some.frozen == set.reading);
    assert(some.log == log1 && some.isLeaf);
}

@("RecordNode.rebuiltWith: the same records, numbers of their own; a node given another rebuilt as that one")
unittest
{
    const all_ = RecordNode.all(log1), a = RecordNode.where(all_, word("a"));
    const kept = RecordNode.of(ComputedRecords(LogReading(log1, 10), RecordNumbers.of([1, 2, 3, 4]).cut(2, 4)));
    const tree = RecordNode.unite(RecordNode.intersect(a, kept), RecordNode.sliceByCount(a, 1, 2, true));
    const copy = RecordNode.rebuiltWith(tree, (const RecordNode n) => null);
    assert(copy !is tree && copy.kind == NodeKind.or && copy.depth == tree.depth);
    const copiedA = copy.sources[0].sources[0];
    assert(copiedA !is a && copiedA is copy.sources[1].sources[0], "a node of two places rebuilt once");
    assert(copiedA.predicate == a.predicate);
    const leaf = copy.sources[0].sources[1];
    assert(leaf.numbers.array == [2, 3] && !leaf.numbers.isPart && leaf.frozen == kept.frozen);
    const slice = copy.sources[1];
    assert(slice.offset == 1 && slice.count == 2 && slice.backward);
    const other = RecordNode.rebuiltWith(tree, (const RecordNode n) => n is kept ? all_ : null);
    assert(other.sources[0].sources[1].kind == NodeKind.all, "kept given all instead");
}

@("RecordNode.tailOf: every record of the log in the tree is read from the number given, a node of two places once")
unittest
{
    const all_ = RecordNode.all(log1), a = RecordNode.where(all_, word("a"));
    const tail = RecordNode.tailOf(RecordNode.unite(a, RecordNode.where(a, word("b"))), 7);
    const tailA = tail.sources[0];
    assert(tailA is tail.sources[1].sources[0], "a rebuilt once");
    const from = tailA.sources[0];
    assert(from.kind == NodeKind.range && from.from == 7 && from.to == ulong.max && from.sources[0].kind == NodeKind.all);
}

@("RecordNode.tailOf: the numbers of a set in the tree before the number given are left out")
unittest
{
    const kept = RecordNode.of(ComputedRecords(LogReading(log1, 10), RecordNumbers.of([1, 2, 7, 9])));
    const tail = RecordNode.tailOf(RecordNode.subtract(kept, RecordNode.all(log1)), 7);
    assert(tail.sources[0].numbers.array == [7, 9] && !tail.sources[0].numbers.isPart, "numbers of its own");
}

@("bytesOfTree: its nodes and the numbers of its sets, a node of many places once")
unittest
{
    const kept = RecordNode.of(ComputedRecords(LogReading(log1, 10), RecordNumbers.of([1, 2, 3])));
    const once = bytesOfTree(kept);
    assert(once >= 3 * uint.sizeof + __traits(classInstanceSize, RecordNode));
    const twice = RecordNode.intersect(kept, kept);
    assert(bytesOfTree(twice) == once + __traits(classInstanceSize, RecordNode) + 2 * size_t.sizeof);
}

@("RecordNode.sliced: a slice anywhere in the tree")
unittest
{
    const all_ = RecordNode.all(log1), a = RecordNode.where(all_, word("a"));
    const first = RecordNode.sliceByCount(a, 0, 1);
    assert(!a.sliced && first.sliced);
    assert(RecordNode.where(first, word("b")).sliced && RecordNode.subtract(all_, first).sliced);
    assert(!RecordNode.subtract(all_, a).sliced);
}

@("RecordNode: where, range, slice of a source: kept as written, a tree one deeper")
unittest
{
    const base = RecordNode.all(log1);
    const one = RecordNode.where(base, word("a"));
    const two = RecordNode.where(one, word("b"));
    assert(two.kind == NodeKind.where && two.sources[0] is one && two.depth == 3, "joined when it is run, not here");
    const cut = RecordNode.range(two, 5, 20);
    assert(cut.kind == NodeKind.range && cut.from == 5 && cut.to == 20 && cut.sources[0] is two && cut.depth == 4);
    const some = RecordNode.sliceByCount(cut, 2, 5);
    assert(some.kind == NodeKind.slice && some.offset == 2 && some.count == 5 && !some.backward && some.log == log1);
    assert(RecordNode.sliceByCount(base, 0, 3, true).backward);
}

@("RecordNode: of a log not read yet (generation 0), it is of the log as it is read, or as a set joined with it is")
unittest
{
    const unread = RecordNode.all(LogRef(DocumentId(1), 0));
    const reread = LogReading(LogRef(DocumentId(1), 3), 10);
    assert(readingOf(unread, reread, "count").log == reread.log);
    const set = RecordNode.of(ComputedRecords(LogReading(log1, 100), RecordNumbers.of([1])));
    assert(RecordNode.intersect(unread, set).log == log1 && RecordNode.subtract(set, unread).log == log1);
    auto e = collectException!CoreException(readingOf(RecordNode.intersect(unread, set), reread, "count"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed, "its set is of the log before it was read anew");
    e = collectException!CoreException(readingOf(unread, LogReading(LogRef(DocumentId(2), 1), 10), "count"));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument, "of another log");
}

@("RecordNode: whether it reads records, told without reading one")
unittest
{
    const all_ = RecordNode.all(log1);
    const set = RecordNode.of(ComputedRecords(LogReading(log1, 100), RecordNumbers.of([1, 2, 3])));
    const found = RecordNode.where(all_, word("a"));
    assert(!all_.reads && !set.reads && found.reads && !RecordNode.range(set, 0, 9).reads);
    assert(RecordNode.sliceByCount(found, 0, 5).reads && RecordNode.unite(set, found).reads);
    assert(!RecordNode.subtract(all_, set).reads);
}

@("RecordNode: and, or, minus of two nodes: the two sources in the order written")
unittest
{
    const a = RecordNode.of(ComputedRecords(LogReading(log1, 100), RecordNumbers.of([1, 2])));
    const b = RecordNode.all(log1);
    foreach (kind; [NodeKind.and, NodeKind.or, NodeKind.minus])
    {
        const joined = kind == NodeKind.and ? RecordNode.intersect(a, b)
            : kind == NodeKind.or ? RecordNode.unite(a, b) : RecordNode.subtract(a, b);
        assert(joined.kind == kind && joined.sources.length == 2 && joined.sources[0] is a && joined.sources[1] is b);
        assert(joined.log == log1 && joined.depth == 2);
    }
}

@("RecordNode: sets of different logs, or of a log read anew, are an error of the operation that joins them")
unittest
{
    const a = RecordNode.all(log1);
    const other = RecordNode.all(LogRef(DocumentId(2), 1));
    const anew = RecordNode.all(LogRef(DocumentId(1), 2));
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
