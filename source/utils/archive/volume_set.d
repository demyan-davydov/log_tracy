//! VolumeSet: the bytes of the volumes of an archive, one after another, read as one, each volume a
//! slice of its own (a mapped file): what reads an archive reads it through. Knows nothing of files
//! nor of logs. Sciter-free.
module utils.archive.volume_set;

import utils.archive.stream : endsTooEarly;

//! The bytes of the volumes of an archive, one after another, read as one: an offset in it is one
//! in the archive
struct VolumeSet
{
    //! The most bytes bytesAt copies, of a record that lies across volumes: the headers of the
    //! records of a zip, never the bytes of a file
    enum size_t maxCopied = 1 << 18;

    private const(ubyte[])[] _volumes;
    private ulong[] _starts; // where each volume starts, and the length of all after them

    //! @param volumes - the bytes of each, in their order, which stay readable while it is read
    this(const(ubyte[])[] volumes) pure nothrow @safe
    {
        _volumes = volumes;
        _starts = new ulong[volumes.length + 1];
        foreach (i, v; volumes)
            _starts[i + 1] = _starts[i] + v.length;
    }

    //! Of all the volumes
    ulong length() const pure nothrow @nogc @safe => _starts.length ? _starts[$ - 1] : 0;

    //! How many volumes
    size_t count() const pure nothrow @nogc @safe => _volumes.length;

    //! Where volume `i` starts in the archive (a zip of volumes tells offsets in its volume)
    ulong startOf(size_t i) const pure nothrow @nogc @safe => _starts[i];

    //! @brief The `count` bytes at `at`: a slice of its volume if they lie in one, else a copy
    //! (at most maxCopied)
    //! @throws ArchiveException if the archive ends before them
    const(ubyte)[] bytesAt(ulong at, size_t count) const
    {
        if (at > length || count > length - at)
            throw endsTooEarly();
        if (count == 0)
            return null;
        size_t i = volumeAt(at);
        auto offset = cast(size_t) (at - _starts[i]);
        if (count <= _volumes[i].length - offset)
            return _volumes[i][offset .. offset + count];
        assert(count <= maxCopied, "a copy across volumes is of a header, not of the bytes of a file");
        auto copy = new ubyte[count];
        for (size_t done; done < count; ++i, offset = 0)
        {
            const part = _volumes[i].length - offset < count - done ? _volumes[i].length - offset : count - done;
            copy[done .. done + part] = _volumes[i][offset .. offset + part];
            done += part;
        }
        return copy;
    }

    //! @brief The parts of the volumes the `count` bytes at `at` lie in, in their order: no copy, what
    //! a stream of the bytes of a file reads (SliceStream, InflateStream)
    //! @throws ArchiveException if the archive ends before them
    const(ubyte)[][] slices(ulong at, ulong count) const
    {
        if (at > length || count > length - at)
            throw endsTooEarly();
        const(ubyte)[][] parts;
        if (!count)
            return parts;
        auto offset = cast(size_t) (at - _starts[volumeAt(at)]);
        for (size_t i = volumeAt(at); count; ++i, offset = 0)
        {
            const rest = _volumes[i].length - offset;
            if (!rest)
                continue;
            const n = count < rest ? cast(size_t) count : rest;
            parts ~= _volumes[i][offset .. offset + n];
            count -= n;
        }
        return parts;
    }

    //! The volume byte `at` (< length) is in: the last of those that start at it or before (empty
    //! ones start where the next does)
    private size_t volumeAt(ulong at) const pure nothrow @nogc @safe
    {
        size_t low = 0, high = _volumes.length; // _starts[low] <= at < _starts[high]
        while (high - low > 1)
        {
            const middle = (low + high) / 2;
            if (_starts[middle] <= at)
                low = middle;
            else
                high = middle;
        }
        return low;
    }
}

@("VolumeSet: a slice of its volume where the bytes lie in one, a copy across volumes")
unittest
{
    const ubyte[] a = [1, 2, 3], b = [4], c = [5, 6, 7, 8];
    const set = VolumeSet([a, b, c]);
    assert(set.length == 8 && set.count == 3);
    assert(set.startOf(0) == 0 && set.startOf(1) == 3 && set.startOf(2) == 4);
    const inA = set.bytesAt(1, 2);
    assert(inA == [2, 3] && inA.ptr is &a[1], "a slice of the volume, no copy");
    const inC = set.bytesAt(5, 3);
    assert(inC == [6, 7, 8] && inC.ptr is &c[1]);
    assert(set.bytesAt(2, 4) == [3, 4, 5, 6], "across three volumes");
    assert(set.bytesAt(8, 0).length == 0, "nothing at the end");
}

@("VolumeSet.slices: the parts of the volumes the bytes lie in, no copy; past the end an ArchiveException")
unittest
{
    import std.exception : assertThrown;
    import utils.archive.stream : ArchiveException;

    const ubyte[] a = [1, 2, 3], none = [], b = [4], c = [5, 6, 7, 8];
    const set = VolumeSet([a, none, b, c]);
    const across = set.slices(1, 5);
    assert(across.length == 3 && across[0] == [2, 3] && across[0].ptr is &a[1] && across[1] == [4]
        && across[2] == [5, 6] && across[2].ptr is &c[0]);
    assert(set.slices(0, 8).length == 3, "no empty part");
    assert(set.slices(5, 2) == [[6, 7]]);
    assert(set.slices(8, 0).length == 0);
    assertThrown!ArchiveException(set.slices(7, 2));
}

@("VolumeSet: empty volumes are skipped, bytes past the end are an ArchiveException")
unittest
{
    import std.exception : assertThrown;
    import utils.archive.stream : ArchiveException;

    const ubyte[] a = [1, 2], none = [], b = [3];
    const set = VolumeSet([a, none, b]);
    assert(set.length == 3 && set.startOf(1) == 2 && set.startOf(2) == 2);
    assert(set.bytesAt(1, 2) == [2, 3]);
    assert(set.bytesAt(2, 1) == [3]);
    assertThrown!ArchiveException(set.bytesAt(2, 2));
    assertThrown!ArchiveException(set.bytesAt(9, 1));
}
