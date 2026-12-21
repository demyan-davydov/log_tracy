//! writeWhole: writes a file whole or not at all. Its bytes go to a file of its own next to
//! it ("<path>.<random>.part", made new: no file there is written over or followed as a
//! link), which takes the place of the file once they are all there: a file written over
//! stays as it was if the writing fails, and a writing refused before its first byte leaves
//! nothing behind. writeWholeOwnerOnly makes a file only its owner reads and writes (a
//! secret in it: the token of a server), whatever mode the file had.
module utils.whole_file;

//! @brief Writes the file `path` with the bytes `fill` gives, whole or not at all; a file
//! there is replaced. The ".part" file is made at the first bytes (or once `fill` is done,
//! for a file of none): if `fill` throws before them, nothing is made. Throws what `fill`
//! throws, and FileException / ErrnoException if the file can't be written
//! @param fill - gives the bytes in order to `write`; may throw to stop
void writeWhole(string path, scope void delegate(scope void delegate(const(ubyte)[] bytes) write) fill)
{
    writeWholeAs(path, fill, false);
}

// writeWhole, its file the owner's only if `ownerOnly`
private void writeWholeAs(string path, scope void delegate(scope void delegate(const(ubyte)[] bytes) write) fill,
    bool ownerOnly)
{
    import std.file : exists, remove, rename;
    import std.stdio : File;
    import utils.secure_random : secureRandomId;

    // A name nobody else has: a file of the user named "<path>.part" is none of its business
    const part = path ~ "." ~ secureRandomId()[0 .. 12] ~ ".part";
    File file;
    bool made; // the .part file is made: only then it removes it
    void make()
    {
        version (Posix)
        {
            import core.sys.posix.fcntl : O_CREAT, O_EXCL, O_WRONLY, open;
            import std.conv : octal;
            import std.exception : ErrnoException;
            import std.string : toStringz;

            // New or nothing: O_EXCL follows no link and opens no file there
            const fd = open(part.toStringz, O_WRONLY | O_CREAT | O_EXCL, ownerOnly ? octal!600 : octal!666);
            if (fd < 0)
                throw new ErrnoException("can't make " ~ part);
            made = true;
            file.fdopen(fd, "wb");
        }
        else
        {
            file = File(part, "wb");
            made = true;
        }
    }

    try
    {
        fill((const(ubyte)[] bytes) {
            if (!made)
                make();
            file.rawWrite(bytes);
        });
        if (!made)
            make();
        file.close();
        rename(part, path);
    }
    catch (Exception e)
    {
        try
        {
            if (file.isOpen)
                file.close();
            if (made && exists(part))
                remove(part);
        }
        catch (Exception)
        {
        }
        throw e;
    }
}

//! @brief As writeWhole, and the file is its owner's only: mode 0600 on Posix, a file there
//! of another mode too. Windows: as writeWhole (the folder's access rules apply)
void writeWholeOwnerOnly(string path, scope void delegate(scope void delegate(const(ubyte)[] bytes) write) fill)
{
    writeWholeAs(path, fill, true);
}

version (unittest)
{
    private string testFolder(string name)
    {
        import std.conv : to;
        import std.file : mkdirRecurse, tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;

        const folder = buildPath(tempDir, "whole_file_" ~ name ~ "_" ~ thisProcessID.to!string);
        mkdirRecurse(folder);
        return folder;
    }

    // The names of the files in `folder`, sorted
    private string[] filesOf(string folder)
    {
        import std.algorithm.iteration : map;
        import std.algorithm.sorting : sort;
        import std.array : array;
        import std.file : dirEntries, SpanMode;
        import std.path : baseName;

        return dirEntries(folder, SpanMode.shallow).map!(e => baseName(e.name)).array.sort.release;
    }
}

@("writeWhole: the bytes given, in order; a file there replaced; nothing else left")
unittest
{
    import std.file : exists, read, rmdirRecurse, write;
    import std.path : buildPath;

    const folder = testFolder("write");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.bin");
    writeWhole(path, (scope write) { write([1, 2]); write([3]); });
    assert((cast(const(ubyte)[]) read(path)) == [1, 2, 3] && filesOf(folder) == ["a.bin"]);

    write(path, "old");
    writeWhole(path, (scope write) { write([4]); });
    assert((cast(const(ubyte)[]) read(path)) == [4], "replaced");

    const empty = buildPath(folder, "empty.bin");
    writeWhole(empty, (scope write) {});
    assert(exists(empty) && (cast(const(ubyte)[]) read(empty)).length == 0, "a file of no bytes is made");
    assert(filesOf(folder) == ["a.bin", "empty.bin"]);
}

@("writeWhole: fill throwing leaves the file there as it was, and nothing else")
unittest
{
    import std.file : exists, read, rmdirRecurse, write;
    import std.path : buildPath;

    const folder = testFolder("throw");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.bin");

    bool thrown;
    try
        writeWhole(path, (scope write) { throw new Exception("refused"); });
    catch (Exception e)
        thrown = e.msg == "refused";
    assert(thrown && filesOf(folder).length == 0, "refused before its bytes: nothing made");

    write(path, "old");
    thrown = false;
    try
        writeWhole(path, (scope write) { write([1, 2]); throw new Exception("stopped"); });
    catch (Exception e)
        thrown = e.msg == "stopped";
    assert(thrown && (cast(const(ubyte)[]) read(path)) == cast(const(ubyte)[]) "old" && filesOf(folder) == ["a.bin"],
        "stopped midway: the old file stays");
}

@("writeWhole: a file of the user named <path>.part is neither written nor removed")
unittest
{
    import std.file : read, rmdirRecurse, write;
    import std.path : buildPath;

    const folder = testFolder("theirs");
    scope (exit)
        rmdirRecurse(folder);
    const path = buildPath(folder, "a.bin");
    write(path ~ ".part", "theirs");
    try
        writeWhole(path, (scope write) { write([1]); throw new Exception("stopped"); });
    catch (Exception)
    {
    }
    assert(cast(string) read(path ~ ".part") == "theirs", "kept through a failure");
    writeWhole(path, (scope write) { write([2]); });
    assert(cast(string) read(path ~ ".part") == "theirs" && (cast(const(ubyte)[]) read(path)) == [2], "and a success");
    assert(filesOf(folder) == ["a.bin", "a.bin.part"]);
}

@("writeWholeOwnerOnly: the file is its owner's only, a file there of another mode too")
unittest
{
    version (Posix)
    {
        import std.conv : octal;
        import std.file : getAttributes, read, rmdirRecurse, setAttributes, write;
        import std.path : buildPath;

        const folder = testFolder("owner");
        scope (exit)
            rmdirRecurse(folder);
        const path = buildPath(folder, "secret.json");
        writeWholeOwnerOnly(path, (scope write) { write([1]); });
        assert((getAttributes(path) & octal!777) == octal!600, "made 0600");
        assert((cast(const(ubyte)[]) read(path)) == [1]);

        write(path, "old");
        setAttributes(path, octal!644);
        writeWholeOwnerOnly(path, (scope write) { write([2]); });
        assert((getAttributes(path) & octal!777) == octal!600, "a file readable by all becomes its owner's");
        assert((cast(const(ubyte)[]) read(path)) == [2]);
    }
}

@("writeWholeOwnerOnly: a link named <path>.part is not followed: what it points to stays as it was")
unittest
{
    version (Posix)
    {
        import std.conv : octal;
        import std.file : getAttributes, read, rmdirRecurse, setAttributes, symlink, write;
        import std.path : buildPath;

        const folder = testFolder("link");
        scope (exit)
            rmdirRecurse(folder);
        const victim = buildPath(folder, "victim.txt");
        write(victim, "precious");
        setAttributes(victim, octal!644);
        const path = buildPath(folder, "settings.json");
        symlink(victim, path ~ ".part");
        writeWholeOwnerOnly(path, (scope write) { write([1]); });
        assert(cast(string) read(victim) == "precious" && (getAttributes(victim) & octal!777) == octal!644);
        assert((cast(const(ubyte)[]) read(path)) == [1]);
    }
}
