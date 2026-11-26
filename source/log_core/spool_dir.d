//! SpoolDir: where the spool files of streams live, and the clean-up of the ones a process left.
module log_core.spool_dir;

import core.atomic : atomicOp;
import std.conv : octal, to;
import std.file : DirEntry, dirEntries, exists, isDir, mkdirRecurse, remove, SpanMode, tempDir;
import std.path : buildPath;
import std.process : thisProcessID;
import utils.ui_text : UiTextException, uiText;

private shared size_t g_spoolNumber;

//! Where the spools of this user are: a folder of the temp folder named by the user (not made)
string spoolFolderPath()
{
    version (Posix)
    {
        import core.sys.posix.unistd : getuid;

        return buildPath(tempDir(), "log_tracy-spool-" ~ getuid().to!string);
    }
    else
        return buildPath(tempDir(), "log_tracy-spool");
}

//! The folder of the spools of this user, made if it isn't there (for the user only on Posix:
//! the temp folder is shared there). A folder of the user with a looser mode is made private
//! again; one that is another user's, or a link, is refused
//! @throws UiTextException if the folder can't be made, or isn't the user's
string spoolFolder()
{
    const folder = spoolFolderPath();
    version (Posix)
    {
        import core.stdc.errno : EEXIST, errno;
        import core.sys.posix.sys.stat : chmod, lstat, mkdir, stat_t;
        import core.sys.posix.unistd : getuid;
        import core.stdc.string : strerror;
        import std.string : fromStringz, toStringz;

        if (mkdir(folder.toStringz, octal!700) != 0 && errno != EEXIST)
        {
            const reason = strerror(errno).fromStringz.idup; // before anything else changes errno
            throw new UiTextException(uiText("can't make the folder {folder} for the spools: {reason}", "folder",
                folder, "reason", reason));
        }
        // A folder somebody else made (the temp folder is shared) is theirs: the spools in it
        // could be read or replaced. A link is looked at, not what it points to
        enum linkMode = octal!120000; // S_IFLNK
        stat_t info;
        if (lstat(folder.toStringz, &info) != 0 || info.st_uid != getuid()
            || (info.st_mode & octal!170000) == linkMode)
            throw new UiTextException(uiText("the folder {folder} for the spools is not for this user alone",
                "folder", folder));
        if ((info.st_mode & octal!77) != 0)
            chmod(folder.toStringz, octal!700); // the user's own, made private again
    }
    else if (!exists(folder))
        mkdirRecurse(folder);
    return folder;
}

//! The spools of the folder of this user removed at the start of the program (cleanSpools):
//! nothing is made if no stream was ever opened
//! @return how many were removed
size_t cleanSpoolsAtStart()
{
    return cleanSpools(spoolFolderPath());
}

//! A new name for a spool in spoolFolder(): `<id of this process>-<number>.spool`: the id only
//! keeps the names of copies that run together apart
string newSpoolPath()
{
    const number = atomicOp!"+="(g_spoolNumber, 1);
    return buildPath(spoolFolder(), thisProcessID.to!string ~ "-" ~ number.to!string ~ ".spool");
}

//! @brief Removes every spool of the folder (`*.spool`), whose ever it was: what is open stays
//! open on Posix (the file only loses its name), and on Windows it can't be removed and stays
//! @param folder - where the spools are
//! @return how many were removed
size_t cleanSpools(string folder)
{
    if (!exists(folder) || !isDir(folder))
        return 0;
    size_t removed;
    foreach (DirEntry entry; dirEntries(folder, "*.spool", SpanMode.shallow))
    {
        try
        {
            remove(entry.name);
            ++removed;
        }
        catch (Exception)
        {
            // Open and not to be removed (Windows), or no right: stays
        }
    }
    return removed;
}

@("newSpoolPath: names in the folder of the spools, each its own, the id of this process in them")
unittest
{
    import std.file : exists, isDir;
    import std.path : baseName, dirName, extension;

    const first = newSpoolPath();
    const second = newSpoolPath();
    assert(first != second);
    assert(dirName(first) == spoolFolder && isDir(spoolFolder));
    assert(extension(first) == ".spool" && baseName(first).length > thisProcessID.to!string.length);
    assert(baseName(first)[0 .. thisProcessID.to!string.length + 1] == thisProcessID.to!string ~ "-");
    assert(!exists(first), "only named: the source makes the file");
}

@("cleanSpools: every spool of the folder is removed, whose ever it was, files of other names stay")
unittest
{
    import std.file : exists, mkdirRecurse, rmdirRecurse, write;

    const folder = buildPath(tempDir(), "log_tracy_spool_test_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);

    const mine = buildPath(folder, thisProcessID.to!string ~ "-1.spool");
    const other = buildPath(folder, "4000000-7.spool");
    const odd = buildPath(folder, "x.spool");
    const notes = buildPath(folder, "notes.txt");
    foreach (path; [mine, other, odd, notes])
        write(path, "data");

    assert(cleanSpools(folder) == 3);
    assert(!exists(mine) && !exists(other) && !exists(odd), "a spool of a copy that runs is let go too");
    assert(exists(notes), "not a spool");
    assert(cleanSpools(folder) == 0);
    assert(cleanSpools(buildPath(folder, "none")) == 0, "no folder, nothing to clean");
}

@("spoolFolderPath: the folder newSpoolPath names its files in, and it isn't made by asking")
unittest
{
    import std.path : dirName;

    assert(dirName(newSpoolPath()) == spoolFolderPath());
}

version (Posix)
@("spoolFolder: the folder is the user's alone")
unittest
{
    import core.sys.posix.sys.stat : stat, stat_t;
    import core.sys.posix.unistd : getuid;
    import std.string : toStringz;

    stat_t info;
    assert(stat(spoolFolder().toStringz, &info) == 0);
    assert(info.st_uid == getuid());
    assert((info.st_mode & octal!77) == 0, "nobody else can read it or write in it");
}

version (Posix)
@("spoolFolder: a folder of the user with a looser mode is made private again")
unittest
{
    import core.sys.posix.sys.stat : chmod, stat, stat_t;
    import std.string : toStringz;

    const folder = spoolFolder();
    assert(chmod(folder.toStringz, octal!755) == 0);
    assert(spoolFolder() == folder);
    stat_t info;
    assert(stat(folder.toStringz, &info) == 0);
    assert((info.st_mode & octal!77) == 0, "private again");
}
