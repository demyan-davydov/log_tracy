//! ByteStream: bytes read one after another, from a slice or inflated (zlib: the deflate of a zip,
//! gzip) as they are read. What the readers of archives read the bytes of a file of an archive with; "gzip member" is a
//! part of a gz with a header and a sum of its own.
//! Knows nothing of logs. Sciter-free.
module utils.archive.stream;

import utils.tr_text : TrText, TrTextException, trText;

//! The bytes of an archive can't be read: damaged, cut, or made in a way this build can't read
class ArchiveException : TrTextException
{
    this(TrText text, string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(text, file, line);
    }
}

//! Every byte of a file of an archive was given, but they aren't those archived: their sum isn't the one the archive tells.
//! Thrown by the read after the last byte, which has none to give: what was read by then is all of the file
class ArchiveSumDiffers : ArchiveException
{
    this(string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(trText("the archive is damaged"), file, line);
    }
}

//! Bytes read one after another
interface ByteStream
{
    //! Reads the next bytes into `buffer`
    //! @return how many: fewer than asked only at the end, 0 once it is over
    //! @throws ArchiveException if they can't be read (damaged, cut); ArchiveSumDiffers in the place of the 0 of the
    //!   end, once they are all read, if they aren't those archived (a file of a zip, of a gz: memberStream)
    size_t read(ubyte[] buffer);

    //! Goes past the next `count` bytes: over a slice a jump, else they are read
    //! @throws ArchiveException if fewer are left, or they can't be read
    void skip(ulong count);

    //! Lets go what it holds outside the GC (the state of zlib) now, not by a finalizer; read no more.
    //! Idempotent
    void close();
}

//! The archive ends before the bytes it tells of: of volumes, its last may be missing (what reads
//! them tells it so: utils.archive.archive)
class ArchiveEndsTooEarly : ArchiveException
{
    this(string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(trText("the archive ends too early"), file, line);
    }
}

//! ditto
ArchiveException endsTooEarly()
{
    return new ArchiveEndsTooEarly;
}

//! Skips `count` bytes of `stream` by reading them (ByteStream.skip of a stream that can't jump)
void skipByReading(ByteStream stream, ulong count)
{
    ubyte[16 * 1024] buffer;
    while (count)
    {
        const want = count < buffer.length ? cast(size_t) count : buffer.length;
        size_t got;
        for (size_t n; got < want && (n = stream.read(buffer[got .. want])) != 0;)
            got += n;
        if (got < want)
            throw endsTooEarly();
        count -= want;
    }
}

//! The bytes of a slice, or of slices one after another (the volumes of an archive)
final class SliceStream : ByteStream
{
    private const(ubyte)[] _rest; // of the piece being read
    private const(ubyte[])[] _pieces; // after it
    private ulong _taken;

    this(const(ubyte)[] bytes) pure nothrow @nogc @safe
    {
        _rest = bytes;
    }

    //! @param pieces - read one after another, which stay readable while it is read
    this(const(ubyte[])[] pieces) pure nothrow @nogc @safe
    {
        _pieces = pieces;
    }

    override size_t read(ubyte[] buffer)
    {
        size_t got;
        while (got < buffer.length && (_rest.length || next()))
        {
            const n = buffer.length - got < _rest.length ? buffer.length - got : _rest.length;
            buffer[got .. got + n] = _rest[0 .. n];
            _rest = _rest[n .. $];
            got += n;
        }
        _taken += got;
        return got;
    }

    override void skip(ulong count)
    {
        while (count)
        {
            if (!_rest.length && !next())
                throw endsTooEarly();
            const n = count < _rest.length ? cast(size_t) count : _rest.length;
            _rest = _rest[n .. $];
            _taken += n;
            count -= n;
        }
    }

    override void close()
    {
    }

    //! How many of its bytes were read
    ulong taken() const pure nothrow @nogc @safe
    {
        return _taken;
    }

    // The next piece read, false if there is none
    private bool next() pure nothrow @nogc @safe
    {
        if (!_pieces.length)
            return false;
        _rest = _pieces[0];
        _pieces = _pieces[1 .. $];
        return true;
    }
}

//! How compressed bytes are wrapped
enum Wrapping
{
    raw, //! deflate alone (a file of a zip), with no sum: who reads it checks it
    gzip, //! one gzip member or more, one after another (a .gz: `cat a.gz b.gz` is one too), each with its sum
}

//! The bytes of `compressed` inflated as they are read
final class InflateStream : ByteStream
{
    import etc.c.zlib : z_stream;

    private z_stream _z;
    private const(ubyte)[] _input; // of the piece being read, not given to zlib yet
    private const(ubyte[])[] _pieces; // after it
    private ulong _taken; // the compressed bytes given to zlib
    private Wrapping _wrapping;
    private bool _open; // _z is initialized
    private bool _over; // no byte more
    private bool _sumDiffers; // of a gzip member gone past

    //! @param pieces - all of them, one after another (the volumes of an archive), which stay
    //! readable while the stream is read
    this(const(ubyte[])[] pieces, Wrapping wrapping)
    {
        _pieces = pieces;
        _wrapping = wrapping;
        start();
    }

    //! @param compressed - all of them, which stay readable while the stream is read
    this(const(ubyte)[] compressed, Wrapping wrapping)
    {
        _input = compressed;
        _wrapping = wrapping;
        start();
    }

    ~this()
    {
        endZlib();
    }

    //! How many of the compressed bytes were inflated
    ulong taken() const pure nothrow @nogc @safe
    {
        return _taken;
    }

    //! Whether a gzip member read to its end has another CRC-32 than it tells: every byte it inflated to was given still.
    //! The end is told by read() as any other. A length told wrong is no damage; raw deflate has no sum
    bool sumDiffers() const pure nothrow @nogc @safe
    {
        return _sumDiffers;
    }

    override size_t read(ubyte[] buffer)
    {
        import etc.c.zlib : inflate, Z_BUF_ERROR, Z_NO_FLUSH, Z_OK;

        size_t produced;
        while (!_over && produced < buffer.length)
        {
            if (!_input.length && next())
                continue;
            _z.next_in = cast(ubyte*) _input.ptr;
            _z.avail_in = cast(uint) (_input.length < uint.max ? _input.length : uint.max);
            const room = buffer.length - produced;
            _z.next_out = buffer.ptr + produced;
            _z.avail_out = cast(uint) (room < uint.max ? room : uint.max);
            const givenIn = _z.avail_in, givenOut = _z.avail_out;
            const status = inflate(&_z, Z_NO_FLUSH);
            _input = _input[givenIn - _z.avail_in .. $];
            _taken += givenIn - _z.avail_in;
            produced += givenOut - _z.avail_out;
            const end = endOf(status, _z.msg);
            if (end != InflateEnd.none)
                goPast(end);
            else if (status == Z_BUF_ERROR || (status == Z_OK && givenIn - _z.avail_in == 0
                    && givenOut == _z.avail_out))
            {
                if (!_input.length && !next())
                    throw endsTooEarly();
            }
            else if (status != Z_OK)
                throw damaged();
        }
        return produced;
    }

    // What a call of inflate came to the end of
    private enum InflateEnd
    {
        none, // of nothing: there is more, or the bytes can't be inflated (the status tells)
        whole, // of the deflate, or of a gzip member: its trailer is read, a length told wrong in it too
        sumDiffers, // of a gzip member whose bytes have another CRC-32: the length after it is not read
    }

    // zlib has one code for every damage (Z_DATA_ERROR): its message tells which. A length told wrong comes after a
    // sum that agrees: the bytes are those archived
    private static InflateEnd endOf(int status, const(char)* message) pure nothrow @nogc
    {
        import core.stdc.string : strcmp;
        import etc.c.zlib : Z_DATA_ERROR, Z_STREAM_END;

        if (status == Z_STREAM_END)
            return InflateEnd.whole;
        if (status != Z_DATA_ERROR || message is null)
            return InflateEnd.none;
        return strcmp(message, "incorrect data check") == 0 ? InflateEnd.sumDiffers
            : strcmp(message, "incorrect length check") == 0 ? InflateEnd.whole : InflateEnd.none;
    }

    // Goes on after `end`: to the next gzip member, or the stream is over
    private void goPast(InflateEnd end)
    {
        import etc.c.zlib : inflateReset;

        if (end == InflateEnd.sumDiffers)
        {
            _sumDiffers = true;
            passInput(4); // the length
        }
        // A gzip member may be followed by another one (its magic and deflate): its bytes go
        // on. Anything else after it is not the file's, as gzip takes it
        if (_wrapping == Wrapping.gzip && memberNext())
            inflateReset(&_z);
        else if (end == InflateEnd.sumDiffers && inputLeft())
            throw damaged(); // the damage may have ended the deflate too early: what is left may be bytes of the file
        else
            _over = true;
    }

    // Goes past `count` compressed bytes, across the pieces
    private void passInput(size_t count)
    {
        while (count)
        {
            if (!_input.length && !next())
                throw endsTooEarly();
            const n = count < _input.length ? count : _input.length;
            _input = _input[n .. $];
            _taken += n;
            count -= n;
        }
    }

    private bool inputLeft() const pure nothrow @nogc @safe
    {
        import std.algorithm.searching : any;

        return _input.length || _pieces.any!(piece => piece.length != 0);
    }

    private static ArchiveException damaged()
    {
        return new ArchiveException(trText("the archive is damaged"));
    }

    // The next piece given, false if there is none
    private bool next() pure nothrow @nogc @safe
    {
        if (!_pieces.length)
            return false;
        _input = _pieces[0];
        _pieces = _pieces[1 .. $];
        return true;
    }

    // Whether the bytes not inflated yet start a gzip member (its magic and deflate), in this piece or
    // across the next ones
    private bool memberNext() const pure nothrow @nogc @safe
    {
        static immutable ubyte[3] magic = [0x1F, 0x8B, 8];
        size_t got;
        bool matches(const(ubyte)[] piece)
        {
            for (size_t i; i < piece.length && got < magic.length; ++i, ++got)
                if (piece[i] != magic[got])
                    return false;
            return true;
        }

        if (!matches(_input))
            return false;
        foreach (piece; _pieces)
            if (got == magic.length || !matches(piece))
                break;
        return got == magic.length;
    }

    override void skip(ulong count)
    {
        skipByReading(this, count);
    }

    override void close()
    {
        endZlib();
        _over = true;
    }

    private void start()
    {
        import etc.c.zlib : inflateInit2, Z_OK;

        // -15: deflate alone; 15 + 16: a gzip header and trailer
        const bits = _wrapping == Wrapping.raw ? -15 : 15 + 16;
        if (inflateInit2(&_z, bits) != Z_OK)
            throw new ArchiveException(trText("the archive can't be read: no memory"));
        _open = true;
    }

    private void endZlib() nothrow @nogc
    {
        import etc.c.zlib : inflateEnd;

        if (_open)
            inflateEnd(&_z);
        _open = false;
    }
}

//! Reads `stream` to its end, at most `limit` bytes
//! @return the bytes read
ubyte[] readAll(ByteStream stream, size_t limit = size_t.max)
{
    ubyte[] all;
    ubyte[64 * 1024] buffer;
    while (all.length < limit)
    {
        const want = limit - all.length < buffer.length ? limit - all.length : buffer.length;
        const n = stream.read(buffer[0 .. want]);
        if (n == 0)
            break;
        all ~= buffer[0 .. n];
    }
    return all;
}

version (unittest)
    import std.conv : to;
version (unittest)
    import utils.archive.samples : cutAt, deflated, gzipped, textOf, withWrongSum;

@("SliceStream: pieces read one after another, empty ones passed, skipped across")
unittest
{
    import std.exception : assertThrown;

    const ubyte[] a = [1, 2], none = [], b = [3, 4, 5];
    auto s = new SliceStream([a, none, b]);
    ubyte[4] buffer;
    assert(s.read(buffer[0 .. 3]) == 3 && buffer[0 .. 3] == [1, 2, 3], "across the pieces");
    assert(s.taken == 3 && s.read(buffer[]) == 2 && buffer[0 .. 2] == [4, 5]);
    assert(s.read(buffer[]) == 0);
    auto skipped = new SliceStream([a, none, b]);
    skipped.skip(4);
    assert(skipped.taken == 4 && readAll(skipped) == [5]);
    assertThrown!ArchiveEndsTooEarly(new SliceStream([a, b]).skip(6));
}

@("InflateStream: gzip and raw deflate cut anywhere, in pieces of a byte too, read as one")
unittest
{
    const text = textOf(200_000);
    foreach (wrapping, packed; [Wrapping.gzip: gzipped(text), Wrapping.raw: deflated(text)])
    {
        foreach (cuts; [[size_t(1)], [size_t(2), 3, 4], [packed.length / 3, packed.length / 3, 2 * packed.length / 3], [packed.length - 1]])
        {
            auto s = new InflateStream(cutAt(packed, cuts), wrapping);
            assert(readAll(s) == text, "cut at " ~ cuts.to!string);
            assert(s.taken == packed.length, "all taken");
        }
    }
}

@("InflateStream: the next gzip member is found across a cut, wherever in its magic")
unittest
{
    const a = textOf(1000), b = textOf(70_000);
    const both = gzipped(a) ~ gzipped(b);
    const seam = gzipped(a).length;
    foreach (at; [seam - 1, seam, seam + 1, seam + 2, seam + 3])
        assert(readAll(new InflateStream(cutAt(both, [at]), Wrapping.gzip)) == a ~ b, "cut at seam + " ~ (at - seam).to!string);
}

@("InflateStream: pieces that end before its end end too early")
unittest
{
    import std.exception : collectException;

    const gz = gzipped(textOf(100_000));
    const pieces = cutAt(gz[0 .. $ / 2], [gz.length / 4]);
    assert(collectException!ArchiveEndsTooEarly(readAll(new InflateStream(pieces, Wrapping.gzip))) !is null);
}

@("SliceStream: its bytes in parts, then none")
unittest
{
    auto s = new SliceStream(cast(const(ubyte)[]) "abcde");
    ubyte[2] b;
    assert(s.read(b[]) == 2 && b == "ab");
    assert(s.read(b[]) == 2 && b == "cd");
    assert(s.read(b[]) == 1 && b[0] == 'e');
    assert(s.read(b[]) == 0);
}

@("SliceStream.skip: a jump past bytes, counted as taken; past its end, the archive ends too early")
unittest
{
    import std.exception : assertThrown;

    auto s = new SliceStream(cast(const(ubyte)[]) "abcdef");
    s.skip(4);
    ubyte[2] b;
    assert(s.taken == 4 && s.read(b[]) == 2 && b == "ef");
    assertThrown!ArchiveEndsTooEarly(s.skip(1));
}

@("InflateStream.skip: the bytes after those skipped; past its end, the archive ends too early")
unittest
{
    import std.exception : assertThrown;

    const text = textOf(100_000);
    auto s = new InflateStream(gzipped(text), Wrapping.gzip);
    s.skip(70_000);
    assert(readAll(s) == text[70_000 .. $]);
    assertThrown!ArchiveEndsTooEarly(new InflateStream(gzipped(text), Wrapping.gzip).skip(100_001));
}

@("InflateStream.close: nothing more is read")
unittest
{
    auto s = new InflateStream(gzipped(textOf(1000)), Wrapping.gzip);
    s.close();
    s.close();
    ubyte[10] b;
    assert(s.read(b[]) == 0);
}

@("InflateStream: raw deflate, read in small parts, gives the bytes back")
unittest
{
    const text = textOf(300_000);
    auto s = new InflateStream(deflated(text), Wrapping.raw);
    ubyte[] got;
    ubyte[1000] b;
    for (size_t n; (n = s.read(b[])) != 0;)
        got ~= b[0 .. n];
    assert(got == text);
}

@("InflateStream: gzip, two members one after another read as one")
unittest
{
    const a = textOf(1000), b = textOf(70_000);
    assert(readAll(new InflateStream(gzipped(a) ~ gzipped(b), Wrapping.gzip)) == a ~ b);
}

@("InflateStream: gzip, bytes after its last member that are no member are not read")
unittest
{
    const a = textOf(1000);
    const ubyte[] trailing = [0x1F, 0x00, 0x00, 0x00];
    assert(readAll(new InflateStream(gzipped(a) ~ trailing, Wrapping.gzip)) == a);
}

@("InflateStream: cut bytes end too early, damaged ones are damaged")
unittest
{
    import std.exception : collectException;

    const gz = gzipped(textOf(100_000));
    assert(collectException!ArchiveEndsTooEarly(readAll(new InflateStream(gz[0 .. $ / 2], Wrapping.gzip))) !is null);
    auto bad = gz.dup;
    bad[20 .. 40] = 0xFF;
    auto damaged = collectException!ArchiveException(readAll(new InflateStream(bad, Wrapping.gzip)));
    assert(damaged !is null && cast(ArchiveEndsTooEarly) damaged is null, damaged is null ? "none" : damaged.msg);
}

@("InflateStream: a gzip member whose sum differs is read whole, the ones after it too, and told; cut anywhere")
unittest
{
    const a = textOf(1000), b = textOf(3000);
    foreach (gz; [withWrongSum(gzipped(a)) ~ gzipped(b), gzipped(a) ~ withWrongSum(gzipped(b))])
    {
        const seam = gz.length - gzipped(b).length;
        size_t[] each;
        foreach (at; 1 .. gz.length)
            each ~= at;
        size_t[][] cutsOf = [[], each, [gz.length - 6], [gz.length - 2]];
        foreach (at; seam - 9 .. seam + 4)
            cutsOf ~= [at]; // in the sum, in the length, in the magic of the next one
        foreach (cuts; cutsOf)
        {
            auto s = new InflateStream(cutAt(gz, cuts), Wrapping.gzip);
            assert(!s.sumDiffers);
            assert(readAll(s) == a ~ b, cuts.length.to!string ~ " cuts");
            assert(s.sumDiffers && s.taken == gz.length, cuts.length.to!string ~ " cuts");
        }
    }
    auto right = new InflateStream(gzipped(a) ~ gzipped(b), Wrapping.gzip);
    assert(readAll(right) == a ~ b && !right.sumDiffers);
}

@("InflateStream: the bytes read together with a sum that differs are given: a buffer of their size and a larger one")
unittest
{
    const text = textOf(1000);
    foreach (room; [text.length, text.length + 500])
    {
        auto s = new InflateStream(withWrongSum(gzipped(text)), Wrapping.gzip);
        auto buffer = new ubyte[room];
        assert(s.read(buffer) == text.length && buffer[0 .. text.length] == text);
        assert(s.read(buffer) == 0 && s.sumDiffers);
    }
}

@("InflateStream: a gzip member that tells its length wrong is no damage")
unittest
{
    const a = textOf(1000), b = textOf(500);
    auto gz = gzipped(a);
    gz[$ - 1] ^= 1;
    auto s = new InflateStream(gz ~ gzipped(b), Wrapping.gzip);
    assert(readAll(s) == a ~ b && !s.sumDiffers);
}

@("InflateStream: a sum that differs with the length cut ends too early; with bytes after it that are no member, damaged")
unittest
{
    import std.exception : collectException;

    const gz = withWrongSum(gzipped(textOf(1000)));
    foreach (cut; 1 .. 5)
        assert(collectException!ArchiveEndsTooEarly(readAll(new InflateStream(gz[0 .. $ - cut], Wrapping.gzip))) !is null);
    // The deflate may have ended before its end: what is left of it was not given
    foreach (cuts; [[], [gz.length]])
    {
        const ubyte[] rest = [1, 2, 3];
        auto thrown = collectException!ArchiveException(readAll(new InflateStream(cutAt(gz ~ rest, cuts), Wrapping.gzip)));
        assert(thrown !is null && cast(ArchiveEndsTooEarly) thrown is null && cast(ArchiveSumDiffers) thrown is null);
    }
}

@("readAll: at most the limit")
unittest
{
    assert(readAll(new SliceStream(textOf(10)), 4) == textOf(4));
}
