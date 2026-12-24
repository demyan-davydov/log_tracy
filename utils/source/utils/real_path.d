//! realPath: a path with the links on its way resolved, for a file told by its folder whichever way it was reached
//! (macOS: the temp folder is /var/folders/... and /private/var/folders/...).
module utils.real_path;

//! @returns `path` with the links of its folders and its own resolved; of one that isn't there, those of the part that is.
//!   Windows: as it is
string realPath(string path)
{
    version (Posix)
    {
        import core.stdc.stdlib : free;
        import core.sys.posix.stdlib : realpath;
        import std.path : baseName, buildPath, dirName;
        import std.string : fromStringz, toStringz;

        if (path.length == 0)
            return path;
        if (auto resolved = realpath(path.toStringz, null))
        {
            scope (exit)
                free(resolved);
            return resolved.fromStringz.idup;
        }
        const folder = dirName(path);
        return folder == path ? path : buildPath(realPath(folder), baseName(path));
    }
    else
        return path;
}

version (Posix)
@("realPath: links on the way are resolved, of a file not there too")
unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, symlink, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    // The temp folder may be reached by a link itself
    const folder = realPath(buildPath(tempDir, "real_path_" ~ thisProcessID.to!string));
    mkdirRecurse(buildPath(folder, "real"));
    scope (exit)
        rmdirRecurse(folder);
    write(buildPath(folder, "real", "a.log"), "one\n");
    symlink(buildPath(folder, "real"), buildPath(folder, "link"));

    assert(realPath(buildPath(folder, "link", "a.log")) == buildPath(folder, "real", "a.log"), realPath(buildPath(folder, "link", "a.log")));
    assert(realPath(buildPath(folder, "link", "gone", "b.log")) == buildPath(folder, "real", "gone", "b.log"));
    assert(realPath(buildPath(folder, "real", "a.log")) == buildPath(folder, "real", "a.log"));
    assert(realPath("") == "" && realPath("/") == "/");
}
