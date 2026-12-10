//! What a run has computed of the record sets of its trees (TreeCache), kept for the questions it asks next, and
//! what the cache decides by: which set is computed whole (wantsWhole), which had no room (noRoom), which node left in
//! trees was asked about too often (askedPast). The engine (log_algebra/node_scan) notes what it found and asks these;
//! a source of sets (log_algebra/log_source) passes the cache along without the engine.
module log_algebra.tree_cache;

import log_algebra.computed_records : ComputedRecords;
import log_algebra.record_node : RecordNode;

//! The sets a run has computed of the nodes of its trees, so that none computed whole is computed again, and how
//! many records each shared node left in a tree was asked about. Of one reading of each log: an evaluation's. Not
//! thread-safe: the thread of the run alone
final class TreeCache
{
    private ComputedRecords[const(RecordNode)] _sets;
    private bool[const(RecordNode)] _cut; // asked for a part of: computed whole when asked again
    // found past the room, or built on such too many times over: not computed whole for the cache again. The count
    // of such sets lying one on another, itself among them
    private uint[const(RecordNode)] _big;
    private size_t[const(RecordNode)] _asked; // the records a node left in trees was asked about so far
    private size_t _bytes;
    private size_t _most = size_t.max; // the bytes the sets kept may take (allow)

    private bool _tail;
    private bool[const(RecordNode)] _lent; // the sets whose numbers live on past the cache (lend)

    //! @returns a cache for one run over the records written since a wait (RecordNode.since): a set built on
    //! twice stays in the tree, read over those records alone, not computed whole for them
    static TreeCache ofTail()
    {
        auto cache = new TreeCache;
        cache._tail = true;
        return cache;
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
    //! @returns their bytes the first time; 0 after it, and for a set not kept here
    size_t lend(const RecordNode node)
    {
        auto set = node in _sets;
        if (set is null || node in _lent)
            return 0;
        _lent[node] = true;
        return set.numbers.bytes;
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

    //! @brief Drops sets kept, in no order, but `spare` and those lent, until `want` bytes are given back or none is
    //! left to drop: what is kept is only for asking again, and it gives way to what is asked now
    //! @returns the bytes given back
    size_t shed(size_t want, const RecordNode spare)
    {
        size_t freed;
        const(RecordNode)[] dropped;
        foreach (node, ref set; _sets)
        {
            if (freed >= want)
                break;
            if (node is spare || node in _lent)
                continue;
            freed += set.bytes;
            dropped ~= node;
        }
        foreach (node; dropped)
            _sets.remove(node);
        _bytes -= freed;
        return freed;
    }

    //! @returns how many numbers a set may have and still be kept; size_t.max: any
    size_t fits() const pure nothrow @nogc
    {
        if (_most == size_t.max)
            return size_t.max;
        const free = _most > _bytes ? _most - _bytes : 0;
        return free > ComputedRecords.sizeof ? (free - ComputedRecords.sizeof) / uint.sizeof : 0;
    }

    //! @brief Keeps the set of `node`; past the room only if `always`. One not kept is noted as of no room, `over`
    //! (noteNoRoom)
    void keep(const RecordNode node, ComputedRecords set, bool always, uint over)
    {
        if (node in _sets)
            return;
        if (!always && _most != size_t.max && set.bytes > (_most > _bytes ? _most - _bytes : 0))
        {
            _big[node] = over;
            return;
        }
        _sets[node] = set;
        _bytes += set.bytes;
    }

    //! @returns whether the set of `node` is computed whole when a part of it is asked for: a node built on more than
    //!   once, or asked for a part of before (noteCut), unless it had no room (noteNoRoom)
    bool wantsWhole(const RecordNode node) const
    {
        return (node.shared_ || (node in _cut) !is null) && (node in _big) is null;
    }

    //! @brief Notes that a part of the set of `node` was asked for: asked again, it is computed whole (wantsWhole)
    void noteCut(const RecordNode node)
    {
        _cut[node] = true;
    }

    //! @brief Notes that the set of `node` has no room in the cache: it is not computed whole for it again
    //! @param over - how many sets of no room lie one on another in it, itself among them
    void noteNoRoom(const RecordNode node, uint over)
    {
        _big[node] = over;
    }

    //! @returns how many sets of no room lie one on another in the set of `node`, itself among them; 0 if it had room
    uint noRoom(const RecordNode node) const => _big.get(node, 0);

    //! @returns whether the cache is for the records written since a wait (ofTail): no shared set computed whole
    bool tail() const pure nothrow @nogc => _tail;

    //! @brief Notes that a tree asks for `records` records of `node`, left in trees, unless the trees have asked
    //! of it more than `few` with them
    //! @returns true if they have: `node` is computed apart then, nothing noted
    bool askedPast(const RecordNode node, size_t records, size_t few)
    {
        const before = _asked.get(node, 0);
        if (before + records > few)
            return true;
        _asked[node] = before + records;
        return false;
    }
}
