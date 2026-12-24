//! The members of a zip by its central directory (zip64 too), and the bytes of one of them:
//! stored or deflated, read as a ByteStream. Over the bytes of the archive (a mapped file), of its
//! volumes too (VolumeSet): one zip cut anywhere, or a zip of volumes (`PK\x07\x08` first, offsets
//! in their volume). Nothing of the bytes of a member is copied; its CRC-32 is checked at its end. Knows nothing of logs.
//! Sciter-free.
module utils.archive.zip;

import utils.archive.member_name : memberName;
import utils.archive.stream : ArchiveException, ArchiveSumDiffers, ByteStream, endsTooEarly, InflateStream,
    skipByReading, SliceStream, Wrapping;
import utils.archive.volume_set : VolumeSet;
import utils.tr_text : trText;

//! A member of a zip, as its central directory tells it
struct ZipEntry
{
    string name; //! its path in the archive, '/' between folders; a folder's ends with '/'
    ushort method; //! of compression: 0 stored, 8 deflated
    bool encrypted;
    ulong compressedSize;
    ulong size; //! unpacked, as told: some archivers tell it wrong (one over 4 GB modulo that)
    uint crc; //! CRC-32 of its bytes unpacked
    ulong localOffset; //! of its local header

    //! A folder, not a file
    bool isFolder() const pure nothrow @nogc @safe
    {
        return name.length && name[$ - 1] == '/';
    }
}

//! Whether `head` (the first bytes of a file) starts a zip, or the first volume of a zip of volumes
//! (`PK\x07\x08` before its first header, of one volume too)
bool isZip(const(ubyte)[] head) pure nothrow @nogc @safe
{
    static immutable ubyte[4] local = [0x50, 0x4B, 0x03, 0x04], spanned = [0x50, 0x4B, 0x07, 0x08];
    return head.length >= 4 && (head[0 .. 4] == local || head.length >= 8 && head[0 .. 4] == spanned
        && head[4 .. 8] == local);
}

//! @param archive - the bytes of the whole zip
//! @return its members, in the order of its central directory
//! @throws ArchiveException if it is damaged or cut
ZipEntry[] zipEntries(const(ubyte)[] archive)
{
    return zipEntries(VolumeSet([archive]));
}

//! ditto, of a zip of volumes: its offsets (localOffset) are of the whole
//! @throws ArchiveException if it is damaged or cut, or one of its volumes is missing
ZipEntry[] zipEntries(in VolumeSet archive)
{
    const end = endRecordAt(archive);
    ulong thisDisk = u16(archive, end + 4);
    ulong cdDisk = u16(archive, end + 6);
    ulong count = u16(archive, end + 10);
    ulong cdSize = u32(archive, end + 12);
    ulong cdOffset = u32(archive, end + 16);
    // Zip64: a locator right before the end record names the zip64 end record
    if (end >= 20 && u32(archive, end - 20) == 0x07064b50)
    {
        const disks = u32(archive, end - 20 + 16);
        const recordDisk = u32(archive, end - 20 + 4);
        ulong at = u64(archive, end - 20 + 8);
        if (disks > 1)
            at = offsetOfDisk(archive, recordDisk) + at;
        if (at > archive.length || u32(archive, at) != 0x06064b50)
            throw damaged();
        thisDisk = u32(archive, at + 16);
        cdDisk = u32(archive, at + 20);
        count = u64(archive, at + 32);
        cdSize = u64(archive, at + 40);
        cdOffset = u64(archive, at + 48);
    }
    // A zip of volumes: the end record is on the last one, the offsets are in their volume. Else its
    // volumes, if any, were cut out of one zip: the offsets are of the whole
    const spanned = thisDisk != 0;
    if (spanned && thisDisk + 1 != archive.count) // no hole in their names (utils.archive.volumes), fewer
        throw new ArchiveException(trText("the archive has {count} volumes, only {found} of them are here",
            "count", thisDisk + 1, "found", archive.count));
    ulong whole(ulong disk, ulong offset) => spanned ? offsetOfDisk(archive, disk) + offset : offset;

    cdOffset = whole(cdDisk, cdOffset);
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
        e.crc = u32(archive, at + 16);
        e.compressedSize = u32(archive, at + 20);
        e.size = u32(archive, at + 24);
        const nameLength = u16(archive, at + 28), extraLength = u16(archive, at + 30),
            commentLength = u16(archive, at + 32);
        ulong disk = u16(archive, at + 34);
        e.localOffset = u32(archive, at + 42);
        const name = bytesAt(archive, at + 46, nameLength);
        const extra = bytesAt(archive, at + 46 + nameLength, extraLength);
        const told = unicodeName(extra, name);
        e.name = memberName(told.length ? told : name);
        readZip64Extra(extra, e, disk);
        e.localOffset = whole(disk, e.localOffset);
        entries ~= e;
        at += 46 + nameLength + extraLength + commentLength;
    }
    return entries;
}

//! @return the bytes of `entry` unpacked as they are read; the read after the last of them throws ArchiveSumDiffers
//!   if they aren't those archived (their CRC-32). A size told wrong is no damage
//! @throws ArchiveException if it is encrypted, compressed in a way this build can't read, or
//! its local header is damaged
ByteStream zipMemberStream(const(ubyte)[] archive, in ZipEntry entry)
{
    return zipMemberStream(VolumeSet([archive]), entry);
}

//! ditto, of a zip of volumes, `entry` as zipEntries of it tells it
ByteStream zipMemberStream(in VolumeSet archive, in ZipEntry entry)
{
    if (entry.encrypted)
        throw new ArchiveException(trText("{name} is encrypted", "name", entry.name));
    if (entry.method != 0 && entry.method != 8)
        throw new ArchiveException(trText("{name} is compressed in a way this version can't read",
            "name", entry.name));
    const at = entry.localOffset;
    if (u32(archive, at) != 0x04034b50)
        throw damaged();
    const start = at + 30 + u16(archive, at + 26) + u16(archive, at + 28);
    if (start > archive.length || entry.compressedSize > archive.length - start)
        throw damaged();
    const pieces = archive.slices(start, entry.compressedSize);
    ByteStream bytes;
    if (entry.method == 0)
        bytes = new SliceStream(pieces);
    else
        bytes = new InflateStream(pieces, Wrapping.raw);
    return new CheckedStream(bytes, entry.crc);
}

//! The bytes of another stream, checked by their CRC-32 once they are all read: the read that finds the end throws
//! ArchiveSumDiffers if it isn't the one told
private final class CheckedStream : ByteStream
{
    private ByteStream _bytes;
    private immutable uint _told;
    private uint _crc; // of the bytes read
    private bool _closed;

    this(ByteStream bytes, uint told)
    {
        _bytes = bytes;
        _told = told;
    }

    override size_t read(ubyte[] buffer)
    {
        import etc.c.zlib : crc32;

        if (_closed || !buffer.length)
            return 0;
        const n = _bytes.read(buffer);
        if (n == 0 && _crc != _told)
            throw new ArchiveSumDiffers;
        for (size_t at; at < n;)
        {
            const part = n - at < uint.max ? n - at : uint.max; // zlib counts in uint
            _crc = cast(uint) crc32(_crc, buffer.ptr + at, cast(uint) part);
            at += part;
        }
        return n;
    }

    // By reading them: they are part of the sum
    override void skip(ulong count)
    {
        skipByReading(this, count);
    }

    override void close()
    {
        _closed = true;
        _bytes.close();
    }
}

//! Where volume `disk` starts in the whole
private ulong offsetOfDisk(in VolumeSet archive, ulong disk)
{
    if (disk >= archive.count)
        throw damaged();
    return archive.startOf(cast(size_t) disk);
}

private ArchiveException damaged()
{
    return new ArchiveException(trText("the archive is damaged"));
}

//! Where the end of central directory record starts: it ends the file, a comment of up to 64 KB after it
private ulong endRecordAt(in VolumeSet archive)
{
    enum size_t endSize = 22;
    if (archive.length < endSize)
        throw damaged();
    const lowest = archive.length > endSize + ushort.max ? archive.length - endSize - ushort.max : 0;
    const tail = archive.bytesAt(lowest, cast(size_t) (archive.length - lowest)); // one copy at most
    for (size_t at = tail.length - endSize + 1; at-- > 0;)
        if (u32(tail, at) == 0x06054b50 && at + endSize + u16(tail, at + 20) == tail.length)
            return lowest + at;
    // Volumes with no end record: the last one, which has it, is missing most likely
    throw archive.count > 1 ? endsTooEarly() : damaged();
}

//! The sizes and the offset of `e` that are too big for their fields (0xFFFFFFFF), and the number of
//! its volume (0xFFFF), from its zip64 extra field (id 1): in this order, only those that are too big
private void readZip64Extra(const(ubyte)[] extra, ref ZipEntry e, ref ulong disk)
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
            if (disk == ushort.max)
                disk = u32(field, 0);
            return;
        }
        at += 4 + length;
    }
}

//! The name in UTF-8 an archiver told beside `name`, the bytes of the name of the member (the extra
//! field 0x7075); empty if it didn't, or told it of another name: the member was renamed since by
//! one that doesn't know the field
private const(ubyte)[] unicodeName(const(ubyte)[] extra, const(ubyte)[] name)
{
    import std.digest.crc : crc32Of;

    for (size_t at; at + 4 <= extra.length;)
    {
        const id = u16(extra, at), length = u16(extra, at + 2);
        at += 4;
        if (length > extra.length - at)
            break; // damaged: the member has its own name
        // A version, the CRC-32 of the name it is of, the name
        if (id == 0x7075 && length > 5)
        {
            const field = extra[at .. at + length];
            return field[0] == 1 && field[1 .. 5] == crc32Of(name)[] ? field[5 .. $] : null;
        }
        at += length;
    }
    return null;
}

private const(ubyte)[] bytesAt(const(ubyte)[] bytes, ulong at, ulong length)
{
    if (at > bytes.length || length > bytes.length - at)
        throw damaged();
    return bytes[cast(size_t) at .. cast(size_t) (at + length)];
}

private const(ubyte)[] bytesAt(in VolumeSet archive, ulong at, ulong length)
{
    if (at > archive.length || length > archive.length - at)
        throw damaged();
    return archive.bytesAt(at, cast(size_t) length);
}

private uint u16(in VolumeSet a, ulong at) => cast(uint) littleEndian!ushort(bytesAt(a, at, 2));
private uint u32(in VolumeSet a, ulong at) => littleEndian!uint(bytesAt(a, at, 4));
private ulong u64(in VolumeSet a, ulong at) => littleEndian!ulong(bytesAt(a, at, 8));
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
    import std.algorithm : countUntil;
    import utils.archive.samples : cutAt, spannedZipOf, textOf, zipOf;
    import utils.archive.stream : readAll;

    // A zip of one stored member whose sizes and offset are in its zip64 extra field, with a zip64
    // end of central directory: what a zip of members over 4 GB has
    private ubyte[] zip64Of(string name, const(ubyte)[] content)
    {
        import std.bitmanip : nativeToLittleEndian;

        import std.digest.crc : crc32Of;

        ubyte[] le(T)(T v) => nativeToLittleEndian(v).dup;
        const crc = crc32Of(content);
        ubyte[] all;
        // Local header: sizes 0xFFFFFFFF, a zip64 extra with both
        const ubyte[] extraLocal = le!ushort(1) ~ le!ushort(16) ~ le!ulong(content.length) ~ le!ulong(content.length);
        all ~= le!uint(0x04034b50) ~ le!ushort(45) ~ le!ushort(0) ~ le!ushort(0) ~ le!uint(0) ~ crc[]
            ~ le!uint(uint.max) ~ le!uint(uint.max) ~ le!ushort(cast(ushort) name.length)
            ~ le!ushort(cast(ushort) extraLocal.length) ~ cast(const(ubyte)[]) name ~ extraLocal ~ content;
        const cdOffset = all.length;
        const ubyte[] extra = le!ushort(1) ~ le!ushort(24) ~ le!ulong(content.length) ~ le!ulong(content.length)
            ~ le!ulong(0);
        all ~= le!uint(0x02014b50) ~ le!ushort(45) ~ le!ushort(45) ~ le!ushort(0) ~ le!ushort(0) ~ le!uint(0)
            ~ crc[] ~ le!uint(uint.max) ~ le!uint(uint.max) ~ le!ushort(cast(ushort) name.length)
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

@("isZip: a zip, the first volume of a zip of volumes (PK\\x07\\x08 before its first header)")
unittest
{
    const content = [textOf(50_000)];
    assert(isZip(spannedZipOf(["a.log"], content, 1000)[0]));
    assert(isZip(spannedZipOf(["a.log"], content, 1 << 20)[0]), "a zip of volumes, a small one: one volume");
    assert(!isZip(cast(const(ubyte)[]) "PK\x07\x08 not a header"));
}

@("zipEntries: one zip cut into volumes anywhere read across them, by offsets of the whole")
unittest
{
    import std.conv : to;

    const names = ["a.log", "dir/", "dir/b.log"];
    const contents = [textOf(70_000), [], textOf(300)];
    const zip = zipOf(names, contents);
    const cd = cast(size_t) zip.countUntil(cast(const(ubyte)[]) "PK\x01\x02");
    foreach (cuts; [[size_t(1), 2, 3], [cd + 1, cd + 47], [zip.length - 21, zip.length - 3], [zip.length / 2]])
    {
        const set = VolumeSet(cutAt(zip, cuts));
        const entries = zipEntries(set);
        assert(entries.length == 3, "cut at " ~ cuts.to!string);
        assert(readAll(zipMemberStream(set, named(entries, "a.log"))) == contents[0], "cut at " ~ cuts.to!string);
        assert(readAll(zipMemberStream(set, named(entries, "dir/b.log"))) == contents[2], "cut at " ~ cuts.to!string);
    }
}

@("zipEntries: a zip of volumes, offsets in their volume, the central directory across them")
unittest
{
    import std.conv : to;

    const names = ["a.log", "b.log", "c.log"];
    const contents = [textOf(300_000), textOf(10), textOf(90_000)];
    foreach (size; [200, 1000, 1 << 20])
    {
        const set = VolumeSet(spannedZipOf(names, contents, size));
        const entries = zipEntries(set);
        assert(entries.length == 3, "volumes of " ~ size.to!string);
        foreach (i, name; names)
        {
            const entry = named(entries, name);
            assert(readAll(zipMemberStream(set, entry)) == contents[i], name ~ ", volumes of " ~ size.to!string);
            assert(i == 0 || entry.localOffset > named(entries, names[i - 1]).localOffset, "offsets of the whole");
        }
    }
}

@("zipEntries: a zip of volumes, a volume before the last missing: how many it has, how many are here")
unittest
{
    import std.algorithm : countUntil;
    import std.conv : to;
    import std.exception : collectException;

    const volumes = spannedZipOf(["a.log"], [textOf(300_000)], 1000);
    const set = VolumeSet(volumes[0 .. $ - 2] ~ volumes[$ - 1]);
    auto e = collectException!ArchiveException(zipEntries(set));
    assert(e !is null);
    // Which number is which, by the names of the text
    foreach (name, count; ["count": volumes.length, "found": volumes.length - 1])
    {
        const at = e.text.names.countUntil(name);
        assert(at >= 0 && e.text.values[at].text == count.to!string, name ~ ": " ~ e.msg);
    }
}

@("zipEntries: a zip of volumes with no end record, the archive ends too early; one file with none, it is damaged")
unittest
{
    import std.exception : collectException;
    import utils.archive.samples : cutEvery;
    import utils.archive.stream : ArchiveEndsTooEarly;

    const zip = zipOf(["a.log"], [textOf(10_000)]);
    const volumes = cutEvery(zip, 1000);
    assert(collectException!ArchiveEndsTooEarly(zipEntries(VolumeSet(volumes[0 .. $ - 1]))) !is null);
    auto one = collectException!ArchiveException(zipEntries(zip[0 .. $ - 30]));
    assert(one !is null && cast(ArchiveEndsTooEarly) one is null, one is null ? "none" : one.msg);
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

@("zipMemberStream: a member whose bytes aren't those archived (their CRC-32) gives them, then tells the sum differs")
unittest
{
    import std.exception : collectException;
    import utils.archive.stream : ArchiveSumDiffers;

    const text = textOf(70_000);
    // Stored: a byte of it changed; deflated: the sum told, what a change of its bytes looks like if they inflate still
    auto stored = zipOf(["a.log"], [text], false), packed = zipOf(["a.log"], [text]);
    stored[cast(size_t) stored.countUntil(text[0 .. 100]) + 50_000] ^= 1;
    packed[cast(size_t) packed.countUntil(cast(const(ubyte)[]) "PK\x01\x02") + 16] ^= 1;
    foreach (zip; [stored, packed])
    {
        auto stream = zipMemberStream(zip, zipEntries(zip)[0]);
        auto bytes = new ubyte[text.length];
        assert(stream.read(bytes) == text.length, "every byte is given");
        ubyte[1] more;
        assert(collectException!ArchiveSumDiffers(stream.read(more[])) !is null, "not one that can't be unpacked");
    }
}

@("zipMemberStream: closed before its end, or its first bytes alone read, it isn't judged")
unittest
{
    auto zip = zipOf(["a.log"], [textOf(70_000)]);
    zip[cast(size_t) zip.countUntil(cast(const(ubyte)[]) "PK\x01\x02") + 16] ^= 1;
    auto stream = zipMemberStream(zip, zipEntries(zip)[0]);
    assert(readAll(stream, 1000) == textOf(1000));
    stream.close();
    ubyte[10] none;
    assert(stream.read(none[]) == 0);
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

@("zipEntries: the name in UTF-8 told beside one that is not, if it is of this very name")
unittest
{
    import std.bitmanip : nativeToLittleEndian;
    import std.digest.crc : crc32Of;
    import std.zip : ArchiveMember, CompressionMethod, ZipArchive;

    // The code page 1251: a guess reads it wrong
    const raw = "\xC6\xF3\xF0\xED.log";
    ZipEntry entryWith(const ubyte[4] crc)
    {
        const told = cast(const(ubyte)[]) "Журн.log";
        auto m = new ArchiveMember;
        m.name = raw;
        m.expandedData = textOf(10);
        m.compressionMethod = CompressionMethod.none;
        m.extra = nativeToLittleEndian!ushort(0x7075).dup ~ nativeToLittleEndian(cast(ushort) (5 + told.length))
            ~ cast(ubyte) 1 ~ crc ~ told;
        auto zip = new ZipArchive;
        zip.addMember(m);
        return zipEntries(cast(ubyte[]) zip.build())[0];
    }

    assert(entryWith(crc32Of(raw)).name == "Журн.log");
    const ubyte[4] another = [1, 2, 3, 4];
    assert(entryWith(another).name != "Журн.log", "the member was renamed since");
}

@("zipEntries: a field of the name longer than its room is no name, the archive opens")
unittest
{
    import std.zip : ArchiveMember, CompressionMethod, ZipArchive;

    auto m = new ArchiveMember;
    m.name = "a.log";
    m.expandedData = textOf(10);
    m.compressionMethod = CompressionMethod.none;
    m.extra = [0x75, 0x70, 0x40, 0, 1, 2];
    auto zip = new ZipArchive;
    zip.addMember(m);
    assert(zipEntries(cast(ubyte[]) zip.build())[0].name == "a.log");
}
