//! radixSort: sorts uint numbers in O(n) by their bytes (least significant first), stable.
module utils.radix_sort;

//! @brief Sorts `items` in ascending order of `key(item)`, stable: items of equal keys keep their order.
//! Four passes of a byte each over the keys at most (a pass in which every key has the same byte is skipped).
//! @param key - the uint key of an item, cheap: it is read once a pass
//! @param scratch - as long as `items`, its contents left undefined
void radixSort(alias key = (uint item) => item)(uint[] items, uint[] scratch) pure nothrow @nogc
{
    assert(scratch.length == items.length, "the scratch as long as the items");
    uint[] from = items, to = scratch;
    foreach (shift; [0, 8, 16, 24])
    {
        size_t[256] counts;
        foreach (item; from)
            ++counts[key(item) >> shift & 0xFF];
        if (counts[key(from.length ? from[0] : 0) >> shift & 0xFF] == from.length)
            continue; // one byte for all: the pass would change nothing
        size_t at;
        foreach (ref count; counts)
        {
            const n = count;
            count = at;
            at += n;
        }
        foreach (item; from)
            to[counts[key(item) >> shift & 0xFF]++] = item;
        auto swapped = from;
        from = to;
        to = swapped;
    }
    if (from.ptr !is items.ptr)
        items[] = from[];
}

@("radixSort: numbers come out as std.algorithm.sort orders them")
unittest
{
    import std.algorithm : sort;
    import std.random : Random, uniform;

    auto random = Random(7);
    foreach (length; [0, 1, 2, 255, 1000, 70_000])
    {
        auto items = new uint[length];
        foreach (ref item; items)
            item = uniform!uint(random);
        auto expected = items.dup;
        expected.sort();
        radixSort(items, new uint[length]);
        assert(items == expected, "sorted");
    }
}

@("radixSort: numbers of a narrow range, all of one byte in most places, are sorted")
unittest
{
    uint[] items = [0x0102_0305, 0x0102_0301, 0x0102_0304, 0x0102_0301, 0x0102_0300];
    radixSort(items, new uint[items.length]);
    assert(items == [0x0102_0300, 0x0102_0301, 0x0102_0301, 0x0102_0304, 0x0102_0305]);
}

@("radixSort: items of equal keys keep their order")
unittest
{
    // The key is the upper half: the lower half tells the order they came in
    uint[] items = [0x0002_0000, 0x0001_0001, 0x0002_0002, 0x0001_0003, 0x0000_0004];
    radixSort!((uint item) => item >> 16)(items, new uint[items.length]);
    assert(items == [0x0000_0004, 0x0001_0001, 0x0001_0003, 0x0002_0000, 0x0002_0002]);
}
