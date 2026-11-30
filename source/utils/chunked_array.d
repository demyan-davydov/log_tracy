//! ChunkedArray: an array that grows by chunks; its elements never move, its head may be let go.
//! lowerBoundBy: a binary search of an array by a key of its elements.
module utils.chunked_array;

//! An array that grows by chunks of memory: elements never move once written,
//! so a reader may keep reading what is there while the array grows, and
//! memory is taken only as the array fills. Its head may be let go
//! (releaseBefore): the elements before first() are gone and read by nobody,
//! the others keep their numbers.

//! @param chunkBits - a chunk holds 2^chunkBits elements
//! @param maxChunks - at most that many chunks: the array holds at most
//! maxChunks << chunkBits elements
struct ChunkedArray(T, size_t chunkBits = 16, size_t maxChunks = 1 << 16)
{
    alias Type = T;
    enum size_t chunkLength = size_t(1) << chunkBits;
    enum size_t maxLength = chunkLength * maxChunks;
    private enum size_t indexMask = chunkLength - 1;

    //! The directory: maxChunks pointers to chunks, reserved on the first
    //! append and never moved, so a chunk is found the same way while the
    //! array grows. Its pages are taken as the chunk pointers fill them
    //! (committed one by one on Windows, on the first write with mmap).
    private T** _chunks;
    // Chunks taken in all, the next free place of the directory: those before _first's chunk
    // are let go (releaseBefore), their pointers null
    private size_t _takenChunks;
    private size_t _length;
    private size_t _first; // the elements before it are gone (releaseBefore)

    @disable this(this); // owns its memory

    ~this() nothrow @nogc
    {
        releaseChunks();
        if (_chunks !is null)
            unmapPages(_chunks, maxChunks * (T*).sizeof);
    }

    //! @return false if the array is full or memory can't be taken; unchanged then
    bool append(T value) nothrow @nogc
    {
        if (!reserve(_length + 1))
            return false;
        slot(_length) = value;
        ++_length;
        return true;
    }

    //! @return false if the slice doesn't fit; unchanged then
    bool append(const(T)[] slice) nothrow @nogc
    {
        if (slice.length > maxLength - _length || !reserve(_length + slice.length))
            return false;
        size_t pos = _length;
        while (slice.length)
        {
            // The part that goes into the chunk of `pos`
            const offset = pos & indexMask;
            const n = slice.length < chunkLength - offset ? slice.length : chunkLength - offset;
            _chunks[pos >> chunkBits][offset .. offset + n] = slice[0 .. n];
            slice = slice[n .. $];
            pos += n;
        }
        _length = pos;
        return true;
    }

    //! Inserts `value` at `pos` (not before first), shifting the tail.
    //! @return false (unchanged) if pos > length or the array can't grow
    bool insertAt(size_t pos, T value) nothrow @nogc
    {
        assert(pos >= _first, "inserted among the elements let go");
        if (pos > _length || !reserve(_length + 1))
            return false;
        for (size_t i = _length; i > pos; --i)
            slot(i) = slot(i - 1);
        slot(pos) = value;
        ++_length;
        return true;
    }

    //! Removes the element at `pos` (not before first), shifting the tail.
    //! @return false if pos is out of range
    bool removeAt(size_t pos) nothrow @nogc
    {
        assert(pos >= _first, "removed among the elements let go");
        if (pos >= _length)
            return false;
        for (size_t i = pos; i + 1 < _length; ++i)
            slot(i) = slot(i + 1);
        --_length;
        return true;
    }

    T opIndex(size_t i) const pure nothrow @nogc
    {
        assert(i < _length && i >= _first);
        return _chunks[i >> chunkBits][i & indexMask];
    }

    //! Replaces the element `i` < length in place: a reader of it at the same time reads
    //! either value or a torn one, the caller keeps readers away from it meanwhile
    void opIndexAssign(T value, size_t i) pure nothrow @nogc
    {
        assert(i < _length && i >= _first);
        slot(i) = value;
    }

    size_t length() const pure nothrow @nogc
    {
        return _length;
    }

    //! The first element left (releaseBefore): those before it are gone, the numbers of the
    //! others stay as they were
    size_t first() const pure nothrow @nogc
    {
        return _first;
    }

    //! @brief Lets the elements before `n` go: the chunks wholly before it give their memory back
    //! (the chunk of `n` stays, the elements before `n` in it unread), the others don't move and
    //! keep their numbers; length() still counts from 0. Nobody reads an element before `n` from
    //! now on: one that did would fault. Other threads may read the elements from `n` on meanwhile
    //! (the chunks they are in stay); first() is a plain field, read by them only in the asserts of
    //! a debug build, where it only grows
    //! @param n - first <= n <= length
    void releaseBefore(size_t n) nothrow @nogc
    {
        assert(n >= _first && n <= _length, "released before the first, or past the end");
        const to = n >> chunkBits; // whole chunks before it, all taken: the length is in them
        foreach (i; (_first >> chunkBits) .. to)
        {
            unmapPages(_chunks[i], chunkLength * T.sizeof);
            _chunks[i] = null;
        }
        _first = n;
    }

    //! Removes all elements and gives their memory back
    void clear() nothrow @nogc
    {
        releaseChunks();
        _length = 0;
        _first = 0;
    }

    //! Chunks of memory held: the array uses allocatedChunks * chunkLength * T.sizeof bytes
    size_t allocatedChunks() const pure nothrow @nogc
    {
        return _takenChunks - (_first >> chunkBits);
    }

    version (unittest)
    {
        //! Where element `i` is kept, to check that elements don't move
        const(T)* addressOf(size_t i) const pure nothrow @nogc
        {
            return &_chunks[i >> chunkBits][i & indexMask];
        }
    }

    private ref T slot(size_t i) pure nothrow @nogc
    {
        return _chunks[i >> chunkBits][i & indexMask];
    }

    //! Takes the chunks for `count` elements
    //! @return false if that's more than maxLength or memory can't be taken
    private bool reserve(size_t count) nothrow @nogc
    {
        if (count > maxLength)
            return false;
        if (_chunks is null)
        {
            void* directory = reservePages(maxChunks * (T*).sizeof);
            if (directory is null)
                return false;
            _chunks = cast(T**) directory;
        }
        while (_takenChunks * chunkLength < count)
        {
            // The directory entry first: its page may not be committed yet
            if (!commitPages(&_chunks[_takenChunks], (T*).sizeof))
                return false;
            void* chunk = mapPages(chunkLength * T.sizeof);
            if (chunk is null)
                return false; // the chunks taken so far stay: they are reused
            _chunks[_takenChunks++] = cast(T*) chunk;
        }
        return true;
    }

    //! The chunks held: those before the first were let go already (releaseBefore)
    private void releaseChunks() nothrow @nogc
    {
        foreach (i; (_first >> chunkBits) .. _takenChunks)
            unmapPages(_chunks[i], chunkLength * T.sizeof);
        _takenChunks = 0;
    }
}

//! @brief The first position of [from, to) whose element's `key` is not below `value`, `to` if there
//! is none: a binary search of anything indexed by position whose keys ascend over the range (a
//! ChunkedArray from its first element on, an index of offsets)
size_t lowerBoundBy(alias key, Array, Value)(ref const Array array, size_t from, size_t to, Value value)
{
    size_t lo = from, hi = to;
    while (lo < hi)
    {
        const mid = lo + (hi - lo) / 2;
        if (key(array[mid]) < value)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

// ─── Pages ──────────────────────────────────────────────────────────────────
// Zeroed read-write memory straight from the system: the pages are taken from
// physical memory only once they are written to.

version (Windows)
{
    //! @returns null if the memory can't be taken
    private void* mapPages(size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualAlloc, MEM_COMMIT, MEM_RESERVE, PAGE_READWRITE;

        return VirtualAlloc(null, bytes, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    }

    //! Address space only: commitPages() before writing to it
    //! @returns null if the address space can't be taken
    private void* reservePages(size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualAlloc, MEM_RESERVE, PAGE_READWRITE;

        return VirtualAlloc(null, bytes, MEM_RESERVE, PAGE_READWRITE);
    }

    //! Commits the pages of reserved memory that hold [address, address + bytes).
    //! Committing a page again does nothing.
    private bool commitPages(void* address, size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualAlloc, MEM_COMMIT, PAGE_READWRITE;

        return VirtualAlloc(address, bytes, MEM_COMMIT, PAGE_READWRITE) !is null;
    }

    //! Frees memory of mapPages() or reservePages()
    private void unmapPages(void* pages, size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualFree, MEM_RELEASE;

        VirtualFree(pages, 0, MEM_RELEASE); // the whole allocation: the size must be 0
    }
}
else version (Posix)
{
    //! @returns null if the memory can't be taken
    private void* mapPages(size_t bytes) nothrow @nogc
    {
        import core.sys.posix.sys.mman : mmap, MAP_ANON, MAP_FAILED, MAP_PRIVATE, PROT_READ, PROT_WRITE;

        void* pages = mmap(null, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        return pages == MAP_FAILED ? null : pages;
    }

    //! Pages of mmap are taken only once written to: reserving is mapping
    private void* reservePages(size_t bytes) nothrow @nogc
    {
        return mapPages(bytes);
    }

    private bool commitPages(void* address, size_t bytes) nothrow @nogc
    {
        return true;
    }

    private void unmapPages(void* pages, size_t bytes) nothrow @nogc
    {
        import core.sys.posix.sys.mman : munmap;

        munmap(pages, bytes);
    }
}
else
    static assert(false, "ChunkedArray: no page allocation for this platform");

// ─── Tests ──────────────────────────────────────────────────────────────────

version (unittest)
{
    //! 4 elements per chunk, at most 3 chunks: every test crosses chunk boundaries
    private alias Small = ChunkedArray!(int, 2, 3);

    private int[] contents(ref const(Small) a)
    {
        int[] result;
        foreach (i; 0 .. a.length)
            result ~= a[i];
        return result;
    }
}

@("ChunkedArray: takes memory only as it fills")
unittest
{
    Small a;
    assert(a.length == 0 && a.allocatedChunks == 0, "nothing taken before the first element");
    assert(a.append(1));
    assert(a.allocatedChunks == 1);
    assert(a.append([2, 3, 4]));
    assert(a.allocatedChunks == 1, "the first chunk holds 4");
    assert(a.append(5));
    assert(a.allocatedChunks == 2);
}

@("ChunkedArray: an element is replaced in place, in any chunk")
unittest
{
    ChunkedArray!(int, 2) array; // 4 elements a chunk
    foreach (i; 0 .. 10)
        assert(array.append(i));
    const where = array.addressOf(9);
    array[1] = 100;
    array[9] = 900;
    assert(array[1] == 100 && array[9] == 900 && array[0] == 0 && array[8] == 8);
    assert(array.addressOf(9) == where && array.length == 10);
}

@("ChunkedArray: append and read across chunks")
unittest
{
    Small a;
    assert(a.append([1, 2, 3]));
    assert(a.append([4, 5, 6, 7, 8, 9])); // crosses two chunk boundaries
    assert(a.append(10));
    assert(a.length == 10);
    assert(contents(a) == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
}

@("ChunkedArray: elements don't move when the array grows")
unittest
{
    Small a;
    assert(a.append([1, 2, 3]));
    const first = a.addressOf(0);
    const third = a.addressOf(2);
    assert(first !is null);
    assert(a.append([4, 5, 6, 7, 8, 9, 10, 11]));
    assert(a.addressOf(0) is first && a.addressOf(2) is third);
}

@("ChunkedArray: a full array takes nothing more and stays unchanged")
unittest
{
    Small a;
    assert(a.append([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]));
    assert(!a.append([12, 13]), "the slice doesn't fit");
    assert(a.length == 11);
    assert(a.append(12), "one more fits: 3 chunks of 4");
    assert(!a.append(13));
    assert(!a.insertAt(0, 0));
    assert(a.length == Small.maxLength && a[11] == 12);
}

@("ChunkedArray: insertAt and removeAt shift the tail across chunks")
unittest
{
    Small a;
    int[] model;
    // Insert at the front, the middle and the end, then remove the same way
    foreach (i, pos; [0, 0, 1, 3, 2, 5, 0, 7, 4, 9, 1])
    {
        assert(a.insertAt(pos, cast(int) i), "insert");
        model = model[0 .. pos] ~ cast(int) i ~ model[pos .. $];
        assert(contents(a) == model);
    }
    assert(!a.insertAt(a.length + 1, 99), "past the end");

    foreach (pos; [0, 5, 8, 2, 0, 3])
    {
        assert(a.removeAt(pos), "remove");
        model = model[0 .. pos] ~ model[pos + 1 .. $];
        assert(contents(a) == model);
    }
    assert(!a.removeAt(a.length), "out of range");
}

@("ChunkedArray: clear gives the memory back, the array can be filled again")
unittest
{
    Small a;
    assert(a.append([1, 2, 3, 4, 5, 6]));
    a.clear();
    assert(a.length == 0 && a.allocatedChunks == 0);
    assert(a.append([7, 8, 9, 10, 11]));
    assert(contents(a) == [7, 8, 9, 10, 11]);
}

@("ChunkedArray.releaseBefore: whole chunks below go, the rest stays where it was, numbered as before")
unittest
{
    Small a;
    assert(a.append([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]));
    const nine = a.addressOf(8);
    a.releaseBefore(5); // the chunk of 5 (4 .. 7) stays: only the first goes
    assert(a.first == 5 && a.length == 10);
    assert(a.allocatedChunks == 2, "one chunk of three given back");
    assert(a[5] == 6 && a[9] == 10 && a.addressOf(8) is nine);

    assert(a.insertAt(5, 50) && a[5] == 50 && a[6] == 6, "inserted above the first");
    assert(a.removeAt(5) && a[5] == 6);
    assert(a.append(11) && a[10] == 11);

    a.releaseBefore(5); // where it was: nothing
    assert(a.allocatedChunks == 2);
    a.clear(); // the chunks let go are not let go twice
    assert(a.length == 0 && a.first == 0 && a.allocatedChunks == 0);
    assert(a.append([1, 2, 3]) && contents(a) == [1, 2, 3], "filled again from 0");
}

@("ChunkedArray.releaseBefore: all of it at the end of a chunk, then it grows into the next one")
unittest
{
    Small a;
    assert(a.append([1, 2, 3, 4, 5, 6, 7, 8]));
    a.releaseBefore(8); // the end, at the start of a chunk not taken yet
    assert(a.first == 8 && a.length == 8 && a.allocatedChunks == 0);
    assert(a.append(9) && a[8] == 9 && a.allocatedChunks == 1);
}

@("ChunkedArray: an array with its head let go is destroyed without letting it go twice")
unittest
{
    {
        Small a;
        assert(a.append([1, 2, 3, 4, 5, 6]));
        a.releaseBefore(4);
    } // its destructor: a crash if it let the first chunk go again
    Small b;
    assert(b.append([1, 2]));
}

@("ChunkedArray: the default size holds 2^32 elements in chunks of 64K")
unittest
{
    alias Index = ChunkedArray!uint;
    static assert(Index.chunkLength == 65_536);
    static assert(Index.maxLength == 1UL << 32);

    Index a;
    foreach (i; 0 .. Index.chunkLength + 1)
        assert(a.append(cast(uint) i));
    assert(a.allocatedChunks == 2);
    assert(a[Index.chunkLength] == Index.chunkLength);
}

@("lowerBoundBy: the first element of a range whose key is not below the value, the end past them all")
unittest
{
    Small a;
    assert(a.append([1, 3, 3, 7, 9, 11]));
    assert(lowerBoundBy!(x => x)(a, 0, a.length, 3) == 1, "the first of equal ones");
    assert(lowerBoundBy!(x => x * 2)(a, 0, a.length, 14) == 3, "by a key of the element");
    assert(lowerBoundBy!(x => x)(a, 0, 3, 5) == 3, "past the range: its end");

    a.releaseBefore(4);
    assert(lowerBoundBy!(x => x)(a, a.first, a.length, 0) == 4, "below them all: the first left, not a freed one");
    assert(lowerBoundBy!(x => x)(a, a.first, a.length, 10) == 5);
    assert(lowerBoundBy!(x => x)(a, a.first, a.length, 12) == 6);
}
