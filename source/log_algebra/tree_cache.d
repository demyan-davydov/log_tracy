//! What a run has computed of the record sets of its trees (TreeCache), kept for the questions it asks next; what the
//! cache decides by: which set is computed whole (wantsWhole), which had no room (noRoomDepth), which node left in
//! trees was asked about too often (chargeAsked); and how many nodes are built on each node (NodeUses), counted by the
//! program as it makes its values (log_script) or by the cache from the trees asked. The engine (log_algebra/node_scan)
//! notes what it found and asks these, package-wide; a source of sets (log_algebra/log_source) passes the cache along.
module log_algebra.tree_cache;

import log_algebra.computed_records : ComputedRecords;
import log_algebra.record_node : RecordNode;
import std.typecons : Rebindable;

//! The sets a run has computed of the nodes of its trees, so that none computed whole is computed again, and how
//! many records each shared node left in a tree was asked about. Of one reading of each log: an evaluation's. Not
//! thread-safe: the thread of the run alone
final class TreeCache
{
    private ComputedRecords[const(RecordNode)] _sets;
    private size_t[const(RecordNode)] _keptAt; // the order the sets were kept in (keep): shed drops the first first
    private size_t _keeps;
    private bool[const(RecordNode)] _cut; // asked for a part of: computed whole when asked again
    // found past the room, or built on such too many times over: not computed whole for the cache again. The count
    // of such sets lying one on another, itself among them
    private uint[const(RecordNode)] _noRoomDepth;
    private size_t[const(RecordNode)] _asked; // the records a node left in trees was asked about so far
    private bool[const(RecordNode)] _shedOnce; // given way once (shed): given way again, of no room
    private size_t _bytes;
    private size_t _most = size_t.max; // the bytes the sets kept may take (allow)

    private bool _tail;
    private bool[const(RecordNode)] _lent; // the sets whose numbers live on past the cache (lend)
    private NodeUses _uses;
    private bool _countsQuestions; // the uses are the cache's own: each tree asked is counted (noteAsked)

    //! @brief A cache with uses of its own: each tree asked is counted in them (noteAsked). For questions of no
    //! program: a node two trees asked are built on is shared
    this()
    {
        _countsQuestions = true;
        _uses = new NodeUses;
    }

    //! @brief A cache of a program: the trees asked are not counted, the program counts its values as it makes them
    //! (log_script): a tree it asks of that is no value is counted by it before
    //! @param uses - how many nodes each node of the trees of the program is built on
    this(NodeUses uses)
    in (uses !is null)
    {
        _uses = uses;
    }

    //! @returns a cache of a program for one run over the records written since a wait (a range from there:
    //! script_wait): a set built on twice stays in the tree, read over those records alone, not computed whole for them
    static TreeCache ofTail(NodeUses uses)
    {
        auto cache = new TreeCache(uses);
        cache._tail = true;
        return cache;
    }

    //! @returns how many nodes each node of the trees is built on (NodeUses)
    const(NodeUses) uses() const pure nothrow @nogc => _uses;

    //! @brief Notes that the tree of `root` is asked about: counted in the uses if they are the cache's own; those
    //! of a program are counted as it makes its values
    package void noteAsked(const RecordNode root)
    {
        if (_countsQuestions)
            _uses.count(root);
    }

    //! @brief From now on the cache takes `more` bytes more than it holds, at most: a set past them is not kept,
    //! unless it is the one runNode was asked for whole
    void allow(size_t more) pure nothrow @nogc
    {
        _most = more > size_t.max - _bytes ? size_t.max : _bytes + more;
    }

    //! @returns the bytes of the sets kept
    size_t bytes() const pure nothrow @nogc => _bytes;

    //! @returns the set of `node`, all of it, if one was computed; null if none
    const(ComputedRecords)* of(const RecordNode node) const => node in _sets;

    //! @brief Notes that the numbers of the set of `node` are taken for a set that lives on past the cache
    //! @returns the bytes of the set the first time (as bytes and sheddable count them); 0 after it, and for a set
    //!   not kept here
    size_t lend(const RecordNode node)
    {
        auto set = node in _sets;
        if (set is null || node in _lent)
            return 0;
        _lent[node] = true;
        return set.bytes;
    }

    //! @returns the bytes of the sets kept that shed may drop: all but those lent
    size_t sheddable() const
    {
        size_t lent;
        foreach (node, _; _lent)
            if (auto set = node in _sets)
                lent += set.bytes;
        return _bytes - lent;
    }

    //! @brief Drops sets kept, those kept first first (those of the question now last), but `spare` and those lent, until `want` bytes are given back or none is
    //! left to drop: what is kept is only for asking again, and it gives way to what is asked now. A set dropped once
    //! is computed whole again when asked; dropped a second time it is of no room, depth 1 unless noted before (what
    //! lies under it is not known here: a tree it stays in binds those under it, and finds them): two sets that fit
    //! one at a time would be computed whole by turns, the log read again at each question
    //! @returns the bytes given back
    size_t shed(size_t want, const RecordNode spare)
    {
        import std.algorithm.sorting : sort;

        static struct Kept
        {
            size_t at; // the order it was kept in
            Rebindable!(const RecordNode) node;
        }

        Kept[] byAge;
        foreach (node, _; _sets)
            if (node !is spare && node !in _lent)
                byAge ~= Kept(_keptAt[node], Rebindable!(const RecordNode)(node));
        byAge.sort!((a, b) => a.at < b.at);
        size_t freed;
        const(RecordNode)[] dropped;
        foreach (kept; byAge)
        {
            if (freed >= want)
                break;
            const node = kept.node.get;
            freed += _sets[node].bytes;
            dropped ~= node;
        }
        foreach (node; dropped)
        {
            _sets.remove(node);
            _keptAt.remove(node);
            if (node !in _shedOnce)
                _shedOnce[node] = true;
            else if (node !in _noRoomDepth)
                _noRoomDepth[node] = 1;
        }
        _bytes -= freed;
        return freed;
    }

    //! @returns how many numbers a set may have and still be kept; size_t.max: any
    package size_t fits() const pure nothrow @nogc
    {
        if (_most == size_t.max)
            return size_t.max;
        const free = _most > _bytes ? _most - _bytes : 0;
        return free > ComputedRecords.sizeof ? (free - ComputedRecords.sizeof) / uint.sizeof : 0;
    }

    //! @brief Keeps the set of `node`; past the room only if `always`
    //! @returns false if it was past the room and not kept
    package bool keep(const RecordNode node, ComputedRecords set, bool always)
    {
        if (node in _sets)
            return true;
        if (!always && _most != size_t.max && set.bytes > (_most > _bytes ? _most - _bytes : 0))
            return false;
        _sets[node] = set;
        _keptAt[node] = _keeps++;
        _bytes += set.bytes;
        return true;
    }

    //! @returns whether the set of `node` is computed whole when a part of it is asked for: a node built on more than
    //!   once (uses), or asked for a part of before (noteCut), unless it had no room (noteNoRoom)
    package bool wantsWhole(const RecordNode node) const
    {
        return (_uses.builtOnTwice(node) || (node in _cut) !is null) && (node in _noRoomDepth) is null;
    }

    //! @brief Notes that a part of the set of `node` was asked for: asked again, it is computed whole (wantsWhole)
    package void noteCut(const RecordNode node)
    {
        _cut[node] = true;
    }

    //! @brief Notes that the set of `node` has no room in the cache: it is not computed whole for it again
    //! @param depth - how many sets of no room lie one on another in it, itself among them (noRoomDepth)
    package void noteNoRoom(const RecordNode node, uint depth)
    {
        _noRoomDepth[node] = depth;
    }

    //! @returns how many sets of no room lie one on another in the set of `node`, itself among them; 0 if it had
    //!   room and was not given way twice (shed)
    package uint noRoomDepth(const RecordNode node) const => _noRoomDepth.get(node, 0);

    //! @returns whether the cache is for the records written since a wait (ofTail): no shared set computed whole
    package bool tail() const pure nothrow @nogc => _tail;

    //! @brief Charges `node`, left in trees, with `records` records a tree asks of it, if the trees ask no more than
    //! `few` of it in all with them
    //! @returns false if they would ask more, nothing charged: `node` is to be computed apart then
    package bool chargeAsked(const RecordNode node, size_t records, size_t few)
    {
        const before = _asked.get(node, 0);
        if (before + records > few)
            return false;
        _asked[node] = before + records;
        return true;
    }
}

//! How many nodes were built on each node of the trees of a run, each edge counted once: a node built on twice is
//! computed once for them all (TreeCache.wantsWhole, log_algebra/node_scan). Of a program: every set it made a value
//! of (log_script), so a node two of its values are built on is shared before either is asked. Not thread-safe: the
//! thread of the run alone
final class NodeUses
{
    private uint[const(RecordNode)] _uses;
    private bool[const(RecordNode)] _seen; // whose sources are counted

    //! @brief Counts the edges of the tree of `root` not counted yet: a node seen before is not gone into again, so a
    //! tree counted twice, or a tree on a value counted already, counts each edge once
    void count(const RecordNode root)
    {
        if (root in _seen)
            return;
        _seen[root] = true;
        foreach (source; root.sources)
        {
            ++_uses[source];
            count(source);
        }
    }

    //! @returns whether more than one node counted was built on `node`
    bool builtOnTwice(const RecordNode node) const => _uses.get(node, 0) > 1;
}

version (unittest)
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogRef;
    import log_algebra.predicate : Predicate;

    private Predicate has(string text)
    {
        import utils.portable_regex : PortableRegex;

        return Predicate.matching(null, PortableRegex.parse(text, ""));
    }

    private enum log1 = LogRef(DocumentId(1), 1);
}

@("NodeUses: two sets made on one node share it; a chain of them shares none")
unittest
{
    auto uses = new NodeUses;
    const all = RecordNode.all(log1), s = RecordNode.where(all, has("a"));
    const t = RecordNode.where(s, has("b"));
    uses.count(s);
    uses.count(t);
    assert(!uses.builtOnTwice(s) && !uses.builtOnTwice(all), "a chain: each built on once");
    uses.count(RecordNode.where(s, has("c")));
    assert(uses.builtOnTwice(s), "two sets on it");
}

@("NodeUses: a tree counted again, or a value counted again, adds nothing")
unittest
{
    auto uses = new NodeUses;
    const s = RecordNode.where(RecordNode.all(log1), has("a"));
    const t = RecordNode.where(s, has("b"));
    foreach (_; 0 .. 3)
        uses.count(t);
    uses.count(s);
    assert(!uses.builtOnTwice(s));
}

@("NodeUses: a node under a step that is no value is counted all the same: slice(where(s)) and where(s) share s")
unittest
{
    auto uses = new NodeUses;
    const s = RecordNode.where(RecordNode.all(log1), has("a"));
    uses.count(s);
    uses.count(RecordNode.slice(RecordNode.where(s, has("b")), 0, 5));
    assert(!uses.builtOnTwice(s));
    uses.count(RecordNode.where(s, has("c")));
    assert(uses.builtOnTwice(s));
}

@("NodeUses: a node two sides of one tree are built on is shared in it")
unittest
{
    auto uses = new NodeUses;
    const all = RecordNode.all(log1), a = RecordNode.where(all, has("a"));
    const tree = RecordNode.unite(RecordNode.intersect(a, RecordNode.where(all, has("b"))),
        RecordNode.intersect(a, RecordNode.where(all, has("c"))));
    uses.count(tree);
    assert(uses.builtOnTwice(a) && uses.builtOnTwice(all));
}

@("TreeCache.shed: the sets kept first give way first, those of the question now last")
unittest
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;

    auto cache = new TreeCache;
    const all = RecordNode.all(log1);
    const set = ComputedRecords(LogReading(log1, 100), RecordNumbers.of([1, 2, 3]));
    const(RecordNode)[] nodes;
    foreach (i; 0 .. 20)
    {
        nodes ~= RecordNode.where(all, has("n" ~ cast(char)('a' + i)));
        cache.keep(nodes[$ - 1], set, true);
    }
    assert(cache.shed(2 * set.bytes, null) == 2 * set.bytes);
    assert(cache.of(nodes[0]) is null && cache.of(nodes[1]) is null, "the two kept first");
    foreach (node; nodes[2 .. $])
        assert(cache.of(node) !is null);
}

@("TreeCache.shed: a set given way once is computed whole again; given way twice, of no room from then on")
unittest
{
    import log_algebra.computed_records : ComputedRecords;
    import log_algebra.log_ref : LogReading;
    import log_algebra.numbers : RecordNumbers;

    auto uses = new NodeUses;
    const all = RecordNode.all(log1);
    const a = RecordNode.where(all, has("a")), b = RecordNode.where(all, has("b")), c = RecordNode.where(all, has("c"));
    foreach (on; [a, a, b, b, c, c])
        uses.count(RecordNode.where(on, has("x"))); // two on each: shared
    auto cache = new TreeCache(uses);
    const set = ComputedRecords(LogReading(log1, 100), RecordNumbers.of([1, 2, 3]));
    foreach (node; [a, b, c])
        cache.keep(node, set, true);
    assert(cache.lend(c) == set.bytes, "the bytes it holds, as sheddable counts them");
    assert(cache.sheddable == set.bytes * 2, "all but the one lent");
    assert(cache.shed(size_t.max, b) == set.bytes);
    assert(cache.of(a) is null && cache.noRoomDepth(a) == 0 && cache.wantsWhole(a),
        "a given way once, for a bigger set: computed whole when asked again");
    assert(cache.of(b) !is null && cache.of(c) !is null, "the one spared, the one lent");
    cache.keep(a, set, true); // computed whole again
    assert(cache.shed(size_t.max, a) == set.bytes && cache.of(b) is null);
    cache.keep(b, set, true);
    assert(cache.shed(size_t.max, b) == set.bytes && cache.of(a) is null);
    assert(cache.noRoomDepth(a) > 0 && !cache.wantsWhole(a),
        "given way twice: two sets fit one at a time, a stays in the trees, not computed whole by turns");
    assert(cache.wantsWhole(b), "the one kept last stays kept");
}
