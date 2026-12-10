//! A set of records of one log described, not computed: a tree of nodes the engine runs when a value is asked for
//! (log_algebra/node_scan). A leaf is every record of a log, or a set of numbers computed; `where`, `intersect`,
//! `unite` and `subtract` join nodes, `range` and `slice` cut one. A node holds what a script said, nothing of a
//! lease, a compiled filter, a time or a snapshot: those are bound when the tree is run (readingOf,
//! node_scan.bind), so a tree can be run again on a later reading of its log and finds what was written since
//! (after a wait; docs/stories/lazy-engine.md, stages 5 and 6). Only a leaf of numbers keeps the reading it was
//! computed of: it is a set frozen, a list of records, and the rest of a tree is read as far as the log goes
//! (readingOf). A set of another log, or of a log read anew, is an error where the operation is written, not where
//! the tree is run.
module log_algebra.record_node;

import log_algebra.caveats : Caveats;
import log_algebra.computed_records : ComputedRecords;
import log_algebra.log_ref : LogReading, LogRef, sharedReading;
import log_algebra.numbers : RecordNumbers;
import log_algebra.predicate : Predicate, PredicateKind;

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
    slice, //!< `limit` records of its source from its position `offset`, from its start or its end: a barrier
}

//! A set of records of one log, described. Immutable but for `uses`: a node is shared by every tree built on it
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
    immutable size_t limit; //!< slice: how many records at most
    immutable bool backward; //!< slice: positions are counted from the end
    immutable ulong from; //!< range: the first number
    immutable ulong to; //!< range: past the last number
    immutable size_t depth; //!< how deep the tree is: 1 for a leaf
    const(RecordNode)[] sources; //!< where, range, slice: its source; and, or, minus: the two, in the order written
    immutable bool reads; //!< some node of the tree is a `where`: its records have to be read
    immutable bool sliced; //!< some node of the tree is a slice: records written later move what it takes

    // How many nodes were built on this one: one built on twice is computed once for them all (node_scan)
    private size_t _uses;

    private this(NodeKind kind, in LogRef log, const(RecordNode)[] sources, in Predicate predicate = Predicate.init,
        in Caveats caveats = Caveats.init, in LogReading frozen = LogReading.init,
        in RecordNumbers numbers = RecordNumbers.init, size_t offset = 0, size_t limit = 0, bool backward = false,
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
        this.limit = limit;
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
            ++(cast(RecordNode) source)._uses;
        }
        this.depth = deepest + 1;
        this.reads = reading;
        this.sliced = cut;
    }

    //! @returns true if more than one node was built on this one
    bool shared_() const pure nothrow @nogc => _uses > 1;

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

    //! @returns the records of `source` that `p` matches (a chain of them is one filter when run: node_scan.bind)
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

    //! @returns `limit` records of `source` from its position `offset`, fewer at its end; with `backward` the
    //!   positions are counted from its end (the last `limit` records: offset 0). A position is of the records of
    //!   `source`, so the records before it have to be told: the tree is run in two parts, the slice first
    static RecordNode slice(const RecordNode source, size_t offset, size_t limit, bool backward = false)
    {
        return new RecordNode(NodeKind.slice, source.log, [source], Predicate.init, Caveats.init, LogReading.init,
            RecordNumbers.init, offset, limit, backward);
    }

    //! @returns the records of `source` numbered `from` and on, to be run once: it does not count as built on
    //! `source`, so a set waited for is computed as before the wait (a tail asked of it again and again)
    static RecordNode since(const RecordNode source, ulong from)
    {
        auto tail = range(source, from, ulong.max);
        --(cast(RecordNode) source)._uses;
        return tail;
    }

    //! @returns a tree of new nodes that holds the records of `node`: built on by nothing yet, so that a tree kept
    //!   and run by several programs is counted by each apart (a node built on twice, node_scan). A node `instead`
    //!   gives another for (not null) is copied as that one, its nodes too; a set of numbers that is a slice of a
    //!   bigger one (RecordNumbers.isPart) gets numbers of its own, so the copy holds no more than its sets.
    //!   With `from`, every record of a log (`all`) is its records numbered `from` and on: for a tree with no
    //!   slice, whose every node takes a record by that record alone, the records of `node` from `from`, each
    //!   node of the copy reading those alone (a node built on twice too, unlike a range of the whole)
    static RecordNode copyOf(const RecordNode node,
        scope const(RecordNode) delegate(const RecordNode) instead = null, ulong from = 0)
    {
        RecordNode[const(RecordNode)] made; // a node of many places copied once

        RecordNode copy(const RecordNode n)
        {
            if (instead !is null)
            {
                if (auto other = instead(n))
                    return copy(other);
            }
            if (auto found = n in made)
                return *found;
            const(RecordNode)[] sources;
            foreach (source; n.sources)
                sources ~= copy(source);
            const numbers = n.numbers.isPart ? n.numbers.compacted : n.numbers;
            auto one = new RecordNode(n.kind, n.log, sources, n.predicate, n.caveats, n.frozen, numbers,
                n.offset, n.limit, n.backward, n.from, n.to);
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

//! @returns true if records written after the first `snapshot` of the log may be of the set `node`: false for a set of
//!   numbers found already, and for what is cut below `snapshot` (before a record). A slice is not asked about
//!   (RecordNode.sliced)
bool mayGain(const RecordNode node, ulong snapshot)
{
    bool[const(RecordNode)] known; // a node of many places asked about once

    bool gains(const RecordNode n)
    {
        if (auto found = n in known)
            return *found;
        bool result;
        final switch (n.kind)
        {
        case NodeKind.all:
            result = true;
            break;
        case NodeKind.numbers:
            break;
        case NodeKind.range:
            result = n.to > snapshot && gains(n.sources[0]);
            break;
        case NodeKind.where:
        case NodeKind.slice:
        case NodeKind.minus:
            result = gains(n.sources[0]);
            break;
        case NodeKind.and:
            result = gains(n.sources[0]) && gains(n.sources[1]);
            break;
        case NodeKind.or:
            result = gains(n.sources[0]) || gains(n.sources[1]);
            break;
        }
        return known[n] = result;
    }

    return gains(node);
}

//! @returns the reading the tree of `node` is run by when its log is read as `current`, of no clock. A set of numbers
//!   is a list of records: it cuts nothing but what it is itself. The snapshot is as far as the tree can have records:
//!   the log's, or less for a tree of frozen sets alone (`and` the less of the two sides, `or` the more, `minus` the
//!   first side's). The first record is the latest of `current`'s and the sets'
//! @throws CoreException: badArgument for a tree of another log than `current`'s, logClosed for a log read anew
//!   since the tree was built; both named by `where`
LogReading readingOf(const RecordNode node, in LogReading current, string where)
{
    import log_algebra.clock : LogClock;
    import std.algorithm.comparison : max;

    const built = node.log.generation ? node.log : LogRef(node.log.log, current.log.generation);
    sharedReading(current, LogReading(built, current.snapshot), where); // the log, and its generation
    const now = LogReading(current.log, current.snapshot, LogClock.init, current.growing, current.first);
    size_t first = current.first;
    LogReading[const(RecordNode)] seen; // as far as each node can have records, a node of many places asked once

    LogReading bound(const RecordNode n)
    {
        if (auto found = n in seen)
            return *found;
        LogReading result = now;
        final switch (n.kind)
        {
        case NodeKind.all:
            break;
        case NodeKind.numbers:
            result = sharedReading(n.frozen, now, where);
            first = max(first, result.first);
            break;
        case NodeKind.where:
        case NodeKind.range:
        case NodeKind.slice:
            result = bound(n.sources[0]);
            break;
        case NodeKind.minus:
            bound(n.sources[1]); // its sets are of this log too, and may have lost records
            result = bound(n.sources[0]);
            break;
        case NodeKind.and:
            const a = bound(n.sources[0]), b = bound(n.sources[1]);
            result = a.snapshot <= b.snapshot ? a : b;
            break;
        case NodeKind.or:
            const a = bound(n.sources[0]), b = bound(n.sources[1]);
            result = a.snapshot >= b.snapshot ? a : b;
            break;
        }
        return seen[n] = result;
    }

    auto reading = bound(node);
    reading.first = first;
    return reading;
}

//! @brief The caveats of the records of `node` read by `reading` (the reading the tree is run by): what each operation
//! of the tree would have put in its result had it been run at once over computed sets (operations.where, unite,
//! intersect, subtract): the caveats of its leaves, and the logs whose records of a leaf are gone from the head of the log
//! by `reading` (Caveats.losing). A `subtract` takes nothing from the records it subtracts, but their caveats. A leaf
//! asked as it is, or cut by a range or a slice alone, is judged the same: it is run now
//! @param reading - the reading the tree is run by (readingOf)
Caveats caveatsOf(const RecordNode node, in LogReading reading)
{
    auto judge = Judge(reading);
    return judge.used(node);
}

// The caveats of the nodes of a tree read by one reading, a node of many places judged once
private struct Judge
{
    LogReading reading;
    private Caveats[const(RecordNode)] _known;

    Caveats own(const RecordNode n)
    {
        if (auto found = n in _known)
            return *found;
        Caveats result;
        final switch (n.kind)
        {
        case NodeKind.all:
            result = Caveats.headless(reading);
            break;
        case NodeKind.numbers:
            result = n.caveats;
            break;
        case NodeKind.range:
            result = own(n.sources[0]).join(n.caveats);
            break;
        case NodeKind.slice:
            result = own(n.sources[0]); // a slice takes the caveats of its set as they are
            break;
        case NodeKind.where:
            result = used(n.sources[0]);
            break;
        case NodeKind.and:
        case NodeKind.or:
            result = used(n.sources[0]).join(used(n.sources[1]));
            break;
        case NodeKind.minus:
            result = used(n.sources[0]).join(own(n.sources[1]));
            break;
        }
        _known[n] = result;
        return result;
    }

    // The caveats of what is made of the records of `n`: its own, and its records gone by the reading
    Caveats used(const RecordNode n)
    {
        return own(n).join(gone(n, 0, ulong.max));
    }

    // Records of [from, to) of a set of numbers taken as it is, or cut, that are gone by the reading. Of the other
    // kinds none is: every record of the log is marked already, and what an operation read it was judged by
    private Caveats gone(const RecordNode n, ulong from, ulong to)
    {
        import std.algorithm.comparison : max, min;

        switch (n.kind)
        {
        case NodeKind.numbers:
            const below = min(to, reading.first); // the records gone are those below the first
            return from < below && !n.numbers.cut(from, below).empty ? Caveats.headless(reading) : Caveats.init;
        case NodeKind.range:
            return gone(n.sources[0], max(from, n.from), min(to, n.to));
        case NodeKind.slice:
            // Whatever the bounds over it: its positions move with every record gone
            return gone(n.sources[0], 0, ulong.max);
        default:
            return Caveats.init;
        }
    }
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.core_error : CoreErrorKind, CoreException;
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

@("RecordNode.since: the records of a set from a number on, not counted as built on it")
unittest
{
    const set = RecordNode.where(RecordNode.all(log1), word("a"));
    const one = RecordNode.since(set, 5), two = RecordNode.since(set, 9);
    assert(one.kind == NodeKind.range && one.from == 5 && one.to == ulong.max && one.sources[0] is set);
    assert(!set.shared_ && two.from == 9, "two tails of it: computed as if it had none");
}

@("RecordNode.copyOf: new nodes of the same records, built on by none; a node given another copied as that one")
unittest
{
    const all_ = RecordNode.all(log1), a = RecordNode.where(all_, word("a"));
    const kept = RecordNode.of(ComputedRecords(LogReading(log1, 10), RecordNumbers.of([1, 2, 3, 4]).cut(2, 4)));
    const tree = RecordNode.unite(RecordNode.intersect(a, kept), RecordNode.slice(a, 1, 2, true));
    assert(a.shared_);
    const copy = RecordNode.copyOf(tree);
    assert(copy !is tree && copy.kind == NodeKind.or && copy.depth == tree.depth && !copy.shared_);
    const copiedA = copy.sources[0].sources[0];
    assert(copiedA !is a && copiedA is copy.sources[1].sources[0], "a node of two places copied once");
    assert(copiedA.shared_ && copiedA.predicate == a.predicate);
    const leaf = copy.sources[0].sources[1];
    assert(leaf.numbers.array == [2, 3] && !leaf.numbers.isPart && leaf.frozen == kept.frozen);
    const slice = copy.sources[1];
    assert(slice.offset == 1 && slice.limit == 2 && slice.backward);
    const other = RecordNode.copyOf(tree, (const RecordNode n) => n is kept ? all_ : null);
    assert(other.sources[0].sources[1].kind == NodeKind.all, "kept given all instead");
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
    const first = RecordNode.slice(a, 0, 1);
    assert(!a.sliced && first.sliced);
    assert(RecordNode.where(first, word("b")).sliced && RecordNode.subtract(all_, first).sliced);
    assert(!RecordNode.subtract(all_, a).sliced);
}

@("mayGain: what is written later may be of every record, not of numbers found, nor before a record")
unittest
{
    const all_ = RecordNode.all(log1), a = RecordNode.where(all_, word("a"));
    const kept = RecordNode.of(ComputedRecords(LogReading(log1, 10), RecordNumbers.of([3])));
    assert(mayGain(all_, 10) && mayGain(a, 10) && !mayGain(kept, 10) && !mayGain(RecordNode.where(kept, word("a")), 10));
    assert(mayGain(RecordNode.unite(kept, a), 10), "either side");
    assert(!mayGain(RecordNode.intersect(kept, a), 10), "both sides");
    assert(mayGain(RecordNode.subtract(a, kept), 10) && !mayGain(RecordNode.subtract(kept, a), 10), "the first side");
    assert(mayGain(RecordNode.range(a, 5, ulong.max), 10) && mayGain(RecordNode.range(a, 100, 200), 10));
    assert(!mayGain(RecordNode.range(a, 0, 10), 10), "all of it is written already");
    // A set joined with itself again and again: each node asked about once
    RecordNode deep = RecordNode.all(log1);
    foreach (i; 0 .. 60)
        deep = RecordNode.intersect(deep, deep);
    assert(mayGain(deep, 10));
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
    const some = RecordNode.slice(cut, 2, 5);
    assert(some.kind == NodeKind.slice && some.offset == 2 && some.limit == 5 && !some.backward && some.log == log1);
    assert(RecordNode.slice(base, 0, 3, true).backward);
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

@("RecordNode.shared_: a node more than one node was built on")
unittest
{
    const base = RecordNode.all(log1);
    const one = RecordNode.where(base, word("a"));
    assert(!base.shared_ && !one.shared_);
    RecordNode.where(one, word("b"));
    assert(!one.shared_);
    RecordNode.slice(one, 0, 1);
    assert(one.shared_ && !base.shared_);
    const twice = RecordNode.where(base, word("c"));
    RecordNode.unite(twice, twice);
    assert(twice.shared_, "the two sides of one node");
}

@("RecordNode: whether it reads records, told without reading one")
unittest
{
    const all_ = RecordNode.all(log1);
    const set = RecordNode.of(ComputedRecords(LogReading(log1, 100), RecordNumbers.of([1, 2, 3])));
    const found = RecordNode.where(all_, word("a"));
    assert(!all_.reads && !set.reads && found.reads && !RecordNode.range(set, 0, 9).reads);
    assert(RecordNode.slice(found, 0, 5).reads && RecordNode.unite(set, found).reads);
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

@("readingOf: the log as it is read now; a tree that can have records of frozen sets alone, as far as those go")
unittest
{
    LogReading now = LogReading(log1, 100);
    const grown = RecordNode.where(RecordNode.all(log1), word("a"));
    size_t of(const RecordNode node) => readingOf(node, now, "x").snapshot;
    RecordNode frozen(size_t snapshot, LogRef log = log1)
    {
        return RecordNode.of(ComputedRecords(LogReading(log, snapshot), RecordNumbers.of([1])));
    }

    const early = frozen(40), late = frozen(60);
    assert(of(grown) == 100, "a tree of no frozen set: all there is now");
    assert(of(early) == 40 && of(RecordNode.where(early, word("a"))) == 40);
    assert(of(RecordNode.range(early, 0, 90)) == 40 && of(RecordNode.slice(early, 0, 1)) == 40);
    assert(of(RecordNode.unite(early, grown)) == 100 && of(RecordNode.unite(early, late)) == 60, "either side");
    assert(of(RecordNode.intersect(early, grown)) == 40 && of(RecordNode.intersect(late, early)) == 40, "both sides");
    assert(of(RecordNode.subtract(grown, early)) == 100 && of(RecordNode.subtract(early, grown)) == 40,
        "the first side: what a list lacks is not known to be less than the log");
    assert(of(frozen(200)) == 100, "not past what there is now");

    now.first = 30;
    assert(readingOf(RecordNode.unite(early, grown), now, "x").first == 30);
    auto e = collectException!CoreException(readingOf(grown, LogReading(LogRef(DocumentId(2), 1), 10), "unite"));
    assert(e !is null && e.error.kind == CoreErrorKind.badArgument && e.error.where == "unite");
    e = collectException!CoreException(readingOf(grown, LogReading(LogRef(DocumentId(1), 2), 10), "count"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
    // A set of the log read anew anywhere in the tree
    e = collectException!CoreException(readingOf(RecordNode.subtract(grown, early),
            LogReading(LogRef(DocumentId(1), 2), 100), "count"));
    assert(e !is null && e.error.kind == CoreErrorKind.logClosed);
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
    // What a `where` over a computed set puts in its result: its caveats and its records gone
    Set whereOf(const Set set) => Set(set.value, set.caveats.join(Caveats.losing(set.value, now)));

    RecordNode leaf(const Set set) => RecordNode.of(set.value, set.caveats);
    void same(const Set eager, const RecordNode node, string what)
    {
        assert(caveatsOf(node, readingOf(node, now, "test")) == eager.caveats, what);
    }

    const all_ = RecordNode.all(now.log);
    same(everything, all_, "every record: the head gone");
    same(whereOf(lost), RecordNode.where(leaf(lost), p), "where of a set with records gone");
    same(whereOf(some), RecordNode.where(leaf(some), p), "where of a set kept");
    same(whereOf(everything), RecordNode.where(all_, p), "where of every record");
    same(O.unite(some, other), RecordNode.unite(leaf(some), leaf(other)), "unite");
    same(O.intersect(some, other), RecordNode.intersect(leaf(some), leaf(other)), "intersect");
    same(O.intersect(some, everything), RecordNode.intersect(leaf(some), all_), "intersect with every record");
    same(O.subtract(some, other), RecordNode.subtract(leaf(some), leaf(other)), "subtract");
    same(O.subtract(other, some), RecordNode.subtract(leaf(other), leaf(some)), "subtract: the caveats of the subtracted");
    same(O.subtract(everything, some), RecordNode.subtract(all_, leaf(some)), "subtract from every record");
    same(O.after(lost, 4), RecordNode.range(leaf(lost), 5, ulong.max), "a range keeps the caveats of its set");
    same(O.slice(some, 1, 1), RecordNode.slice(leaf(some), 1, 1), "so does a slice");
    const marked = Caveats(null, false, [DocumentId(7)]);
    assert(caveatsOf(RecordNode.range(leaf(some), 0, 9, marked), now) == some.caveats.join(marked),
        "and those of the records of its bounds");
    const eager = O.unite(whereOf(some), O.subtract(other, whereOf(some)));
    same(eager, RecordNode.unite(RecordNode.where(leaf(some), p),
            RecordNode.subtract(leaf(other), RecordNode.where(leaf(some), p))), "a tree");

    // The one place it judges more than the operations: sets of an older reading, joined alone, are judged by the
    // reading they share (the head was there for it); the tree is judged by the reading it is run by, the log's now
    const old = Set(ComputedRecords(early, RecordNumbers.of([5, 6, 9])), Caveats.init);
    const node = RecordNode.unite(leaf(lost), leaf(old));
    assert(O.unite(lost, old).caveats.empty, "the operations: the head was there for both");
    assert(caveatsOf(node, readingOf(node, now, "test")).trimmed == [DocumentId(1)],
        "the tree: it is run now, and a leaf lost records");

    // A set asked as it is, or cut alone, lost its records too: no operation had to read it for that
    bool gone(const RecordNode n) => caveatsOf(n, readingOf(n, now, "test")).trimmed == [DocumentId(1)];
    assert(gone(leaf(lost)), "a set of numbers asked as it is");
    assert(gone(RecordNode.range(leaf(lost), 0, 6)), "a range that had a record gone");
    assert(gone(RecordNode.range(RecordNode.range(leaf(lost), 0, 6), 1, 9)), "a range of a range");
    assert(gone(RecordNode.slice(leaf(lost), 0, 1)), "a slice: its positions move");
    assert(gone(RecordNode.range(RecordNode.slice(leaf(lost), 1, 1), 4, 9)), "bounds over a slice don't hide it");
    assert(gone(RecordNode.where(RecordNode.range(leaf(lost), 0, 6), p)), "read by a where");
    assert(!gone(leaf(other)) && !gone(RecordNode.range(leaf(lost), 2, 6)), "none of them gone");
}
