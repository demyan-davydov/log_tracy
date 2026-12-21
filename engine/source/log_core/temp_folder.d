//! The folder the temporary files of sources go to: the spools of streams (StreamSource), the files
//! unpacked from archives (ArchiveSource).
module log_core.temp_folder;

//! @brief The folder the temporary files of sources are made in (AnonFile): the spools of streams,
//! the files unpacked from archives. A place on a disk: a stream has no end and no size limit, a file
//! of an archive may be bigger than the memory, and the temp folder of some Linux systems is memory
//! (tmpfs). The temp folder of the user (macOS and Windows have it on a disk, one for each user); on
//! Linux `/var/tmp`, which is meant for the big and the long-lived and is a disk, unless TMPDIR names
//! a folder
string sourceTempFolder()
{
    import std.file : exists, isDir, tempDir;
    import std.process : environment;

    bool linux;
    version (linux)
        linux = true;
    return folderOf(linux, environment.get("TMPDIR", ""), f => exists(f) && isDir(f), tempDir());
}

//! sourceTempFolder() of a system: @param systemTemp - what the system calls its temp folder
private string folderOf(bool linux, string tmpdir, scope bool delegate(string) isFolder, string systemTemp)
{
    if (!linux || (tmpdir.length && isFolder(tmpdir)))
        return systemTemp; // a TMPDIR that is a folder is what the system tells
    return isFolder("/var/tmp") ? "/var/tmp" : systemTemp;
}

@("folderOf: on Linux the disk folder unless TMPDIR names a folder, elsewhere the temp folder of the system")
unittest
{
    bool there(string folder)
    {
        return folder == "/var/tmp" || folder == "/home/u/tmp";
    }

    assert(folderOf(true, "", &there, "/tmp") == "/var/tmp", "no TMPDIR: the disk, not /tmp");
    assert(folderOf(true, "/home/u/tmp", &there, "/home/u/tmp") == "/home/u/tmp", "TMPDIR is the user's");
    assert(folderOf(true, "/home/u/gone", &there, "/tmp") == "/var/tmp", "a TMPDIR that is no folder");
    assert(folderOf(true, "", f => false, "/tmp") == "/tmp", "no /var/tmp");
    assert(folderOf(false, "", &there, "/var/folders/x/T") == "/var/folders/x/T", "macOS, Windows");
}
