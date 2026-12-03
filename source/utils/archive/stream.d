//! ByteStream: bytes read one after another, from a slice or inflated (zlib: the deflate of a zip,
//! gzip) as they are read. What the readers of archives read the bytes of a member with.
//! Knows nothing of logs. Sciter-free.
module utils.archive.stream;

import utils.ui_text : UiText, UiTextException, uiText;

//! The bytes of an archive can't be read: damaged, cut, or made in a way this build can't read
class ArchiveException : UiTextException
{
    this(UiText text, string file = __FILE__, size_t line = __LINE__) @safe
    {
        super(text, file, line);
    }
}

//! Bytes read one after another
interface ByteStream
{
    //! Reads the next bytes into `buffer`
    //! @return how many: fewer than asked only at the end, 0 once it is over
    //! @throws ArchiveException if they can't be read (damaged, cut)
    size_t read(ubyte[] buffer);

    //! Goes past the next `count` bytes: over a slice a jump, else they are read
    //! @throws ArchiveException if fewer are left, or they can't be read
    void skip(ulong count);

    //! Lets go what it holds outside the GC (the state of zlib) now, not by a finalizer; read no more.
    //! Idempotent
    void close();
}

//! The archive ends before the bytes it tells of
ArchiveException endsTooEarly()
{
    return new ArchiveException(uiText("the archive ends too early"));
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

//! The bytes of a slice
final class SliceStream : ByteStream
{
    private const(ubyte)[] _rest;
    private ulong _taken;

    this(const(ubyte)[] bytes) pure nothrow @nogc @safe
    {
        _rest = bytes;
    }

    override size_t read(ubyte[] buffer)
    {
        const n = buffer.length < _rest.length ? buffer.length : _rest.length;
        buffer[0 .. n] = _rest[0 .. n];
        _rest = _rest[n .. $];
        _taken += n;
        return n;
    }

    override void skip(ulong count)
    {
        if (count > _rest.length)
            throw endsTooEarly();
        _rest = _rest[cast(size_t) count .. $];
        _taken += count;
    }

    override void close()
    {
    }

    //! How many of its bytes were read
    ulong taken() const pure nothrow @nogc @safe
    {
        return _taken;
    }
}

//! How compressed bytes are wrapped
enum Wrapping
{
    raw, //! deflate alone (a member of a zip)
    gzip, //! one gzip member or more, one after another (a .gz: `cat a.gz b.gz` is one too)
}

//! The bytes of `compressed` inflated as they are read
final class InflateStream : ByteStream
{
    import etc.c.zlib : z_stream;

    private z_stream _z;
    private const(ubyte)[] _input; // not given to zlib yet
    private size_t _length; // of all the compressed bytes
    private Wrapping _wrapping;
    private bool _open; // _z is initialized
    private bool _over; // no byte more

    //! @param compressed - all of them, which stay readable while the stream is read
    this(const(ubyte)[] compressed, Wrapping wrapping)
    {
        _input = compressed;
        _length = compressed.length;
        _wrapping = wrapping;
        start();
    }

    ~this()
    {
        end();
    }

    //! How many of the compressed bytes were inflated
    ulong taken() const pure nothrow @nogc @safe
    {
        return _length - _input.length;
    }

    override size_t read(ubyte[] buffer)
    {
        import etc.c.zlib : inflate, inflateReset, Z_BUF_ERROR, Z_NO_FLUSH, Z_OK, Z_STREAM_END;

        size_t produced;
        while (!_over && produced < buffer.length)
        {
            _z.next_in = cast(ubyte*) _input.ptr;
            _z.avail_in = cast(uint) (_input.length < uint.max ? _input.length : uint.max);
            const room = buffer.length - produced;
            _z.next_out = buffer.ptr + produced;
            _z.avail_out = cast(uint) (room < uint.max ? room : uint.max);
            const givenIn = _z.avail_in, givenOut = _z.avail_out;
            const status = inflate(&_z, Z_NO_FLUSH);
            _input = _input[givenIn - _z.avail_in .. $];
            produced += givenOut - _z.avail_out;
            if (status == Z_STREAM_END)
            {
                // A gzip member may be followed by another one (its magic and deflate): its bytes go
                // on. Anything else after it is not the file's, as gzip takes it
                if (_wrapping == Wrapping.gzip && _input.length >= 3 && _input[0] == 0x1F && _input[1] == 0x8B
                    && _input[2] == 8)
                    inflateReset(&_z);
                else
                    _over = true;
            }
            else if (status == Z_BUF_ERROR || (status == Z_OK && givenIn - _z.avail_in == 0
                    && givenOut == _z.avail_out))
            {
                if (_input.length == 0)
                    throw endsTooEarly();
            }
            else if (status != Z_OK)
                throw new ArchiveException(uiText("the archive is damaged"));
        }
        return produced;
    }

    override void skip(ulong count)
    {
        skipByReading(this, count);
    }

    override void close()
    {
        end();
        _over = true;
    }

    private void start()
    {
        import etc.c.zlib : inflateInit2, Z_OK;

        // -15: deflate alone; 15 + 16: a gzip header and trailer
        const bits = _wrapping == Wrapping.raw ? -15 : 15 + 16;
        if (inflateInit2(&_z, bits) != Z_OK)
            throw new ArchiveException(uiText("the archive can't be read: no memory"));
        _open = true;
    }

    private void end() nothrow @nogc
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
    import utils.archive.samples : deflated, gzipped, textOf;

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
    assertThrown!ArchiveException(s.skip(1));
}

@("InflateStream.skip: the bytes after those skipped; past its end, the archive ends too early")
unittest
{
    import std.exception : assertThrown;

    const text = textOf(100_000);
    auto s = new InflateStream(gzipped(text), Wrapping.gzip);
    s.skip(70_000);
    assert(readAll(s) == text[70_000 .. $]);
    assertThrown!ArchiveException(new InflateStream(gzipped(text), Wrapping.gzip).skip(100_001));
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
    auto cut = collectException!ArchiveException(readAll(new InflateStream(gz[0 .. $ / 2], Wrapping.gzip)));
    assert(cut !is null && cut.text.text == "the archive ends too early", cut is null ? "none" : cut.text.text);
    auto bad = gz.dup;
    bad[20 .. 40] = 0xFF;
    assert(collectException!ArchiveException(readAll(new InflateStream(bad, Wrapping.gzip))) !is null);
}

@("readAll: at most the limit")
unittest
{
    assert(readAll(new SliceStream(textOf(10)), 4) == textOf(4));
}
