//! The path of a file in an archive, written as if the archive were a folder:
//! `/logs/bundle.zip/dir/trace.dlt`. Split into the archive and the path in it by the first file
//! up the path (a file has no files under it, so no path is both), and put together back.
//! Sciter-free.
module utils.archive.archive_path;

//! A file in an archive
struct ArchivePath
{
    string archive; //! the path of the archive file
    string inner; //! of the file in it, '/' between folders
}

//! @brief Splits `path` at the first file up from it (`isFile` tells), if it isn't one itself
//! @return false if `path` is a file, or there is none up from it
bool splitArchivePath(string path, scope bool delegate(string) isFile, out ArchivePath split)
{
    import std.array : replace;
    import std.path : dirName, isDirSeparator;

    if (!path.length || isFile(path))
        return false;
    for (string up = dirName(path), at = path; up != at; at = up, up = dirName(up))
    {
        if (up == "." || !isFile(up))
            continue;
        auto inner = path[up.length .. $];
        while (inner.length && isDirSeparator(inner[0]))
            inner = inner[1 .. $];
        if (!inner.length)
            return false;
        version (Windows)
            inner = inner.replace('\\', '/');
        split = ArchivePath(up, inner);
        return true;
    }
    return false;
}

//! Whether there is a file at `path`, not a folder nor a pipe; false too if the disk can't tell
bool isFileAt(string path) nothrow
{
    import std.file : exists, isFile;

    try
        return exists(path) && isFile(path);
    catch (Exception)
        return false;
}

//! @brief The file on the disk that holds the source of `path`: the archive of a path in one, else
//! `path` itself (whether it is there or not). What is shown in a folder, what tells it is still there
string diskFileOf(string path)
{
    ArchivePath split;
    return splitArchivePath(path, p => isFileAt(p), split) ? split.archive : path;
}

//! The path of the file `inner` of the archive at `archive`, written with the separator of the system
string archiveMemberPath(string archive, string inner) pure @safe
{
    import std.array : replace;
    import std.path : dirSeparator;

    return archive ~ dirSeparator ~ inner.replace("/", dirSeparator);
}

@("splitArchivePath: at the first file up the path, the rest with '/'")
unittest
{
    bool isFile(string p) => p == "/logs/bundle.zip";

    ArchivePath split;
    assert(splitArchivePath("/logs/bundle.zip/dir/trace.dlt", &isFile, split));
    assert(split == ArchivePath("/logs/bundle.zip", "dir/trace.dlt"));
    assert(splitArchivePath("/logs/bundle.zip/a.log", &isFile, split) && split.inner == "a.log");
}

@("splitArchivePath: a file itself, or no file up the path, is not split")
unittest
{
    bool isFile(string p) => p == "/logs/bundle.zip" || p == "/logs/a.log";

    ArchivePath split;
    assert(!splitArchivePath("/logs/bundle.zip", &isFile, split));
    assert(!splitArchivePath("/logs/a.log", &isFile, split));
    assert(!splitArchivePath("/other/b.log", &isFile, split));
    assert(!splitArchivePath("relative.log", &isFile, split));
    assert(!splitArchivePath("", &isFile, split));
}

@("splitArchivePath: on Windows both separators, the rest with '/'")
unittest
{
    version (Windows)
    {
        bool isFile(string p) => p == `C:\logs\bundle.zip`;

        ArchivePath split;
        assert(splitArchivePath(`C:\logs\bundle.zip\dir/trace.dlt`, &isFile, split));
        assert(split == ArchivePath(`C:\logs\bundle.zip`, "dir/trace.dlt"));
    }
}

@("archiveMemberPath: the archive and the path in it, with the separator of the system; split back")
unittest
{
    import std.path : dirSeparator;

    assert(archiveMemberPath("/logs/b.zip", "dir/t.dlt") == "/logs/b.zip" ~ dirSeparator ~ "dir" ~ dirSeparator ~ "t.dlt");
    bool isFile(string p) => p == "/logs/b.zip";

    ArchivePath split;
    assert(splitArchivePath(archiveMemberPath("/logs/b.zip", "dir/t.dlt"), &isFile, split));
    assert(split == ArchivePath("/logs/b.zip", "dir/t.dlt"));
}

@("diskFileOf: the archive of a path in it, a file itself, or what is not there as it is")
unittest
{
    import std.conv : to;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const archive = buildPath(tempDir(), "archive_path_" ~ thisProcessID.to!string ~ ".zip");
    write(archive, "PK");
    scope (exit)
        remove(archive);
    assert(diskFileOf(archiveMemberPath(archive, "dir/a.log")) == archive);
    assert(diskFileOf(archive) == archive);
    const none = buildPath(tempDir(), "archive_path_none", "a.log");
    assert(diskFileOf(none) == none);
}
