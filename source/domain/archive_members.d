//! The files of an archive a log can be opened of: each told by its first bytes, as the detection of
//! a format tells (formats.registry.detectFormat), without unpacking it whole.
module domain.archive_members;

import utils.archive.archive : ArchiveKind;
import utils.ui_text : UiTextException, uiText;

//! @brief The paths in the archive at `archive` of its files a log can be opened of, in its order
//! @param progress - told the bytes of the archive read and their total, now and then: false stops
//! @param stopped - set if `progress` stopped it: no paths then
//! @throws UiTextException if it can't be read, is damaged, or has no such file (with the problem of
//! a file that could not be read, if one had one: encrypted...)
string[] openableMembers(string archive, scope bool delegate(ulong done, ulong total) progress, out bool stopped)
{
    import formats.registry : detectFormat, detectionHeadSize;
    import log_core.log_format : FormatException;
    import utils.archive.archive : ArchiveMember, archiveGone, archiveKindOf, eachMember;
    import utils.mapped_file : MappedFile;
    import utils.ui_text : UiText;

    auto file = MappedFile(archive);
    scope (exit)
        file.close();
    const bytes = file.data;
    const kind = archiveKindOf(bytes);
    if (kind == ArchiveKind.none)
        throw new UiTextException(uiText("{path} is not an archive", "path", archive));
    string[] members;
    UiText problem; // of the first file that could not be read
    const done = eachMember(bytes, kind, archive, detectionHeadSize, (in ArchiveMember m, const(ubyte)[] head) {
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
    }, progress is null ? null : (ulong read) => progress(read, bytes.length));
    if (file.lost)
        throw new UiTextException(archiveGone()); // what was read of it was zeros
    if (!done)
    {
        stopped = true;
        return null;
    }
    if (!members.length)
        throw new UiTextException(problem.empty ? uiText("there is no log in the archive") : problem);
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
    import std.algorithm : countUntil;
    import std.exception : collectException;

    const folder = testFolder("archive_members_none");
    scope (exit)
        rmdirRecurse(folder);
    const pictures = buildPath(folder, "pictures.zip");
    write(pictures, zipOf(["pic.png"], [png]));
    bool stopped;
    auto none = collectException!UiTextException(openableMembers(pictures, null, stopped));
    assert(none !is null && none.text == uiText("there is no log in the archive"));

    auto zip = zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"]);
    zip[zip.countUntil(cast(const(ubyte)[]) "PK\x01\x02") + 8] |= 1; // encrypted
    const encrypted = buildPath(folder, "encrypted.zip");
    write(encrypted, zip);
    auto e = collectException!UiTextException(openableMembers(encrypted, null, stopped));
    assert(e !is null && e.text == uiText("{name} is encrypted", "name", "a.log"));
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
    assertThrown!UiTextException(openableMembers(log, null, stopped));
    const damaged = buildPath(folder, "d.zip");
    write(damaged, zipOf(["a.log"], [cast(const(ubyte)[]) "one\n"])[0 .. 40]);
    assertThrown!UiTextException(openableMembers(damaged, null, stopped));
}
