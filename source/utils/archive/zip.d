//! The members of a zip by its central directory (zip64 too), and the bytes of one of them:
//! stored or deflated, read as a ByteStream. Over the bytes of the whole archive (a mapped file):
//! nothing of it is copied. Knows nothing of logs. Sciter-free.
module utils.archive.zip;

import utils.archive.stream : ArchiveException, ByteStream, InflateStream, SliceStream, Wrapping;
import utils.ui_text : uiText;

//! A member of a zip, as its central directory tells it
struct ZipEntry
{
    string name; //! its path in the archive, '/' between folders; a folder's ends with '/'
    ushort method; //! of compression: 0 stored, 8 deflated
    bool encrypted;
    ulong compressedSize;
    ulong size; //! unpacked
    ulong localOffset; //! of its local header

    //! A folder, not a file
    bool isFolder() const pure nothrow @nogc @safe
    {
        return name.length && name[$ - 1] == '/';
    }
}

//! Whether `head` (the first bytes of a file) starts a zip
bool isZip(const(ubyte)[] head) pure nothrow @nogc @safe
{
    return head.length >= 4 && head[0 .. 4] == [0x50, 0x4B, 0x03, 0x04];
}

//! @param archive - the bytes of the whole zip
//! @return its members, in the order of its central directory
//! @throws ArchiveException if it is damaged or cut
ZipEntry[] zipEntries(const(ubyte)[] archive)
{
    const end = endRecordAt(archive);
    ulong count = u16(archive, end + 10);
    ulong cdSize = u32(archive, end + 12);
    ulong cdOffset = u32(archive, end + 16);
    // Zip64: a locator right before the end record names the zip64 end record
    if (end >= 20 && u32(archive, end - 20) == 0x07064b50)
    {
        const at = u64(archive, end - 20 + 8);
        if (at > archive.length || u32(archive, at) != 0x06064b50)
            throw damaged();
        count = u64(archive, at + 32);
        cdSize = u64(archive, at + 40);
        cdOffset = u64(archive, at + 48);
    }
    if (cdOffset > archive.length || cdSize > archive.length - cdOffset)
        throw damaged();

    ZipEntry[] entries;
    ulong at = cdOffset;
    foreach (i; 0 .. count)
    {
        if (u32(archive, at) != 0x02014b50)
            throw damaged();
        ZipEntry e;
        const flags = u16(archive, at + 8);
        e.encrypted = (flags & 1) != 0;
        e.method = cast(ushort) u16(archive, at + 10);
        e.compressedSize = u32(archive, at + 20);
        e.size = u32(archive, at + 24);
        const nameLength = u16(archive, at + 28), extraLength = u16(archive, at + 30),
            commentLength = u16(archive, at + 32);
        e.localOffset = u32(archive, at + 42);
        const name = bytesAt(archive, at + 46, nameLength);
        e.name = (cast(const(char)[]) name).idup;
        const extra = bytesAt(archive, at + 46 + nameLength, extraLength);
        readZip64Extra(extra, e);
        entries ~= e;
        at += 46 + nameLength + extraLength + commentLength;
    }
    return entries;
}

//! @return the bytes of `entry` unpacked as they are read
//! @throws ArchiveException if it is encrypted, compressed in a way this build can't read, or
//! its local header is damaged
ByteStream zipMemberStream(const(ubyte)[] archive, in ZipEntry entry)
{
    if (entry.encrypted)
        throw new ArchiveException(uiText("{name} is encrypted", "name", entry.name));
    if (entry.method != 0 && entry.method != 8)
        throw new ArchiveException(uiText("{name} is compressed in a way this version can't read",
            "name", entry.name));
    const at = entry.localOffset;
    if (u32(archive, at) != 0x04034b50)
        throw damaged();
    const start = at + 30 + u16(archive, at + 26) + u16(archive, at + 28);
    const compressed = bytesAt(archive, start, entry.compressedSize);
    if (entry.method == 0)
        return new SliceStream(compressed);
    return new InflateStream(compressed, Wrapping.raw);
}

private ArchiveException damaged()
{
    return new ArchiveException(uiText("the archive is damaged"));
}

//! Where the end of central directory record starts: it ends the file, a comment of up to 64 KB after it
private ulong endRecordAt(const(ubyte)[] archive)
{
    enum size_t endSize = 22;
    if (archive.length < endSize)
        throw damaged();
    const lowest = archive.length > endSize + ushort.max ? archive.length - endSize - ushort.max : 0;
    for (size_t at = archive.length - endSize + 1; at-- > lowest;)
        if (u32(archive, at) == 0x06054b50 && at + endSize + u16(archive, at + 20) == archive.length)
            return at;
    throw damaged();
}

//! The sizes and the offset of `e` that are too big for their fields (0xFFFFFFFF), from its zip64
//! extra field (id 1): in this order, only those that are too big
private void readZip64Extra(const(ubyte)[] extra, ref ZipEntry e)
{
    for (size_t at; at + 4 <= extra.length;)
    {
        const id = u16(extra, at), length = u16(extra, at + 2);
        if (id == 1)
        {
            auto field = bytesAt(extra, at + 4, length);
            ulong next()
            {
                const v = u64(field, 0);
                field = field[8 .. $];
                return v;
            }

            if (e.size == uint.max)
                e.size = next();
            if (e.compressedSize == uint.max)
                e.compressedSize = next();
            if (e.localOffset == uint.max)
                e.localOffset = next();
            return;
        }
        at += 4 + length;
    }
}

private const(ubyte)[] bytesAt(const(ubyte)[] bytes, ulong at, ulong length)
{
    if (at > bytes.length || length > bytes.length - at)
        throw damaged();
    return bytes[cast(size_t) at .. cast(size_t) (at + length)];
}

private uint u16(const(ubyte)[] b, ulong at) => cast(uint) littleEndian!ushort(bytesAt(b, at, 2));
private uint u32(const(ubyte)[] b, ulong at) => littleEndian!uint(bytesAt(b, at, 4));
private ulong u64(const(ubyte)[] b, ulong at) => littleEndian!ulong(bytesAt(b, at, 8));

private T littleEndian(T)(const(ubyte)[] b)
{
    import std.bitmanip : littleEndianToNative;

    return littleEndianToNative!T(b[0 .. T.sizeof]);
}

version (unittest)
{
    import utils.archive.samples : textOf, zipOf;
    import utils.archive.stream : readAll;

    // A zip of one stored member whose sizes and offset are in its zip64 extra field, with a zip64
    // end of central directory: what a zip of members over 4 GB has
    private ubyte[] zip64Of(string name, const(ubyte)[] content)
    {
        import std.bitmanip : nativeToLittleEndian;

        ubyte[] le(T)(T v) => nativeToLittleEndian(v).dup;
        ubyte[] all;
        // Local header: sizes 0xFFFFFFFF, a zip64 extra with both
        const ubyte[] extraLocal = le!ushort(1) ~ le!ushort(16) ~ le!ulong(content.length) ~ le!ulong(content.length);
        all ~= le!uint(0x04034b50) ~ le!ushort(45) ~ le!ushort(0) ~ le!ushort(0) ~ le!uint(0) ~ le!uint(0)
            ~ le!uint(uint.max) ~ le!uint(uint.max) ~ le!ushort(cast(ushort) name.length)
            ~ le!ushort(cast(ushort) extraLocal.length) ~ cast(const(ubyte)[]) name ~ extraLocal ~ content;
        const cdOffset = all.length;
        const ubyte[] extra = le!ushort(1) ~ le!ushort(24) ~ le!ulong(content.length) ~ le!ulong(content.length)
            ~ le!ulong(0);
        all ~= le!uint(0x02014b50) ~ le!ushort(45) ~ le!ushort(45) ~ le!ushort(0) ~ le!ushort(0) ~ le!uint(0)
            ~ le!uint(0) ~ le!uint(uint.max) ~ le!uint(uint.max) ~ le!ushort(cast(ushort) name.length)
            ~ le!ushort(cast(ushort) extra.length) ~ le!ushort(0) ~ le!ushort(0) ~ le!ushort(0) ~ le!uint(0)
            ~ le!uint(uint.max) ~ cast(const(ubyte)[]) name ~ extra;
        const cdSize = all.length - cdOffset;
        const zip64End = all.length;
        all ~= le!uint(0x06064b50) ~ le!ulong(44) ~ le!ushort(45) ~ le!ushort(45) ~ le!uint(0) ~ le!uint(0)
            ~ le!ulong(1) ~ le!ulong(1) ~ le!ulong(cdSize) ~ le!ulong(cdOffset);
        all ~= le!uint(0x07064b50) ~ le!uint(0) ~ le!ulong(zip64End) ~ le!uint(1);
        all ~= le!uint(0x06054b50) ~ le!ushort(0) ~ le!ushort(0) ~ le!ushort(ushort.max) ~ le!ushort(ushort.max)
            ~ le!uint(uint.max) ~ le!uint(uint.max) ~ le!ushort(0);
        return all;
    }
}

@("zipEntries: the members of a zip by its central directory, folders told")
unittest
{
    const zip = zipOf(["a.log", "dir/", "dir/b.dlt"], [textOf(10), [], textOf(5000)]);
    assert(isZip(zip));
    const entries = zipEntries(zip);
    assert(entries.length == 3, "3 members");
    const a = named(entries, "a.log"), dir = named(entries, "dir/"), b = named(entries, "dir/b.dlt");
    assert(a.size == 10 && !a.isFolder);
    assert(dir.isFolder);
    assert(b.size == 5000 && b.method == 8);
}

version (unittest) private ZipEntry named(const ZipEntry[] entries, string name)
{
    foreach (e; entries)
        if (e.name == name)
            return e;
    assert(0, "no member " ~ name);
}

@("zipEntries: with a comment after the central directory")
unittest
{
    import std.zip : ZipArchive;

    auto zip = new ZipArchive;
    zip.comment = "made by a tool";
    auto bytes = cast(ubyte[]) zip.build();
    assert(zipEntries(bytes).length == 0);
    bytes = zipOf(["x"], [textOf(3)]);
    // A comment of its own: the end record names its length
    bytes[$ - 2] = 7;
    bytes ~= cast(const(ubyte)[]) "comment";
    assert(zipEntries(bytes).length == 1);
}

@("zipEntries: zip64, sizes and offset in the extra field")
unittest
{
    const zip = zip64Of("big.log", textOf(100));
    const entries = zipEntries(zip);
    assert(entries.length == 1 && entries[0].size == 100 && entries[0].compressedSize == 100
        && entries[0].localOffset == 0);
    assert(readAll(zipMemberStream(zip, entries[0])) == textOf(100));
}

@("zipEntries: damaged or cut, an ArchiveException")
unittest
{
    import std.exception : assertThrown;

    const zip = zipOf(["a.log"], [textOf(10)]);
    assertThrown!ArchiveException(zipEntries(zip[0 .. $ - 30]));
    assertThrown!ArchiveException(zipEntries(cast(const(ubyte)[]) "PK\x03\x04 nothing more"));
}

@("zipMemberStream: deflated and stored members give their bytes")
unittest
{
    foreach (deflate; [true, false])
    {
        const zip = zipOf(["a.log", "b.log"], [textOf(70_000), textOf(30)], deflate);
        const entries = zipEntries(zip);
        assert(readAll(zipMemberStream(zip, named(entries, "a.log"))) == textOf(70_000));
        assert(readAll(zipMemberStream(zip, named(entries, "b.log"))) == textOf(30));
    }
}

@("zipMemberStream: encrypted or of another method, an ArchiveException")
unittest
{
    import std.exception : assertThrown;

    const zip = zipOf(["a.log"], [textOf(10)]);
    auto entry = zipEntries(zip)[0];
    entry.encrypted = true;
    assertThrown!ArchiveException(zipMemberStream(zip, entry));
    entry.encrypted = false;
    entry.method = 12; // bzip2
    assertThrown!ArchiveException(zipMemberStream(zip, entry));
}
