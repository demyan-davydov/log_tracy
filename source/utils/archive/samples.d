//! Archives made for the tests of the readers of archives and of what opens logs in them: zip, tar,
//! gzip, deflate, and the text in them. Only in a build of the tests.
module utils.archive.samples;

version (unittest):

//! `n` bytes of numbered lines of text
ubyte[] textOf(size_t n)
{
    import std.conv : to;

    ubyte[] all;
    for (size_t i = 0; all.length < n; ++i)
        all ~= cast(const(ubyte)[]) ("line " ~ i.to!string ~ "\n");
    return all[0 .. n];
}

//! `bytes` deflated alone, as a member of a zip is
ubyte[] deflated(const(ubyte)[] bytes)
{
    import std.zlib : compress;

    auto zlib = cast(ubyte[]) compress(bytes, 9);
    return zlib[2 .. $ - 4]; // without the zlib header and its adler32
}

//! `bytes` as a gz
ubyte[] gzipped(const(ubyte)[] bytes)
{
    import std.zlib : Compress, HeaderFormat;

    auto c = new Compress(9, HeaderFormat.gzip);
    auto all = cast(ubyte[]) c.compress(bytes);
    all ~= cast(ubyte[]) c.flush();
    return all;
}

//! A zip of the files `names` (a name ending in '/' is a folder) with `contents`, deflated or stored
ubyte[] zipOf(const string[] names, const(ubyte[][]) contents, bool deflate = true)
{
    import std.zip : ArchiveMember, CompressionMethod, ZipArchive;

    auto zip = new ZipArchive;
    foreach (i, name; names)
    {
        auto m = new ArchiveMember;
        m.name = name;
        m.expandedData = contents[i].dup;
        m.compressionMethod = deflate ? CompressionMethod.deflate : CompressionMethod.none;
        zip.addMember(m);
    }
    return cast(ubyte[]) zip.build();
}

//! ditto, of one file
ubyte[] zipOf(string name, const(ubyte)[] content)
{
    return zipOf([name], [content]);
}

//! A member of a tar: a header of `type` for `name`, then `content` padded to 512
ubyte[] tarMember(string name, const(ubyte)[] content, char type = '0', bool ustar = true)
{
    import std.format : format;

    ubyte[512] h;
    h[0 .. name.length] = cast(const(ubyte)[]) name;
    h[100 .. 108] = cast(const(ubyte)[]) "0000644\0";
    h[124 .. 136] = cast(const(ubyte)[]) format("%011o\0", content.length);
    h[136 .. 148] = cast(const(ubyte)[]) "00000000000\0";
    h[156] = type;
    if (ustar)
        h[257 .. 265] = cast(const(ubyte)[]) "ustar\x0000";
    h[148 .. 156] = ' ';
    uint sum;
    foreach (b; h)
        sum += b;
    h[148 .. 156] = cast(const(ubyte)[]) format("%06o\0 ", sum);
    ubyte[] all = h[].dup ~ content;
    all.length = (all.length + 511) / 512 * 512;
    return all;
}

//! The end blocks of a tar
ubyte[] tarEnd() => new ubyte[1024];
