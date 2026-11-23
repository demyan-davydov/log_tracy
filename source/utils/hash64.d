//! Hash64: a 64-bit hash of a stream of values (UTF-16 code units, numbers), fed piece by
//! piece without building the whole text, and of bytes (hashOf): what picks the place of a key
//! in a table. A hash never tells two keys apart for sure: two different keys may share one, and
//! a table that must not merge them compares the keys themselves (the bytes of a key:
//! log_core/column_key). The odds of a shared hash, about n²/2⁶⁵ for n keys, hold only for a hash
//! that behaves at random: this mix of our own was never checked on the texts of logs. Not for
//! anything an adversary chooses.
module utils.hash64;

//! The hash of a key (Hash64.value, hashOf): equal keys have equal hashes; two different keys may
//! share one, so a hash alone is never their equality
alias KeyHash = ulong;

//! @brief A hash being fed: put() the values in order, then value(). The same values put in
//! any pieces give the same hash
struct Hash64
{
    private ulong _state = 0x9E37_79B9_7F4A_7C15;
    private ulong _units; // up to 4 code units waiting, the first in the low bits
    private uint _waiting; // how many
    private ulong _length; // the code units and numbers put

    //! @brief Feeds one code unit
    void put(wchar unit) pure nothrow @nogc @safe
    {
        _units |= ulong(unit) << (16 * _waiting);
        if (++_waiting == 4)
            flush();
        ++_length;
    }

    //! @brief Feeds code units
    void put(scope const(wchar)[] units) pure nothrow @nogc @safe
    {
        foreach (unit; units)
            put(unit);
    }

    //! @brief Feeds a number: apart from the code units around it (a text and a number never
    //! share a hash by accident of their bits)
    void put(ulong number) pure nothrow @nogc @safe
    {
        if (_waiting)
            flush();
        mix(number ^ 0xA076_1D64_78BD_642F);
        ++_length;
    }

    //! @returns the hash of what was put
    KeyHash value() const pure nothrow @nogc @safe
    {
        Hash64 copy = this;
        if (copy._waiting)
            copy.flush();
        return finalMix(copy._state ^ copy._length);
    }

    private void flush() pure nothrow @nogc @safe
    {
        mix(_units);
        _units = 0;
        _waiting = 0;
    }

    private void mix(ulong word) pure nothrow @nogc @safe
    {
        _state = rotateLeft((_state ^ finalMix(word)) * 0xE703_7ED1_A0B4_28DB, 29);
    }
}

//! @returns the hash of `bytes`: of their 8-byte words and of their length (so that bytes and the
//!   same bytes with a zero more are apart)
KeyHash hashOf(scope const(ubyte)[] bytes) pure nothrow @nogc @safe
{
    import std.bitmanip : littleEndianToNative;

    Hash64 hash;
    size_t i = 0;
    for (; i + 8 <= bytes.length; i += 8)
        hash.put(littleEndianToNative!ulong(bytes[i .. i + 8][0 .. 8]));
    ulong tail;
    foreach (k; i .. bytes.length)
        tail |= ulong(bytes[k]) << (8 * (k - i));
    hash.put(tail);
    hash.put(ulong(bytes.length));
    return hash.value;
}

//! @returns `x` with its bits mixed (the finalizer of MurmurHash3): a key spread over a table
ulong finalMix(ulong x) pure nothrow @nogc @safe
{
    x ^= x >> 33;
    x *= 0xFF51_AFD7_ED55_8CCD;
    x ^= x >> 33;
    x *= 0xC4CE_B9FE_1A85_EC53;
    x ^= x >> 33;
    return x;
}

private ulong rotateLeft(ulong x, uint bits) pure nothrow @nogc @safe
{
    return (x << bits) | (x >> (64 - bits));
}

@("Hash64: the same values in any pieces hash alike, different ones don't")
unittest
{
    Hash64 whole, pieces;
    whole.put("Retry # of # for id=#"w);
    pieces.put("Retry # o"w);
    pieces.put("f # for id=#"w);
    assert(whole.value == pieces.value);

    Hash64 other;
    other.put("Retry # of # for id=?"w);
    assert(other.value != whole.value);

    // A text and its prefix, empty or not, are different
    Hash64 empty, shorter;
    shorter.put("Retry # of # for id="w);
    assert(empty.value != shorter.value && shorter.value != whole.value);
}

@("Hash64: a number is apart from the text around it")
unittest
{
    Hash64 a, b;
    a.put("ab"w);
    a.put(ulong(1));
    b.put("a"w);
    b.put(ulong(1));
    b.put("b"w);
    assert(a.value != b.value);

    Hash64 c, d;
    c.put(ulong(1));
    d.put(ulong(2));
    assert(c.value != d.value);
}

@("Hash64: no collision among a million short texts")
unittest
{
    import std.conv : to;

    bool[ulong] seen;
    foreach (i; 0 .. 1_000_000)
    {
        Hash64 h;
        h.put(i.to!wstring);
        seen[h.value] = true;
    }
    assert(seen.length == 1_000_000);
}

@("hashOf: the hash of bytes; bytes and the same bytes with a zero more apart")
unittest
{
    immutable ubyte[] a = [1, 2, 3], b = [1, 2, 3, 0];
    assert(hashOf(a) == hashOf(a.dup) && hashOf(a) != hashOf(b));
    assert(hashOf(null) == hashOf([]));
}
