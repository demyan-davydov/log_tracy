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

//! The gz `gz` whose last gzip member tells another CRC-32 than its bytes have: what a change of them looks like if they
//! inflate still
ubyte[] withWrongSum(const(ubyte)[] gz)
{
    auto all = gz.dup;
    all[$ - 8] ^= 1; // the sum, then 4 bytes of the length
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

//! `bytes` cut at the offsets `at` (in their order), as a file is cut into volumes of one size
const(ubyte)[][] cutAt(const(ubyte)[] bytes, const size_t[] at)
{
    const(ubyte)[][] pieces;
    size_t from;
    foreach (to; at)
    {
        pieces ~= bytes[from .. to];
        from = to;
    }
    return pieces ~ bytes[from .. $];
}

//! `bytes` cut into volumes of `size` bytes, the last one shorter
const(ubyte)[][] cutEvery(const(ubyte)[] bytes, size_t size)
{
    const(ubyte)[][] pieces;
    for (size_t from; from < bytes.length; from += size)
        pieces ~= bytes[from .. from + size < bytes.length ? from + size : bytes.length];
    return pieces;
}

//! @brief A zip of volumes (a spanned zip): `PK\x07\x08` first, the members deflated, every
//! offset (of a local header, of the central directory) in its volume with the number of the volume,
//! the number of the last volume in the end record; cut every `volumeSize` bytes, wherever that is
//! (`x.z01`, `x.z02`… `x.zip`)
const(ubyte)[][] spannedZipOf(const string[] names, const(ubyte[][]) contents, size_t volumeSize)
{
    import std.bitmanip : nativeToLittleEndian;
    import std.zlib : crc32;

    ubyte[] le(T)(T v) => nativeToLittleEndian(v).dup;
    ushort disk(ulong at) => cast(ushort) (at / volumeSize);
    uint inDisk(ulong at) => cast(uint) (at % volumeSize);

    ubyte[] all = le!uint(0x08074b50);
    ulong[] local;
    ubyte[][] packed;
    uint[] crcs;
    foreach (i, name; names)
    {
        packed ~= deflated(contents[i]);
        crcs ~= crc32(0, contents[i]);
        local ~= all.length;
        all ~= le!uint(0x04034b50) ~ le!ushort(20) ~ le!ushort(0) ~ le!ushort(8) ~ le!uint(0) ~ le!uint(crcs[i])
            ~ le!uint(cast(uint) packed[i].length) ~ le!uint(cast(uint) contents[i].length)
            ~ le!ushort(cast(ushort) name.length) ~ le!ushort(0) ~ cast(const(ubyte)[]) name ~ packed[i];
    }
    const cdStart = all.length;
    foreach (i, name; names)
        all ~= le!uint(0x02014b50) ~ le!ushort(20) ~ le!ushort(20) ~ le!ushort(0) ~ le!ushort(8) ~ le!uint(0)
            ~ le!uint(crcs[i]) ~ le!uint(cast(uint) packed[i].length) ~ le!uint(cast(uint) contents[i].length)
            ~ le!ushort(cast(ushort) name.length) ~ le!ushort(0) ~ le!ushort(0) ~ le!ushort(disk(local[i]))
            ~ le!ushort(0) ~ le!uint(0) ~ le!uint(inDisk(local[i])) ~ cast(const(ubyte)[]) name;
    const cdSize = all.length - cdStart;
    const lastDisk = disk(all.length + 22 - 1);
    all ~= le!uint(0x06054b50) ~ le!ushort(lastDisk) ~ le!ushort(disk(cdStart)) ~ le!ushort(cast(ushort) names.length)
        ~ le!ushort(cast(ushort) names.length) ~ le!uint(cast(uint) cdSize) ~ le!uint(inDisk(cdStart)) ~ le!ushort(0);
    return cutEvery(all, volumeSize);
}
