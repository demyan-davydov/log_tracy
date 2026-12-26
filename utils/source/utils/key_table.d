//! KeyTable: the keys of groups or blocks of the record sets, the values of a block of records, exactly: a key is its bytes
//! (whoever adds it writes them), its hash only picks a place, two keys are one when their
//! bytes are (docs/stories/record-sets.md, section 16). Each key gets a number, in the order
//! keys come, and keeps how many items were added to it, the first and the last. Tables of
//! consecutive parts merge in order (merge), giving the numbers of the later one in this one.
//! Its memory is its own (malloc, not the GC: a table of millions of keys would make every
//! collection scan it), freed by its destructor; it is moved, never copied.
module utils.key_table;

static import utils.hash64;
import utils.hash64 : KeyHash;

//! @brief The keys added, exactly, by their bytes; each a number from 0 in the order they came.
//! Items are added in increasing order and later tables merged in order, else the first and
//! the last items of a key are not those (the numbers and the counts still hold: marks of
//! the same records by other filters can fill one table one after another). Not thread-safe
//! @param hash - the hash of the bytes of a key: where it is looked for (a test gives one hash
//!   to every key: the bytes still tell them apart)
struct KeyTable(alias hash = utils.hash64.hashOf)
{
    // A key: where its bytes are, its hash, and its items. The items are numbers of records:
    // a uint holds them and their count (32 bytes a key, not 48: millions of keys are a case)
    package static struct Entry
    {
        const(ubyte)* bytes;
        KeyHash hash;
        uint length;
        uint count, first, last;
    }

    private enum size_t firstPlaces = 64, firstEntries = 64; // room taken at the first key, doubled after
    private uint* _slots; // the number of a key plus 1 at its place; 0: none. _capacity of them, a power of two
    private size_t _capacity;
    private Entry* _entries; // by number
    private size_t _length, _room;
    private size_t _items;
    private ByteArena _arena; // the bytes of the keys

    @disable this(this);

    ~this() nothrow @nogc
    {
        import core.stdc.stdlib : free;

        free(_slots);
        free(_entries);
    }

    //! @returns how many keys there are
    size_t length() const pure nothrow @nogc @safe
    {
        return _length;
    }

    //! @returns the items added, over every key
    size_t items() const pure nothrow @nogc @safe
    {
        return _items;
    }

    //! @returns the bytes it has taken: its places, its keys (their room too) and the blocks of their bytes
    size_t memoryBytes() const pure nothrow @nogc @safe
    {
        return _capacity * uint.sizeof + _room * Entry.sizeof + _arena.memoryBytes;
    }

    //! @returns the number of the key of `bytes`, `item` counted in it; `fresh` true if the key is
    //!   new. Items come in increasing order
    uint add(scope const(ubyte)[] bytes, size_t item, out bool fresh) nothrow @nogc
    in (item <= uint.max, "an item is a number of a record")
    {
        const id = numberOf(hash(bytes), bytes, fresh);
        auto entry = &_entries[id];
        if (fresh)
            entry.first = cast(uint) item;
        ++entry.count;
        entry.last = cast(uint) item;
        ++_items;
        return id;
    }

    //! @brief One more item of the key `id` the table has: `add` of its bytes without looking for them, for a caller that
    //! knows it is that key again
    void addTo(uint id, size_t item) pure nothrow @nogc
    in (id < _length && item <= uint.max)
    {
        auto entry = &_entries[id];
        ++entry.count;
        entry.last = cast(uint) item;
        ++_items;
    }

    //! @brief Adds the keys of `later`, counted over items after the ones of this table
    //! @param map - its length that of `later`: the number in this table of each key of `later`
    void merge(ref const KeyTable later, uint[] map) nothrow @nogc
    in (map.length == later.length)
    {
        foreach (id; 0 .. later._length)
        {
            const other = later._entries[id];
            bool fresh;
            const mine = numberOf(other.hash, other.bytes[0 .. other.length], fresh);
            auto entry = &_entries[mine];
            if (fresh)
                entry.first = other.first;
            entry.count += other.count;
            entry.last = other.last;
            map[id] = mine;
        }
        _items += later._items;
    }

    //! @returns true and in `id` the number of the key of `bytes`, if the table has it; nothing added. A table no
    //!   longer added to may be looked into from many threads at once
    bool find(scope const(ubyte)[] bytes, out uint id) const nothrow @nogc
    {
        if (_length == 0)
            return false;
        const h = hash(bytes);
        for (size_t at = placeOf(h);; at = (at + 1) & (_capacity - 1))
        {
            const taken = _slots[at];
            if (taken == 0)
                return false;
            const entry = &_entries[taken - 1];
            if (entry.hash == h && entry.bytes[0 .. entry.length] == bytes)
            {
                id = taken - 1;
                return true;
            }
        }
    }

    //! @returns how many items the key `id` has
    size_t count(uint id) const pure nothrow @nogc
    {
        return _entries[id].count;
    }

    //! @returns its first item
    size_t first(uint id) const pure nothrow @nogc
    {
        return _entries[id].first;
    }

    //! @returns its last item
    size_t last(uint id) const pure nothrow @nogc
    {
        return _entries[id].last;
    }

    //! @returns the bytes of the key `id`; valid while the table is
    const(ubyte)[] bytes(uint id) const pure nothrow @nogc return
    {
        return _entries[id].bytes[0 .. _entries[id].length];
    }

    // The number of the key of `bytes` with the hash `h`; a new one, its bytes copied, if none
    private uint numberOf(KeyHash h, scope const(ubyte)[] bytes, out bool fresh) nothrow @nogc
    in (bytes.length <= uint.max, "a key of 4 GB")
    {
        if ((_length + 1) * 2 > _capacity)
            grow();
        for (size_t at = placeOf(h);; at = (at + 1) & (_capacity - 1))
        {
            const taken = _slots[at];
            if (taken == 0)
            {
                fresh = true;
                const id = cast(uint) _length;
                append(Entry(_arena.copy(bytes), h, cast(uint) bytes.length));
                _slots[at] = id + 1;
                return id;
            }
            const entry = &_entries[taken - 1];
            if (entry.hash == h && entry.bytes[0 .. entry.length] == bytes) // the hash only picks the place
                return taken - 1;
        }
    }

    private size_t placeOf(KeyHash h) const pure nothrow @nogc
    {
        import utils.hash64 : finalMix;

        return cast(size_t) finalMix(h) & (_capacity - 1);
    }

    private void append(Entry entry) nothrow @nogc
    {
        import core.exception : onOutOfMemoryError;
        import core.stdc.stdlib : realloc;

        assert(_length < uint.max, "more keys than a key number holds: more than the records of a log");
        if (_length == _room)
        {
            _room = _room ? _room * 2 : firstEntries;
            auto grown = cast(Entry*) realloc(_entries, _room * Entry.sizeof);
            if (grown is null)
                onOutOfMemoryError();
            _entries = grown;
        }
        _entries[_length++] = entry;
    }

    // Twice the places (at least firstPlaces), the keys placed again
    private void grow() nothrow @nogc
    {
        import core.exception : onOutOfMemoryError;
        import core.stdc.stdlib : calloc, free;

        free(_slots);
        _capacity = _capacity ? _capacity * 2 : firstPlaces;
        _slots = cast(uint*) calloc(_capacity, uint.sizeof);
        if (_slots is null)
            onOutOfMemoryError();
        foreach (id; 0 .. _length)
        {
            size_t at = placeOf(_entries[id].hash);
            while (_slots[at] != 0)
                at = (at + 1) & (_capacity - 1);
            _slots[at] = cast(uint)(id + 1);
        }
    }
}

// Bytes kept for as long as the arena is: in blocks of malloc, written once, freed together
private struct ByteArena
{
    private enum size_t blockSize = 64 * 1024;

    private ubyte*[] _blocks; // malloc'd, as is this array (of _room pointers)
    private size_t _room;
    private size_t _used; // of the last block, if it is a shared one
    private bool _lastShared;
    private size_t _taken; // bytes of its blocks and of their list

    @disable this(this);

    // The bytes it has taken
    size_t memoryBytes() const pure nothrow @nogc @safe
    {
        return _taken;
    }

    ~this() nothrow @nogc
    {
        import core.stdc.stdlib : free;

        foreach (block; _blocks)
            free(block);
        free(_blocks.ptr);
    }

    // A copy of `bytes`, never moved; null for none
    const(ubyte)* copy(scope const(ubyte)[] bytes) nothrow @nogc
    {
        import core.stdc.string : memcpy;

        if (bytes.length == 0)
            return null;
        ubyte* place;
        if (bytes.length > blockSize / 4) // a long key a block of its own: the shared block not wasted
            place = newBlock(bytes.length, false);
        else
        {
            if (!_lastShared || _used + bytes.length > blockSize)
            {
                newBlock(blockSize, true);
                _used = 0;
            }
            place = _blocks[$ - 1] + _used;
            _used += bytes.length;
        }
        memcpy(place, bytes.ptr, bytes.length);
        return place;
    }

    private ubyte* newBlock(size_t size, bool shared_) nothrow @nogc
    {
        import core.exception : onOutOfMemoryError;
        import core.stdc.stdlib : malloc, realloc;

        auto block = cast(ubyte*) malloc(size);
        if (block is null)
            onOutOfMemoryError();
        _taken += size;
        if (_blocks.length == _room) // twice the room: a list of many long keys is not copied a key
        {
            _taken += (_room ? _room : 16) * (ubyte*).sizeof;
            _room = _room ? _room * 2 : 16;
            auto grown = cast(ubyte**) realloc(_blocks.ptr, _room * (ubyte*).sizeof);
            if (grown is null)
                onOutOfMemoryError();
            _blocks = grown[0 .. _blocks.length];
        }
        _blocks = _blocks.ptr[0 .. _blocks.length + 1];
        _blocks[$ - 1] = block;
        if (shared_)
            _lastShared = true;
        else if (_lastShared) // the shared block is no longer the last: keep filling it
        {
            swap(_blocks[$ - 1], _blocks[$ - 2]);
        }
        return block;
    }

    private static void swap(ref ubyte* a, ref ubyte* b) nothrow @nogc
    {
        auto t = a;
        a = b;
        b = t;
    }
}

version (unittest)
{
    // Every key the same hash: a table must still tell them apart by their bytes
    private ulong sameHash(scope const(ubyte)[] bytes) pure nothrow @nogc @safe
    {
        return 7;
    }

    private immutable(ubyte)[] key(string text)
    {
        return cast(immutable(ubyte)[]) text;
    }
}

@("KeyTable: equal bytes one key, other bytes another, though their hash is one")
unittest
{
    KeyTable!sameHash table;
    bool fresh;
    assert(table.add(key("a"), 10, fresh) == 0 && fresh);
    assert(table.add(key("b"), 11, fresh) == 1 && fresh, "the same hash, other bytes");
    assert(table.add(key("a"), 12, fresh) == 0 && !fresh);
    assert(table.add(key(""), 13, fresh) == 2 && fresh, "no bytes is a key too");
    assert(table.length == 3 && table.items == 4);
    assert(table.count(0) == 2 && table.first(0) == 10 && table.last(0) == 12);
    assert(table.bytes(1) == key("b") && table.bytes(2).length == 0);
}

@("KeyTable.addTo: one more item of a key there, as added by its bytes")
unittest
{
    KeyTable!sameHash table;
    bool fresh;
    table.add(key("a"), 1, fresh);
    table.add(key("b"), 2, fresh);
    table.addTo(0, 3);
    assert(table.length == 2 && table.items == 3);
    assert(table.count(0) == 2 && table.first(0) == 1 && table.last(0) == 3 && table.count(1) == 1);
}

@("KeyTable.find: the number of a key there, by its bytes though their hash is one; none of a key not there")
unittest
{
    KeyTable!sameHash table;
    uint id;
    assert(!table.find(key("a"), id), "an empty table has none");
    bool fresh;
    table.add(key("a"), 1, fresh);
    table.add(key("b"), 2, fresh);
    assert(table.find(key("b"), id) && id == 1 && table.find(key("a"), id) && id == 0);
    assert(!table.find(key("c"), id), "the same hash, bytes not there");
    assert(table.length == 2 && table.items == 2, "nothing added by a look");
}

@("KeyTable.merge: the keys of a later part, their numbers in this table; counts added, first ones kept")
unittest
{
    KeyTable!sameHash all;
    bool fresh;
    all.add(key("a"), 0, fresh);
    all.add(key("b"), 1, fresh);
    uint[] map;
    {
        KeyTable!sameHash later;
        later.add(key("c"), 2, fresh);
        later.add(key("a"), 3, fresh);
        later.add(key("c"), 4, fresh);
        map = new uint[later.length];
        all.merge(later, map);
    } // the later table is freed: the bytes of its new keys were copied
    assert(map == [2, 0], "c new, a known");
    assert(all.length == 3 && all.items == 5);
    assert(all.count(0) == 2 && all.first(0) == 0 && all.last(0) == 3);
    assert(all.count(2) == 2 && all.first(2) == 2 && all.last(2) == 4);
    assert(all.bytes(2) == key("c"));
}

@("KeyTable: many keys, long ones and short ones, each kept by its own bytes")
unittest
{
    import std.conv : to;

    KeyTable!() table; // the hash of the bytes
    bool fresh;
    auto big = new ubyte[200_000]; // past a block of the memory of the keys
    big[] = 5;
    assert(table.add(big, 0, fresh) == 0 && fresh);
    foreach (i; 0 .. 100_000)
        assert(table.add(key(i.to!string), i + 1, fresh) == i + 1 && fresh);
    foreach (i; 0 .. 100_000)
        assert(table.add(key(i.to!string), i + 100_001, fresh) == i + 1 && !fresh);
    assert(table.bytes(0) == big && table.bytes(77) == key("76"));
    assert(table.count(77) == 2 && table.last(77) == 76 + 100_001);
}

@("KeyTable: long keys between short ones: every key's bytes stay where they were written")
unittest
{
    KeyTable!() table;
    bool fresh;
    auto long1 = new ubyte[50_000], long2 = new ubyte[60_000];
    long1[] = 1;
    long2[] = 2;
    table.add(key("short one"), 0, fresh);
    table.add(long1, 1, fresh);
    table.add(key("short two"), 2, fresh);
    table.add(long2, 3, fresh);
    table.add(key("short three"), 4, fresh);
    assert(table.bytes(0) == key("short one") && table.bytes(1) == long1 && table.bytes(2) == key("short two"));
    assert(table.bytes(3) == long2 && table.bytes(4) == key("short three"));
}

@("KeyTable.merge: an empty table into one, and one into an empty table")
unittest
{
    KeyTable!() all, empty;
    bool fresh;
    all.add(key("a"), 0, fresh);
    all.merge(empty, null);
    assert(all.length == 1 && all.items == 1);
    KeyTable!() none;
    auto map = new uint[1];
    none.merge(all, map);
    assert(none.length == 1 && map == [0] && none.bytes(0) == key("a") && none.count(0) == 1);
}

@("KeyTable: a key takes 32 bytes besides its places and its bytes")
unittest
{
    assert(KeyTable!().Entry.sizeof == 32);
}

@("KeyTable.memoryBytes: nothing taken before a key; its places, keys and their bytes after")
unittest
{
    KeyTable!() table;
    assert(table.memoryBytes == 0);
    bool fresh;
    table.add(key("a"), 0, fresh);
    const one = table.memoryBytes;
    assert(one >= KeyTable!().firstPlaces * uint.sizeof + KeyTable!().firstEntries * KeyTable!().Entry.sizeof
        + ByteArena.blockSize, "the first places, entries, block");
    foreach (i; 1 .. 10_000)
        table.add(cast(immutable(ubyte)[]) [cast(ubyte) i, cast(ubyte)(i >> 8)], i, fresh);
    assert(table.memoryBytes >= 10_000 * (2 * uint.sizeof + KeyTable!().Entry.sizeof), "grows with the keys");
    auto long_ = new ubyte[100_000];
    table.add(long_, 10_000, fresh);
    assert(table.memoryBytes >= 10_000 * KeyTable!().Entry.sizeof + 100_000, "a long key's block counted");
}
