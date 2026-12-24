//! The files of an archive a log can be opened of: each told by its first bytes, as the detection of
//! a format tells (formats.registry.detectFormat), without unpacking it whole.
module domain.archive_members;

import utils.archive.archive : ArchiveKind;
import utils.tr_text : TrTextException, trText;

//! @brief The paths in the archive at `archive` (any of its volumes) of its files a log can be opened
//! of, in its order
//! @param progress - told the bytes of the archive read and their total, now and then: false stops
//! @param stopped - set if `progress` stopped it: no paths then
//! @throws TrTextException if it can't be read, is damaged, or has no such file (with the problem of
//! a file that could not be read, if one had one: encrypted...)
string[] openableMembers(string archive, scope bool delegate(ulong done, ulong total) progress, out bool stopped)
{
    import formats.registry : detectFormat, detectionHeadSize;
    import log_core.log_format : FormatException;
    import utils.archive.archive : ArchiveMember, archiveGone, archiveKindOf, eachMember;
    import utils.archive.mapped_volumes : MappedVolumes;
    import utils.tr_text : TrText;

    auto volumes = MappedVolumes(archive);
    scope (exit)
        volumes.close();
    const kind = archiveKindOf(volumes.first);
    if (kind == ArchiveKind.none)
        throw new TrTextException(trText("{path} is not an archive", "path", archive));
    string[] members;
    TrText problem; // of the first file that could not be read
    const total = volumes.set.length;
    const done = eachMember(volumes.set, kind, archive, detectionHeadSize, (in ArchiveMember m, const(ubyte)[] head) {
        if (!m.problem.empty)
        {
            if (problem.empty)
                problem = m.problem;
            return;
        }
        if (head.length == 0)
            return; // an empty file: nothing to open
        try
        {
            detectFormat(m.path, head);
            members ~= m.path;
        }
        catch (FormatException)
        {
            // Not a log: a picture, a binary
        }
    }, progress is null ? null : (ulong read) => progress(read, total));
    if (volumes.lost)
        throw new TrTextException(archiveGone()); // what was read of it was zeros
    if (!done)
    {
        stopped = true;
        return null;
    }
    if (!members.length)
        throw new TrTextException(problem.empty ? trText("there is no log in the archive") : problem);
    return members;
}

version (unittest)
{
    import formats.dlt.testing_utils : buildDltMessage;
    import std.file : rmdirRecurse, write;
    import std.path : buildPath;
    import utils.anon_file : testFolder;
    import utils.archive.samples : zipOf;

    private const(ubyte)[] png() => cast(const(ubyte)[]) "\x89PNG\r\n\x1A\n\0\0\0\rIHDR\0\0\0\x01\0\0\0\x01\x08\x02\0\0\0";
}

@("openableMembers: the logs of a zip, its pictures and empty files not")
unittest
{
    import std.algorithm : sort;

    const folder = testFolder("archive_members_zip");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.zip");
    write(path, zipOf(["dir/trace.dlt", "a.log", "pic.png", "empty.log"],
        [buildDltMessage(), cast(const(ubyte)[]) "one\ntwo\n", png, []]));
    bool stopped;
    auto members = openableMembers(path, null, stopped);
    assert(!stopped);
    assert(members.sort.release == ["a.log", "dir/trace.dlt"]);
}

@("openableMembers: a small log whose bytes aren't those archived is offered as the sound ones")
unittest
{
    import std.algorithm : countUntil, sort;

    const folder = testFolder("archive_members_sum");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.zip");
    auto zip = zipOf(["a.log", "b.log"], [cast(const(ubyte)[]) "one\ntwo\n", cast(const(ubyte)[]) "three\n"], false);
    zip[cast(size_t) zip.countUntil(cast(const(ubyte)[]) "two")] = 'T'; // stored: its CRC-32 is of another byte
    write(path, zip);
    bool stopped;
    auto members = openableMembers(path, null, stopped);
    assert(members.sort.release == ["a.log", "b.log"]);
}

@("openableMembers: the logs of a zip of volumes, whichever is named; a volume missing, an error naming it")
unittest
{
    import std.algorithm : canFind, sort;
    import std.exception : collectException;
    import std.file : remove;
    import std.format : format;
    import utils.archive.samples : cutEvery, textOf;

    const folder = testFolder("archive_members_volumes");
    scope (exit)
        rmdirRecurse(folder);
    const parts = cutEvery(zipOf(["a.log", "b.log"], [textOf(30_000), cast(const(ubyte)[]) "two\n"]), 1000);
    assert(parts.length > 2);
    foreach (i, part; parts)
        write(buildPath(folder, "a.zip." ~ format("%03d", i + 1)), part);
    bool stopped;
    assert(openableMembers(buildPath(folder, "a.zip.002"), null, stopped).sort.release == ["a.log", "b.log"]);
    remove(buildPath(folder, "a.zip.002"));
    auto e = collectException!TrTextException(openableMembers(buildPath(folder, "a.zip.001"), null, stopped));
    assert(e !is null && e.msg.canFind("a.zip.002") && e.msg.canFind("missing"), e is null ? "" : e.msg);
}

@("openableMembers: progress told, false stops it")
unittest
{
    const folder = testFolder("archive_members_stop");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.zip");
    write(path, zipOf(["a.log", "b.log"], [cast(const(ubyte)[]) "one\n", cast(const(ubyte)[]) "two\n"]));
    bool stopped;
    ulong total;
    openableMembers(path, (ulong done, ulong all) { total = all; return true; }, stopped);
    assert(!stopped && total > 0);
    assert(openableMembers(path, (ulong, ulong) => false, stopped) is null && stopped);
}

@("openableMembers: none to open, or an encrypted one only: an error that says it")
unittest
{
    import std.algorithm : canFind, countUntil;
    import std.exception : collectException;

    const folder = testFolder("archive_members_none");
    scope (exit)
        rmdirRecurse(folder);
    const pictures = buildPath(folder, "pictures.zip");
    write(pictures, zipOf(["pic.png"], [png]));
    bool stopped;
    auto none = collectException!TrTextException(openableMembers(pictures, null, stopped));
    // That there is no log: not of a file that could not be read, nor of an archive that could not
    assert(none !is null && none.msg.canFind("no log") && !none.msg.canFind("pic.png") && !none.msg.canFind("encrypted")
        && !none.msg.canFind("pictures.zip"), none is null ? "" : none.msg);

    auto zip = zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]);
    zip[zip.countUntil(cast(const(ubyte)[]) "PK\x01\x02") + 8] |= 1; // encrypted
    const encrypted = buildPath(folder, "encrypted.zip");
    write(encrypted, zip);
    auto e = collectException!TrTextException(openableMembers(encrypted, null, stopped));
    assert(e !is null && e.msg.canFind("a.log") && e.msg.canFind("encrypted"), e is null ? "" : e.msg);
}

@("openableMembers: not an archive, or a damaged one, can't be listed")
unittest
{
    import std.exception : assertThrown;

    const folder = testFolder("archive_members_bad");
    scope (exit)
        rmdirRecurse(folder);
    const log = buildPath(folder, "a.log");
    write(log, "one\n");
    bool stopped;
    assertThrown!TrTextException(openableMembers(log, null, stopped));
    const damaged = buildPath(folder, "d.zip");
    write(damaged, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"])[0 .. 40]);
    assertThrown!TrTextException(openableMembers(damaged, null, stopped));
}
