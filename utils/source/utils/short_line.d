//! A short text made on the stack (ShortLine), with numbers in decimal and hex: the pieces of
//! a line that decoders of binary records write without allocating.
module utils.short_line;

//! A short text made on the stack, for a piece of a line a decoder writes (a header, an
//! address); what doesn't fit is dropped
struct ShortLine
{
    private enum capacity = 128; // characters
    private char[capacity] _chars;
    private size_t _length;

    const(char)[] text() const pure nothrow @nogc return
    {
        return _chars[0 .. _length];
    }

    ref ShortLine put(const(char)[] s) pure nothrow @nogc return
    {
        foreach (c; s)
            if (_length < _chars.length)
                _chars[_length++] = c;
        return this;
    }

    //! `0x` and `digits` uppercase hex digits
    ref ShortLine hex(ulong value, uint digits) pure nothrow @nogc return
    {
        put("0x");
        foreach_reverse (i; 0 .. digits)
        {
            const nibble = (value >> (i * 4)) & 0xF;
            const char c = cast(char)(nibble < 10 ? '0' + nibble : 'A' + nibble - 10);
            put((&c)[0 .. 1]);
        }
        return this;
    }

    //! Lowercase hex without leading zeros, as a group of an IPv6 address
    ref ShortLine hexLower(uint value) pure nothrow @nogc return
    {
        bool started;
        foreach_reverse (i; 0 .. 4)
        {
            const nibble = (value >> (i * 4)) & 0xF;
            if (nibble == 0 && !started && i != 0)
                continue;
            started = true;
            const char c = cast(char)(nibble < 10 ? '0' + nibble : 'a' + nibble - 10);
            put((&c)[0 .. 1]);
        }
        return this;
    }

    //! An IPv4 address of 4 bytes in network order: `10.0.0.1`
    ref ShortLine ipv4(const(ubyte)[] address) pure nothrow @nogc return
    {
        foreach (i, b; address[0 .. 4])
        {
            if (i)
                put(".");
            dec(b);
        }
        return this;
    }

    //! An IPv6 address of 16 bytes in network order, as RFC 5952 writes it
    ref ShortLine ipv6(const(ubyte)[] address) pure nothrow @nogc return
    {
        uint group(size_t i)
        {
            return address[i * 2] << 8 | address[i * 2 + 1];
        }

        // An IPv4-mapped address (::ffff:0:0/96): its IPv4 part in dotted quad
        bool mapped = group(5) == 0xFFFF;
        foreach (i; 0 .. 5)
            mapped = mapped && group(i) == 0;
        if (mapped)
        {
            put("::ffff:");
            foreach (i; 12 .. 16)
            {
                if (i != 12)
                    put(".");
                dec(address[i]);
            }
            return this;
        }

        // The longest run of two zero groups or more, the first of equal ones, becomes "::"
        size_t runStart = 8, runLength;
        for (size_t i = 0; i < 8;)
        {
            size_t j = i;
            while (j < 8 && group(j) == 0)
                ++j;
            if (j - i > runLength && j - i >= 2)
            {
                runStart = i;
                runLength = j - i;
            }
            i = j == i ? i + 1 : j;
        }
        foreach (i; 0 .. 8)
        {
            if (i == runStart)
                put("::");
            if (i >= runStart && i < runStart + runLength)
                continue;
            if (i && i != runStart + runLength)
                put(":");
            hexLower(group(i));
        }
        return this;
    }

    ref ShortLine dec(ulong value) pure nothrow @nogc return
    {
        char[20] digits;
        size_t count;
        do
        {
            digits[count++] = cast(char)('0' + value % 10);
            value /= 10;
        }
        while (value);
        foreach_reverse (i; 0 .. count)
            put(digits[i .. i + 1]);
        return this;
    }
}

@("ShortLine: text, hex with its digits, lowercase hex without leading zeros, decimal; what doesn't fit is dropped")
unittest
{
    ShortLine t;
    t.put("a ").hex(0x7B, 4).put(" ").hexLower(0x0012).put(" ").hexLower(0).put(" ").dec(0).put(" ").dec(30_501);
    assert(t.text == "a 0x007B 12 0 0 30501", t.text);

    ShortLine full;
    full.put("a");
    foreach (_; 0 .. ShortLine.capacity)
        full.put("x");
    assert(full.text.length == ShortLine.capacity && full.text[0] == 'a', "the start kept, the rest dropped");
}

@("ShortLine.ipv6: the longest run of zero groups as ::, the first of equal ones, none of one group")
unittest
{
    string of(const(ubyte)[] address)
    {
        ShortLine t;
        return t.ipv6(address).text.idup;
    }

    ubyte[16] a;
    assert(of(a) == "::");
    a[0] = 0xFD;
    a[15] = 1;
    assert(of(a) == "fd00::1");
    a = [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1];
    assert(of(a) == "2001:db8:0:1::1", "the longer run");
    a = [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1];
    assert(of(a) == "2001:db8::1:0:0:1", "the first of equal runs");
    a = [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1];
    assert(of(a) == "2001:db8:0:1:1:1:1:1", "one zero group stays");
    a = [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    assert(of(a) == "fe80::");
    a = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 10, 0, 0, 1];
    assert(of(a) == "::ffff:10.0.0.1", "an IPv4-mapped address in dotted quad");
}

@("ShortLine.ipv4: an IPv4 address of 4 bytes as four decimals")
unittest
{
    ShortLine t;
    const ubyte[4] address = [10, 0, 255, 1];
    assert(t.ipv4(address).text == "10.0.255.1");
}
