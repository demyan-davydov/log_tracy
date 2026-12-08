//! An archive cut into volumes (pieces), by their names: which files of a folder are the volumes of
//! one, in their order, which is missing, and the path the archive is known by. Volumes are
//! `x.z01…` with `x.zip` last (a zip of volumes), and `.001…` or `.01…` (from 0 or 1, one width) or `.aa…` (a file
//! cut into pieces of one size) after `.zip`, `.tar`, `.tar.gz`, `.tgz`, `.gz`. Their bytes read as
//! one: utils.archive.volume_set. Knows nothing of logs. Sciter-free.
module utils.archive.volumes;

//! The volumes of an archive, by the path of one of them
struct Volumes
{
    string[] paths; //! the volumes there are, in their order
    string main; //! the path the archive is known by: its first volume, the .zip of a set of .z01
    string missing; //! the path of the first volume missing among them; empty if none is

    //! Whether the path is of a volume (if none of them is there, `missing` is the first)
    bool any() const pure nothrow @nogc @safe => main.length != 0;
}

//! @brief The volumes the file at `path` is one of, from the files of its folder (listed only if its
//! name is of a volume)
//! @return none (any() false) if it is of no volume
Volumes volumesOf(string path)
{
    import std.algorithm : filter, map, startsWith;
    import std.array : array;
    import std.file : dirEntries, SpanMode;
    import std.path : baseName, dirName;
    import utils.archive.archive_path : isFileAt;

    const name = baseName(path);
    const piece = pieceOf(name);
    if (piece.numbering == Numbering.none)
        return Volumes.init;
    const prefix = path[0 .. $ - name.length];
    // A .zip is the last volume beside a .z01, or if it starts no zip (its .z01 missing): the folder
    // isn't listed for every zip
    if (piece.numbering == Numbering.zipLast && !isFileAt(prefix ~ piece.stem ~ ".z01")
        && !isFileAt(prefix ~ piece.stem ~ ".Z01") && startsZip(path))
        return Volumes.init;
    // Only the names of its stem are asked whether they are files: a folder of logs may have thousands,
    // and asking is a stat of each
    string[] siblings;
    try
        siblings = dirEntries(dirName(path), SpanMode.shallow, false)
            .filter!(e => baseName(e.name).startsWith(piece.stem) && e.isFile).map!(e => baseName(e.name)).array;
    catch (Exception)
    {
        // A folder that can't be listed: what there is of the volumes is missing
    }
    return volumesIn(path, siblings);
}

//! Whether the file at `path` starts as a zip does, of one file or the first volume of a zip of
//! volumes (or is empty, or no regular file, or can't be read: nothing to look for beside it). A pipe
//! or a device is never opened: its open or read may wait forever
private bool startsZip(string path)
{
    import std.stdio : File;
    import utils.archive.archive_path : isFileAt;

    if (!isFileAt(path))
        return true;
    ubyte[4] head;
    try
    {
        auto got = File(path, "rb").rawRead(head[]);
        return got.length < 4 || got[0 .. 2] == "PK" && (got[2 .. 4] == [3, 4] || got[2 .. 4] == [7, 8]
            || got[2 .. 4] == [5, 6]);
    }
    catch (Exception)
        return true;
}

//! @brief The volumes the file at `path` is one of
//! @param siblings - the names of the files in its folder, in any order
//! @return none (any() false) if it is of no volume
Volumes volumesIn(string path, const(string)[] siblings) pure @safe
{
    import std.algorithm : sort;
    import std.path : baseName;

    const name = baseName(path);
    const opened = pieceOf(name);
    if (opened.numbering == Numbering.none)
        return Volumes.init;
    const prefix = path[0 .. $ - name.length];
    const zip = opened.numbering == Numbering.zipPart || opened.numbering == Numbering.zipLast;

    bool ofTheSet(in Piece p)
    {
        if (p.stem != opened.stem)
            return false;
        final switch (opened.numbering)
        {
        case Numbering.none:
            return false;
        case Numbering.zipPart:
        case Numbering.zipLast:
            return p.numbering == Numbering.zipPart;
        case Numbering.number:
            return p.numbering == Numbering.number && p.width == opened.width;
        case Numbering.letters:
            return p.numbering == Numbering.letters && p.width == opened.width;
        }
    }

    static struct Present
    {
        ulong index;
        string name;
    }

    Present[] present;
    string zipLast; // the name of the .zip of a set of .z01, if it is there
    foreach (s; siblings)
    {
        const p = pieceOf(s);
        if (zip && p.numbering == Numbering.zipLast && p.stem == opened.stem)
            zipLast = s;
        else if (ofTheSet(p))
            present ~= Present(p.index, s);
    }
    if (opened.numbering == Numbering.zipLast && !present.length)
        return Volumes.init; // a zip of its own
    present.sort!((a, b) => a.index < b.index);

    // From 1 (z01, 001), from 0 if it is there (000), aa (index 0)
    ulong first = 1;
    if (opened.numbering == Numbering.letters || opened.numbering == Numbering.number && present.length
        && present[0].index == 0)
        first = 0;
    // Numbers of volumes are padded with zeros (`.001`, `.01`): `x.gz.10`, `x.gz.11` are rotations
    if (opened.numbering == Numbering.number)
    {
        bool zeros;
        foreach (p; present ~ Present(opened.index, name))
            zeros |= numberName(p.index, 0).length < opened.width;
        if (!zeros)
            return Volumes.init;
    }
    // A file alone past the first only looks like a volume (`x.tar.gz.old`, `x.gz.2024`): a file of its own
    if ((opened.numbering == Numbering.number || opened.numbering == Numbering.letters) && opened.index != first)
    {
        bool another;
        foreach (p; present)
            another |= p.name != name;
        if (!another)
            return Volumes.init;
    }

    string nameOf(ulong index)
    {
        final switch (opened.numbering)
        {
        case Numbering.none:
            assert(0);
        case Numbering.zipPart:
        case Numbering.zipLast: // its letter is the z of .zip
            return opened.stem ~ "." ~ opened.letter ~ numberName(index, 2);
        case Numbering.number:
            return opened.stem ~ "." ~ numberName(index, opened.width);
        case Numbering.letters:
            return opened.stem ~ "." ~ lettersName(index, opened.width);
        }
    }

    ulong last = present.length ? present[$ - 1].index : first;
    if (opened.numbering != Numbering.zipLast && opened.index > last)
        last = opened.index; // the opened one, not there (any more)

    Volumes v;
    size_t at;
    foreach (i; first .. last + 1)
    {
        while (at < present.length && present[at].index < i)
            ++at;
        if (at < present.length && present[at].index == i)
            v.paths ~= prefix ~ present[at].name;
        else if (!v.missing.length)
            v.missing = prefix ~ nameOf(i);
    }
    if (zip)
    {
        const zipName = zipLast.length ? zipLast
            : opened.stem ~ (opened.letter == 'Z' ? ".ZIP" : ".zip");
        if (zipLast.length)
            v.paths ~= prefix ~ zipLast;
        else if (!v.missing.length)
            v.missing = prefix ~ zipName;
        v.main = prefix ~ zipName;
    }
    else
        v.main = prefix ~ nameOf(first);
    return v;
}

//! `path` without the number of its volume (`.001`, `.aa` after `.zip`, `.tar`, `.gz`, `.tgz`), if it
//! has one: the name of the archive it is a volume of
string withoutVolumeNumber(string path) pure @safe
{
    import std.path : baseName;

    const name = baseName(path);
    const piece = pieceOf(name);
    if (piece.numbering != Numbering.number && piece.numbering != Numbering.letters)
        return path;
    return path[0 .. $ - name.length] ~ piece.stem;
}

//! @brief The path an archive of volumes is known by (Volumes.main), of any of its volumes, or of a
//! file in one (`x.zip.002/dir/a.log` → `x.zip.001/dir/a.log`), if that volume is there; else `path`
string mainPathOf(string path)
{
    import utils.archive.archive_path : ArchivePath, archiveMemberPath, isFileAt, splitArchivePath;

    // Not one that isn't there (its first missing): the path chosen stays in the recent list, where its
    // folder can be shown, and the open tells which volume is missing
    bool known(in Volumes v, string chosen) => v.any && v.main != chosen && isFileAt(v.main);

    ArchivePath split;
    if (splitArchivePath(path, p => isFileAt(p), split))
    {
        const volumes = volumesOf(split.archive);
        return known(volumes, split.archive) ? archiveMemberPath(volumes.main, split.inner) : path;
    }
    const volumes = volumesOf(path);
    return known(volumes, path) ? volumes.main : path;
}

private enum Numbering
{
    none, // no volume
    zipPart, // .z01 of a zip of volumes
    zipLast, // the .zip after them
    number, // .001, .01: two digits at least, one width
    letters, // .aa of a file cut into pieces
}

//! What the name of a file tells of the volume it may be
private struct Piece
{
    Numbering numbering;
    string stem; // the name before the number
    ulong index; // the number, of the letters from 0 (aa)
    size_t width; // of the number or the letters
    char letter; // of .z01: 'z' or 'Z'
}

private enum size_t maxDigits = 6, maxLetters = 4;

private Piece pieceOf(string name) pure @safe
{
    import std.ascii : isDigit, isLower;
    import std.algorithm : all;
    import std.string : lastIndexOf;
    import std.uni : sicmp;

    const dot = name.lastIndexOf('.');
    if (dot <= 0 || dot + 1 == name.length)
        return Piece.init;
    const stem = name[0 .. dot], suffix = name[dot + 1 .. $];
    if (sicmp(suffix, "zip") == 0)
        return Piece(Numbering.zipLast, stem, 0, 0, suffix[0]);
    const digits = suffix[1 .. $];
    if ((suffix[0] == 'z' || suffix[0] == 'Z') && digits.length >= 2 && digits.length <= maxDigits
        && digits.all!isDigit)
        return Piece(Numbering.zipPart, stem, numberOf(digits), digits.length, suffix[0]);
    if (!isArchiveName(stem))
        return Piece.init;
    // One digit is no volume: `x.gz.1`, `x.gz.2` are rotations of a log, each a whole gz
    if (suffix.length >= 2 && suffix.length <= maxDigits && suffix.all!isDigit)
        return Piece(Numbering.number, stem, numberOf(suffix), suffix.length);
    if (suffix.length >= 2 && suffix.length <= maxLetters && suffix.all!isLower)
    {
        ulong index;
        foreach (c; suffix)
            index = index * 26 + (c - 'a');
        return Piece(Numbering.letters, stem, index, suffix.length);
    }
    return Piece.init;
}

//! Whether `name` is of an archive a volume of which may be numbered after it
private bool isArchiveName(string name) pure @safe
{
    import std.uni : sicmp;

    foreach (extension; [".zip", ".tar", ".gz", ".tgz"])
        if (name.length > extension.length && sicmp(name[$ - extension.length .. $], extension) == 0)
            return true;
    return false;
}

private ulong numberOf(string digits) pure nothrow @nogc @safe
{
    ulong n;
    foreach (c; digits)
        n = n * 10 + (c - '0');
    return n;
}

private string numberName(ulong n, size_t width) pure @safe
{
    import std.conv : to;

    string s = n.to!string;
    while (s.length < width)
        s = "0" ~ s;
    return s;
}

private string lettersName(ulong index, size_t width) pure @safe
{
    auto s = new char[width];
    foreach_reverse (ref c; s)
    {
        c = cast(char) ('a' + index % 26);
        index /= 26;
    }
    return s.idup;
}

@("volumesIn: the numbered volumes of an archive in their order, whichever is opened")
unittest
{
    import std.path : buildPath;

    string at(string name) => buildPath("logs", name);
    const v = volumesIn(at("x.tar.gz.002"), ["x.tar.gz.003", "x.tar.gz.001", "other.log", "x.tar.gz.002"]);
    assert(v.paths == [at("x.tar.gz.001"), at("x.tar.gz.002"), at("x.tar.gz.003")], "the order of their numbers");
    assert(v.main == at("x.tar.gz.001"), "known by the first");
    assert(v.missing == "");
}

@("volumesIn: a set of .z01 ends with its .zip, by which it is known")
unittest
{
    import std.path : buildPath;

    string at(string name) => buildPath("logs", name);
    const siblings = ["x.z02", "x.zip", "x.z01"];
    foreach (opened; siblings)
    {
        const v = volumesIn(at(opened), siblings);
        assert(v.paths == [at("x.z01"), at("x.z02"), at("x.zip")], "opened " ~ opened);
        assert(v.main == at("x.zip") && v.missing == "", "opened " ~ opened);
    }
    const upper = volumesIn(at("X.ZIP"), ["X.Z01", "X.ZIP"]);
    assert(upper.paths == [at("X.Z01"), at("X.ZIP")], "in any case");
}

@("volumesIn: a .zip with no .z01 beside it, a log numbered after a log, a number alone, no volume")
unittest
{
    assert(volumesIn("x.zip", ["x.zip", "y.z01"]).paths.length == 0);
    assert(volumesIn("app.log.1", ["app.log.1", "app.log.2"]).paths.length == 0);
    assert(volumesIn("trace.dlt.001", ["trace.dlt.001", "trace.dlt.002"]).paths.length == 0);
    assert(volumesIn("x.gz.a", ["x.gz.a", "x.gz.b"]).paths.length == 0, "one letter is no volume");
    assert(volumesIn("x.gz.AA", ["x.gz.AA", "x.gz.AB"]).paths.length == 0, "the letters of pieces are small");
    assert(volumesIn("001", ["001"]).paths.length == 0);
}

@("volumesIn: the first volume missing: in a gap, the first, the .zip of a set of .z01")
unittest
{
    import std.path : buildPath;

    string at(string name) => buildPath("logs", name);
    const gap = volumesIn(at("x.zip.001"), ["x.zip.001", "x.zip.003"]);
    assert(gap.missing == at("x.zip.002") && gap.paths == [at("x.zip.001"), at("x.zip.003")]);
    const first = volumesIn(at("x.gz.003"), ["x.gz.002", "x.gz.003"]);
    assert(first.missing == at("x.gz.001") && first.main == at("x.gz.001"), "known by the first, missing as it is");
    const partGap = volumesIn(at("x.z03"), ["x.z01", "x.z03", "x.zip"]);
    assert(partGap.missing == at("x.z02"));
    assert(volumesIn(at("x.zip"), ["x.z01", "x.z03", "x.zip"]).missing == at("x.z02"), "the .zip opened");
    const noZip = volumesIn(at("x.z01"), ["x.z01", "x.z02"]);
    assert(noZip.missing == at("x.zip") && noZip.main == at("x.zip"));
}

@("volumesIn: numbers of one width (.01…, .001…), never of one digit: rotations of a log are no volumes")
unittest
{
    import std.conv : to;
    import std.format : format;
    import std.path : buildPath;

    string at(string name) => buildPath("logs", name);
    string[] rotations;
    foreach (i; 1 .. 12)
        rotations ~= "x.gz." ~ i.to!string;
    assert(!volumesIn(at("x.gz.10"), rotations).any, "x.gz.1, x.gz.2…: whole gz each");
    assert(!volumesIn(at("x.gz.2"), rotations).any);
    const padded = volumesIn(at("x.gz.02"), ["x.gz.01", "x.gz.02", "x.gz.3", "x.gz.003"]);
    assert(padded.paths == [at("x.gz.01"), at("x.gz.02")], padded.paths.to!string);
    string[] hundred;
    foreach (i; 1 .. 101)
        hundred ~= format("x.zip.%03d", i);
    assert(volumesIn(at("x.zip.100"), hundred).paths.length == 100, "the width kept past the zeros");
}

@("volumesIn: a file alone whose name only looks like a volume past the first is none")
unittest
{
    foreach (name; ["x.tar.gz.old", "logs.zip.bak", "x.gz.2024", "x.tgz.ab", "x.zip.002"])
        assert(!volumesIn(name, [name]).any, name);
    assert(volumesIn("x.gz.001", ["x.gz.001"]).any && volumesIn("x.tar.aa", ["x.tar.aa"]).any, "the first alone is one");
    assert(volumesIn("x.zip.003", ["x.zip.002", "x.zip.003"]).missing == "x.zip.001", "with another, the first missing");
}

@("volumesIn: letters from aa, numbers from 000 or 001, a volume alone is a set of one")
unittest
{
    import std.path : buildPath;

    string at(string name) => buildPath("logs", name);
    const gap = volumesIn(at("x.tar.ab"), ["x.tar.ab", "x.tar.aa", "x.tar.ba"]);
    assert(gap.paths == [at("x.tar.aa"), at("x.tar.ab"), at("x.tar.ba")] && gap.missing == at("x.tar.ac"),
        "ba comes after az");
    const letters = volumesIn(at("x.tgz.ab"), ["x.tgz.ab", "x.tgz.ac"]);
    assert(letters.missing == at("x.tgz.aa") && letters.main == at("x.tgz.aa"));
    const zero = volumesIn(at("x.zip.001"), ["x.zip.000", "x.zip.001"]);
    assert(zero.paths == [at("x.zip.000"), at("x.zip.001")] && zero.main == at("x.zip.000"));
    const alone = volumesIn(at("X.TAR.GZ.001"), ["X.TAR.GZ.001"]);
    assert(alone.paths == [at("X.TAR.GZ.001")] && alone.main == at("X.TAR.GZ.001") && alone.missing == "");
}

@("volumesOf: the volumes of a folder; a file of no volume, no list of the folder")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = buildPath(tempDir(), "volumes_of_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    foreach (name; ["x.z01", "x.zip", "plain.zip", "a.log.gz.001", "a.log.gz.002"])
        write(buildPath(folder, name), "");
    assert(volumesOf(buildPath(folder, "x.zip")).paths == [buildPath(folder, "x.z01"), buildPath(folder, "x.zip")]);
    assert(volumesOf(buildPath(folder, "a.log.gz.002")).main == buildPath(folder, "a.log.gz.001"));
    assert(volumesOf(buildPath(folder, "plain.zip")).paths.length == 0);
    assert(volumesOf(buildPath(folder, "none.gz.001")).missing == buildPath(folder, "none.gz.001"),
        "a volume not there is missing itself");
}

@("volumesOf: the .zip of a zip of volumes whose .z01 is missing: no zip by its bytes, its folder is listed, .z01 missing")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = buildPath(tempDir(), "volumes_of_no_z01_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "x.z02"), "middle");
    write(buildPath(folder, "x.zip"), "the end of the bytes of a member, then the central directory");
    write(buildPath(folder, "plain.zip"), "PK\x03\x04 a zip");
    write(buildPath(folder, "plain.z02"), "a stray old volume");
    const volumes = volumesOf(buildPath(folder, "x.zip"));
    assert(volumes.missing == buildPath(folder, "x.z01"), volumes.missing);
    assert(volumesOf(buildPath(folder, "plain.zip")).paths.length == 0, "a zip: no list of the folder");
}

version (Posix) @("volumesOf: a pipe named .zip is not opened, no volume")
unittest
{
    import core.sys.posix.fcntl : O_NONBLOCK, O_RDONLY, O_WRONLY, open;
    import core.sys.posix.sys.stat : mkfifo;
    import core.sys.posix.unistd : close, read, write;
    import core.thread : Thread;
    import std.conv : octal, to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.string : toStringz;

    const folder = buildPath(tempDir(), "volumes_of_pipe_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const pipe = buildPath(folder, "x.zip");
    assert(mkfifo(pipe.toStringz, octal!600) == 0);
    // A writer of no zip bytes: whoever opens the pipe to read gets them instead of waiting forever
    auto writer = new Thread({
        const fd = open(pipe.toStringz, O_WRONLY);
        if (fd < 0)
            return;
        write(fd, "abcd".ptr, 4);
        close(fd);
    });
    writer.start();
    const volumes = volumesOf(pipe);
    const reader = open(pipe.toStringz, O_RDONLY | O_NONBLOCK); // lets the writer go if no one opened it
    writer.join();
    char[8] left;
    const got = read(reader, left.ptr, left.length);
    close(reader);
    assert(got == 4, "the bytes of the writer were read: the pipe was opened");
    assert(!volumes.any);
}

@("withoutVolumeNumber: the name of the archive of a numbered volume, other names as they are")
unittest
{
    assert(withoutVolumeNumber("/logs/a.log.gz.002") == "/logs/a.log.gz");
    assert(withoutVolumeNumber("a.TAR.ab") == "a.TAR");
    assert(withoutVolumeNumber("x.z01") == "x.z01", "a set of .z01 is named by its .zip");
    assert(withoutVolumeNumber("app.log.1") == "app.log.1" && withoutVolumeNumber("x.zip") == "x.zip");
}

@("mainPathOf: of a volume its first one, of a file in one the same file in the first, other paths as they are")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import utils.archive.archive_path : archiveMemberPath;

    const folder = buildPath(tempDir(), "main_path_of_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    string at(string name) => buildPath(folder, name);
    foreach (name; ["x.zip.001", "x.zip.002", "y.z01", "y.zip", "plain.zip", "w.zip.002", "w.zip.003", "v.z01"])
        write(at(name), "");
    assert(mainPathOf(at("w.zip.003")) == at("w.zip.003"), "the first missing: the path chosen, which is there");
    assert(mainPathOf(at("v.z01")) == at("v.z01"));
    assert(mainPathOf(at("x.zip.002")) == at("x.zip.001"));
    assert(mainPathOf(at("y.z01")) == at("y.zip"));
    assert(mainPathOf(archiveMemberPath(at("x.zip.002"), "dir/a.log")) == archiveMemberPath(at("x.zip.001"), "dir/a.log"));
    assert(mainPathOf(at("plain.zip")) == at("plain.zip"));
    assert(mainPathOf(archiveMemberPath(at("plain.zip"), "a.log")) == archiveMemberPath(at("plain.zip"), "a.log"));
    assert(mainPathOf("tcp://127.0.0.1:5000") == "tcp://127.0.0.1:5000");
}
