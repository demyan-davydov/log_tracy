//! bigAlloc, bigRealloc, bigFree: memory not of the GC that goes back to the system once freed. Small
//! blocks come from malloc; from bigBytes on, pages straight from the system (mmap, VirtualAlloc): malloc
//! keeps what it freed, which the process counts as its own (macOS 27 keeps even a block of 128 MB, and
//! malloc_zone_pressure_relief gives none of it back). For the buffers of a big work that let go of them
//! (the sort of a log). The caller tells the size of a block when it frees or grows it. In tests,
//! `withAllocationsFailing` makes every one fail, and those of the modules that ask `allocationFails`.
//! BigBuffer: an array of them that grows. Pages: mapPages, unmapPages, reservePages, commitPages, the calls of the
//! system for the blocks of utils/chunked_array too.
module utils.big_memory;

//! From this size on a block is pages of its own (a trial value, 2026-12-15)
enum size_t bigBytes = 1 << 20;

//! @brief A block of `bytes` (> 0), not zeroed. @return null if the memory can't be taken
void* bigAlloc(size_t bytes) nothrow @nogc
{
    import core.stdc.stdlib : malloc;

    version (unittest)
        if (allocationFails)
            return null;
    return bytes < bigBytes ? malloc(bytes) : mapPages(bytes);
}

//! @brief A block of `count` items of `size` bytes, zeroed. @return null if the memory can't be taken
void* bigCalloc(size_t count, size_t size) nothrow @nogc
{
    import core.stdc.stdlib : calloc;

    const bytes = count * size;
    assert(size == 0 || bytes / size == count, "too big");
    version (unittest)
        if (allocationFails)
            return null;
    return bytes < bigBytes ? calloc(count, size) : mapPages(bytes); // pages come zeroed
}

//! @brief The block `block` of `bytes` (null: none) grown or shrunk to `wanted` bytes (> 0), its items kept
//! @return null if the memory can't be taken: `block` stays as it was then
void* bigRealloc(void* block, size_t bytes, size_t wanted) nothrow @nogc
{
    import core.stdc.stdlib : realloc;
    import core.stdc.string : memcpy;

    if (block is null)
        return bigAlloc(wanted);
    version (unittest)
        if (allocationFails)
            return null;
    if (bytes < bigBytes && wanted < bigBytes)
        return realloc(block, wanted);
    auto moved = bigAlloc(wanted);
    if (moved is null)
        return null;
    memcpy(moved, block, bytes < wanted ? bytes : wanted);
    bigFree(block, bytes);
    return moved;
}

//! Frees the block `block` of `bytes` (null: none)
void bigFree(void* block, size_t bytes) nothrow @nogc
{
    import core.stdc.stdlib : free;

    if (block is null)
        return;
    if (bytes < bigBytes)
        free(block);
    else
        unmapPages(block, bytes);
}

//! An array that grows, not of the GC (bigRealloc): let go with it. Memory not taken: an OutOfMemoryError (the
//! app ends, utils/fatal)
struct BigBuffer(T)
{
    private T* _items;
    private size_t _length;
    private size_t _capacity;

    @disable this(this);

    ~this() nothrow @nogc
    {
        bigFree(_items, _capacity * T.sizeof);
    }

    size_t length() const pure nothrow @nogc => _length;

    inout(T)[] opIndex() inout pure nothrow @nogc => _items[0 .. _length];

    ref inout(T) opIndex(size_t i) inout pure nothrow @nogc
    {
        assert(i < _length);
        return _items[i];
    }

    //! Room for `capacity` items at least
    void reserve(size_t capacity) nothrow @nogc
    {
        if (capacity <= _capacity)
            return;
        auto items = cast(T*) bigRealloc(_items, _capacity * T.sizeof, capacity * T.sizeof);
        if (items is null)
        {
            import core.exception : onOutOfMemoryError;

            onOutOfMemoryError();
        }
        _items = items;
        _capacity = capacity;
    }

    //! Appends `item`, the room doubled when it is full
    void append(T item) nothrow @nogc
    {
        if (_length == _capacity)
            reserve(_capacity ? 2 * _capacity : 1024);
        _items[_length++] = item;
    }

    //! Keeps the first `length` items
    void shrink(size_t length) nothrow @nogc
    {
        assert(length <= _length);
        _length = length;
    }
}

// ─── Pages ──────────────────────────────────────────────────────────────────
// Zeroed read-write memory straight from the system: the pages are taken from physical memory only once
// they are written to, and go back to it once unmapped; an address space reserved and committed a part at a time
// (reservePages, commitPages: utils/chunked_array).

version (Windows)
{
    //! @returns null if the memory can't be taken
    void* mapPages(size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualAlloc, MEM_COMMIT, MEM_RESERVE, PAGE_READWRITE;

        return VirtualAlloc(null, bytes, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
    }

    //! Frees memory of mapPages() (or of an address space reserved by VirtualAlloc)
    void unmapPages(void* pages, size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualFree, MEM_RELEASE;

        VirtualFree(pages, 0, MEM_RELEASE); // the whole allocation: the size must be 0
    }

    //! Address space only: commitPages() before writing to it (utils/chunked_array)
    //! @returns null if the address space can't be taken
    void* reservePages(size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualAlloc, MEM_RESERVE, PAGE_READWRITE;

        return VirtualAlloc(null, bytes, MEM_RESERVE, PAGE_READWRITE);
    }

    //! Commits the pages of reserved memory that hold [address, address + bytes).
    //! Committing a page again does nothing.
    bool commitPages(void* address, size_t bytes) nothrow @nogc
    {
        import core.sys.windows.windows : VirtualAlloc, MEM_COMMIT, PAGE_READWRITE;

        return VirtualAlloc(address, bytes, MEM_COMMIT, PAGE_READWRITE) !is null;
    }
}
else version (Posix)
{
    //! @returns null if the memory can't be taken
    void* mapPages(size_t bytes) nothrow @nogc
    {
        import core.sys.posix.sys.mman : mmap, MAP_ANON, MAP_FAILED, MAP_PRIVATE, PROT_READ, PROT_WRITE;

        void* pages = mmap(null, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        return pages == MAP_FAILED ? null : pages;
    }

    //! Frees memory of mapPages()
    void unmapPages(void* pages, size_t bytes) nothrow @nogc
    {
        import core.sys.posix.sys.mman : munmap;

        munmap(pages, bytes);
    }

    //! Pages of mmap are taken only once written to: reserving is mapping (utils/chunked_array)
    void* reservePages(size_t bytes) nothrow @nogc
    {
        return mapPages(bytes);
    }

    //! ditto: nothing to commit
    bool commitPages(void* address, size_t bytes) nothrow @nogc
    {
        return true;
    }
}
else
    static assert(false, "big_memory: no page allocation for this platform");

version (unittest)
{
    private shared bool failing;

    //! Runs `test` with every allocation of here failing, and those of the modules that ask allocationFails (of
    //! any thread): for the tests of what a failed one does
    void withAllocationsFailing(scope void delegate() test)
    {
        import core.atomic : atomicStore;

        atomicStore(failing, true);
        scope (exit)
            atomicStore(failing, false);
        test();
    }

    //! True while withAllocationsFailing runs: an allocation fails
    bool allocationFails() nothrow @nogc
    {
        import core.atomic : atomicLoad;

        return atomicLoad(failing);
    }

    version (OSX)
    {
        private extern (C) uint mach_task_self() nothrow @nogc;
        private extern (C) int task_info(uint task, int flavor, int* info, uint* count) nothrow @nogc;
    }

    //! The memory of the process as macOS counts it (TASK_VM_INFO phys_footprint), in bytes; 0 elsewhere: for
    //! the tests of what gives memory back
    size_t footprint() nothrow @nogc
    {
        version (OSX)
        {
            ulong[64] info;
            uint count = info.sizeof / 4;
            return task_info(mach_task_self(), 22, cast(int*) info.ptr, &count) == 0 ? cast(size_t) info[18] : 0;
        }
        else
            return 0;
    }

    // Writes every page of `block` and reads it back: the pages are the process's
    private size_t touch(void* block, size_t bytes) nothrow @nogc
    {
        auto data = cast(ubyte*) block;
        foreach (i; 0 .. bytes)
            data[i] = cast(ubyte) i;
        size_t sum;
        for (size_t i = 0; i < bytes; i += 4096)
            sum += data[i];
        return sum;
    }
}

@("bigAlloc: a big block freed goes back to the system, grown it keeps its items")
unittest
{
    // The process is measured: one thread of tests, nothing else taken meanwhile; a margin of a quarter
    enum bytes = 64 << 20;
    const before = footprint();
    auto block = bigAlloc(bytes);
    assert(block !is null);
    touch(block, bytes);
    block = bigRealloc(block, bytes, 2 * bytes);
    assert(block !is null && (cast(ubyte*) block)[bytes - 1] == cast(ubyte)(bytes - 1), "the items kept");
    touch(block, 2 * bytes);
    bigFree(block, 2 * bytes);
    version (OSX)
        assert(footprint() < before + bytes / 4, "given back");
}

@("bigAlloc: small blocks and zeroed ones, grown from none and shrunk")
unittest
{
    auto small = cast(ubyte*) bigAlloc(100);
    small[0 .. 100] = 7;
    small = cast(ubyte*) bigRealloc(small, 100, 3 << 20); // to pages
    assert(small[99] == 7);
    small = cast(ubyte*) bigRealloc(small, 3 << 20, 50); // back to malloc
    assert(small[49] == 7);
    bigFree(small, 50);

    auto zeros = cast(uint*) bigCalloc(1 << 20, uint.sizeof);
    assert(zeros[0] == 0 && zeros[(1 << 20) - 1] == 0);
    bigFree(zeros, (1 << 20) * uint.sizeof);
    auto grown = cast(ubyte*) bigRealloc(null, 0, 2 << 20);
    assert(grown !is null);
    bigFree(grown, 2 << 20);
    bigFree(null, 0);
}

@("bigAlloc: every allocation fails while withAllocationsFailing runs, then they are taken again")
unittest
{
    auto kept = bigAlloc(16);
    withAllocationsFailing({
        assert(bigAlloc(16) is null && bigAlloc(bigBytes) is null && bigCalloc(4, 4) is null);
        assert(bigRealloc(kept, 16, 32) is null && bigRealloc(null, 0, 8) is null);
    });
    kept = bigRealloc(kept, 16, 32);
    assert(kept !is null);
    bigFree(kept, 32);
}
