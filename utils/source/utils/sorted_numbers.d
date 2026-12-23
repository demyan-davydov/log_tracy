//! SortedNumbers: distinct uint numbers in ascending order, read by their positions, kept in
//! buckets of 65 536 numbers that each take the lighter of two forms (a sorted array or a bitmap).
module utils.sorted_numbers;

import utils.chunked_array : lowerBoundBy;

version (unittest)
    import utils.big_memory : allocationFails;

//! @brief Distinct uint numbers in ascending order, the n-th read by its position, in about a bit
//! each when they are dense and 2 bytes each when they are sparse, and a directory of 24 bytes per
//! 65 536 of the range up to the highest number (most of what far-apart numbers take). The numbers that share their upper
//! 16 bits are a bucket, and a bucket keeps its lower 16 bits in the lighter of two forms: a
//! sorted array of ushort while it has at most `arrayLimit` of them (2 bytes a number), a bitmap
//! of 65 536 bits past that (8 KB whatever it holds). A bucket never goes back to an array.
//! The head may be let go (releaseBefore): the numbers before first() are gone, the others keep
//! their positions.
//!
//! Not thread-safe: a writer (append, insertSorted, removeSorted, releaseBefore, replaceFrom, clear) may
//! move what a bucket holds, so readers on other threads run only while nobody writes (the
//! holder's lock, or a phase with no writer). Readers alone may run at the same time, each with
//! a Cursor of its own (at moves the one it is given).
//!
//! Its memory is malloc's; in tests it fails as that of utils/big_memory does (allocationFails,
//! withAllocationsFailing).
struct SortedNumbers
{
    alias Type = uint;

    //! Numbers a bucket keeps as a sorted array at most: past them it is a bitmap, which takes
    //! as much memory as an array of that many (trial: where the two forms weigh the same)
    enum size_t arrayLimit = 4096;

    // Bucket k: the numbers whose upper 16 bits are k. Every bucket up to the last number's is
    // there, empty ones too, so a bucket is found by its number. Its capacity is the power of 2
    // its length reached (directoryCapacity): it moves as it grows
    private Bucket[] _buckets;
    private size_t _length;
    private size_t _first; // the numbers before it are gone (releaseBefore)
    private size_t _firstBucket; // the buckets before it are let go, its own is the bucket of _first
    private size_t _bytes; // what the buckets hold takes
    private size_t _changes; // the changes that moved positions (Cursor): inserted, removed, let go, cut, cleared

    @disable this(this); // owns its memory

    ~this() nothrow @nogc
    {
        freeBuckets();
        freeDirectory();
    }

    //! Memory the numbers have taken, in bytes
    size_t reservedBytes() const pure nothrow @nogc
    {
        return _bytes + directoryCapacity(_buckets.length) * Bucket.sizeof;
    }

    //! @brief Appends `value`, above every number held
    //! @return false if memory can't be taken; unchanged then
    bool append(Type value) nothrow @nogc
    {
        assert(_length == _first || value > this[_length - 1], "appended in ascending order");
        const key = value >> 16;
        if (!openBucket(key))
            return false;
        if (!_buckets[key].add(cast(ushort) value, _bytes))
            return false;
        countAfter(key, 1);
        ++_length;
        return true;
    }

    //! @brief Appends `values`, ascending and above every number held
    //! @return false if memory can't be taken; unchanged then
    bool append(const(Type)[] values) nothrow @nogc
    {
        assert(values.length == 0 || _length == _first || values[0] > this[_length - 1], "appended in ascending order");
        // The room of every bucket first, so that a failure leaves the numbers as they were
        for (auto rest = values; rest.length; rest = rest[sameBucket(rest) .. $])
            if (!openBucket(rest[0] >> 16) || !_buckets[rest[0] >> 16].reserve(sameBucket(rest), _bytes))
                return false;
        for (auto rest = values; rest.length;)
        {
            const key = rest[0] >> 16, n = sameBucket(rest);
            foreach (value; rest[0 .. n])
            {
                const added = _buckets[key].add(cast(ushort) value, _bytes);
                assert(added, "room was made");
            }
            countAfter(key, n);
            _length += n;
            rest = rest[n .. $];
        }
        return true;
    }

    //! The number at `position`, first <= position < length
    Type opIndex(size_t position) const pure nothrow @nogc
    {
        assert(position >= _first && position < _length, "a number gone, or past the end");
        const key = bucketOf(position);
        const bucket = _buckets[key];
        return cast(Type)(key << 16 | bucket.at(position - bucket.before));
    }

    //! @brief Where a reader read last (at): a position read right after it (the next row of a table) costs a step,
    //! not a search. Its reader keeps it, for one SortedNumbers only: given to another, it may be taken for
    //! that one's. Any change that moves the positions makes it stale, and it is read anew
    struct Cursor
    {
        private size_t position = size_t.max; // read last; max: none
        private size_t bucket; // of it
        private ushort low; // its lower 16 bits
        private size_t changes; // the SortedNumbers' changes when it was read
    }

    //! @brief The number at `position` (first <= position < length), read from where `cursor` read last when it
    //! can (a step to the next position). @param cursor - of this SortedNumbers; moves to `position`
    Type at(size_t position, ref Cursor cursor) const pure nothrow @nogc
    {
        assert(position >= _first && position < _length, "a number gone, or past the end");
        if (cursor.changes == _changes && cursor.position != size_t.max && cursor.bucket >= _firstBucket)
        {
            if (position == cursor.position)
                return cast(Type)(cursor.bucket << 16 | cursor.low);
            const bucket = &_buckets[cursor.bucket];
            if (position == cursor.position + 1 && position < bucket.before + bucket.count)
            {
                // The next one of the same bucket: appended numbers come after it, so they don't move it
                cursor.low = bucket.isBitmap ? bucket.bitmap.nextAfter(cursor.low) : bucket.values[position - bucket.before];
                cursor.position = position;
                return cast(Type)(cursor.bucket << 16 | cursor.low);
            }
        }
        const key = bucketOf(position);
        const bucket = &_buckets[key];
        cursor = Cursor(position, key, bucket.at(position - bucket.before), _changes);
        return cast(Type)(key << 16 | cursor.low);
    }

    //! @brief The numbers at the positions `position .. position + into.length` into `into`, read one after
    //! another: cheaper than as many opIndex. @param position - first <= position, the last < length
    void copyTo(size_t position, size_t[] into) const pure nothrow @nogc
    {
        if (into.length == 0)
            return;
        assert(position >= _first && position + into.length <= _length, "a number gone, or past the end");
        size_t key = bucketOf(position);
        size_t n = position - _buckets[key].before; // the first one's place in its bucket
        while (into.length)
        {
            const copied = _buckets[key].copyTo(n, key << 16, into);
            into = into[copied .. $];
            n = 0;
            ++key;
        }
    }

    size_t length() const pure nothrow @nogc
    {
        return _length;
    }

    //! The first position left (releaseBefore): those before it are gone, the positions stay
    size_t first() const pure nothrow @nogc
    {
        return _first;
    }

    //! The position of the first number >= `value` among those left (from first() on)
    size_t lowerBound(Type value) const pure nothrow @nogc
    {
        const key = value >> 16;
        if (key >= _buckets.length)
            return _length;
        if (key < _firstBucket)
            return _first;
        const bucket = _buckets[key];
        const position = bucket.before + bucket.rank(cast(ushort) value);
        return position < _first ? _first : position;
    }

    //! @brief Whether `value` is held, without reading a number by its position (cheaper than lowerBound and
    //! opIndex) @param position - where it is, else where it would be: lowerBound(value)
    //! @return false if it is not held, or gone
    bool positionOf(Type value, out size_t position) const pure nothrow @nogc
    {
        const key = value >> 16;
        if (key >= _buckets.length || key < _firstBucket)
        {
            position = lowerBound(value);
            return false;
        }
        const bucket = &_buckets[key];
        bool held;
        const rank = bucket.before + bucket.rankHolding(cast(ushort) value, held);
        position = rank < _first ? _first : rank;
        return rank >= _first && held;
    }

    //! @brief Inserts `value` in its place; nothing if held already. Not among those let go
    //! @return false if memory can't be taken; unchanged then
    bool insertSorted(Type value) nothrow @nogc
    {
        const key = value >> 16;
        const low = cast(ushort) value;
        if (!openBucket(key))
            return false;
        auto bucket = &_buckets[key];
        if (bucket.holds(low))
            return true;
        assert(bucket.before + bucket.rank(low) >= _first, "inserted among the numbers let go");
        if (!bucket.insert(low, _bytes))
            return false;
        ++_changes;
        countAfter(key, 1);
        ++_length;
        return true;
    }

    //! @brief Removes `value`. Not among those let go
    //! @return false if it was not held
    bool removeSorted(Type value) nothrow @nogc
    {
        const key = value >> 16;
        const low = cast(ushort) value;
        if (key >= _buckets.length || key < _firstBucket)
            return false; // past them, or in a bucket let go: none held
        auto bucket = &_buckets[key];
        if (!bucket.holds(low))
            return false;
        assert(bucket.before + bucket.rank(low) >= _first, "removed among the numbers let go");
        bucket.remove(low);
        ++_changes;
        countAfter(key, -1);
        --_length;
        return true;
    }

    //! @brief Lets the numbers before `position` go: the buckets wholly before the one of
    //! `position` give their memory back and are empty from now on (a number above those gone may
    //! come into one again), the bucket of `position` stays (the last one if `position` is length),
    //! its numbers before `position` unread. Nobody reads a number before `position` from now on.
    //! The directory keeps its entries: 24 bytes per 65 536 of the range up to the highest number held.
    //! @param position - first <= position <= length
    void releaseBefore(size_t position) nothrow @nogc
    {
        assert(position >= _first && position <= _length, "released before the first, or past the end");
        size_t kept = position < _length ? bucketOf(position) : _buckets.length ? _buckets.length - 1 : 0;
        foreach (ref bucket; _buckets[_firstBucket .. kept])
            bucket.free(_bytes);
        _firstBucket = kept;
        _first = position;
        ++_changes;
    }

    //! The first number of the bucket of `value`: what a tail for replaceFrom(value) starts with
    static Type bucketStart(Type value) pure nothrow @nogc @safe
    {
        return value & ~Type(0xFFFF);
    }

    //! @brief Replaces the numbers from bucketStart(value) on by those of `tail`, all from there on (built off the
    //! holder's lock): takes its buckets, which leaves it empty, and gives back those it had there. Costs the
    //! buckets, no number; takes no memory but that of the directory, when `tail` reaches further. So the numbers of
    //! the bucket before `value` are the tail's to hold too: the bucket goes whole, and keeping its head here would take
    //! memory, which the lock it is called under has none for. Not after a releaseBefore past the bucket of `value`.
    //! @return false if memory can't be taken; unchanged then
    bool replaceFrom(Type value, ref SortedNumbers tail) nothrow @nogc
    {
        const key = value >> 16;
        assert(tail._first == 0 && (tail._length == 0 || tail[0] >= bucketStart(value)),
            "the tail holds numbers from the bucket of value on");
        assert(key >= _firstBucket || _length == _first, "not among those let go");
        const last = tail._buckets.length > key + 1 ? tail._buckets.length : key + 1;
        if (!reachBucket(last - 1))
            return false;
        size_t count = _buckets[key].before;
        foreach (b; key .. _buckets.length)
        {
            _buckets[b].free(_bytes);
            if (b < tail._buckets.length)
            {
                auto from = &tail._buckets[b];
                const bytes = from.bytesHeld;
                _buckets[b].data = from.data;
                _buckets[b].count = from.count;
                _buckets[b].capacity = from.capacity;
                _bytes += bytes;
                tail._bytes -= bytes;
                from.data = null;
                from.count = from.capacity = 0;
            }
            _buckets[b].before = count;
            count += _buckets[b].count;
        }
        _length = count;
        ++_changes;
        tail.clear();
        return true;
    }

    //! Removes every number and gives the memory back
    void clear() nothrow @nogc
    {
        freeBuckets();
        freeDirectory();
        _length = 0;
        _first = 0;
        _firstBucket = 0;
        ++_changes;
    }

    //! How many of `values`, from the first, share its bucket
    private static size_t sameBucket(const(Type)[] values) pure nothrow @nogc
    {
        size_t n = 1;
        while (n < values.length && values[n] >> 16 == values[0] >> 16)
            ++n;
        return n;
    }

    //! The bucket that holds the number at `position`, first <= position < length
    private size_t bucketOf(size_t position) const pure nothrow @nogc
    {
        return lowerBoundBy!((ref const Bucket b) => b.before + b.count)(_buckets, _firstBucket, _buckets.length,
            position + 1);
    }

    //! @brief Makes the buckets up to `key` (empty ones), and `key`'s readable: one let go is empty, the first
    //! read from now on. @return false if memory can't be taken
    private bool openBucket(size_t key) nothrow @nogc
    {
        if (!reachBucket(key))
            return false;
        if (key < _firstBucket)
        {
            assert(_buckets[key].count == 0, "let go: empty");
            _firstBucket = key;
        }
        return true;
    }

    //! Makes the buckets up to `key` (empty ones). @return false if memory can't be taken
    private bool reachBucket(size_t key) nothrow @nogc
    {
        import core.stdc.stdlib : realloc;

        if (key < _buckets.length)
            return true;
        const old = directoryCapacity(_buckets.length);
        const capacity = directoryCapacity(key + 1);
        auto at = _buckets.ptr;
        if (capacity > old)
        {
            version (unittest)
                if (allocationFails)
                    return false;
            at = cast(Bucket*) realloc(at, capacity * Bucket.sizeof);
            if (at is null)
                return false;
        }
        const from = _buckets.length;
        _buckets = at[0 .. key + 1];
        foreach (ref bucket; _buckets[from .. $])
            bucket = Bucket(null, 0, 0, _length);
        return true;
    }

    private void freeDirectory() nothrow @nogc
    {
        import core.stdc.stdlib : free;

        free(_buckets.ptr);
        _buckets = null;
    }

    //! The buckets after `key` have `change` numbers more before them
    private void countAfter(size_t key, ptrdiff_t change) nothrow @nogc
    {
        foreach (ref bucket; _buckets[key + 1 .. $])
            bucket.before += change;
    }

    private void freeBuckets() nothrow @nogc
    {
        foreach (ref bucket; _buckets[_firstBucket .. $])
            bucket.free(_bytes);
        assert(_bytes == 0, "every bucket counted");
    }
}

//! The buckets the directory has room for when it has `length` of them: the power of 2 it reached
private size_t directoryCapacity(size_t length) pure nothrow @nogc @safe
{
    import core.bitop : bsr;

    return length == 0 ? 0 : size_t(1) << (bsr(length) + (length & (length - 1) ? 1 : 0));
}

// ─── Buckets ────────────────────────────────────────────────────────────────

private enum uint bitmapForm = uint.max; // Bucket.capacity of a bitmap

//! The lower 16 bits of the numbers of one bucket: a sorted array or a bitmap
private struct Bucket
{
    void* data; // ushort[capacity] or a Bitmap; null while it has none, or let go
    uint count; // numbers it holds
    uint capacity; // of the array; bitmapForm: a bitmap
    size_t before; // numbers in the buckets before it

    bool isBitmap() const pure nothrow @nogc
    {
        return capacity == bitmapForm;
    }

    //! The `n`-th number, n < count
    ushort at(size_t n) const pure nothrow @nogc
    {
        assert(n < count);
        return isBitmap ? bitmap.at(n, count) : values[n];
    }

    //! @brief Its numbers from the `n`-th on into `into`, as many as fit (none if n >= count)
    //! @param upper - OR-ed into each: the bucket's own upper bits (its key << 16)
    //! @return how many it copied
    size_t copyTo(size_t n, size_t upper, size_t[] into) const pure nothrow @nogc
    {
        const copied = n >= count ? 0 : count - n < into.length ? count - n : into.length;
        if (copied == 0)
            return 0;
        if (isBitmap)
            bitmap.copyTo(bitmap.at(n, count), upper, into[0 .. copied]);
        else
            foreach (i, ref number; into[0 .. copied])
                number = upper | values[n + i];
        return copied;
    }

    //! How many numbers below `low` it holds
    size_t rank(ushort low) const pure nothrow @nogc
    {
        if (count == 0)
            return 0;
        if (isBitmap)
            return bitmap.rank(low, count);
        const held = values[0 .. count];
        return lowerBoundBy!((ushort v) => v)(held, 0, count, low);
    }

    bool holds(ushort low) const pure nothrow @nogc
    {
        bool held;
        rankHolding(low, held);
        return held;
    }

    //! rank(low), and whether it holds `low` (`held`): one search of an array, not two
    size_t rankHolding(ushort low, out bool held) const pure nothrow @nogc
    {
        if (isBitmap)
        {
            held = bitmap.holds(low);
            return rank(low);
        }
        const n = rank(low);
        held = n < count && values[n] == low;
        return n;
    }

    //! @brief Adds `low`, above every number it holds. @param bytes - counts what it takes
    //! @return false if memory can't be taken; unchanged then
    bool add(ushort low, ref size_t bytes) nothrow @nogc
    {
        assert(count == 0 || low > at(count - 1), "added in ascending order");
        if (!reserve(1, bytes))
            return false;
        if (isBitmap)
            bitmap.set(low, count);
        else
            values[count] = low;
        ++count;
        return true;
    }

    //! @brief Inserts `low`, not held, in its place. @param bytes - counts what it takes
    //! @return false if memory can't be taken; unchanged then
    bool insert(ushort low, ref size_t bytes) nothrow @nogc
    {
        assert(!holds(low));
        if (!reserve(1, bytes))
            return false;
        if (isBitmap)
            bitmap.set(low, count);
        else
        {
            const n = rank(low);
            foreach_reverse (i; n .. count)
                values[i + 1] = values[i];
            values[n] = low;
        }
        ++count;
        return true;
    }

    //! Removes `low`, held. An array keeps its capacity, a bitmap stays one
    void remove(ushort low) nothrow @nogc
    {
        assert(holds(low));
        if (isBitmap)
            bitmap.clear(low);
        else
        {
            foreach (i; rank(low) .. count - 1)
                values[i] = values[i + 1];
        }
        --count;
    }

    //! The bytes its numbers take
    size_t bytesHeld() const pure nothrow @nogc
    {
        return data is null ? 0 : isBitmap ? Bitmap.sizeof : capacity * ushort.sizeof;
    }

    //! @brief Gives its memory back: empty from now on, its numbers counted as before it, so that the
    //! positions of the buckets after it stay. @param bytes - counts what it gave
    void free(ref size_t bytes) nothrow @nogc
    {
        import core.stdc.stdlib : cFree = free;

        before += count;
        count = 0;
        if (data is null)
            return;
        bytes -= isBitmap ? Bitmap.sizeof : capacity * ushort.sizeof;
        cFree(data);
        data = null;
        capacity = 0;
    }

    //! @brief Room for `extra` numbers more: the array grows, one that would pass arrayLimit becomes a bitmap
    //! @param bytes - counts what it takes @return false if memory can't be taken; its numbers as they were then
    bool reserve(size_t extra, ref size_t bytes) nothrow @nogc
    {
        import core.stdc.stdlib : calloc, cFree = free, realloc;

        if (isBitmap || count + extra <= capacity)
            return true;
        if (count + extra <= SortedNumbers.arrayLimit)
        {
            uint grown = capacity == 0 ? 4 : capacity; // doubled from 4: arrayLimit at most
            while (grown < count + extra)
                grown *= 2;
            version (unittest)
                if (allocationFails)
                    return false;
            auto moved = realloc(data, grown * ushort.sizeof);
            if (moved is null)
                return false;
            bytes += (grown - capacity) * ushort.sizeof;
            data = moved;
            capacity = grown;
            return true;
        }
        version (unittest)
            if (allocationFails)
                return false;
        auto map = cast(Bitmap*) calloc(1, Bitmap.sizeof);
        if (map is null)
            return false;
        foreach (i, low; values[0 .. count])
            map.set(low, i);
        bytes += Bitmap.sizeof;
        bytes -= capacity * ushort.sizeof;
        cFree(data);
        data = map;
        capacity = bitmapForm;
        return true;
    }

    private inout(ushort)* values() inout pure nothrow @nogc
    {
        return cast(inout(ushort)*) data;
    }

    private inout(Bitmap)* bitmap() inout pure nothrow @nogc
    {
        return cast(inout(Bitmap)*) data;
    }
}

//! 65 536 bits, and the numbers set before each block of 512 of them, to find the n-th set bit
//! without counting them all
private struct Bitmap
{
    enum size_t blockWords = 8; // 512 bits
    enum size_t blocks = 65_536 / 64 / blockWords;

    ulong[65_536 / 64] words;
    //! The bits set in the blocks before each, of the blocks before `filled`; every bit set is
    //! in them: those after it have count() before them
    ushort[blocks] before;
    uint filled;

    bool holds(ushort low) const pure nothrow @nogc
    {
        return (words[low >> 6] >> (low & 63) & 1) != 0;
    }

    //! The bits set below `low`, of `count` set
    size_t rank(ushort low, size_t count) const pure nothrow @nogc
    {
        import core.bitop : popcnt;

        const block = low / (64 * blockWords);
        if (block >= filled)
            return count;
        size_t n = before[block];
        const word = low >> 6;
        foreach (w; words[block * blockWords .. word])
            n += popcnt(w);
        return n + popcnt(words[word] & ((1UL << (low & 63)) - 1));
    }

    //! The `n`-th bit set, n < `count` set
    ushort at(size_t n, size_t count) const pure nothrow @nogc
    {
        import core.bitop : popcnt;

        // The last block with no more than n before it: guessed as if the bits were spread evenly, then searched
        // for from there by halves (the bits of a bucket may crowd in a few of its blocks)
        size_t block = n * filled / count;
        size_t lo = 0, hi = filled; // before[lo] <= n, the block is below hi
        if (before[block] > n)
            hi = block;
        else
        {
            lo = block;
            if (block + 1 < filled && before[block + 1] > n)
                hi = block + 1; // the guess was right
        }
        while (hi - lo > 1)
        {
            const middle = (lo + hi) / 2;
            if (before[middle] <= n)
                lo = middle;
            else
                hi = middle;
        }
        block = lo;
        size_t left = n - before[block];
        foreach (i; block * blockWords .. (block + 1) * blockWords)
        {
            const set = popcnt(words[i]);
            if (left < set)
                return cast(ushort)(i * 64 + nthBit(words[i], left));
            left -= set;
        }
        assert(0, "fewer bits set than counted");
    }

    //! The first bit set after `low`; there is one
    ushort nextAfter(ushort low) const pure nothrow @nogc
    {
        import core.bitop : bsf;

        size_t word = low >> 6;
        ulong bits = (low & 63) == 63 ? 0 : words[word] & ~((2UL << (low & 63)) - 1);
        while (bits == 0)
            bits = words[++word];
        return cast(ushort)(word << 6 | bsf(bits));
    }

    //! @brief The places of the bits set from `low` on, each OR-ed with `upper`, into `into`
    //! @param low - a bit set, from which at least `into.length` are set (else it reads past the words)
    void copyTo(ushort low, size_t upper, size_t[] into) const pure nothrow @nogc
    {
        import core.bitop : bsf;

        size_t word = low >> 6;
        ulong bits = words[word] & ~((1UL << (low & 63)) - 1);
        foreach (ref number; into)
        {
            while (bits == 0)
                bits = words[++word];
            number = upper | word << 6 | bsf(bits);
            bits &= bits - 1;
        }
    }

    //! Sets `low`, not set, of `count` set
    void set(ushort low, size_t count) pure nothrow @nogc
    {
        const block = low / (64 * blockWords);
        if (block >= filled)
        {
            foreach (b; filled .. block + 1)
                before[b] = cast(ushort) count;
            filled = cast(uint) block + 1;
        }
        else
            foreach (b; block + 1 .. filled)
                ++before[b];
        words[low >> 6] |= 1UL << (low & 63);
    }

    //! Clears `low`, set
    void clear(ushort low) pure nothrow @nogc
    {
        const block = low / (64 * blockWords);
        foreach (b; block + 1 .. filled)
            --before[b];
        words[low >> 6] &= ~(1UL << (low & 63));
    }
}

//! The place of the `n`-th set bit of `word`, n < its bits set
private uint nthBit(ulong word, size_t n) pure nothrow @nogc @safe
{
    import core.bitop : bsf, popcnt;

    uint place = 0;
    static foreach (half; [32, 16, 8])
    {
        {
            const below = popcnt(word & ((1UL << half) - 1));
            if (n >= below)
            {
                n -= below;
                word >>= half;
                place += half;
            }
        }
    }
    foreach (i; 0 .. n)
        word &= word - 1;
    return place + bsf(word);
}

@("nthBit: the place of the n-th set bit")
unittest
{
    assert(nthBit(1, 0) == 0 && nthBit(1UL << 63, 0) == 63);
    const word = 0b1011UL | 1UL << 40 | 1UL << 63;
    assert(nthBit(word, 0) == 0 && nthBit(word, 1) == 1 && nthBit(word, 2) == 3);
    assert(nthBit(word, 3) == 40 && nthBit(word, 4) == 63);
    assert(nthBit(ulong.max, 37) == 37);
}

version (unittest)
{
    private uint[] contents(ref const SortedNumbers numbers)
    {
        uint[] r;
        foreach (i; numbers.first .. numbers.length)
            r ~= numbers[i];
        return r;
    }

    //! Checks that `numbers` holds `expected` (from its first() on) and finds each by lowerBound
    private void check(ref const SortedNumbers numbers, const(uint)[] expected, string what)
    {
        import std.format : format;

        assert(numbers.length - numbers.first == expected.length,
            format("%s: %s numbers, not %s", what, numbers.length - numbers.first, expected.length));
        foreach (i, v; expected)
        {
            const position = numbers.first + i;
            assert(numbers[position] == v, format("%s: [%s] is %s, not %s", what, position, numbers[position], v));
            assert(numbers.lowerBound(v) == position, format("%s: lowerBound(%s) is %s, not %s", what, v,
                numbers.lowerBound(v), position));
        }
    }
}

@("SortedNumbers: empty, it holds no number and takes no memory")
unittest
{
    SortedNumbers numbers;
    assert(numbers.length == 0 && numbers.first == 0);
    assert(numbers.lowerBound(0) == 0 && numbers.lowerBound(uint.max) == 0);
    assert(numbers.reservedBytes == 0);
}

@("SortedNumbers: numbers appended over many buckets are read by position and found by lowerBound")
unittest
{
    SortedNumbers numbers;
    uint[] expected = [0, 1, 65_535, 65_536, 65_537, 3 * 65_536 + 7, 1_000_000, uint.max - 1, uint.max];
    assert(numbers.append(expected[0 .. 4]));
    foreach (v; expected[4 .. $])
        assert(numbers.append(v));
    check(numbers, expected, "appended");
    assert(numbers.lowerBound(2) == 2, "between two numbers: the next one");
    assert(numbers.lowerBound(65_536 * 2) == 5, "in an empty bucket: the first number after it");
    assert(numbers.lowerBound(999_999) == 6);
}

@("SortedNumbers: a bucket past arrayLimit numbers becomes a bitmap, as heavy at most as the array")
unittest
{
    SortedNumbers sparse, dense;
    foreach (uint v; 0 .. SortedNumbers.arrayLimit)
        assert(sparse.append(v * 16));
    const arrayBytes = sparse.reservedBytes;
    assert(arrayBytes >= SortedNumbers.arrayLimit * ushort.sizeof, "2 bytes a number in an array");

    foreach (uint v; 0 .. 65_536 * 3)
        assert(dense.append(v));
    check(dense, () { uint[] r; foreach (uint v; 0 .. 65_536 * 3) r ~= v; return r; }(), "dense");
    // Three buckets, each as heavy as the array but for its counts and its place in the directory
    assert(dense.reservedBytes < 3 * (arrayBytes + arrayBytes / 8), "a bitmap a bucket");
}

@("SortedNumbers: a few numbers far apart take a few bytes each and the directory, not a chunk")
unittest
{
    SortedNumbers numbers;
    foreach (uint v; 0 .. 100)
        assert(numbers.append(v * 1_000_000)); // over 1 511 buckets
    // Small arrays and the directory, where 4 bytes a number took a whole chunk
    import utils.chunked_array : ChunkedArray;

    assert(numbers.reservedBytes < ChunkedArray!uint.chunkLength * uint.sizeof / 4, "small arrays and the directory");
}

@("SortedNumbers.insertSorted: in place, a bucket full of an array becomes a bitmap, held numbers stay once")
unittest
{
    SortedNumbers numbers;
    uint[] expected;
    foreach (uint v; 0 .. SortedNumbers.arrayLimit)
        expected ~= v * 2 + 65_536; // the second bucket, every other number
    assert(numbers.append(5));
    assert(numbers.append(expected));
    assert(numbers.append(1_000_000));
    expected = 5 ~ expected ~ 1_000_000;

    assert(numbers.insertSorted(65_536 + 3), "the bucket becomes a bitmap");
    assert(numbers.insertSorted(65_536 + 3) && numbers.length == expected.length + 1, "held: once");
    assert(numbers.insertSorted(4) && numbers.insertSorted(2_000_000) && numbers.insertSorted(70_000_000));
    import std.algorithm : sort;
    expected ~= [65_536 + 3, 4, 2_000_000, 70_000_000];
    expected.sort();
    check(numbers, expected, "inserted");
}

@("SortedNumbers.removeSorted: from an array and from a bitmap, the positions after it move up")
unittest
{
    SortedNumbers numbers;
    foreach (uint v; 0 .. 65_536)
        assert(numbers.append(v)); // a bitmap
    assert(numbers.append([70_000u, 70_010, 70_020])); // an array
    assert(numbers.removeSorted(100) && !numbers.removeSorted(100), "removed once");
    assert(numbers.removeSorted(70_010) && !numbers.removeSorted(70_011));
    assert(numbers.length == 65_536 + 1);
    assert(numbers[100] == 101 && numbers[65_534] == 65_535);
    assert(numbers[65_535] == 70_000 && numbers[65_536] == 70_020);
    assert(numbers.lowerBound(100) == 100 && numbers.lowerBound(70_010) == 65_536);
}

@("SortedNumbers.releaseBefore: the positions stay, the buckets wholly before give their memory back")
unittest
{
    SortedNumbers numbers;
    foreach (uint v; 0 .. 4 * 65_536)
        assert(numbers.append(v));
    const before = numbers.reservedBytes;
    numbers.releaseBefore(2 * 65_536 + 10);
    assert(numbers.first == 2 * 65_536 + 10 && numbers.length == 4 * 65_536);
    assert(numbers.reservedBytes < before, "two bitmaps given back");
    assert(numbers[2 * 65_536 + 10] == 2 * 65_536 + 10);
    assert(numbers.lowerBound(0) == numbers.first, "a value below them all: the first left");
    assert(numbers.lowerBound(65_536 * 3) == 65_536 * 3);

    assert(numbers.insertSorted(4 * 65_536 + 5) && numbers.removeSorted(3 * 65_536));
    assert(numbers[3 * 65_536] == 3 * 65_536 + 1);
}

@("SortedNumbers.releaseBefore: a number above those gone, in a bucket let go, is inserted at first and removed")
unittest
{
    SortedNumbers numbers;
    assert(numbers.append([100u, 70_000, 200_000, 200_100]));
    // The numbers below 150 000 go: the first left is 200 000, the buckets 0 .. 2 are let go
    numbers.releaseBefore(numbers.lowerBound(150_000));
    assert(numbers.first == 2);
    size_t position;
    assert(!numbers.positionOf(150_100, position) && position == 2, "where it would be: the first left");
    assert(!numbers.removeSorted(150_100), "not held");
    assert(numbers.insertSorted(150_100) && numbers.length == 5);
    check(numbers, [150_100u, 200_000, 200_100], "inserted in a bucket let go");
    assert(numbers.positionOf(150_100, position) && position == 2);
    assert(numbers.insertSorted(131_073), "before it, in the same bucket");
    check(numbers, [131_073u, 150_100, 200_000, 200_100], "two inserted");
    assert(numbers.removeSorted(131_073) && numbers.removeSorted(150_100) && !numbers.removeSorted(150_100));
    check(numbers, [200_000u, 200_100], "removed");
}

@("SortedNumbers.releaseBefore: past every number, a number appended into a bucket let go is read")
unittest
{
    SortedNumbers numbers;
    assert(numbers.append([1u, 200_000]));
    assert(numbers.removeSorted(200_000)); // the last bucket stays, empty
    numbers.releaseBefore(numbers.length); // the buckets before the last one go, 1's too
    assert(numbers.append(70_000), "into a bucket let go");
    check(numbers, [70_000u], "appended");
}

@("SortedNumbers.releaseBefore: past every number, the numbers appended after it are read")
unittest
{
    SortedNumbers numbers;
    assert(numbers.append([1u, 2, 70_000]));
    numbers.releaseBefore(3);
    assert(numbers.first == 3 && numbers.length == 3);
    assert(numbers.lowerBound(80_000) == 3);
    assert(numbers.append([70_001u, 200_000]), "into the last bucket kept, and a new one");
    check(numbers, [70_001u, 200_000], "after the release");
    numbers.clear();
    assert(numbers.length == 0 && numbers.first == 0 && numbers.reservedBytes == 0);
    assert(numbers.append(7) && numbers[0] == 7);
}

@("SortedNumbers.positionOf: the position of a number held, in an array and in a bitmap; of one not held or gone, where it would be")
unittest
{
    SortedNumbers numbers;
    foreach (uint v; 0 .. 65_536)
        assert(numbers.append(v * 2)); // a bitmap in the first two buckets
    assert(numbers.append([200_000u, 200_005]));
    size_t position;
    assert(numbers.positionOf(10, position) && position == 5);
    assert(numbers.positionOf(131_070, position) && position == 65_535);
    assert(numbers.positionOf(200_005, position) && position == 65_537);
    assert(!numbers.positionOf(11, position) && position == 6, "not held: where it would be");
    assert(!numbers.positionOf(200_001, position) && position == 65_537);
    assert(!numbers.positionOf(300_000, position) && position == 65_538, "past every bucket");
    numbers.releaseBefore(65_536 + 1);
    assert(!numbers.positionOf(10, position) && position == 65_537, "gone: the first left");
    assert(!numbers.positionOf(200_000, position) && position == 65_537, "gone, in the bucket kept");
    assert(numbers.positionOf(200_005, position) && position == 65_537);
}

@("SortedNumbers.copyTo: the numbers of a run of positions over arrays and bitmaps, as opIndex reads them")
unittest
{
    import std.random : Random, uniform, uniform01;

    auto rnd = Random(7);
    foreach (density; [0.0005, 0.06, 0.5, 1.0])
    {
        SortedNumbers numbers;
        foreach (uint v; 0 .. 5 * 65_536)
            if (uniform01(rnd) < density)
                assert(numbers.append(v));
        numbers.releaseBefore(numbers.length / 5);
        size_t[300] into;
        foreach (step; 0 .. 200)
        {
            const count = uniform(0, into.length + 1, rnd) % (numbers.length - numbers.first + 1);
            const position = uniform(numbers.first, numbers.length - count + 1, rnd);
            numbers.copyTo(position, into[0 .. count]);
            foreach (i; 0 .. count)
                assert(into[i] == numbers[position + i], "the number at each position");
        }
        numbers.copyTo(numbers.length, into[0 .. 0]); // none past the end
    }
}

@("SortedNumbers: a bitmap whose numbers crowd in a few blocks, at either end or apart, reads each by position")
unittest
{
    foreach (const(uint)[] ranges; [[60_000u, 65_536], [0u, 5_000], [0u, 3_000, 62_000, 65_536], [30_000u, 35_000]])
    {
        SortedNumbers numbers;
        uint[] expected;
        for (size_t r = 0; r < ranges.length; r += 2)
            foreach (uint v; ranges[r] .. ranges[r + 1])
                expected ~= 65_536 + v;
        assert(numbers.append(expected) && expected.length > SortedNumbers.arrayLimit, "a bitmap");
        check(numbers, expected, "crowded");
    }
}

@("SortedNumbers.Cursor: positions read in a row, back, by jumps and after a change, as opIndex reads them")
unittest
{
    import std.random : Random, uniform, uniform01;

    auto rnd = Random(3);
    foreach (density; [0.001, 0.05, 0.9])
    {
        SortedNumbers numbers;
        uint[] all;
        foreach (uint v; 0 .. 4 * 65_536)
            if (uniform01(rnd) < density)
                all ~= v;
        assert(numbers.append(all));
        SortedNumbers.Cursor cursor;
        foreach (position; 0 .. numbers.length) // every one in a row, over the buckets
            assert(numbers.at(position, cursor) == all[position], "in a row");
        foreach (step; 0 .. 2_000)
        {
            const position = uniform(numbers.first, numbers.length, rnd);
            foreach (p; position .. position + 3 < numbers.length ? position + 3 : numbers.length)
                assert(numbers.at(p, cursor) == numbers[p], "a jump, then in a row");
            if (step % 100 == 0) // a change moves the positions after it
            {
                // Above those let go
                const v = uniform(numbers.first < numbers.length ? numbers[numbers.first] + 1 : 0, 4u * 65_536, rnd);
                size_t at;
                if (numbers.positionOf(v, at) ? numbers.removeSorted(v) : numbers.insertSorted(v))
                    if (at < numbers.length)
                        assert(numbers.at(at, cursor) == numbers[at], "after a change");
            }
            if (step == 1_000)
            {
                numbers.releaseBefore((numbers.first + numbers.length) / 2);
                assert(numbers.at(numbers.first, cursor) == numbers[numbers.first], "after a release");
            }
        }
    }
}

@("SortedNumbers.Cursor: the next position of a bitmap after one inserted before the cursor reads anew")
unittest
{
    SortedNumbers numbers;
    foreach (uint v; 0 .. 5_000)
        assert(numbers.append(v * 2));
    SortedNumbers.Cursor cursor;
    assert(numbers.at(10, cursor) == 20);
    assert(numbers.insertSorted(3)); // [0, 2, 3, 4, ...]: position 11 is 20 now
    assert(numbers.at(11, cursor) == 20, "moved by the insert");
    assert(numbers.removeSorted(3) && numbers.at(11, cursor) == 22, "moved back");
}

@("SortedNumbers: random sets of every density hold what a plain array holds, through inserts and removes")
unittest
{
    import std.algorithm : canFind, countUntil, remove, sort;
    import std.random : Random, uniform, uniform01;

    auto rnd = Random(42);
    // How likely a number is held: nearly none, around the array limit, nearly all
    foreach (density; [0.0005, 0.06, 0.07, 0.5, 0.999])
    {
        SortedNumbers numbers;
        uint[] expected;
        foreach (uint v; 0 .. 5 * 65_536)
            if (uniform01(rnd) < density)
                expected ~= v;
        assert(numbers.append(expected));
        check(numbers, expected, "appended");
        foreach (step; 0 .. 300)
        {
            const v = uniform(0u, 6u * 65_536, rnd);
            if (uniform01(rnd) < 0.5)
            {
                assert(numbers.insertSorted(v));
                if (!expected.canFind(v))
                {
                    expected ~= v;
                    expected.sort();
                }
            }
            else
            {
                const i = expected.countUntil(v);
                assert(numbers.removeSorted(v) == (i >= 0));
                if (i >= 0)
                    expected = expected.remove(i);
            }
        }
        check(numbers, expected, "changed");
        foreach (step; 0 .. 300)
        {
            const v = uniform(0u, 7u * 65_536, rnd);
            const bound = expected.countUntil!(e => e >= v);
            assert(numbers.lowerBound(v) == (bound < 0 ? expected.length : bound));
        }
    }
}

@("SortedNumbers.replaceFrom: the numbers from the bucket of a value on replaced by another's buckets; no memory but the directory's")
unittest
{
    import std.algorithm : filter;
    import std.array : array;
    import std.format : format;
    import std.random : Random, uniform, uniform01;
    import utils.big_memory : withAllocationsFailing;

    auto rnd = Random(9);
    foreach (density; [0.001, 0.06, 0.5, 0.999])
    {
        uint[] all;
        foreach (uint v; 0 .. 4 * 65_536)
            if (uniform01(rnd) < density)
                all ~= v;
        uint[] cuts = [65_536 + 300, 2 * 65_536, 0, 5 * 65_536];
        foreach (step; 0 .. 6)
            cuts ~= uniform(0u, 4u * 65_536, rnd);
        foreach (cut; cuts)
        {
            // The tail: the numbers of the bucket of `cut` below it as they were, then others
            const start = SortedNumbers.bucketStart(cut);
            uint[] more = all.filter!(v => v >= start && v < cut).array;
            foreach (uint v; cut .. cut + 3 * 65_536)
                if (uniform01(rnd) < density)
                    more ~= v;
            SortedNumbers numbers, tail;
            assert(numbers.append(all) && tail.append(more));
            SortedNumbers.Cursor cursor;
            if (numbers.length)
                numbers.at(numbers.length - 1, cursor);
            if (more.length)
                assert(numbers.reachBucket(more[$ - 1] >> 16), "the directory: what alone takes memory");
            withAllocationsFailing({ assert(numbers.replaceFrom(cut, tail)); });
            auto expected = all.filter!(v => v < start).array ~ more;
            check(numbers, expected, format("density %s, from %s", density, cut));
            assert(tail.length == 0 && tail.reservedBytes == 0, "its buckets taken");
            if (expected.length)
                assert(numbers.at(expected.length - 1, cursor) == expected[$ - 1], "a cursor read anew");
            assert(numbers.append(cut + 4 * 65_536), "appended after it");
            check(numbers, expected ~ (cut + 4 * 65_536), "appended");
        }
    }
}
