//! KeptSets: the record sets a run keeps of the nodes of its trees (log_algebra/tree_cache), with the bytes they take
//! and the room they may take; those lent to sets that live on past them (snapshot()), and the oldest given way first
//! when what is asked now needs their room. It decides nothing of the engine: the cache does (TreeCache).
module log_algebra.kept_sets;

import log_algebra.computed_records : ComputedRecords;
import log_algebra.record_node : RecordNode;
import std.typecons : Rebindable;

//! The sets kept of nodes, in the order they were kept, and the bytes they take. Not thread-safe: the thread of the
//! run alone
struct KeptSets
{
    @disable this(this); // one per cache: a copy would part from it silently

    private ComputedRecords[const(RecordNode)] _sets;
    private size_t[const(RecordNode)] _keptAt; // the order the sets were kept in (keep): shed drops the first first
    private size_t _keeps;
    private size_t _bytes;
    private size_t _most = size_t.max; // the bytes the sets kept may take (allow)
    private bool[const(RecordNode)] _lent; // the sets whose numbers live on past the cache (lend)

    //! @brief From now on `more` bytes more than are held may be kept, at most: a set past them is not kept, unless
    //! told to keep it always
    void allow(size_t more) pure nothrow @nogc
    {
        _most = more > size_t.max - _bytes ? size_t.max : _bytes + more;
    }

    //! @returns the bytes of the sets kept
    size_t bytes() const pure nothrow @nogc => _bytes;

    //! @returns the set of `node`, if one is kept; null if none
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

    //! @brief Drops sets kept, those kept first first, but `spare` and those lent, until `want` bytes are given back
    //! or none is left to drop; then tells `dropped` of each, the sets and their bytes as they are after it
    //! @returns the bytes given back
    size_t shed(size_t want, const RecordNode spare, scope void delegate(const RecordNode) dropped)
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
        size_t freed, count;
        foreach (kept; byAge)
        {
            if (freed >= want)
                break;
            const node = kept.node.get;
            freed += _sets[node].bytes;
            _sets.remove(node);
            _keptAt.remove(node);
            ++count;
        }
        _bytes -= freed;
        foreach (kept; byAge[0 .. count])
            dropped(kept.node.get);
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

    //! @brief Keeps the set of `node`; past the room only if `always`
    //! @returns false if it was past the room and not kept
    bool keep(const RecordNode node, ComputedRecords set, bool always)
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
}
