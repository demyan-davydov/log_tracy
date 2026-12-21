//! RecordHolds: the offsets of a log its readers hold (RecordHold of domain/index/record_store),
//! each with how many holds it has: the lowest one bounds a trim. A multiset kept as (offset,
//! count) pairs, its lowest found by a walk: the holds are few (a save, the leases of a reader or
//! two). Thread-safe by a mutex of its own: a hold is let go on any thread, also once the holder of
//! the store is gone.
module domain.index.record_holds;

import core.sync.mutex : Mutex;

//! The offsets held
final class RecordHolds
{
    //! An offset held and by how many holds
    private static struct Kept
    {
        size_t offset;
        size_t count;
    }

    private Kept[] _kept;
    private Mutex _lock;

    this()
    {
        _lock = new Mutex;
    }

    //! `offset` is held once more
    void add(size_t offset) nothrow
    {
        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        foreach (ref k; _kept)
            if (k.offset == offset)
            {
                ++k.count;
                return;
            }
        _kept ~= Kept(offset, 1);
    }

    //! `offset`, held already, is held once more (a copy of a hold): never allocates
    void addAgain(size_t offset) nothrow @nogc
    {
        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        foreach (ref k; _kept)
            if (k.offset == offset)
            {
                ++k.count;
                return;
            }
        assert(false, "a copy of a hold of an offset not held");
    }

    //! A hold of `offset` is let go: once none is left, it is not held
    void remove(size_t offset) nothrow @nogc
    {
        _lock.lock_nothrow();
        scope (exit)
            _lock.unlock_nothrow();
        foreach (i, ref k; _kept)
            if (k.offset == offset)
            {
                if (--k.count == 0)
                {
                    _kept[i] = _kept[$ - 1];
                    _kept = _kept[0 .. $ - 1];
                }
                return;
            }
        assert(false, "let go more often than held");
    }

    //! The lowest offset held, size_t.max if none
    size_t lowest() const nothrow @nogc
    {
        auto lock = cast(Mutex) _lock;
        lock.lock_nothrow();
        scope (exit)
            lock.unlock_nothrow();
        size_t low = size_t.max;
        foreach (k; _kept)
            if (k.offset < low)
                low = k.offset;
        return low;
    }
}

@("RecordHolds: the lowest of the offsets held; none: size_t.max")
unittest
{
    auto holds = new RecordHolds;
    assert(holds.lowest == size_t.max);
    holds.add(30);
    holds.add(10);
    holds.add(20);
    assert(holds.lowest == 10);
    holds.remove(10);
    assert(holds.lowest == 20);
    holds.remove(20);
    holds.remove(30);
    assert(holds.lowest == size_t.max);
}

@("RecordHolds: holds of one offset, added apart or again, keep it till the last goes")
unittest
{
    auto holds = new RecordHolds;
    holds.add(10);
    holds.add(10); // another reader of the same start
    holds.addAgain(10); // a copy of a hold
    holds.add(20);
    holds.remove(10);
    holds.remove(10);
    assert(holds.lowest == 10, "one hold of it is left");
    holds.remove(10);
    assert(holds.lowest == 20);
}
