//! FileStamp: what tells a file read now from the file read before: whether it is there, its
//! size and when it was written last. Two stamps that differ say the file changed (or went);
//! equal ones say nothing for sure, as a size and a time can't.
module utils.file_stamp;

import std.datetime.systime : SysTime;

//! A file as it was at one moment
struct FileStamp
{
    bool exists; /// a file (not a folder) is there; nothing else is set otherwise
    ulong size;
    SysTime modified;
}

//! @returns the stamp of the file at `path` now; never throws: a file that can't be read
//!   counts as gone
FileStamp fileStamp(string path) nothrow
{
    import std.file : DirEntry;

    try
    {
        auto entry = DirEntry(path);
        if (!entry.isFile)
            return FileStamp.init;
        return FileStamp(true, entry.size, entry.timeLastModified);
    }
    catch (Exception)
        return FileStamp.init;
}

@("fileStamp: a file's size and time; gone, a folder or an empty path are none")
unittest
{
    import core.time : seconds;
    import std.conv : to;
    import std.file : mkdirRecurse, remove, rmdirRecurse, setTimes, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const folder = buildPath(tempDir, "file_stamp_test_" ~ thisProcessID.to!string);
    mkdirRecurse(folder);
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.log");
    write(path, "abc");
    const before = fileStamp(path);
    assert(before.exists && before.size == 3);
    assert(fileStamp(path) == before, "the same file: the same stamp");

    setTimes(path, before.modified + 5.seconds, before.modified + 5.seconds);
    assert(fileStamp(path) != before, "written again");
    write(path, "abcd");
    assert(fileStamp(path).size == 4);

    remove(path);
    assert(!fileStamp(path).exists && fileStamp(path) == FileStamp.init);
    assert(!fileStamp(folder).exists, "a folder is no file");
    assert(!fileStamp("").exists);
}
