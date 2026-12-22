//! What format detection picks for the file at a path, asked by the File Info page and the menus
//! of "Open as" (to mark that format, and disable those that can't open the file): read from the first bytes of the file once, remembered while
//! the file stays as it is (its size and time of change), so the pages that ask again and again
//! (a progress of the load, every render of the start screen) read nothing. Only a regular file is
//! read: a pipe or a device would wait. A file of an archive is told by its archive's size and time,
//! by its head unpacked if that is cheap (utils.archive.archive.cheapMemberHead: not of a tar.gz).
module ui.detected_formats;

import formats.registry : DetectedFormat, detectedFormatOf, detectionHeadSize;
import log_core.stream_address : isStreamAddress;
import utils.archive.archive : withoutGz;
import utils.archive.archive_path : diskFileOf;

import std.algorithm : min;

final class DetectedFormats
{
    private struct Known
    {
        ulong size;
        long modified; // stdTime
        DetectedFormat told;
    }

    private Known[string] _known;
    /// The first bytes of the file at a path (replaced by a test)
    private const(ubyte)[] delegate(string path) _readHead;

    this(const(ubyte)[] delegate(string path) readHead = null)
    {
        _readHead = readHead !is null ? readHead : (string path) => readHeadOf(path);
    }

    /// Returns: what the first bytes of the file tell; DetectedFormat.init if it can't be read or is no
    /// regular file
    DetectedFormat of(string path)
    {
        import std.file : DirEntry;

        if (isStreamAddress(path))
            return DetectedFormat.init; // no file to read: opening it is what tells its format

        try
        {
            // One stat for the kind, the size and the time of change: the file may be on a slow disk.
            // Of a file of an archive, those of the archive
            auto entry = DirEntry(diskFileOf(path));
            if (!entry.isFile)
                return DetectedFormat.init;
            const size = entry.size;
            const modified = entry.timeLastModified.stdTime;
            if (auto have = path in _known)
                if (have.size == size && have.modified == modified)
                    return have.told;
            const told = detectedFormatOf(withoutGz(path), _readHead(path)); // a gz: by the name of its log
            _known[path] = Known(size, modified, told);
            return told;
        }
        catch (Exception)
            return DetectedFormat.init;
    }
}

// Of a file of an archive, or of a gz, the bytes of its log
private const(ubyte)[] readHeadOf(string path)
{
    import std.stdio : File;
    import utils.archive.archive : ArchiveKind, archiveKindAt, cheapMemberHead;
    import utils.archive.archive_path : ArchivePath, isFileAt, splitArchivePath;

    ArchivePath split;
    const inArchive = splitArchivePath(path, p => isFileAt(p), split);
    if (inArchive || archiveKindAt(path) == ArchiveKind.gz)
    {
        auto head = inArchive ? cheapMemberHead(split.archive, split.inner, detectionHeadSize)
            : cheapMemberHead(path, "", detectionHeadSize);
        if (head is null)
            throw new Exception("not read: it would be unpacked up to the file"); // not told
        return head;
    }

    auto file = File(path, "rb");
    auto head = new ubyte[min(file.size, detectionHeadSize)];
    return file.rawRead(head);
}

version (unittest)
{
    private enum logcatLine = "11-03 14:22:01.123  1234  1250 I Tag: text\n";
}

@("DetectedFormats: the format of a file, read once while the file stays as it is, again when it changes")
unittest
{
    import std.file : append, remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "detected_formats_cache.log");
    write(path, logcatLine);
    scope (exit)
        remove(path);
    int reads;
    auto detected = new DetectedFormats((string p) { ++reads; return cast(const(ubyte)[]) logcatLine; });

    assert(detected.of(path).id == "logcat" && detected.of(path).id == "logcat");
    assert(reads == 1, "asked twice, read once");
    append(path, logcatLine);
    assert(detected.of(path).id == "logcat");
    assert(reads == 2, "the file grew: read again");
}

@("DetectedFormats: nothing for what is not a regular file, a file that is not there or what no format reads")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    int reads;
    auto detected = new DetectedFormats((string p) { ++reads; return cast(const(ubyte)[]) [0x01, 0x00, 0x02]; });
    assert(detected.of(tempDir()).id == "" && detected.of(buildPath(tempDir(), "detected_none.log")).id == "");
    assert(reads == 0, "a folder and a missing file are not read");

    const path = buildPath(tempDir(), "detected_formats_binary.bin");
    write(path, [0x01, 0x00, 0x02]);
    scope (exit)
        remove(path);
    assert(detected.of(path).id == "", "no format reads it");
}

@("DetectedFormats: the real head of a file is what is detected")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const path = buildPath(tempDir(), "detected_formats_real.log");
    write(path, logcatLine);
    scope (exit)
        remove(path);
    assert(new DetectedFormats().of(path).id == "logcat");
}

// A guard: it passed before the branch for the address too (DirEntry threw and was swallowed)
@("DetectedFormats.of: the address of a stream is detected from no file, nothing is read")
unittest
{
    size_t reads;
    auto formats = new DetectedFormats(delegate const(ubyte)[](string path) { ++reads; return null; });
    assert(formats.of("tcp://127.0.0.1:3490").id == "");
    assert(formats.of("serial:///dev/ttyUSB0?baud=9600").id == "");
    assert(reads == 0);
}

@("DetectedFormats.of: a file of a zip by its head unpacked, a gz by its log, a file of a tar.gz not read")
unittest
{
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.archive_path : archiveMemberPath;
    import utils.archive.samples : gzipped, tarEnd, tarMember, zipOf;

    const folder = testFolder("detected_formats_archive");
    scope (exit)
        rmdirRecurse(folder);
    const line = cast(const(ubyte)[]) logcatLine;
    const zip = buildPath(folder, "a.zip"), gz = buildPath(folder, "a.log.gz"), tgz = buildPath(folder, "a.tgz");
    write(zip, zipOf("dir/a.log", line));
    write(gz, gzipped(line));
    write(tgz, gzipped(tarMember("a.log", line) ~ tarEnd()));
    auto formats = new DetectedFormats;
    assert(formats.of(archiveMemberPath(zip, "dir/a.log")).id == "logcat");
    assert(formats.of(gz).id == "logcat");
    assert(formats.of(archiveMemberPath(tgz, "a.log")).id == "", "it would be unpacked up to the file");
    assert(formats.of(archiveMemberPath(zip, "none.log")).id == "");
}
