//! An archive of any kind this build reads (zip, tar, tar.gz, gz), the same way: its kind by its
//! bytes, its files one after another with their first bytes, the bytes of one of them by its path,
//! those of a gz and a tar.gz checked by the sums of gzip (CheckedGz; a zip checks its own).
//! Over the bytes of the whole archive (a mapped file), or of its volumes one after another
//! (VolumeSet). Knows nothing of logs. Sciter-free.
module utils.archive.archive;

import utils.archive.stream : ArchiveEndsTooEarly, ArchiveException, ArchiveSumDiffers, ByteStream, InflateStream,
    SliceStream, Wrapping;
import utils.archive.tar : isTar, TarEntry, TarReader;
import utils.archive.volume_set : VolumeSet;
import utils.archive.zip : isZip, ZipEntry, zipEntries, zipMemberStream;
import utils.tr_text : TrText, trText;

//! The kinds of archives this build reads
enum ArchiveKind
{
    none, //! not an archive
    zip,
    tar,
    tarGz, //! a tar compressed by gzip
    gz, //! one file compressed by gzip
}

//! Whether an archive of `kind` holds files, one of which is opened by its path in it (zip, tar,
//! tar.gz), not one file opened by the path of the archive itself (gz)
bool holdsFiles(ArchiveKind kind) pure nothrow @nogc @safe
{
    return kind == ArchiveKind.zip || kind == ArchiveKind.tar || kind == ArchiveKind.tarGz;
}

//! Thrown when what reads an archive was told to stop (eachMember's progress, memberStream's stopped)
final class ArchiveStopped : Exception
{
    this() pure nothrow @safe
    {
        super("stopped");
    }
}

//! A file of an archive
struct ArchiveMember
{
    string path; //! in the archive: '/' between folders, no "./" nor "/" before
    ulong size; //! unpacked, as the archive tells it (0 for a gz: it doesn't tell it for sure)
    TrText problem; //! why its bytes can't be read (encrypted...); empty if they can
}

//! @param bytes - of the file, its start at least (a gz: 512 bytes of it inflate to a tar's header)
//! @return what kind of archive they start, none if no kind this build reads
ArchiveKind archiveKindOf(const(ubyte)[] bytes)
{
    if (isZip(bytes))
        return ArchiveKind.zip;
    if (isTar(bytes))
        return ArchiveKind.tar;
    if (bytes.length < 2 || bytes[0] != 0x1F || bytes[1] != 0x8B)
        return ArchiveKind.none;
    // A gz: a tar inside it if its first bytes are a tar's header
    ubyte[512] head;
    size_t got;
    try
    {
        auto stream = new InflateStream(bytes, Wrapping.gzip);
        for (size_t n; got < head.length && (n = stream.read(head[got .. $])) != 0;)
            got += n;
    }
    catch (ArchiveException)
    {
        // Damaged or only its start given: what inflated tells
    }
    return isTar(head[0 .. got]) ? ArchiveKind.tarGz : ArchiveKind.gz;
}

//! The kind of archive the file at `path` is, by its first bytes: none if it isn't one, can't be read,
//! or is no regular file (a pipe or a device would wait for its bytes). A volume of an archive
//! (utils.archive.volumes) is of the kind its first volume starts, or, if a volume is missing, of the
//! kind its name tells: what opens it tells then which one is missing
ArchiveKind archiveKindAt(string path)
{
    import utils.archive.volumes : volumesOf;

    const volumes = volumesOf(path);
    if (!volumes.any)
        return fileKindAt(path);
    if (volumes.missing.length)
        return kindByName(volumes.main);
    return fileKindAt(volumes.paths[0]);
}

//! The kind of archive the name of the first volume of one tells: `x.zip` of a set of .z01, the
//! name of the archive of one of `.001` or `.aa` (utils.archive.volumes knows its number)
private ArchiveKind kindByName(string first) pure @safe
{
    import std.path : baseName;
    import std.uni : sicmp;
    import utils.archive.volumes : withoutVolumeNumber;

    const name = baseName(withoutVolumeNumber(first));
    bool endsWith(string end) => name.length > end.length && sicmp(name[$ - end.length .. $], end) == 0;

    if (endsWith(".zip"))
        return ArchiveKind.zip;
    if (endsWith(".tar"))
        return ArchiveKind.tar;
    if (endsWith(".tgz") || endsWith(".tar.gz"))
        return ArchiveKind.tarGz;
    return endsWith(".gz") ? ArchiveKind.gz : ArchiveKind.none;
}

//! The kind of archive the file at `path` starts, by its first bytes
private ArchiveKind fileKindAt(string path)
{
    import std.file : DirEntry;
    import std.stdio : File;

    try
    {
        if (!DirEntry(path).isFile)
            return ArchiveKind.none;
        ubyte[4096] head;
        auto file = File(path, "rb");
        return archiveKindOf(file.rawRead(head[]));
    }
    catch (Exception)
        return ArchiveKind.none;
}

//! @brief Visits the files of the archive in their order, with their first bytes (at most
//! `headSize`): folders, links and the like are not visited
//! @param name - of the archive file: the name of the file of a gz is its own without ".gz"
//! @param progress - told how many bytes of the archive were read, now and then: false stops
//! @return false if `progress` stopped it
//! @throws ArchiveException if it is damaged or cut; a sum that differs is no such damage, and isn't told here
bool eachMember(const(ubyte)[] archive, ArchiveKind kind, string name, size_t headSize,
    scope void delegate(in ArchiveMember, const(ubyte)[] head) visit, scope bool delegate(ulong) progress = null)
{
    return eachMember(VolumeSet([archive]), kind, name, headSize, visit, progress);
}

//! ditto, of an archive of volumes: `progress` told the bytes of all of them
bool eachMember(in VolumeSet archive, ArchiveKind kind, string name, size_t headSize,
    scope void delegate(in ArchiveMember, const(ubyte)[] head) visit, scope bool delegate(ulong) progress = null)
{
    auto head = new ubyte[headSize];
    try
    {
        final switch (kind)
        {
        case ArchiveKind.none:
            throw notAnArchive();
        case ArchiveKind.zip:
            foreach (entry; zipEntries(archive))
            {
                if (entry.isFolder)
                    continue;
                auto member = ArchiveMember(normalizedMemberPath(entry.name), entry.size);
                size_t got;
                try
                {
                    // Its zlib let go at once: a zip may have many thousands of files
                    auto stream = zipMemberStream(archive, entry);
                    scope (exit)
                        stream.close();
                    got = readHead(stream, head);
                }
                catch (ArchiveException e)
                    member.problem = e.text; // the others can be read still
                if (!isMacMetadata(member.path, head[0 .. got]))
                    visit(member, head[0 .. got]);
                if (progress !is null && !progress(entry.localOffset + entry.compressedSize))
                    return false;
            }
            break;
        case ArchiveKind.tar:
        case ArchiveKind.tarGz:
            auto source = new Watched(sourceOf(archive, kind), progress);
            scope (exit)
                source.close();
            auto reader = new TarReader(source);
            TarEntry entry;
            while (reader.next(entry))
                if (entry.kind == TarEntry.Kind.file)
                {
                    const got = readHead(reader.member, head);
                    const path = normalizedMemberPath(entry.name);
                    if (!isMacMetadata(path, head[0 .. got]))
                        visit(ArchiveMember(path, entry.size), head[0 .. got]);
                }
            break;
        case ArchiveKind.gz:
            auto stream = new InflateStream(archive.slices(0, archive.length), Wrapping.gzip);
            scope (exit)
                stream.close();
            const got = readHead(stream, head);
            visit(ArchiveMember(gzFileName(name), 0), head[0 .. got]);
            break;
        }
    }
    catch (ArchiveStopped)
        return false;
    catch (ArchiveEndsTooEarly e)
        throw cutOf(archive, e);
    return progress is null || progress(archive.length);
}

//! What the user is told of `archive` cut short: of volumes, that its last may be missing (one in the
//! middle is found by the names: utils.archive.volumes)
private ArchiveException cutOf(in VolumeSet archive, ArchiveEndsTooEarly e)
{
    return archive.count < 2 ? e : lastVolumeMissing();
}

//! ditto, of volumes
private ArchiveException lastVolumeMissing()
{
    return new ArchiveException(trText("the archive ends too early: its last volume may be missing"));
}

//! @return the bytes of the file at `path` of the archive as they are unpacked (a gz: its file,
//! whatever `path`). The read after the last of them throws ArchiveSumDiffers if they aren't those archived: of a zip
//! and of a gz. The sum of a tar.gz is of the whole archive, which isn't unpacked past the file, so a file of it isn't
//! checked, but for the sums met by its end, of an archive of several gzip members: one that differs is told so too,
//! though the damage may be in a file before
//! @throws ArchiveException if there is no such file, or its bytes can't be read
ByteStream memberStream(const(ubyte)[] archive, ArchiveKind kind, string path)
{
    ulong size;
    return memberStream(archive, kind, path, size);
}

//! ditto, `size` set to its size unpacked as far as it is known: a gz tells it only modulo 4 GB,
//! and a size the bytes it is made of can't hold is a lie (plausibleSize) (0: not known)
//! @param stopped - asked now and then, every MB gone past on the way to the file (a tar.gz is
//! unpacked up to it) and read of it: true stops the search and the reads of the stream given, which throw
//! ArchiveStopped then
ByteStream memberStream(const(ubyte)[] archive, ArchiveKind kind, string path, out ulong size,
    bool delegate() stopped = null)
{
    return memberStream(VolumeSet([archive]), kind, path, size, stopped);
}

//! ditto, of an archive of volumes
ByteStream memberStream(in VolumeSet archive, ArchiveKind kind, string path, out ulong size,
    bool delegate() stopped = null)
{
    try
    {
        auto stream = memberStreamOf(archive, kind, path, size, stopped);
        return archive.count > 1 ? new CutTold(stream) : stream;
    }
    catch (ArchiveEndsTooEarly e)
        throw cutOf(archive, e);
}

private ByteStream memberStreamOf(in VolumeSet archive, ArchiveKind kind, string path, out ulong size,
    bool delegate() stopped)
{
    const wanted = normalizedMemberPath(path);
    final switch (kind)
    {
    case ArchiveKind.none:
        throw notAnArchive();
    case ArchiveKind.zip:
        foreach (entry; zipEntries(archive))
            if (!entry.isFolder && normalizedMemberPath(entry.name) == wanted)
            {
                // Stored, it is its bytes as they are; deflated, at most what deflate makes of them
                size = plausibleSize(entry.size, entry.method == 0 ? entry.compressedSize : inflated(entry.compressedSize));
                return zipMemberStream(archive, entry);
            }
        break;
    case ArchiveKind.tar:
    case ArchiveKind.tarGz:
        auto bytes = sourceOf(archive, kind);
        auto source = new Watched(bytes, stopped is null ? null : (ulong) => !stopped());
        auto reader = new TarReader(source);
        TarEntry entry;
        while (reader.next(entry))
            if (entry.kind == TarEntry.Kind.file && normalizedMemberPath(entry.name) == wanted)
            {
                // A tar holds no file longer than itself, nor a tar.gz more than deflate makes of it
                size = plausibleSize(entry.size, kind == ArchiveKind.tar ? archive.length : inflated(archive.length));
                auto member = new Owning(reader.member, source);
                if (auto gz = cast(InflateStream) bytes)
                    return new CheckedGz(member, gz);
                return member;
            }
        source.close();
        break;
    case ArchiveKind.gz:
        size = plausibleSize(gzSize(archive), inflated(archive.length));
        auto gz = new InflateStream(archive.slices(0, archive.length), Wrapping.gzip);
        return new CheckedGz(gz, gz);
    }
    throw new ArchiveException(trText("there is no {path} in the archive", "path", path));
}

//! @brief The first bytes of a file of an archive (at most `size`), if they can be had without
//! unpacking more than them: of a zip, a tar, a gz (the file of a gz whatever `inner`); not of a
//! tar.gz, which is unpacked up to the file
//! @param archive - the path of the archive file, of any of its volumes
//! @return null if it is a tar.gz or no archive
//! @throws Exception if it can't be read, or has no such file
ubyte[] cheapMemberHead(string archive, string inner, size_t size)
{
    import utils.archive.mapped_volumes : MappedVolumes;

    // Its kind by its first volume: of a tar.gz the others aren't mapped for nothing
    const kind = archiveKindAt(archive);
    if (kind == ArchiveKind.none || kind == ArchiveKind.tarGz)
        return null;
    auto volumes = MappedVolumes(archive);
    scope (exit)
        volumes.close();
    ulong unpacked;
    auto stream = memberStream(volumes.set, kind, inner, unpacked);
    scope (exit)
        stream.close();
    auto head = new ubyte[size];
    const got = readHead(stream, head);
    if (volumes.lost)
        throw new ArchiveException(archiveGone()); // zeros, not its bytes
    return head[0 .. got];
}

//! A path of an archive as the members are named: '/' between folders, no "./" nor "/" before,
//! no "." between
string normalizedMemberPath(string path) pure @safe
{
    import std.algorithm : filter, splitter;
    import std.array : join, replace;

    const folder = path.length && (path[$ - 1] == '/' || path[$ - 1] == '\\');
    const joined = path.replace('\\', '/').splitter('/').filter!(p => p.length && p != ".").join("/");
    return folder && joined.length ? joined ~ "/" : joined;
}

//! @brief Whether the file at `path` of an archive, whose first bytes are `head`, is metadata macOS
//! puts in archives, no file of their own: the "._" files of AppleDouble (resource forks, extended
//! attributes: by their name and their magic number), all of "__MACOSX/" (a zip of the Finder)
private bool isMacMetadata(string path, const(ubyte)[] head) pure nothrow @nogc @safe
{
    import std.algorithm : startsWith;

    if (path.startsWith("__MACOSX/"))
        return true;
    size_t start = path.length;
    while (start > 0 && path[start - 1] != '/')
        --start;
    const name = path[start .. $];
    return name.startsWith("._") && head.length >= 4 && head[0 .. 4] == [0x00, 0x05, 0x16, 0x07];
}

//! `size` told for a file of an archive, if the bytes it is made of can hold it (`most`); else 0, not
//! known (a damaged or a forged archive)
private ulong plausibleSize(ulong size, ulong most) pure nothrow @nogc @safe
{
    return size <= most ? size : 0;
}

//! The most deflate makes of `compressed` bytes: 1032 of one
private ulong inflated(ulong compressed) pure nothrow @nogc @safe
{
    enum ulong deflateRatio = 1032;
    return compressed <= ulong.max / deflateRatio ? compressed * deflateRatio : ulong.max;
}

//! The size of the file of a gz as its trailer tells it: modulo 4 GB, of its last member only. Not
//! less than the gz itself (a log is compressed), else not known: 0
private ulong gzSize(in VolumeSet archive)
{
    if (archive.length < 18)
        return 0;
    const t = archive.bytesAt(archive.length - 4, 4); // a copy if it lies across volumes
    const size = cast(ulong) (t[0] | t[1] << 8 | t[2] << 16 | cast(uint) t[3] << 24);
    return size >= archive.length ? size : 0;
}

//! The name of the file of a gz: the archive's own without ".gz"
private string gzFileName(string name) pure @safe
{
    import std.path : baseName;

    return withoutGz(baseName(name));
}

//! @brief `path` without ".gz" at its end, if it has it, and the number of a volume after it
//! (`trace.dlt.gz.002`): the name of the log a gz holds, which tells its format as the name of a log
//! does (`trace.dlt.gz`)
string withoutGz(string path) pure @safe
{
    import std.uni : sicmp;
    import utils.archive.volumes : withoutVolumeNumber;

    bool isGz(string p) => p.length > 3 && sicmp(p[$ - 3 .. $], ".gz") == 0;

    const archive = withoutVolumeNumber(path);
    if (isGz(archive))
        return archive[0 .. $ - 3];
    return isGz(path) ? path[0 .. $ - 3] : path;
}

private ByteStream sourceOf(in VolumeSet archive, ArchiveKind kind)
{
    const pieces = archive.slices(0, archive.length);
    if (kind == ArchiveKind.tarGz)
        return new InflateStream(pieces, Wrapping.gzip);
    return new SliceStream(pieces);
}

//! Why an archive can't be read any more: the disk it is on is gone (its mapping read zeros,
//! MappedFile.lost)
TrText archiveGone()
{
    return trText("the disk of the archive is gone");
}

private ArchiveException notAnArchive()
{
    return new ArchiveException(trText("not an archive"));
}

// Reads the first bytes of a member: as many as fit, fewer only at the end. They aren't judged by its sum, whether
// it is short enough to be read whole here or not: that is told when it is unpacked to be opened
private size_t readHead(ByteStream stream, ubyte[] buffer)
{
    size_t got;
    try
    {
        for (size_t n; got < buffer.length && (n = stream.read(buffer[got .. $])) != 0;)
            got += n;
    }
    catch (ArchiveSumDiffers)
    {
    }
    return got;
}

// The member of a tar, the stream of the tar under it closed with it
private final class Owning : ByteStream
{
    private ByteStream _member, _source;

    this(ByteStream member, ByteStream source)
    {
        _member = member;
        _source = source;
    }

    override size_t read(ubyte[] buffer) => _member.read(buffer);

    override void skip(ulong count)
    {
        _member.skip(count);
    }

    override void close()
    {
        _source.close();
    }
}

// The bytes of a file inflated from a gz, all of it or a part (a file of a tar.gz): the read that finds their end throws
// ArchiveSumDiffers if a sum met by then differs
private final class CheckedGz : ByteStream
{
    private ByteStream _bytes;
    private InflateStream _gz;
    private bool _closed;

    //! @param bytes - of the file, closed with this
    //! @param gz - they are inflated by: `bytes` itself, or what is under it
    this(ByteStream bytes, InflateStream gz)
    {
        _bytes = bytes;
        _gz = gz;
    }

    override size_t read(ubyte[] buffer)
    {
        if (_closed || !buffer.length)
            return 0;
        const n = _bytes.read(buffer);
        if (n == 0 && _gz.sumDiffers)
            throw new ArchiveSumDiffers;
        return n;
    }

    override void skip(ulong count)
    {
        _bytes.skip(count);
    }

    override void close()
    {
        _closed = true;
        _bytes.close();
    }
}

// The stream of a file of an archive of volumes: cut short, it tells that the last may be missing
private final class CutTold : ByteStream
{
    private ByteStream _stream;

    this(ByteStream stream)
    {
        _stream = stream;
    }

    override size_t read(ubyte[] buffer)
    {
        try
            return _stream.read(buffer);
        catch (ArchiveEndsTooEarly e)
            throw lastVolumeMissing();
    }

    override void skip(ulong count)
    {
        try
            _stream.skip(count);
        catch (ArchiveEndsTooEarly e)
            throw lastVolumeMissing();
    }

    override void close()
    {
        _stream.close();
    }
}

// A stream that tells the bytes of the archive it read to a progress that may stop it, every MB it
// goes past: of its own bytes, inflated ones too, not of the archive's. A file packed to almost
// nothing takes long to go past and next to none of the archive
private final class Watched : ByteStream
{
    enum ulong every = 1 << 20;
    private ByteStream _source; // a SliceStream or an InflateStream: taken() tells it
    private bool delegate(ulong) _progress;
    private ulong _untold; // of its bytes, gone past since the progress was told

    this(ByteStream source, bool delegate(ulong) progress)
    {
        _source = source;
        _progress = progress;
    }

    override size_t read(ubyte[] buffer)
    {
        const n = _source.read(buffer);
        tell(n);
        return n;
    }

    override void skip(ulong count)
    {
        // By parts: a file is inflated to be skipped, and may be of many GB
        while (count)
        {
            const part = count < every ? count : every;
            _source.skip(part);
            count -= part;
            tell(part);
        }
    }

    override void close()
    {
        _source.close();
    }

    private void tell(ulong passed)
    {
        if (_progress is null)
            return;
        _untold += passed;
        if (_untold >= every)
        {
            _untold = 0;
            if (!_progress(takenOf(_source)))
                throw new ArchiveStopped;
        }
    }

    private static ulong takenOf(ByteStream s)
    {
        if (auto slice = cast(SliceStream) s)
            return slice.taken;
        return (cast(InflateStream) s).taken;
    }
}

version (unittest)
{
    import utils.archive.samples : gzipped, tarEnd, tarMember, textOf, withWrongSum, zipOf;
    import utils.archive.stream : readAll;

    private ubyte[][string] headsOfVolumes(const(ubyte[])[] volumes, ArchiveKind kind, string name, size_t headSize)
    {
        ubyte[][string] heads;
        eachMember(VolumeSet(volumes), kind, name, headSize, (in ArchiveMember m, const(ubyte)[] head) {
            heads[m.path] = head.dup;
        });
        return heads;
    }

    private ubyte[][string] headsOf(const(ubyte)[] archive, string name, size_t headSize)
    {
        ubyte[][string] heads;
        eachMember(archive, archiveKindOf(archive), name, headSize, (in ArchiveMember m, const(ubyte)[] head) {
            heads[m.path] = head.dup;
        });
        return heads;
    }
}

@("eachMember: an archive of each kind cut into volumes has the files and heads of the whole")
unittest
{
    import std.conv : to;
    import utils.archive.samples : cutEvery, spannedZipOf;

    const a = textOf(70_000), b = textOf(300);
    const tar = tarMember("a.log", a) ~ tarMember("b.log", b) ~ tarEnd();
    foreach (whole; [zipOf(["a.log", "b.log"], [a, b]), tar, gzipped(tar), gzipped(a)])
    {
        const kind = archiveKindOf(whole);
        auto expected = headsOf(whole, "x.log.gz", 100);
        foreach (size; [333, 4096, whole.length - 1])
            assert(headsOfVolumes(cutEvery(whole, size), kind, "x.log.gz", 100) == expected,
                kind.to!string ~ " in volumes of " ~ size.to!string);
    }
    auto spanned = headsOfVolumes(spannedZipOf(["a.log", "b.log"], [a, b], 500), ArchiveKind.zip, "x", 100);
    assert(spanned == ["a.log": a[0 .. 100].dup, "b.log": b[0 .. 100].dup], "a zip of volumes");
}

@("memberStream: a file of an archive of each kind cut into volumes, its bytes and its size")
unittest
{
    import std.conv : to;
    import utils.archive.samples : cutAt, cutEvery, spannedZipOf;

    const a = textOf(70_000);
    const tar = tarMember("a.log", a) ~ tarEnd();
    const gz = gzipped(a);
    foreach (volumes; [cutEvery(zipOf(["a.log"], [a]), 333), cutEvery(tar, 333), cutEvery(gzipped(tar), 333),
            cutEvery(gz, 333), cutAt(gz, [gz.length - 2]), spannedZipOf(["a.log"], [a], 500)])
    {
        const set = VolumeSet(volumes);
        const kind = archiveKindOf(volumes[0]);
        ulong size;
        auto stream = memberStream(set, kind, "a.log", size);
        assert(readAll(stream) == a, kind.to!string ~ " of " ~ volumes.length.to!string ~ " volumes");
        assert(size == a.length || kind == ArchiveKind.tarGz && size == 0,
            kind.to!string ~ " of " ~ volumes.length.to!string ~ " volumes: size " ~ size.to!string);
    }
}

@("eachMember, memberStream: an archive of volumes cut short, its last volume may be missing; one file cut, it ends too early")
unittest
{
    import std.algorithm : canFind;
    import std.conv : to;
    import std.exception : collectException;
    import utils.archive.samples : cutEvery;

    const a = textOf(70_000);
    const tar = tarMember("a.log", a) ~ tarEnd();
    // Not the error of one file cut: this one names the volume
    static bool tellsOfVolume(ArchiveException e)
    {
        return e !is null && cast(ArchiveEndsTooEarly) e is null && e.msg.canFind("volume");
    }
    foreach (whole; [zipOf(["a.log"], [a]), tar, gzipped(tar), gzipped(a)])
    {
        const kind = archiveKindOf(whole);
        const volumes = cutEvery(whole, 4096);
        const set = VolumeSet(volumes[0 .. $ - 1]);
        if (kind != ArchiveKind.gz) // its listing reads only the head
        {
            auto listed = collectException!ArchiveException(eachMember(set, kind, "x.log.gz", 100,
                (in ArchiveMember, const(ubyte)[]) {}));
            assert(tellsOfVolume(listed), kind.to!string ~ ": " ~ (listed is null ? "none" : listed.msg));
        }
        auto read = collectException!ArchiveException({
            ulong size;
            auto stream = memberStream(set, kind, "a.log", size);
            scope (exit)
                stream.close();
            readAll(stream);
        }());
        assert(tellsOfVolume(read), kind.to!string ~ ": " ~ (read is null ? "none" : read.msg));
    }
    assert(collectException!ArchiveEndsTooEarly(readAll(memberStream(tar[0 .. $ - 5000], ArchiveKind.tar, "a.log")))
        !is null);
}

@("cheapMemberHead: of a gz and a zip of volumes, whichever volume is named")
unittest
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import std.format : format;
    import utils.archive.samples : cutEvery;

    const folder = testFolder("cheap_head_volumes");
    scope (exit)
        rmdirRecurse(folder);
    const text = textOf(50_000);
    foreach (i, part; cutEvery(gzipped(text), 1000))
        write(buildPath(folder, "a.log.gz." ~ format("%03d", i + 1)), part);
    assert(cheapMemberHead(buildPath(folder, "a.log.gz.002"), "", 100) == text[0 .. 100]);
    foreach (i, part; cutEvery(zipOf(["dir/b.log"], [text]), 1000))
        write(buildPath(folder, "b.zip." ~ format("%03d", i + 1)), part);
    assert(cheapMemberHead(buildPath(folder, "b.zip.003"), "dir/b.log", 100) == text[0 .. 100]);
}

@("cheapMemberHead: of a tar.gz of volumes none, by its first volume: the others aren't mapped, a missing one isn't told")
unittest
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.samples : cutEvery;

    const folder = testFolder("cheap_head_tar_gz");
    scope (exit)
        rmdirRecurse(folder);
    const parts = cutEvery(gzipped(tarMember("a.log", textOf(50_000)) ~ tarEnd()), 1000);
    write(buildPath(folder, "a.tgz.001"), parts[0]);
    write(buildPath(folder, "a.tgz.003"), parts[2]); // 002 missing: told when it is unpacked
    assert(cheapMemberHead(buildPath(folder, "a.tgz.003"), "a.log", 100) is null);
}

@("eachMember: the file of a gz of volumes is named as the archive without its number and .gz")
unittest
{
    string[] paths;
    eachMember(gzipped(textOf(10)), ArchiveKind.gz, "/logs/a.log.gz.002", 10, (in ArchiveMember m, const(ubyte)[]) {
        paths ~= m.path;
    });
    assert(paths == ["a.log"]);
}

@("archiveKindOf: zip, tar, tar.gz and gz by their bytes, none for a log")
unittest
{
    const tar = tarMember("a.log", textOf(10)) ~ tarEnd();
    assert(archiveKindOf(zipOf(["a"], [textOf(3)])) == ArchiveKind.zip);
    assert(archiveKindOf(tar) == ArchiveKind.tar);
    assert(archiveKindOf(gzipped(tar)) == ArchiveKind.tarGz);
    assert(archiveKindOf(gzipped(textOf(2000))) == ArchiveKind.gz);
    assert(archiveKindOf(textOf(2000)) == ArchiveKind.none);
    assert(archiveKindOf(null) == ArchiveKind.none);
}

@("archiveKindOf: a damaged gz is a gz still: what is wrong is told when it is read")
unittest
{
    auto gz = gzipped(textOf(2000));
    gz[12 .. 30] = 0xFF;
    assert(archiveKindOf(gz) == ArchiveKind.gz);
}

@("eachMember: the files of a zip, a tar and a tar.gz with their heads, folders not visited")
unittest
{
    const names = ["./a.log", "dir/", "dir/b.dlt"];
    const ubyte[][] contents = [textOf(100), [], textOf(5000)];
    const tar = tarMember(names[0], contents[0]) ~ tarMember(names[1], [], '5') ~ tarMember(names[2], contents[2])
        ~ tarEnd();
    foreach (archive; [zipOf(names.dup, contents.dup), tar, gzipped(tar)])
    {
        const heads = headsOf(archive, "x", 1000);
        assert(heads.length == 2, "the files only");
        assert(heads["a.log"] == textOf(100), "a whole small one, without ./");
        assert(heads["dir/b.dlt"] == textOf(1000), "a head of a big one");
    }
}

@("eachMember: the metadata of macOS (._ files of AppleDouble, __MACOSX/ of a zip) is no file")
unittest
{
    const ubyte[] appleDouble = cast(const(ubyte)[]) "\x00\x05\x16\x07\x00\x02\x00\x00Mac OS X        ";
    const tar = tarMember("._a.log", appleDouble) ~ tarMember("a.log", textOf(10)) ~ tarMember("dir/._b.log", appleDouble)
        ~ tarEnd();
    assert(headsOf(tar, "x", 100).keys == ["a.log"]);
    const zip = zipOf(["a.log", "__MACOSX/._a.log"], [textOf(10), appleDouble]);
    assert(headsOf(zip, "x", 100).keys == ["a.log"]);
    const named = tarMember("._notes.log", textOf(10)) ~ tarEnd();
    assert(headsOf(named, "x", 100).keys == ["._notes.log"], "a ._ file of its own, not AppleDouble, is one");
}

@("eachMember: a gz is one file named as the archive without .gz")
unittest
{
    const heads = headsOf(gzipped(textOf(50)), "trace.dlt.gz", 1000);
    assert(heads.keys == ["trace.dlt"] && heads["trace.dlt"] == textOf(50));
    assert(headsOf(gzipped(textOf(5)), "packed", 10).keys == ["packed"], "no .gz: its own name");
}

@("eachMember: progress is told, false stops it")
unittest
{
    // Told every MB: a member longer than that is stopped in
    const tar = tarMember("a.log", textOf(3_000_000)) ~ tarMember("b.log", textOf(10)) ~ tarEnd();
    ulong last;
    int visits;
    assert(eachMember(tar, ArchiveKind.tar, "x", 10, (in ArchiveMember, const(ubyte)[]) { ++visits; }, (ulong done) {
        last = done;
        return true;
    }));
    assert(visits == 2 && last == tar.length, "the whole archive read at the end");
    visits = 0;
    assert(!eachMember(tar, ArchiveKind.tar, "x", 10, (in ArchiveMember, const(ubyte)[]) { ++visits; },
        (ulong) => false));
    assert(visits <= 1);
}

@("eachMember: an encrypted member of a zip is visited with its problem, no head")
unittest
{
    auto zip = zipOf(["a.log"], [textOf(10)]);
    // The flag of encryption, in the central directory (the local header is not read for it)
    import std.algorithm : countUntil;

    const at = zip.countUntil(cast(const(ubyte)[]) "PK\x01\x02");
    zip[at + 8] |= 1;
    bool told;
    eachMember(zip, ArchiveKind.zip, "x", 100, (in ArchiveMember m, const(ubyte)[] head) {
        told = !m.problem.empty && head.length == 0;
    });
    assert(told);
}

@("memberStream: the bytes of a file by its path, ./ or not; none such, an ArchiveException")
unittest
{
    import std.exception : assertThrown;

    const tar = tarMember("./dir/b.log", textOf(3000)) ~ tarEnd();
    foreach (archive; [zipOf(["dir/b.log"], [textOf(3000)]), tar, gzipped(tar)])
    {
        const kind = archiveKindOf(archive);
        assert(readAll(memberStream(archive, kind, "dir/b.log")) == textOf(3000));
        assertThrown!ArchiveException(memberStream(archive, kind, "dir/none.log"));
    }
    assert(readAll(memberStream(gzipped(textOf(20)), ArchiveKind.gz, "")) == textOf(20));
}

@("memberStream: the file of a gz whose sum differs is given whole, the read after it tells; closed, or nothing asked, not")
unittest
{
    import std.exception : collectException;
    import utils.archive.samples : cutEvery;

    const text = textOf(70_000);
    const gz = withWrongSum(gzipped(text));
    foreach (volumes; [[gz], cutEvery(gz, 333)])
    {
        ulong size;
        auto stream = memberStream(VolumeSet(volumes), ArchiveKind.gz, "", size);
        auto bytes = new ubyte[text.length];
        assert(stream.read(bytes) == text.length && bytes == text);
        assert(stream.read(null) == 0);
        ubyte[1] more;
        foreach (again; 0 .. 2)
            assert(collectException!ArchiveSumDiffers(stream.read(more[])) !is null);
        auto past = collectException!ArchiveException(stream.skip(1));
        assert(past !is null && cast(ArchiveSumDiffers) past is null, "too few bytes, not another sum");
        stream.close();
        assert(stream.read(more[]) == 0);
    }
}

@("eachMember, memberStream: the sum of a tar.gz, past its files, isn't told: they are listed and read; a file cut in it ends too early")
unittest
{
    import std.exception : collectException;

    const text = textOf(3000);
    const tar = tarMember("a.log", text);
    foreach (end; [tarEnd(), null]) // without its end blocks the reader of the tar comes to the end of the gz
    {
        const gz = withWrongSum(gzipped(tar ~ end));
        assert(headsOf(gz, "x.tar.gz", 100) == ["a.log": text[0 .. 100].dup]);
        assert(readAll(memberStream(gz, ArchiveKind.tarGz, "a.log")) == text);
    }
    const cut = withWrongSum(gzipped(tar[0 .. 2000]));
    assert(collectException!ArchiveEndsTooEarly(readAll(memberStream(cut, ArchiveKind.tarGz, "a.log"))) !is null);
}

@("memberStream: a sum that differs met on the way through a tar.gz of several gzip members is told at the end of the file")
unittest
{
    import std.conv : to;
    import std.exception : collectException;

    const text = textOf(70_000);
    const tar = tarMember("first.log", textOf(3000)) ~ tarMember("a.log", text) ~ tarEnd();
    // The first member ends in the file before, in the file; the second one's sum lies past the file: not read
    foreach (cut; [2000, 30_000])
    {
        const a = gzipped(tar[0 .. cut]), b = gzipped(tar[cut .. $]);
        foreach (i, gz; [withWrongSum(a) ~ b, a ~ withWrongSum(b), a ~ b])
        {
            auto stream = memberStream(gz, ArchiveKind.tarGz, "a.log");
            auto bytes = new ubyte[text.length];
            assert(stream.read(bytes) == text.length && bytes == text, "every byte is given");
            ubyte[1] more;
            const told = collectException!ArchiveSumDiffers(stream.read(more[])) !is null;
            assert(told == (i == 0), cut.to!string ~ ", " ~ i.to!string);
            stream.close();
            assert(stream.read(more[]) == 0);
        }
    }
}

@("memberStream: the size of the file, of a gz by its trailer")
unittest
{
    ulong size;
    memberStream(zipOf(["a.log"], [textOf(3000)]), ArchiveKind.zip, "a.log", size);
    assert(size == 3000);
    memberStream(tarMember("a.log", textOf(700)) ~ tarEnd(), ArchiveKind.tar, "a.log", size);
    assert(size == 700);
    memberStream(gzipped(textOf(50_000)), ArchiveKind.gz, "", size);
    assert(size == 50_000);
}

@("memberStream: a size the bytes of the file can't hold isn't known (0): more than deflate makes of them, more than stored, more than a tar has")
unittest
{
    import std.algorithm : countUntil;
    import std.bitmanip : littleEndianToNative, nativeToLittleEndian;
    import std.format : format;

    ulong size;
    auto zip = zipOf(["a.log"], [textOf(3000)]);
    const at = zip.countUntil(cast(const(ubyte)[]) "PK\x01\x02"); // the central directory
    const ubyte[4] field = zip[at + 20 .. at + 24];
    const compressed = littleEndianToNative!uint(field);
    zip[at + 24 .. at + 28] = nativeToLittleEndian(cast(uint) (compressed * 1032));
    memberStream(zip, ArchiveKind.zip, "a.log", size);
    assert(size == compressed * 1032, "a lie it can hold is told as it is");
    zip[at + 24 .. at + 28] = nativeToLittleEndian(cast(uint) (compressed * 1032 + 1));
    memberStream(zip, ArchiveKind.zip, "a.log", size);
    assert(size == 0, "deflate makes at most 1032 bytes of one: of its own, not of the whole archive");

    auto stored = zipOf(["a.log"], [textOf(3000)], false);
    const s = stored.countUntil(cast(const(ubyte)[]) "PK\x01\x02");
    stored[s + 24 .. s + 28] = nativeToLittleEndian(cast(uint) 3001);
    memberStream(stored, ArchiveKind.zip, "a.log", size);
    assert(size == 0, "stored: its bytes as they are");

    // The size in the header bigger than the tar: the reader finds the file, its bytes not yet read
    auto tar = tarMember("a.log", textOf(700)) ~ tarEnd();
    tar[124 .. 136] = cast(const(ubyte)[]) format("%011o\0", tar.length + 1);
    tar[148 .. 156] = ' ';
    uint sum;
    foreach (b; tar[0 .. 512])
        sum += b;
    tar[148 .. 156] = cast(const(ubyte)[]) format("%06o\0 ", sum);
    memberStream(tar, ArchiveKind.tar, "a.log", size);
    assert(size == 0, "a tar holds no file longer than itself");
}

@("archiveKindAt: a volume is of the kind its first volume starts, by the name of the archive if one is missing")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = buildPath(tempDir(), "archive_kind_volumes_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    string at(string name) => buildPath(folder, name);
    const tarGz = gzipped(tarMember("a.log", textOf(5000)) ~ tarEnd());
    const third = tarGz.length / 3;
    write(at("x.tar.gz.001"), tarGz[0 .. third]);
    write(at("x.tar.gz.002"), tarGz[third .. 2 * third]);
    write(at("x.tar.gz.003"), tarGz[2 * third .. $]);
    assert(archiveKindAt(at("x.tar.gz.003")) == ArchiveKind.tarGz, "by the bytes of the first");
    write(at("t.tgz.001"), "not an archive");
    write(at("t.tgz.002"), tarGz);
    assert(archiveKindAt(at("t.tgz.002")) == ArchiveKind.none, "the first tells it");

    remove(at("x.tar.gz.001"));
    assert(archiveKindAt(at("x.tar.gz.002")) == ArchiveKind.tarGz, "the first missing: by the name");
    // Each with the volume after it: one alone past the first is no volume
    foreach (name, kind; ["y.zip.002": ArchiveKind.zip, "y.tar.002": ArchiveKind.tar, "y.TGZ.002": ArchiveKind.tarGz,
            "y.log.gz.ab": ArchiveKind.gz, "y.z02": ArchiveKind.zip])
    {
        write(at(name), tarGz);
        write(at(name[0 .. $ - 1] ~ cast(char) (name[$ - 1] + 1)), tarGz);
        assert(archiveKindAt(at(name)) == kind, name);
    }
    write(at("trace.dlt.001"), tarGz);
    assert(archiveKindAt(at("trace.dlt.001")) == ArchiveKind.tarGz, "no volume: by its own bytes");
}

version (Posix)
@("archiveKindAt: a pipe is no archive, and isn't waited for")
unittest
{
    import core.sys.posix.sys.stat : mkfifo;
    import std.conv : octal, to;
    import std.file : remove, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.string : toStringz;

    // Opened for reading, a pipe with no writer would hold the caller till one comes
    const fifo = buildPath(tempDir(), "archive_kind_fifo_" ~ thisProcessID.to!string);
    assert(mkfifo(fifo.toStringz, octal!600) == 0);
    scope (exit)
        remove(fifo);
    assert(archiveKindAt(fifo) == ArchiveKind.none);
}

@("holdsFiles: a zip, a tar and a tar.gz hold files, a gz is one")
unittest
{
    assert(holdsFiles(ArchiveKind.zip) && holdsFiles(ArchiveKind.tar) && holdsFiles(ArchiveKind.tarGz));
    assert(!holdsFiles(ArchiveKind.gz) && !holdsFiles(ArchiveKind.none));
}

@("memberStream: stopped while it looks for the file in a tar or a tar.gz, ArchiveStopped")
unittest
{
    import std.exception : assertThrown;

    import std.random : Random, uniform;

    // A file before it of more than the MB it is asked every, compressed too
    auto random = Random(7);
    auto noise = new ubyte[3_000_000];
    foreach (ref x; noise)
        x = cast(ubyte) uniform(0, 256, random);
    const tar = tarMember("a.bin", noise) ~ tarMember("b.log", textOf(10)) ~ tarEnd();
    foreach (archive; [tar, gzipped(tar)])
    {
        ulong size;
        assertThrown!ArchiveStopped(memberStream(archive, archiveKindOf(archive), "b.log", size, () => true));
        assert(readAll(memberStream(archive, archiveKindOf(archive), "b.log", size, () => false)) == textOf(10));
    }
}

@("memberStream: asked to stop every MB it goes past, of a file that is packed to almost nothing too")
unittest
{
    enum before = 8;
    const tar = tarMember("core.dump", new ubyte[before << 20]) ~ tarMember("b.log", textOf(10)) ~ tarEnd();
    foreach (archive; [tar, gzipped(tar)])
    {
        ulong size;
        size_t asked;
        assert(readAll(memberStream(archive, archiveKindOf(archive), "b.log", size, () { ++asked; return false; })) == textOf(10));
        assert(asked >= before);
    }
}

@("memberStream: a file whose name is no UTF-8 is opened by the path the list gives, a zip and a tar alike")
unittest
{
    import std.utf : toUTF16, toUTF8;

    // In the code pages 866 and 1251
    foreach (name; ["\x86\xE3\xE0\xAD.log", "\xC6\xF3\xF0\xED.log"])
        foreach (archive; [zipOf([name], [textOf(10)]), tarMember(name, textOf(10)) ~ tarEnd()])
        {
            string[] listed;
            eachMember(VolumeSet([archive]), archiveKindOf(archive), "a", 16,
                (in ArchiveMember m, const(ubyte)[]) { listed ~= m.path; });
            assert(listed.length == 1);
            // The way of a path to the script and back
            assert(readAll(memberStream(archive, archiveKindOf(archive), listed[0].toUTF16.toUTF8)) == textOf(10));
        }
}

@("withoutGz: the name of the log a gz holds")
unittest
{
    assert(withoutGz("/logs/trace.dlt.gz") == "/logs/trace.dlt");
    assert(withoutGz("a.log.GZ") == "a.log" && withoutGz("a.log") == "a.log" && withoutGz(".gz") == ".gz");
    assert(withoutGz("/logs/a.log.gz.002") == "/logs/a.log" && withoutGz("a.log.gz.ab") == "a.log", "of a volume");
    // A guard (it passed before the volumes): a number after no .gz stays
    assert(withoutGz("x.zip.001") == "x.zip.001" && withoutGz("app.log.1") == "app.log.1");
}

@("normalizedMemberPath: no ./ nor / before, no ./ between, backslashes of a zip made on Windows")
unittest
{
    assert(normalizedMemberPath("./a/./b.log") == "a/b.log");
    assert(normalizedMemberPath("/a//b.log") == "a/b.log");
    assert(normalizedMemberPath("a\\b.log") == "a/b.log");
    assert(normalizedMemberPath("dir/") == "dir/");
}
