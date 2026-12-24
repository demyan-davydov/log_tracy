//! What a tree of record sets (log_algebra/record_node) is when it is run on a reading of its log: the reading it is
//! run by (readingOf: as far as it can have records, from the first record none of its sets lost), the caveats of its
//! records (caveatsOf: what each operation would have put in its result had it been run at once over computed sets),
//! whether records written later may be of it (mayGain), and whether what is in them chooses it (readsRecords).
//! A node of many places is asked about once.
module log_algebra.node_reading;

import log_algebra.caveats : Caveats;
import log_algebra.log_ref : LogReading, LogRef, sharedReading;
import log_algebra.record_node : NodeKind, RecordNode;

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

//! @returns true if a condition chooses the records of the set `node`: by their texts, which are others once the log is
//!   decoded another way (LogSource.decoding). False for numbers found already and for what is cut of them or of the
//!   whole log
bool readsRecords(const RecordNode node)
{
    bool[const(RecordNode)] seen; // a node of many places asked about once

    bool reads(const RecordNode n)
    {
        if (n in seen)
            return false;
        seen[n] = true;
        if (n.kind == NodeKind.where)
            return true;
        foreach (source; n.sources)
            if (reads(source))
                return true;
        return false;
    }

    return reads(node);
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
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.numbers : RecordNumbers;
    import log_algebra.predicate : Predicate;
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

@("readsRecords: a set chosen by a condition, wherever it is in the tree; not every record, numbers, nor their cuts")
unittest
{
    const all_ = RecordNode.all(log1), a = RecordNode.where(all_, word("a"));
    const kept = RecordNode.of(ComputedRecords(LogReading(log1, 10), RecordNumbers.of([1, 2])));
    assert(readsRecords(a) && readsRecords(RecordNode.range(a, 0, 5)) && readsRecords(RecordNode.where(kept, word("a"))));
    assert(readsRecords(RecordNode.subtract(all_, a)), "of what is taken away too");
    assert(!readsRecords(all_) && !readsRecords(kept) && !readsRecords(RecordNode.unite(kept, RecordNode.range(all_, 0, 5))));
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
    assert(of(RecordNode.range(early, 0, 90)) == 40 && of(RecordNode.sliceByCount(early, 0, 1)) == 40);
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
    same(O.sliceByCount(some, 1, 1), RecordNode.sliceByCount(leaf(some), 1, 1), "so does a slice");
    const marked = Caveats(trimmed: [DocumentId(7)]);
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
    assert(gone(RecordNode.sliceByCount(leaf(lost), 0, 1)), "a slice: its positions move");
    assert(gone(RecordNode.range(RecordNode.sliceByCount(leaf(lost), 1, 1), 4, 9)),
        "bounds over a slice don't hide it");
    assert(gone(RecordNode.where(RecordNode.range(leaf(lost), 0, 6), p)), "read by a where");
    assert(!gone(leaf(other)) && !gone(RecordNode.range(leaf(lost), 2, 6)), "none of them gone");
}
