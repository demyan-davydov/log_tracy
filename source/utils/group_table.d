//! GroupTable: how many of something there are in each group, by a 64-bit key, with the
//! first and the last of each group: a count by a value over millions of items. Its memory
//! is its own (malloc, not the GC: a table of a million groups would make every collection
//! scan it), taken on the first add, freed by its destructor; it is moved, never copied.
//! Tables of consecutive parts merge in order (merge), the first and the last staying
//! right; the groups shown are picked from it (select), not sorted all.
module utils.group_table;

//! One group of a GroupTable
struct Group
{
    ulong key;
    size_t count; // 0: an empty slot
    size_t first, last; // the first and the last item added
}

//! @brief The groups counted: add() items in increasing order, merge() tables of what comes
//! later. Not thread-safe
struct GroupTable
{
    private Group* _slots; // _capacity of them, a power of two; null until the first add
    private size_t _capacity;
    private size_t _length; // groups
    private size_t _items; // items added, over every group

    @disable this(this);

    ~this() nothrow @nogc
    {
        import core.stdc.stdlib : free;

        free(_slots);
    }

    //! @returns the groups
    size_t length() const pure nothrow @nogc @safe
    {
        return _length;
    }

    //! @returns the items counted, over every group
    size_t items() const pure nothrow @nogc @safe
    {
        return _items;
    }

    //! @returns the bytes it has taken: its slots, the free ones too
    size_t memoryBytes() const pure nothrow @nogc @safe
    {
        return _capacity * Group.sizeof;
    }

    //! @brief Counts the item `item` in the group `key`; items come in increasing order
    //! @returns true if it is the first item of the group
    bool add(ulong key, size_t item) nothrow @nogc
    {
        auto group = slotOf(key);
        const fresh = group.count++ == 0;
        if (fresh)
            group.first = item;
        group.last = item;
        ++_items;
        return fresh;
    }

    //! @brief Adds the groups of `later`, counted over items after the ones of this table
    //! @returns false once there are more than `maxGroups` groups (counted then all the same)
    bool merge(ref const GroupTable later, size_t maxGroups = size_t.max) nothrow @nogc
    {
        foreach (ref other; later.slots)
        {
            if (other.count == 0)
                continue;
            auto group = slotOf(other.key);
            if (group.count == 0)
                group.first = other.first;
            group.count += other.count;
            group.last = other.last;
        }
        _items += later._items;
        return _length <= maxGroups;
    }

    //! @returns the group `key`; null if there is none
    const(Group)* find(ulong key) const pure nothrow @nogc
    {
        if (_slots is null)
            return null;
        for (size_t at = indexOf(key);; at = (at + 1) & (_capacity - 1))
        {
            if (_slots[at].count == 0)
                return null;
            if (_slots[at].key == key)
                return &_slots[at];
        }
    }

    //! @returns at most `n` groups, those `before` puts first, in that order
    //! @param before - `before(a, b)`: true if `a` goes before `b`; a strict order
    Group[] select(size_t n, scope bool delegate(ref const Group a, ref const Group b) before) const
    {
        import std.algorithm.iteration : filter;
        import std.algorithm.sorting : SortOutput, topNCopy;

        auto chosen = new Group[n < _length ? n : _length];
        if (chosen.length)
            topNCopy!((ref const Group a, ref const Group b) => before(a, b))(slots.filter!(g => g.count > 0),
                chosen, SortOutput.yes);
        return chosen;
    }

    // The slots: empty ones too
    private const(Group)[] slots() const pure nothrow @nogc return
    {
        return _slots is null ? null : _slots[0 .. _capacity];
    }

    // The slot of `key`, made (empty) if there is none
    private Group* slotOf(ulong key) nothrow @nogc
    {
        if ((_length + 1) * 2 > _capacity)
            grow();
        size_t at = indexOf(key);
        while (_slots[at].count != 0 && _slots[at].key != key)
            at = (at + 1) & (_capacity - 1);
        if (_slots[at].count == 0)
        {
            _slots[at].key = key;
            ++_length;
        }
        return &_slots[at];
    }

    private size_t indexOf(ulong key) const pure nothrow @nogc
    {
        import utils.hash64 : finalMix;

        return cast(size_t) finalMix(key) & (_capacity - 1);
    }

    // Twice the slots (at least 64), the groups placed again
    private void grow() nothrow @nogc
    {
        import core.exception : onOutOfMemoryError;
        import core.stdc.stdlib : calloc, free;

        auto old = _slots[0 .. _capacity];
        _capacity = _capacity ? _capacity * 2 : 64;
        _slots = cast(Group*) calloc(_capacity, Group.sizeof);
        if (_slots is null)
            onOutOfMemoryError();
        foreach (ref group; old)
        {
            if (group.count == 0)
                continue;
            size_t at = indexOf(group.key);
            while (_slots[at].count != 0)
                at = (at + 1) & (_capacity - 1);
            _slots[at] = group;
        }
        free(old.ptr);
    }
}

version (unittest)
{
    // The most first; equal counts by their first item
    private bool most(ref const Group a, ref const Group b)
    {
        return a.count != b.count ? a.count > b.count : a.first < b.first;
    }

    private bool least(ref const Group a, ref const Group b)
    {
        return a.count != b.count ? a.count < b.count : a.first < b.first;
    }
}

@("GroupTable: counts each group with its first and last item")
unittest
{
    GroupTable table;
    assert(table.length == 0 && table.find(7) is null);
    foreach (item, key; [7UL, 3, 7, 0, 7, 3])
        table.add(key, item);
    assert(table.length == 3 && table.items == 6);
    assert(*table.find(7) == Group(7, 3, 0, 4));
    assert(*table.find(3) == Group(3, 2, 1, 5));
    assert(*table.find(0) == Group(0, 1, 3, 3), "the key 0 is a key like any other");
    assert(table.find(1) is null);
}

@("GroupTable: grows past its first slots, every group kept")
unittest
{
    GroupTable table;
    foreach (item; 0 .. 100_000)
        table.add(item % 30_000, item);
    assert(table.length == 30_000 && table.items == 100_000);
    foreach (key; 0 .. 30_000)
    {
        const group = table.find(key);
        assert(group !is null && group.first == key);
        assert(group.last == key + (key < 10_000 ? 90_000 : 60_000));
        assert(group.count == (key < 10_000 ? 4 : 3));
    }
}

@("GroupTable: tables of consecutive parts merge in order")
unittest
{
    GroupTable all, first, second;
    first.add(1, 0);
    first.add(2, 1);
    second.add(2, 2);
    second.add(3, 3);
    second.add(1, 4);
    assert(all.merge(first) && all.merge(second));
    assert(all.length == 3 && all.items == 5);
    assert(*all.find(1) == Group(1, 2, 0, 4));
    assert(*all.find(2) == Group(2, 2, 1, 2));
    assert(*all.find(3) == Group(3, 1, 3, 3));
}

@("GroupTable: a merge past the most groups allowed says so")
unittest
{
    GroupTable all, part;
    foreach (item; 0 .. 5)
        part.add(item, item);
    assert(all.merge(part, 5));
    GroupTable more;
    more.add(5, 5);
    assert(!all.merge(more, 5));
}

@("GroupTable: select picks the most or the least, equal counts by their first item")
unittest
{
    GroupTable table;
    // key: count, first: 10: 3 at 0, 20: 1 at 1, 30: 3 at 2, 40: 1 at 3, 50: 2 at 4
    foreach (item, key; [10UL, 20, 30, 40, 50, 10, 30, 50, 10, 30])
        table.add(key, item);
    import std.algorithm.iteration : map;
    import std.array : array;
    import std.functional : toDelegate;

    assert(table.select(3, toDelegate(&most)).map!(g => g.key).array == [10, 30, 50]);
    assert(table.select(2, toDelegate(&least)).map!(g => g.key).array == [20, 40]);
    assert(table.select(100, toDelegate(&most)).length == 5);
    assert(table.select(0, toDelegate(&most)).length == 0);
    GroupTable empty;
    assert(empty.select(5, toDelegate(&most)).length == 0);
}

@("GroupTable: adds and merges take nothing of the GC")
unittest
{
    import core.memory : GC;

    GroupTable all;
    const before = GC.allocatedInCurrentThread;
    foreach (part; 0 .. 4)
    {
        GroupTable block;
        foreach (item; part * 50_000 .. (part + 1) * 50_000)
            block.add(item % 70_000, item);
        all.merge(block);
    }
    assert(GC.allocatedInCurrentThread == before, "the GC was used");
    assert(all.length == 70_000 && all.items == 200_000);
}

@("GroupTable.add: true for the first item of a group")
unittest
{
    GroupTable table;
    assert(table.add(5, 0) && !table.add(5, 1) && table.add(6, 2));
}

@("GroupTable.memoryBytes: nothing taken before the first add; its slots after")
unittest
{
    GroupTable table;
    assert(table.memoryBytes == 0);
    table.add(1, 0);
    assert(table.memoryBytes == 64 * Group.sizeof);
    foreach (item; 0 .. 1000)
        table.add(item, item);
    assert(table.memoryBytes == 2048 * Group.sizeof, "1000 groups: 2048 slots, half of them free at most");
}
