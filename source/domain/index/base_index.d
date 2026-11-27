//! The base of the filter and search indexes of a log: entries that grow by chunks and
//! never move. The offset index is compact, of its own (domain/index/offset_index).
module domain.index.base_index;

import utils.chunked_array;

//! An index of a log: grows as it fills (see ChunkedArray), its entries
//! don't move, so the indexing thread may read them while the UI thread
//! appends, and the other way round, as LogIndex does.
struct BaseIndex(T)
{
    alias Type = T;
    private ChunkedArray!Type _data;

    //! Memory the index has taken, in bytes
    size_t reservedBytes() const pure nothrow @nogc
    {
        return _data.allocatedChunks * _data.chunkLength * Type.sizeof;
    }

    //! @return false if the index is full (2^32 entries) or out of memory
    bool append(Type value) nothrow @nogc
    {
        return _data.append(value);
    }

    //! @return false if the slice doesn't fit
    bool append(const(Type)[] slice) nothrow @nogc
    {
        return _data.append(slice);
    }

    //! The first entry left (releaseBefore): those before it are gone, the positions stay
    size_t first() const pure nothrow @nogc
    {
        return _data.first;
    }

    //! @brief Lets the entries before `position` go, their memory in whole chunks: nobody reads
    //! them from now on. @param position - first <= position <= length
    void releaseBefore(size_t position) nothrow @nogc
    {
        _data.releaseBefore(position);
    }

    //! @brief For an index sorted ascending: position of the first element >= value, among
    //! those left (first). Templated, so it is only instantiated for comparable element types.
    size_t lowerBound()(Type value) const pure nothrow @nogc
    {
        size_t lo = _data.first, hi = _data.length;
        while (lo < hi)
        {
            const mid = lo + (hi - lo) / 2;
            if (_data[mid] < value)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo;
    }

    //! @brief Inserts `value` keeping the index sorted; no-op if already present.
    //! @return false if the index is full (2^32 entries) or out of memory
    bool insertSorted()(Type value) nothrow @nogc
    {
        const pos = lowerBound(value);
        if (pos < _data.length && _data[pos] == value)
            return true;
        return _data.insertAt(pos, value);
    }

    //! @brief Removes `value` from a sorted index.
    //! @return false if it was not present
    bool removeSorted()(Type value) nothrow @nogc
    {
        const pos = lowerBound(value);
        if (pos < _data.length && _data[pos] == value)
            return _data.removeAt(pos);
        return false;
    }

    Type opIndex(size_t i) const pure nothrow @nogc
    {
        return _data[i];
    }


    size_t length() const pure nothrow @nogc
    {
        return _data.length;
    }

    void clear() nothrow @nogc
    {
        _data.clear();
    }
}

@("BaseIndex.releaseBefore: the sorted search starts at the first entry left, an insert or remove after it")
unittest
{
    BaseIndex!uint index;
    foreach (uint record; 0 .. 70_000) // past the first chunk of 64K
        assert(index.append(record * 2));
    index.releaseBefore(66_000);
    assert(index.first == 66_000 && index.length == 70_000);
    assert(index.reservedBytes == 64 * 1024 * uint.sizeof, "the first chunk given back");

    assert(index.lowerBound(0) == 66_000, "a value below them all: the first left, not a freed one");
    assert(index.lowerBound(132_001) == 66_001);
    assert(index.insertSorted(132_001) && index[66_001] == 132_001 && index.length == 70_001);
    assert(index.removeSorted(132_001) && index[66_001] == 132_002);
}

@("BaseIndex: sorted insert and remove")
unittest
{
    BaseIndex!uint index;
    assert(index.append([2u, 5, 9]));

    assert(index.insertSorted(7)); // [2, 5, 7, 9]
    assert(index.insertSorted(0)); // [0, 2, 5, 7, 9]
    assert(index.insertSorted(5) && index.length == 5, "present values are not duplicated");
    assert(index[0] == 0 && index[3] == 7 && index[4] == 9);

    assert(index.removeSorted(5)); // [0, 2, 7, 9]
    assert(!index.removeSorted(5), "already removed");
    assert(index.length == 4 && index[2] == 7);
    assert(index.lowerBound(8) == 3 && index.lowerBound(100) == 4);
}
